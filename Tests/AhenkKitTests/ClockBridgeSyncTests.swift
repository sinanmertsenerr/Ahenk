import Foundation
import Testing
@testable import AhenkKit

@Suite("Clock and bridge synchronization")
struct ClockBridgeSyncTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func snapshot(rate: Double = 1) -> NowPlayingSnapshot {
        NowPlayingSnapshot(
            track: Track(id: "meta:Ice", source: .otherApp, title: "Ice", artist: "North", duration: 200),
            bundleIdentifier: "test.browser", elapsedTime: 40, playbackRate: rate, timestamp: start,
            capabilities: .transport
        )
    }

    @Test("Seek confirmation uses the sampled rate and requires a fresh, known position", arguments: [0.0, 0.5, 2.0, 3.0])
    func confirmation(rate: Double) throws {
        var sample = snapshot(rate: rate)
        let seek = try #require(PlaybackExpectation.after(.seek(to: 90), on: sample, at: start + 1, lifetime: 10))
        sample.elapsedTime = 90
        #expect(!seek.isConfirmed(by: sample, at: start + 1))
        sample.timestamp = start + 5
        sample.elapsedTime = 90 + 4 * rate
        sample.isPositionKnown = false
        #expect(!seek.isConfirmed(by: sample, at: start + 5))
        sample.isPositionKnown = true
        #expect(seek.isConfirmed(by: sample, at: start + 5.2))
        sample.elapsedTime = 94
        #expect(!seek.isConfirmed(by: sample, at: start + 5.2))
    }

    @Test("A browser handoff keeps the start order and selected player with a real tab ID")
    func playbackOrder() {
        var core = HubCore(priorities: ["mediaremote": 10, "browser": 20, "other": 20])
        core.setShadowing(true, for: "browser")
        let system = snapshot()
        var tab = system
        tab.instanceIdentifier = "p/9"
        tab.track.source = .youtubeMusic
        tab.track.id = "https://music.youtube.com/watch?v=ahenkMock01"
        var other = system
        other.bundleIdentifier = "other.app"
        core.ingest([system], from: "mediaremote", now: start)
        core.ingest([other], from: "other", now: start + 1)
        core.ingest([tab], from: "browser", now: start + 2)
        #expect(core.state.activeID == PlayerID(snapshot: other))
        #expect(core.state.player(PlayerID(snapshot: tab))?.playingSince == start)
        core.choose(PlayerID(snapshot: tab), now: start + 3)
        core.ingest([], from: "browser", now: start + 4)
        #expect(core.state.activeID == PlayerID(snapshot: system))
        core.ingest([tab], from: "browser", now: start + 5)
        #expect(core.state.activeID == PlayerID(snapshot: tab))
        #expect(core.provider(for: .pause, on: PlayerID(snapshot: tab)) == "browser")
        #expect(core.state.conflict == nil)
    }

    @Test("Clip requests retain the optional preferred recording on the wire")
    func wireRecording() throws {
        var request = BridgeRequest(id: "r1", kind: .clip, site: "youtubeMusic", videoID: "ahenkMock0V")
        let legacy = try BridgeOutbound.request(request).encoded()
        #expect(!String(decoding: legacy, as: UTF8.self).contains("expectedSongId"))
        request.expectedSongID = "ahenkMock02"
        let message = BridgeOutbound.request(request)
        let data = try message.encoded()
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["expectedSongId"] as? String == "ahenkMock02")
        #expect(try BridgeOutbound.decode(data) == message)
    }
}

extension ClockBridgeSyncTests {
    @Test("A tab stall freezes playback until a newer clock reports playing")
    func bufferingHandoff() {
        var core = HubCore(priorities: ["mediaremote": 10, "browser": 20])
        core.setShadowing(true, for: "browser")
        var system = snapshot()
        system.track.title = "Ice - YouTube Music"
        var tab = snapshot()
        tab.instanceIdentifier = "profile/9"
        tab.track.source = .youtubeMusic
        tab.track.id = "https://music.youtube.com/watch?v=ahenkMock01"
        core.ingest([system], from: "mediaremote", now: start)
        core.ingest([tab], from: "browser", now: start + 0.1)
        // Buffering or explicit pause on the bridge freezes the clock.
        tab.setPlaying(false, at: start + 1)
        core.ingest([tab], from: "browser", now: start + 1)
        #expect(core.state.activeID == PlayerID(snapshot: tab))
        #expect(core.state.activeSnapshot?.isPlaying == false)
        #expect(core.state.activeSnapshot?.elapsed(at: start + 3) == 41)

        // A delayed older MediaRemote playing sample for the same recording
        // arriving after the bridge pause must not restart or override playback.
        var stale = system
        stale.elapsedTime = 40.5
        stale.timestamp = start + 0.5
        core.ingest([stale], from: "mediaremote", now: start + 1.5)
        #expect(core.state.activeID == PlayerID(snapshot: tab))
        #expect(core.state.activeSnapshot?.isPlaying == false)
        #expect(core.state.activeSnapshot?.elapsed(at: start + 3) == 41)

        // An older MediaRemote playing sample for a different recording in the
        // same browser is not blocked by the paused tab.
        var otherSong = snapshot()
        otherSong.track.id = "meta:Different"
        otherSong.track.title = "Different Song"
        otherSong.timestamp = start + 0.5
        core.ingest([otherSong], from: "mediaremote", now: start + 2)
        #expect(core.state.activeID == PlayerID(snapshot: otherSong))
        #expect(core.state.activeSnapshot?.isPlaying == true)

        // Restore stale same-recording sample: stays blocked behind paused tab.
        core.ingest([stale], from: "mediaremote", now: start + 2.2)
        #expect(core.state.activeID == PlayerID(snapshot: tab))
        #expect(core.state.activeSnapshot?.isPlaying == false)

        // Only a genuinely newer MediaRemote playing sample can take over.
        system.timestamp = start + 3
        core.ingest([system], from: "mediaremote", now: start + 3)
        #expect(core.state.activeID == PlayerID(snapshot: system))
        #expect(core.state.activeSnapshot?.isPlaying == true)
    }

    @Test("The router forwards expectedSongID for exact counterpart selection and a closed socket stops accepting commands during grace")
    @MainActor
    func clipAndDisconnect() async throws {
        let server = BrowserBridgeServer(configuration: .init(basePort: Int.random(in: 51000...51990), appVersion: "test"))
        server.start()
        defer { server.stop() }
        try #require(await eventually { if case .listening = server.currentStatus { true } else { false } })
        guard case .listening(let port) = server.currentStatus else { return }
        let client = BridgeLoopbackClient(port: port, origin: BridgeLoopbackClient.extensionOrigin)
        _ = try await client.greet(profile: "test")
        let tab = BridgeTab(tabID: 5, site: "youtubeMusic", title: "Ice", artist: "North", position: 10,
                            sampledAt: Date().timeIntervalSince1970 * 1000, state: .playing, capabilities: [.clip, .playPause])
        try await client.send(.tab(tab))
        try #require(await eventually { server.currentTabs.count == 1 })
        let before = server.currentTabs
        let router = BridgePlaybackRouter(server: server)

        let counterparts: [String: BridgeClip] = [
            "ahenkMock01": BridgeClip(
                videoID: "ahenkMock0V", songID: "ahenkMock01", songSeconds: 214,
                direction: .primary, songVideoType: "MUSIC_VIDEO_TYPE_ATV",
                segments: [BridgeClip.Segment(video: 10, song: 0, duration: 120)]
            ),
            "ahenkMock02": BridgeClip(
                videoID: "ahenkMock0V", songID: "ahenkMock02", songSeconds: 218,
                direction: .counterpart, songVideoType: "MUSIC_VIDEO_TYPE_ATV",
                segments: [BridgeClip.Segment(video: 41, song: 0.613, duration: 120)]
            ),
        ]

        // Forwarding expectedSongID selects the exact counterpart recording.
        async let exactReply = router.clipResult(ofVideo: "ahenkMock0V", expectedSongID: "ahenkMock02")
        guard case .request(let exactRequest) = try await client.receive() else {
            Issue.record("Missing clip request with expectedSongID")
            return
        }
        #expect(exactRequest.tabID == 5 && exactRequest.kind == .clip && exactRequest.videoID == "ahenkMock0V")
        #expect(exactRequest.expectedSongID == "ahenkMock02")
        let chosenExact = try #require(exactRequest.expectedSongID.flatMap { counterparts[$0] } ?? counterparts["ahenkMock01"])
        try await client.send(.result(BridgeResult(id: exactRequest.id, ok: true, tabID: 5, clip: chosenExact)))
        #expect(await exactReply == .success(counterparts["ahenkMock02"]!))

        // Omitting expectedSongID leaves it nil on the wire and falls back to the default counterpart.
        async let defaultReply = router.clipResult(ofVideo: "ahenkMock0V")
        guard case .request(let defaultRequest) = try await client.receive() else {
            Issue.record("Missing default clip request")
            return
        }
        #expect(defaultRequest.expectedSongID == nil)
        let chosenDefault = try #require(defaultRequest.expectedSongID.flatMap { counterparts[$0] } ?? counterparts["ahenkMock01"])
        try await client.send(.result(BridgeResult(id: defaultRequest.id, ok: true, tabID: 5, clip: chosenDefault)))
        #expect(await defaultReply == .success(counterparts["ahenkMock01"]!))

        // Unpaired videos still surface explicit .noPairing.
        async let missReply = router.clipResult(ofVideo: "ahenkMock0V", expectedSongID: "ahenkMock02")
        guard case .request(let missRequest) = try await client.receive() else {
            Issue.record("Missing clip miss request")
            return
        }
        #expect(missRequest.expectedSongID == "ahenkMock02")
        try await client.send(.result(BridgeResult(id: missRequest.id, ok: false, outcome: .notFound)))
        #expect(await missReply == .failure(.noPairing))

        client.close()
        try #require(await eventually { server.connectedBrowsers.isEmpty })
        #expect(server.currentTabs == before)
        #expect(await server.send(.pause, toTab: "test/5") == false)
    }
}
