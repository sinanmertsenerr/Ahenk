import Foundation
import Testing
@testable import AhenkKit

@Suite("Wallpaper: the song's video as YouTube files it")
struct YouTubeMusicMatchTests {
    private func entry(_ id: String, _ title: String, _ artists: [String], _ duration: TimeInterval?, _ kind: YouTubeMusicEntry.Kind) -> YouTubeMusicEntry {
        YouTubeMusicEntry(id: id, title: title, artists: artists, duration: duration, kind: kind)
    }

    @Test("An official video named after the song beats every upload")
    func named() {
        let entries = [
            entry("fan00000001", "Nova Atlas - Glass Harbor (Lyrics)", ["Some Fan"], 201, .userUpload),
            entry("off00000001", "Glass Harbor", ["Nova Atlas"], 214, .officialVideo),
            entry("off00000002", "Glass Harbor", ["Nova Atlas"], 290, .officialVideo),
        ]
        let found = YouTubeMusicMatcher.officialVideo(among: entries, title: "Glass Harbor (feat. Mira Sol)", artist: "Nova Atlas", duration: 200)
        #expect(found?.id == "off00000001", "the cut closest to the song's length")
    }

    @Test("A session's video is the song's when both artists and the length agree")
    func session() {
        let entries = [
            entry("ses00000001", "Nova Atlas x Mira Sol | Tide Room Session", ["Nova Atlas", "Mira Sol"], 204, .officialVideo),
            entry("fan00000001", "Nova Atlas - Glass Harbor", ["A Channel"], 200, .userUpload),
        ]
        #expect(YouTubeMusicMatcher.officialVideo(among: entries, title: "Glass Harbor", artist: "Nova Atlas, Mira Sol", duration: 200)?.id == "ses00000001")
        #expect(YouTubeMusicMatcher.officialVideo(among: entries, title: "Glass Harbor", artist: "Nova Atlas", duration: 200) == nil, "one artist is not enough without the name")
        #expect(YouTubeMusicMatcher.officialVideo(among: entries, title: "Glass Harbor", artist: "Nova Atlas, Mira Sol", duration: 240) == nil, "nor another length")
    }

    @Test("Another artist's video, another take and another song stay out")
    func others() {
        let entries = [
            entry("oth00000001", "Glass Harbor", ["Juniper Coast"], 200, .officialVideo),
            entry("liv00000001", "Glass Harbor (Live)", ["Nova Atlas"], 205, .officialVideo),
            entry("oth00000002", "Undertow Parade", ["Nova Atlas"], 200, .officialVideo),
            entry("flm00000001", "Glass Harbor (The Film)", ["Nova Atlas"], 900, .officialVideo),
        ]
        #expect(YouTubeMusicMatcher.officialVideo(among: entries, title: "Glass Harbor", artist: "Nova Atlas", duration: 200) == nil)
    }

    @Test("Without a video, the label's recording of the same length")
    func recording() {
        let entries = [
            entry("art00000001", "Glass Harbor (feat. Mira Sol)", ["Nova Atlas"], 201, .artTrack),
            entry("art00000002", "Glass Harbor", ["Nova Atlas"], 260, .artTrack),
            entry("art00000003", "Glass Harbor Nights", ["Nova Atlas"], 200, .artTrack),
        ]
        #expect(YouTubeMusicMatcher.recording(among: entries, title: "Glass Harbor", artist: "Nova Atlas", duration: 200)?.id == "art00000001")
        #expect(YouTubeMusicMatcher.recording(among: entries, title: "Glass Harbor", artist: "Juniper Coast", duration: 200) == nil)
    }

    @Test("Reading an answer: title, artists, length and what YouTube calls it")
    func reading() throws {
        let json = """
        {"contents":[{"musicResponsiveListItemRenderer":{"flexColumns":[
          {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Glass Harbor","navigationEndpoint":{"watchEndpoint":{"videoId":"off00000001",
            "watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_OMV"}}}}}]}}},
          {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Nova Atlas","navigationEndpoint":{"browseEndpoint":{"browseId":"UC1"}}},
            {"text":" & "},{"text":"Mira Sol","navigationEndpoint":{"browseEndpoint":{"browseId":"UC2"}}},{"text":" • "},{"text":"1.2M views"},{"text":" • "},{"text":"3:34"}]}}}
        ]}}]}
        """
        let entries = try #require(YouTubeMusicMatcher.entries(from: Data(json.utf8)))
        #expect(entries == [YouTubeMusicEntry(id: "off00000001", title: "Glass Harbor", artists: ["Nova Atlas", "Mira Sol"], duration: 214, kind: .officialVideo)])
        #expect(YouTubeMusicMatcher.seconds("1:02:03") == 3723 && YouTubeMusicMatcher.seconds("views") == nil)
    }

    @Test("A closer upload cannot replace an OMV or acquire its provenance")
    func closerUpload() {
        let entries = [
            YouTubeMusicEntry(id: "lab00000001", title: "Kaya X Deniz X Mira - Last Light", artists: ["North Records"], duration: 262, kind: .userUpload),
            YouTubeMusicEntry(id: "omv00000001", title: "Last Light (feat. Deniz)", artists: ["Mira", "Kaya"], duration: 293, kind: .officialVideo),
            YouTubeMusicEntry(id: "lyr00000001", title: "Kaya X Deniz X Mira - Last Light LYRICS", artists: ["someone"], duration: 262, kind: .userUpload),
        ]
        let found = YouTubeMusicMatcher.officialVideo(among: entries, title: "Last Light", artist: "Mira, Kaya, Deniz", duration: 245)
        #expect(found?.id == "omv00000001")
        #expect(found?.kind == .officialVideo)
        // Close enough in length: YouTube's word stands.
        #expect(YouTubeMusicMatcher.officialVideo(among: entries, title: "Last Light", artist: "Mira, Kaya, Deniz", duration: 280)?.id == "omv00000001")
        // A shortened release: the real, longer video stays, although a
        // cut-down copy far below it fits the length.
        let cut = [
            YouTubeMusicEntry(id: "omv00000002", title: "Last Light (feat. Deniz)", artists: ["Mira", "Kaya"], duration: 285, kind: .officialVideo),
            YouTubeMusicEntry(id: "cut00000001", title: "Mira, Kaya, Deniz - Last Light (Clean)", artists: ["somebody"], duration: 226, kind: .userUpload),
        ]
        #expect(YouTubeMusicMatcher.officialVideo(among: cut, title: "Last Light", artist: "Mira, Kaya, Deniz", duration: 229)?.id == "omv00000002")
        // A lyric video or a copy that names one artist of three is not it.
        let weak = [entries[1], entries[2], YouTubeMusicEntry(id: "fan00000001", title: "Mira - Last Light", artists: ["fan"], duration: 262, kind: .userUpload)]
        #expect(YouTubeMusicMatcher.officialVideo(among: weak, title: "Last Light", artist: "Mira, Kaya, Deniz", duration: 245)?.id == "omv00000001")
    }

    @Test("Re-uploads above a disqualified OMV remain user uploads")
    func uploadAbove() {
        let official = YouTubeMusicEntry(id: "omv00000003", title: "Amber (feat. Deniz & Kaya)", artists: ["Mira", "Ada"], duration: 285, kind: .officialVideo)
        let entries = [
            YouTubeMusicEntry(id: "reu00000001", title: "Mira - Amber ft Ada - Deniz - Kaya [KLİP] 2023", artists: ["a fan"], duration: 284, kind: .userUpload),
            YouTubeMusicEntry(id: "rmx00000001", title: "Mira & Ada - Amber (Flute remix)", artists: ["x"], duration: 319, kind: .userUpload),
            official,
            YouTubeMusicEntry(id: "low00000001", title: "Amber - Mira x Ada x Deniz (Official Music Video)", artists: ["y"], duration: 284, kind: .userUpload),
        ]
        #expect(YouTubeMusicMatcher.isNotTheVideo("Mira & Ada & Deniz - Amber (Sözleri/Lyrics)", songTitle: "Amber"))
        #expect(YouTubeMusicMatcher.isNotTheVideo("Mira - Amber (Audio) (feat. Deniz)", songTitle: "Amber"))
        #expect(YouTubeMusicMatcher.isNotTheVideo("tiktok | Mira - Amber (Lyrics) (432Hz)", songTitle: "Amber"))
        #expect(!YouTubeMusicMatcher.isNotTheVideo("Mira - Amber (Official Lyric Video)", songTitle: "Amber (Official Lyric Video)"))
        #expect(!YouTubeMusicMatcher.isNotTheVideo("Mira - Amber (Official Video)", songTitle: "Amber"))
        let candidates = YouTubeMusicMatcher.videoCandidates(among: entries, title: "Amber", artist: "Mira, Ada, Deniz, Kaya", duration: 229)
        #expect(candidates == [official])
    }

    private func searchResponse(_ items: [(id: String, title: String, artists: [String], duration: String, type: String)]) -> String {
        let renderers = items.map { item -> [String: Any] in
            var detail: [[String: Any]] = []
            for (i, artist) in item.artists.enumerated() {
                if i > 0 { detail.append(["text": " & "]) }
                detail.append(["text": artist, "navigationEndpoint": ["browseEndpoint": ["browseId": "UC\(i)"]]])
            }
            detail.append(["text": " • "])
            detail.append(["text": item.duration])
            return ["musicResponsiveListItemRenderer": ["flexColumns": [
                ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [[
                    "text": item.title,
                    "navigationEndpoint": ["watchEndpoint": [
                        "videoId": item.id,
                        "watchEndpointMusicSupportedConfigs": ["watchEndpointMusicConfig": ["musicVideoType": item.type]],
                    ]],
                ]]]]],
                ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": detail]]],
            ]]]
        }
        let data = try! JSONSerialization.data(withJSONObject: ["contents": renderers])
        return String(decoding: data, as: UTF8.self)
    }

    @Test("oEmbed verification rejects lyric/TikTok/audio uploads filed as official even when closer in length")
    func oEmbedVerification() async throws {
        // Fan TikTok lyric upload (320 s) is closer to studio song (314 s) than
        // the artist's real official music video (324 s), and YTM gives both the
        // same clean song title. oEmbed exposes the real upload title and channel.
        let searchJSON = searchResponse([
            ("fan00000001", "Velvet Tide (feat. Mira)", ["Nova Atlas"], "5:20", "MUSIC_VIDEO_TYPE_OMV"),
            ("vevo0000001", "Velvet Tide (feat. Mira)", ["Nova Atlas"], "5:24", "MUSIC_VIDEO_TYPE_OMV"),
        ])
        let fetcher = TableFetcher([
            "youtubei/v1/search": (searchJSON, 200),
            "v%3Dfan00000001": (#"{"title":"tiktok | Nova Atlas - Velvet Tide (Lyrics) ft. Mira (432Hz)","author_name":"432Hz VIBEz"}"#, 200),
            "v%3Dvevo0000001": (#"{"title":"Nova Atlas - Velvet Tide (Official Music Video) ft. Mira","author_name":"NovaAtlasVEVO"}"#, 200),
        ])
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "TR" })
        let matched = try #require(await matcher.match(title: "Velvet Tide", artist: "Nova Atlas", duration: 314))
        #expect(matched.id == "vevo0000001")
        #expect(matched.kind == .officialVideo)
    }

    @Test("Audio-only uploads filed as OMV are rejected; songs without a clip return no official video")
    func rejectsAudioOMV() async {
        let searchJSON = searchResponse([
            ("aud00000001", "Quiet Harbor (Audio) (feat. Mira)", ["Nova Atlas"], "4:52", "MUSIC_VIDEO_TYPE_OMV"),
        ])
        let fetcher = TableFetcher([
            "youtubei/v1/search": (searchJSON, 200),
            "v%3Daud00000001": (#"{"title":"Nova Atlas - Quiet Harbor (Audio) ft. Mira","author_name":"Nova Atlas"}"#, 200),
        ])
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "TR" })
        let matched = await matcher.match(title: "Quiet Harbor", artist: "Nova Atlas", duration: 291)
        #expect(matched?.kind != .officialVideo)
    }

    @Test("Playing an open clip matches its exact video length and respects explicit clip titles")
    func playingClipMatchesExactLength() async throws {
        let searchJSON = searchResponse([
            ("lyr00000001", "Signal Flame (Official Lyric Video)", ["Nova Atlas", "Mira"], "3:29", "MUSIC_VIDEO_TYPE_OMV"),
            ("off00000001", "Signal Flame", ["Nova Atlas", "Mira"], "4:15", "MUSIC_VIDEO_TYPE_OMV"),
        ])
        let fetcher = TableFetcher([
            "youtubei/v1/search": (searchJSON, 200),
            "v%3Dlyr00000001": (#"{"title":"Nova Atlas, Mira - Signal Flame (Official Lyric Video)","author_name":"NovaAtlasVEVO"}"#, 200),
            "v%3Doff00000001": (#"{"title":"Nova Atlas, Mira - Signal Flame (Official Video)","author_name":"NovaAtlasVEVO"}"#, 200),
        ])
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "TR" })
        let clip = try #require(await matcher.match(
            title: "Signal Flame (Official Lyric Video)", artist: "Nova Atlas ve Mira", duration: 208.6, forPlayingClip: true
        ))
        #expect(clip.id == "lyr00000001")
    }

    @Test("Abbreviated studio titles match their official video's expanded title without mistaking unrelated songs")
    func abbreviatedOfficialVideoTitle() async throws {
        // Real-world case: studio song "B2LA" (154 s) vs official music video
        // "Cakal - BACK2LA ( Official Music Video )" (153 s).
        let searchJSON = searchResponse([
            ("b2la0000001", "Nova - BACK2LA ( Official Music Video )", ["Nova"], "2:33", "MUSIC_VIDEO_TYPE_OMV"),
            ("othr0000001", "Another Single", ["Nova"], "2:34", "MUSIC_VIDEO_TYPE_OMV"),
        ])
        let fetcher = TableFetcher([
            "youtubei/v1/search": (searchJSON, 200),
            "v%3Db2la0000001": (#"{"title":"Nova - BACK2LA ( Official Music Video )","author_name":"Nova"}"#, 200),
        ])
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "TR" })
        let matched = try #require(await matcher.match(title: "B2LA", artist: "Nova", duration: 154))
        #expect(matched.id == "b2la0000001")
        #expect(matched.kind == .officialVideo)

        // Strict abbreviation check must still reject unrelated songs of the same artist.
        #expect(YouTubeMusicMatcher.titleMatches(core: "b2la", in: "nova back2la official music video").matched)
        #expect(YouTubeMusicMatcher.titleMatches(core: "b2la", in: "nova back 2 la official music video").matched)
        #expect(YouTubeMusicMatcher.titleMatches(core: "s o s", in: "nova sos official video").exact)
        #expect(!YouTubeMusicMatcher.titleMatches(core: "b2la", in: "nova another single official music video").matched)
        #expect(!YouTubeMusicMatcher.titleMatches(core: "b2la", in: "nova barista official music video").matched)
    }

    @Test("Consensus on another song by the same artist is not a match")
    func topResultConsensusForAlternateTitle() async throws {
        // Song titled "Signal" (154 s) whose official video has a completely
        // different title "Harbor Lights" (153 s), confirmed as both YTM's
        // Top Result card and Videos #1 by the same artist.
        let combinedJSON = """
        {"contents":[
          {"musicCardShelfRenderer":{
            "title":{"runs":[{"text":"Nova - Harbor Lights (Official Video)"}]},
            "subtitle":{"runs":[{"text":"Video"},{"text":" • "},{"text":"Nova","navigationEndpoint":{"browseEndpoint":{"browseId":"UC1"}}},{"text":" • "},{"text":"2:33"}]},
            "onTap":{"watchEndpoint":{"videoId":"alt00000001","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_OMV"}}}}
          }},
          {"musicResponsiveListItemRenderer":{"flexColumns":[
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Nova - Harbor Lights (Official Video)","navigationEndpoint":{"watchEndpoint":{"videoId":"alt00000001","watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"MUSIC_VIDEO_TYPE_OMV"}}}}}]}}},
            {"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Nova","navigationEndpoint":{"browseEndpoint":{"browseId":"UC1"}}},{"text":" • "},{"text":"2:33"}]}}}
          ]}}
        ]}
        """
        let fetcher = TableFetcher([
            "youtubei/v1/search": (combinedJSON, 200),
            "v%3Dalt00000001": (#"{"title":"Nova - Harbor Lights (Official Video)","author_name":"Nova"}"#, 200),
        ])
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "TR" })
        #expect(await matcher.match(title: "Signal", artist: "Nova", duration: 154) == nil)

        // When the duration differs by > 10 s (another song), consensus rejects it.
        let far = await matcher.match(title: "Signal", artist: "Nova", duration: 185)
        #expect(far == nil)
    }
}

extension YouTubeMusicMatchTests {
    private func omvs(_ title: String, ids: [String]) -> String {
        searchResponse(ids.map { ($0, title, ["Nova"], "2:00", "MUSIC_VIDEO_TYPE_OMV") })
    }

    @Test("Last Breath and Ice Cold audio-only OMVs cannot be played", arguments: ["Last Breath", "Ice Cold"])
    func audioOnly(title: String) async {
        let ids = ["mKeqZ_AcL_A", "ice00000002", "ice00000003"]
        let fetcher = TableFetcher([
            "youtubei/v1/search": (omvs(title, ids: ids), 200),
            ids[0]: (#"{"title":"Nova - \#(title) (Official Audio)","author_name":"Nova"}"#, 200),
            ids[1]: (#"{"title":"Nova - \#(title) / Audio","author_name":"Nova"}"#, 200),
            ids[2]: (#"{"title":"Nova - \#(title)","author_name":"Nova - Topic"}"#, 200),
        ])
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "TR" })
        #expect(await matcher.rankedMatch(title: title, artist: "Nova", duration: 120) == .notFound)
        let count = fetcher.requests.count
        #expect(count == 5)
        #expect(await matcher.match(title: title, artist: "Nova", duration: 120) == nil)
        #expect(fetcher.requests.count == count)
    }

    @Test("A failed verification cannot authorize a clip or cache a miss")
    func verificationFailure() async {
        let id = "mKeqZ_AcL_A"
        let fetcher = TableFetcher(["youtubei/v1/search": (omvs("Last Breath", ids: [id]), 200)])
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "US" })
        func result() async -> YouTubeMusicMatcher.Outcome {
            await matcher.rankedMatch(title: "Last Breath", artist: "Nova", duration: 120)
        }
        #expect(await result() == .transportFailure)
        fetcher.set(id, "", status: 503)
        #expect(await result() == .transportFailure)
        fetcher.set(id, #"{"author_name":"Nova"}"#)
        #expect(await result() == .unrecognizedPayload)
        fetcher.set(id, #"{"title":"Last Breath","author_name":"Nova","type":"photo"}"#)
        #expect(await result() == .unrecognizedPayload)
        fetcher.set(id, #"{"title":"Last Breath (Official Video)","author_name":"Nova"}"#)
        #expect(await matcher.match(title: "Last Breath", artist: "Nova", duration: 120)?.id == id)
    }

    @Test("Verified alternates survive a blocked first embed and partial results are retried")
    func alternates() async {
        let ids = (1...7).map { "vid0000000\($0)" }
        let fetcher = TableFetcher(["youtubei/v1/search": (omvs("Ice Cold", ids: ids + [ids[5]]), 200)])
        let valid = #"{"title":"Ice Cold (Official Video)","author_name":"Nova"}"#
        for id in ids.prefix(4) { fetcher.set(id, #"{"title":"Ice Cold / Audio","author_name":"Nova"}"#) }
        fetcher.set(ids[4], valid)
        fetcher.set(ids[5], valid)
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "US" })
        func ranked() async -> [String] {
            let result = await matcher.rankedMatch(title: "Ice Cold", artist: "Nova", duration: 120)
            guard case .videos(let videos) = result else { Issue.record("Expected verified OMVs"); return [] }
            #expect(videos.allSatisfy { $0.kind == .officialVideo })
            return videos.map(\.id)
        }
        let first = await ranked()
        #expect(first == Array(ids[4...5]))
        let blocked = Set([ids[4]])
        #expect(first.first { !blocked.contains($0) } == ids[5])
        #expect(fetcher.requests.count == 8)
        fetcher.set(ids[6], valid)
        #expect(await ranked() == Array(ids[4...]))
        #expect(await ranked() == Array(ids[4...]))
        #expect(fetcher.requests.count == 16)
    }

    @Test("Malformed 200s and transport failures retry. Region, edition and recording separate cached answers")
    func cacheIdentity() async {
        let id = "vid00000001"
        let search = "youtubei/v1/search"
        let fetcher = TableFetcher()
        let cache = CatalogCache(directory: nil)
        func result(_ title: String = "Ice Cold", region: String = "US", recording: String = "1") async -> YouTubeMusicMatcher.Outcome {
            let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { region }, cache: cache)
            return await matcher.rankedMatch(title: title, artist: "Nova", duration: 120, recordingID: recording)
        }
        #expect(await result() == .transportFailure)
        for json in ["{}", "[]", #"{"contents":[]}"#, #"{"error":{"message":"no consent"}}"#] {
            fetcher.set(search, json)
            #expect(await result() == .unrecognizedPayload)
        }
        fetcher.set(search, omvs("Ice Cold", ids: [id]))
        fetcher.set(id, #"{"title":"Ice Cold (Official Video)","author_name":"Nova"}"#)
        let hit = await result()
        guard case .videos = hit else { Issue.record("expected success"); return }
        fetcher.set(search, "{}")
        #expect(await result("Ice Cold [HD]") == hit)
        #expect(await result("Ice Cold (Live)") == .unrecognizedPayload)
        #expect(await result(region: "TR") == .unrecognizedPayload)
        #expect(await result(recording: "2") == .unrecognizedPayload)
    }

    private struct CancellingFetcher: HTTPFetching {
        let search: String
        func get(_ url: URL) async throws -> (data: Data, status: Int) {
            if url.path.contains("oembed") {
                withUnsafeCurrentTask { $0?.cancel() }
                return (Data(#"{"title":"Ice Cold (Official Video)","author_name":"Nova"}"#.utf8), 200)
            }
            return (Data(search.utf8), 200)
        }
    }

    @Test("Cancellation during verification cannot write a positive or negative result")
    func cancelledVerification() async {
        let cache = CatalogCache(directory: nil)
        let fetcher = CancellingFetcher(search: omvs("Ice Cold", ids: ["vid00000001"]))
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "US" }, cache: cache)
        let pending = Task { await matcher.rankedMatch(title: "Ice Cold", artist: "Nova", duration: 120) }
        #expect(await pending.value == .cancelled)
        let retry = YouTubeMusicMatcher(fetcher: TableFetcher(), region: { "US" }, cache: cache)
        #expect(await retry.rankedMatch(title: "Ice Cold", artist: "Nova", duration: 120) == .transportFailure)
    }

    @Test("A closer user upload keeps its provenance, even in clip mode")
    func uploadProvenance() async {
        let search = searchResponse([
            ("fan00000001", "Nova - Ice Cold", ["Some Fan"], "2:00", "MUSIC_VIDEO_TYPE_UGC"),
            ("omv00000001", "Ice Cold", ["Nova"], "3:00", "MUSIC_VIDEO_TYPE_OMV"),
        ])
        let fetcher = TableFetcher([
            "youtubei/v1/search": (search, 200),
            "omv00000001": (#"{"title":"Ice Cold (Official Video)","author_name":"Nova"}"#, 200),
        ])
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "TR" })
        #expect(await matcher.match(title: "Ice Cold", artist: "Nova", duration: 120)?.id == "omv00000001")
        fetcher.set("fan00000001", #"{"title":"Nova - Ice Cold","author_name":"Some Fan"}"#)
        let clip = await matcher.match(title: "Ice Cold", artist: "Nova", duration: 120, forPlayingClip: true)
        #expect(clip?.id == "fan00000001" && clip?.kind == .userUpload)
    }
}
