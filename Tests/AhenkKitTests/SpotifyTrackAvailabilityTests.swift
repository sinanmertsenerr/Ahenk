import Foundation
import Testing
@testable import AhenkKit

// Invented tracks only.

private final class PageFetcher: HTTPFetching, @unchecked Sendable {
    var pages: [String: (String, Int)] = [:]
    var asked = 0
    func get(_ url: URL) async throws -> (data: Data, status: Int) {
        asked += 1
        guard let page = pages[url.lastPathComponent] else { throw URLError(.notConnectedToInternet) }
        return (Data(page.0.utf8), page.1)
    }
}

private struct TableFinder: SpotifyTrackFinding {
    var ids: [SongQuery: String]
    func spotifyTrackIDs(for songs: [SongQuery]) async -> [SongQuery: String] { ids.filter { songs.contains($0.key) } }
}

@Suite("Whether Spotify can play a track")
struct SpotifyTrackAvailabilityTests {
    static func page(playable: Bool?) -> String {
        let field = playable.map { #""isPlayable":\#($0),"# } ?? ""
        return #"<html><script id="__NEXT_DATA__" type="application/json">{"props":{"pageProps":{"state":{"data":{"entity":{"type":"track","name":"Velvet Harbor Lights",\#(field)"artists":[{"name":"Orchid Telemetry"}]}}}}}}</script></html>"#
    }

    let playing = "4uLU6hMCjMI75M1A2tKUQC"
    let gone = "1301WleyT98MSxVHPZCA6M"
    let unread = "7ouMYWpwJ422jRcDASZB7P"

    @Test("The embed page says whether its track plays")
    func page() {
        #expect(SpotifyTrackAvailability.isPlayable(inEmbedPage: Self.page(playable: true)) == true)
        #expect(SpotifyTrackAvailability.isPlayable(inEmbedPage: Self.page(playable: false)) == false)
        #expect(SpotifyTrackAvailability.isPlayable(inEmbedPage: Self.page(playable: nil)) == nil, "a page that does not say")
        #expect(SpotifyTrackAvailability.isPlayable(inEmbedPage: "<html></html>") == nil)
    }

    @Test("Asked once per track and kept; what cannot be told is not an answer")
    func kept() async {
        final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_800_000_000) }
        let clock = Clock()
        let fetcher = PageFetcher()
        fetcher.pages = [playing: (Self.page(playable: true), 200), gone: (Self.page(playable: false), 200), "0000000000000000000000": ("", 404)]
        let availability = SpotifyTrackAvailability(fetcher: fetcher, cache: CatalogCache(directory: nil), clock: { clock.now })
        #expect(await availability.isPlayable(trackID: playing) == true)
        #expect(await availability.isPlayable(trackID: gone) == false)
        #expect(await availability.isPlayable(trackID: "0000000000000000000000") == false, "no such track")
        #expect(await availability.isPlayable(trackID: unread) == nil, "offline: not told")
        #expect(await availability.isPlayable(trackID: "not an id") == false)
        let asked = fetcher.asked
        #expect(await availability.isPlayable(trackID: playing) == true)
        #expect(await availability.isPlayable(trackID: gone) == false)
        #expect(fetcher.asked == asked, "kept")
        // A track that could not be played is looked at again the next day (it may be back).
        clock.now += 2 * 86_400
        fetcher.pages[gone] = (Self.page(playable: true), 200)
        #expect(await availability.isPlayable(trackID: gone) == true)
    }

    @Test("A mapping service's track is passed on only when Spotify can play it")
    func finder() async {
        let fetcher = PageFetcher()
        fetcher.pages = [playing: (Self.page(playable: true), 200), gone: (Self.page(playable: false), 200)]
        let availability = SpotifyTrackAvailability(fetcher: fetcher, cache: CatalogCache(directory: nil))
        let here = SongQuery(title: "Velvet Harbor Lights", artist: "Orchid Telemetry", album: "")
        let takenDown = SongQuery(title: "Quiet Engines", artist: "Nadia Ferro", album: "")
        let notTold = SongQuery(title: "Saffron Static", artist: "Kestrel & Vale", album: "")
        let finder = PlayableSpotifyFinder(TableFinder(ids: [here: playing, takenDown: gone, notTold: unread]), availability: availability)
        let found = await finder.spotifyTrackIDs(for: [here, takenDown, notTold])
        #expect(found[here] == playing)
        #expect(found[takenDown] == nil, "Spotify would stop what plays and start nothing")
        #expect(found[notTold] == unread, "what could not be looked at is tried")
    }

    @Test("A Spotify that was sent a track it cannot play stands stopped with no track")
    func refused() {
        func check(_ state: String, _ id: String, _ position: String = "0") -> ScriptValue {
            .list([.text("state"), .text(state), .text(id), .text(position)])
        }
        #expect(SpotifyAppScripts.isEmpty(check: check("stopped", "")))
        #expect(!SpotifyAppScripts.isEmpty(check: check("stopped", "spotify:track:\(playing)")), "stopped on a track it holds")
        #expect(!SpotifyAppScripts.isEmpty(check: check("playing", "spotify:track:\(playing)", "1,2")))
        #expect(!SpotifyAppScripts.isEmpty(check: check("paused", "")))
        #expect(!SpotifyAppScripts.isEmpty(check: .list([.text("notrunning")])))
    }
}
