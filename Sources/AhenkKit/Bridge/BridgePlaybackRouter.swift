import Foundation
import os

/// Plays picks, lists playlists, reads queues and volumes on music sites,
/// through the browser extension (`BrowserBridgeServer` requests), following
/// `BrowserPlaybackPolicy`.
public final class BridgePlaybackRouter: BrowserPlaybackRouting, @unchecked Sendable {
    // Safety: `server` is Sendable; `playlistURLs` is behind its lock.
    private let server: BrowserBridgeServer
    private let activePlayer: @Sendable () -> PlayerID?
    private let accessPolicy: @Sendable (MusicSource, BrowserPlaybackPolicy.Intent) -> YouTubeMusicPlayback.BridgeAccess
    private let playlistURLs = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
    private static let log = AhenkLogger(category: "bridge")

    /// Playing a pick can mean loading a search page and its results.
    public static let playTimeout: TimeInterval = 25
    public static let readTimeout: TimeInterval = 10

    public init(
        server: BrowserBridgeServer,
        activePlayer: @escaping @Sendable () -> PlayerID? = { nil },
        access: @escaping @Sendable (MusicSource, BrowserPlaybackPolicy.Intent) -> YouTubeMusicPlayback.BridgeAccess
    ) {
        self.server = server
        self.activePlayer = activePlayer
        self.accessPolicy = access
    }

    public convenience init(
        server: BrowserBridgeServer,
        canUseSite: @escaping @Sendable (MusicSource, BrowserPlaybackPolicy.Intent) -> Bool = { _, _ in true }
    ) {
        self.init(server: server, access: { source, intent in
            canUseSite(source, intent) ? .anyBrowser : .denied
        })
    }

    public var isConnected: Bool { !server.connectedBrowsers.isEmpty }

    public var extensionNeedsReload: Bool {
        server.connectedBrowsers.contains { ExtensionVersion.needsReload(reported: $0.extensionVersion) }
    }

    private func route(for site: MusicSource, intent: BrowserPlaybackPolicy.Intent = .controls) -> BrowserPlaybackPolicy.Route {
        let access = accessPolicy(site, intent)
        guard access.isAllowed else { return .noExtension }
        let active = activePlayer()
        // A pick can intentionally target the Dock app while a regular
        // browser is active. Within that destination never switch tabs.
        let target = active.flatMap { player -> PlayerID? in
            guard player.source == site else { return nil }
            if intent == .pick, !access.allows(bundleIdentifier: player.bundleIdentifier) { return nil }
            return player
        }
        let browsers = server.connectedBrowsers.filter {
            access.allows(bundleIdentifier: $0.bundleIdentifier)
                && (target?.bundleIdentifier == nil || target?.bundleIdentifier == $0.bundleIdentifier)
        }
        return BrowserPlaybackPolicy.route(
            for: site, tabs: browsers.flatMap(\.tabs), connections: browsers.map(\.id), active: target
        )
    }

    // MARK: Playing a pick

    public func play(_ request: BrowserPlayRequest) async -> BrowserPlayOutcome {
        guard let site = BrowserSite(source: request.site) else { return .failed("not a music site") }
        let song = BrowserPlaybackPolicy.bridgeSong(request.song, on: request.site, spotifyTrackID: request.spotifyTrackID)
        let target: (connection: Int, tabID: Int?)
        switch route(for: request.site, intent: .pick) {
        case .noExtension: return .noExtension
        case .tab(let connection, let tabID): target = (connection, tabID)
        case .newTab(let connection): target = (connection, nil)
        }
        Self.log.info("Bridge: asking \(site.rawValue) to play a pick\(target.tabID == nil ? " in a new tab" : "")")
        let result = await server.request({ id in
            BridgeRequest(id: id, kind: .play, site: site.rawValue, tabID: target.tabID, song: song)
        }, on: target.connection, timeout: Self.playTimeout)
        let outcome = BrowserPlaybackPolicy.outcome(of: result)
        Self.log.info("Bridge: \(site.rawValue) answered the pick: \(Self.describe(outcome))")
        return outcome
    }

    private static func describe(_ outcome: BrowserPlayOutcome) -> String {
        switch outcome {
        case .started: "started"
        case .opened: "shown, not started (the browser lets a page play only after a click in it)"
        case .notFound: "not found"
        case .noTab: "no tab of the site"
        case .noExtension: "no extension"
        case .failed(let reason): "failed (\(reason))"
        }
    }

    // MARK: Playlists

    public func playlists(on source: MusicSource) async -> [CatalogPlaylist]? {
        guard let site = BrowserSite(source: source), case .tab(let connection, let tabID) = route(for: source) else { return nil }
        let result = await server.request({ id in
            BridgeRequest(id: id, kind: .playlists, site: site.rawValue, tabID: tabID)
        }, on: connection, timeout: Self.readTimeout)
        guard let result, result.ok, let lists = result.playlists else { return nil }
        playlistURLs.withLock { urls in
            for list in lists { if let url = list.url { urls[BrowserPlaybackPolicy.playlistID(list.id, on: site)] = url } }
        }
        return lists.compactMap { BrowserPlaybackPolicy.catalogPlaylist($0, on: site) }
    }

    public func songs(ofPlaylist id: String, on source: MusicSource) async -> [CatalogSong] {
        guard let (site, ownID) = BrowserPlaybackPolicy.parsePlaylistID(id), site.source == source,
              case .tab(let connection, let tabID) = route(for: source)
        else { return [] }
        let url = playlistURLs.withLock { $0[id] }
        let result = await server.request({ requestID in
            BridgeRequest(id: requestID, kind: .playlistSongs, site: site.rawValue, tabID: tabID, playlistID: ownID, playlistURL: url)
        }, on: connection, timeout: Self.readTimeout)
        return (result?.songs ?? []).map { BrowserPlaybackPolicy.catalogSong($0, on: site) }
    }

    public func playPlaylist(_ id: String, from index: Int?, on source: MusicSource) async -> BrowserPlayOutcome {
        guard let (site, ownID) = BrowserPlaybackPolicy.parsePlaylistID(id), site.source == source else { return .notFound }
        let target: (connection: Int, tabID: Int?)
        switch route(for: source, intent: .pick) {
        case .noExtension: return .noExtension
        case .tab(let connection, let tabID): target = (connection, tabID)
        case .newTab(let connection): target = (connection, nil)
        }
        let url = playlistURLs.withLock { $0[id] }
        let result = await server.request({ requestID in
            BridgeRequest(id: requestID, kind: .playPlaylist, site: site.rawValue, tabID: target.tabID, playlistID: ownID, playlistURL: url, index: index)
        }, on: target.connection, timeout: Self.playTimeout)
        let outcome = BrowserPlaybackPolicy.outcome(of: result)
        Self.log.info("Bridge: \(site.rawValue) answered the playlist: \(Self.describe(outcome))")
        return outcome
    }

    // MARK: A song's music video

    /// Where a song falls in its music video, as YouTube Music pairs the
    /// two (`BridgeClip`): asked of a YouTube Music tab that can say.
    /// `nil`: no such tab, or the site pairs the video with no song for
    /// this listener.
    public func clip(ofVideo videoID: String) async -> BridgeClip? {
        try? await clipResult(ofVideo: videoID).get()
    }

    /// The exact tab that can answer now. Connection ID changes on
    /// reconnect even when the profile and tab key stay the same.
    public var clipTab: BrowserTabReport? { try? clipTarget().get() }

    private func clipTarget() -> Result<BrowserTabReport, BridgeFailure> {
        let access = accessPolicy(.youtubeMusic, .captions)
        guard access.isAllowed else { return .failure(.noCapability) }
        let active = activePlayer()
        let browsers = server.connectedBrowsers.filter { access.allows(bundleIdentifier: $0.bundleIdentifier) }
        guard !browsers.isEmpty else { return .failure(.disconnected) }
        let tabs = browsers.flatMap(\.tabs)
        let capable = tabs.filter { $0.bridgeCapabilities.contains(.clip) }
        if let tab = BrowserPlaybackPolicy.tab(for: .youtubeMusic, among: capable, active: active) {
            return .success(tab)
        }
        return .failure(BrowserPlaybackPolicy.tab(for: .youtubeMusic, among: tabs, active: active) == nil
            ? .tabMissing : .noCapability)
    }

    public func clipResult(ofVideo videoID: String, expectedSongID: String? = nil) async -> Result<BridgeClip, BridgeFailure> {
        guard BrowserSite.youtubeVideoID(videoID) == videoID else { return .failure(.rejected("invalid-video-id")) }
        let tab: BrowserTabReport
        switch clipTarget() {
        case .success(let target): tab = target
        case .failure(let failure): return .failure(failure)
        }
        guard let connection = tab.connectionID, let tabID = tab.browserTabID else { return .failure(.tabMissing) }
        let answer = await server.requestResult({ id in
            BridgeRequest(id: id, kind: .clip, site: BrowserSite.youtubeMusic.rawValue, tabID: tabID, videoID: videoID, expectedSongID: expectedSongID)
        }, on: connection, timeout: Self.readTimeout)
        return answer.flatMap { result in
            guard result.tabID == nil || result.tabID == tabID else { return .failure(.invalidResponse) }
            guard result.ok else {
                if result.error == "tab-missing" || result.outcome == .noTab { return .failure(.tabMissing) }
                if result.error == "no-capability" { return .failure(.noCapability) }
                if let reason = result.error { return .failure(.rejected(reason)) }
                return .failure(result.outcome == .notFound ? .noPairing : .invalidResponse)
            }
            guard let clip = result.clip, clip.videoID == videoID,
                  let song = clip.songID, song != videoID, BrowserSite.youtubeVideoID(song) == song
            else { return .failure(.invalidResponse) }
            return .success(clip)
        }
    }

    /// The words a video's own captions hear in it, timed for that video
    /// (`nil`: no tab can read them, the video has none, or it was read
    /// before and had none). Asked of a YouTube tab, whichever is open.
    public func videoWords(inTab tabID: Int?, videoID: String) async -> [RecognizedWord]? {
        guard BrowserSite.youtubeVideoID(videoID) == videoID else { return nil }
        let ytmAccess = accessPolicy(.youtubeMusic, .captions)
        let ytAccess = accessPolicy(.youtube, .captions)
        let tabs = server.currentTabs.filter { tab in
            switch tab.site {
            case .youtubeMusic: ytmAccess.allows(bundleIdentifier: tab.browserBundleIdentifier)
            case .youtube: ytAccess.allows(bundleIdentifier: tab.browserBundleIdentifier)
            default: false
            }
        }
        let active = activePlayer()
        let tab: BrowserTabReport?
        if let active, active.source == .youtubeMusic || active.source == .youtube {
            tab = BrowserPlaybackPolicy.tab(for: active.source, among: tabs, active: active)
            if let tabID, tab?.browserTabID != tabID { return nil }
        } else if let tabID {
            let matches = tabs.filter { $0.browserTabID == tabID }
            tab = matches.count == 1 ? matches.first : nil
        } else {
            tab = BrowserPlaybackPolicy.tab(for: .youtubeMusic, among: tabs)
                ?? BrowserPlaybackPolicy.tab(for: .youtube, among: tabs)
        }
        guard let tab, let connection = tab.connectionID, let id = tab.browserTabID else { return nil }
        let key = "\(connection)/\(id)/\(videoID)"
        if let words = wordsCache.withLock({ $0[key] }) { return words.isEmpty ? nil : words }
        let result = await server.request({ requestID in
            BridgeRequest(id: requestID, kind: .captions, site: tab.site.rawValue, tabID: id, videoID: videoID)
        }, on: connection, timeout: Self.readTimeout)
        guard let result, result.ok else { return nil }
        let words = (result.captions ?? []).flatMap { line -> [RecognizedWord] in
            if let words = line.words, !words.isEmpty {
                return words.map { RecognizedWord(text: $0.text, start: $0.start, end: $0.end ?? $0.start + 0.3) }
            }
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? [] : [RecognizedWord(text: text, start: line.start, end: line.end ?? line.start + 3)]
        }
        wordsCache.withLock { $0[key] = words }
        return words.isEmpty ? nil : words
    }

    /// Videos whose words were asked for, and what they had (empty: none).
    private let wordsCache = OSAllocatedUnfairLock<[String: [RecognizedWord]]>(initialState: [:])

    // MARK: Queue

    public func queue(on source: MusicSource) async -> BrowserQueue? {
        guard let site = BrowserSite(source: source), case .tab(let connection, let tabID) = route(for: source) else { return nil }
        let tab = server.currentTabs.first { $0.connectionID == connection && $0.browserTabID == tabID }
        guard tab?.bridgeCapabilities.contains(.queue) == true else { return nil }
        let result = await server.request({ id in
            BridgeRequest(id: id, kind: .queue, site: site.rawValue, tabID: tabID)
        }, on: connection, timeout: Self.readTimeout)
        guard let result, result.ok, let items = result.queue else { return nil }
        return BrowserQueue(
            site: source,
            items: items.map { BrowserQueue.Item(index: $0.index, song: BrowserPlaybackPolicy.catalogSong($0.song, on: site), isCurrent: $0.isCurrent) },
            canRemove: tab?.bridgeCapabilities.contains(.queueEdit) == true
        )
    }

    public func playQueueItem(_ index: Int, on source: MusicSource) async -> Bool {
        await simpleRequest(.playQueueItem, on: source, index: index)
    }

    public func removeQueueItem(_ index: Int, on source: MusicSource) async -> Bool {
        await simpleRequest(.removeQueueItem, on: source, index: index)
    }

    // MARK: Volume

    public func volume(on source: MusicSource) async -> Double? {
        guard let site = BrowserSite(source: source), case .tab(let connection, let tabID) = route(for: source) else { return nil }
        let result = await server.request({ id in
            BridgeRequest(id: id, kind: .volume, site: site.rawValue, tabID: tabID)
        }, on: connection, timeout: Self.readTimeout)
        return result?.ok == true ? result?.volume : nil
    }

    public func setVolume(_ volume: Double, on source: MusicSource) async {
        _ = await simpleRequest(.setVolume, on: source, volume: min(1, max(0, volume)))
    }

    public func hasVolume(on source: MusicSource) -> Bool {
        guard case .tab(let connection, let tabID) = route(for: source) else { return false }
        return server.currentTabs.contains {
            $0.connectionID == connection && $0.browserTabID == tabID && $0.bridgeCapabilities.contains(.volume)
        }
    }

    private func simpleRequest(_ kind: BridgeRequest.Kind, on source: MusicSource, index: Int? = nil, volume: Double? = nil) async -> Bool {
        guard let site = BrowserSite(source: source), case .tab(let connection, let tabID) = route(for: source) else { return false }
        let result = await server.request({ id in
            BridgeRequest(id: id, kind: kind, site: site.rawValue, tabID: tabID, index: index, volume: volume)
        }, on: connection, timeout: Self.readTimeout)
        return result?.ok == true
    }
}
