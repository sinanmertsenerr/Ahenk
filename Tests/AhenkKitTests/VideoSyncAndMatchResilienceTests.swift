import Foundation
import Testing
@testable import AhenkKit

@Suite("Video sync, throttle and match resilience")
struct VideoSyncAndMatchResilienceTests {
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

    @Test("Last Breath 60 s drift replay eliminates seek thrashing on both bridge and MediaRemote clocks")
    func lastBreathSixtySecondReplay() {
        let start = Date(timeIntervalSinceReferenceDate: 900_000_000)

        // 1. Oscillating -270 ms / +236 ms drift (the exact Last Breath seek-thrash signature) on bridge clock:
        //    zero hard seeks over a full 60 s replay.
        var bridgeOsc = VideoSync.Tracking()
        var bridgeOscSeeks = 0
        for step in 0..<(60 * 4) {
            let elapsed = Double(step) * 0.25
            let error = (step % 6 < 3) ? -0.270 : 0.236
            let target = 10.0 + elapsed
            let action = bridgeOsc.action(
                time: target + error, target: target, duration: 210, rate: 1.0,
                now: start.addingTimeInterval(elapsed), source: .bridge
            )
            if case .seek = action { bridgeOscSeeks += 1 }
        }
        #expect(bridgeOscSeeks == 0, "oscillating -270/+236 ms drift must never hard-seek")

        // 2. Sustained minor drift (-270 ms) on bridge clock: micro-slews back into deadband with 0 hard seeks.
        var bridgeSlew = VideoSync.Tracking()
        var videoPos = 10.0 - 0.270
        var appliedRate = 1.0
        var slewSeeks = 0
        var slewAdjustments = 0
        for step in 0..<(60 * 4) {
            let elapsed = Double(step) * 0.25
            let target = 10.0 + elapsed
            if step > 0 { videoPos += 0.25 * appliedRate }
            let action = bridgeSlew.action(
                time: videoPos, target: target, duration: 210, rate: 1.0,
                now: start.addingTimeInterval(elapsed), source: .bridge
            )
            switch action {
            case .none:
                break
            case .setRate(let r):
                #expect((0.95...1.05).contains(r), "micro-slew rate must stay bounded within ±5%")
                if abs(r - 1.0) > 0.001 { slewAdjustments += 1 }
                appliedRate = r
            case .seek:
                slewSeeks += 1
            }
        }
        #expect(slewSeeks == 0, "minor drift must converge via micro-slew without hard seeks")
        #expect(slewAdjustments > 0, "minor drift should trigger bounded micro-slew")
        #expect(abs(videoPos - (10.0 + 59.75)) <= 0.08, "micro-slew should converge inside deadband")
        #expect(appliedRate == 1.0, "nominal rate should be restored once inside deadband")

        // 3. MediaRemote clock (-270 ms / +236 ms) stays quietly inside its 300 ms deadband: 0 seeks, 0 rate changes.
        var mr = VideoSync.Tracking()
        for step in 0..<(60 * 4) {
            let elapsed = Double(step) * 0.25
            let error = (step % 8 < 4) ? -0.270 : 0.236
            let target = 10.0 + elapsed
            let action = mr.action(
                time: target + error, target: target, duration: 210, rate: 1.0,
                now: start.addingTimeInterval(elapsed), source: .mediaRemote
            )
            #expect(action == .none)
        }
    }

    @Test("VideoSync requires known position, caps repeated unsuccessful seeks, and resets on discontinuity")
    func videoSyncGuardsAndBackoff() {
        let t0 = Date(timeIntervalSinceReferenceDate: 900_000_000)
        var tracker = VideoSync.Tracking()

        // Unknown position or buffering never triggers a correction.
        #expect(tracker.action(time: nil, target: 20, duration: 200, rate: 1, now: t0) == .none)
        #expect(tracker.action(time: 10, target: nil, duration: 200, rate: 1, now: t0) == .none)
        #expect(tracker.action(time: 10, target: 20, duration: 200, rate: 1, now: t0, buffering: true) == .none)

        // Repeated unsuccessful large-drift seeks back off (2 s, then 6 s) and cap at 3 attempts.
        guard case .seek = tracker.action(time: 5, target: 20, duration: 200, rate: 1, now: t0) else {
            Issue.record("expected initial hard seek")
            return
        }
        #expect(tracker.action(time: 5, target: 21, duration: 200, rate: 1, now: t0 + 1.0) == .none, "backoff before 2 s")
        guard case .seek = tracker.action(time: 5, target: 22, duration: 200, rate: 1, now: t0 + 2.0) else {
            Issue.record("expected second seek after 2 s backoff")
            return
        }
        #expect(tracker.action(time: 5, target: 27, duration: 200, rate: 1, now: t0 + 7.0) == .none, "backoff before 6 s")
        guard case .seek = tracker.action(time: 5, target: 28, duration: 200, rate: 1, now: t0 + 8.0) else {
            Issue.record("expected third seek after 6 s backoff")
            return
        }
        // Attempt cap reached: no fourth seek even long afterwards.
        #expect(tracker.action(time: 5, target: 50, duration: 200, rate: 1, now: t0 + 30.0) == .none)
        // Explicit discontinuity clears backoff/cap and seeks immediately.
        guard case .seek = tracker.action(time: 5, target: 80, duration: 200, rate: 1, now: t0 + 31.0, discontinuity: true) else {
            Issue.record("discontinuity should reset cap and allow immediate seek")
            return
        }
    }

    @Test("RequestThrottle refunds cancelled reservations so rapid metadata refinement never exhausts budget")
    func throttleRefundsCancelledReservations() async throws {
        let clock = ManualClock(Date(timeIntervalSince1970: 1_800_000_000))
        let throttle = RequestThrottle(limit: 2, per: 60, maximumWait: 4, clock: clock.function) { _ in
            try await Task.sleep(for: .seconds(60))
        }
        // Fill the 2-request window at t = 0.
        try await throttle.acquire()
        try await throttle.acquire()
        // Advance to t = 57 so the next reservation has a 3 s wait (<= 4 s maximumWait).
        clock.advance(57)

        // Rapidly spawn and cancel 10 waiting tasks; each cancellation must refund its slot.
        for _ in 0..<10 {
            let waiter = Task { try await throttle.acquire() }
            try await Task.sleep(for: .milliseconds(10))
            waiter.cancel()
            _ = await waiter.result
        }
        // Budget must still have room for a real waiter at t = 57 (wait = 3 s <= 4 s).
        #expect(await throttle.delay() == 3)

        // An already-cancelled task must never consume a fresh slot either.
        clock.advance(10)
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await throttle.acquire()
        }
        _ = await preCancelled.result
        #expect(await throttle.delay() == 0)
        try await throttle.acquire()
        try await throttle.acquire()
    }

    @Test("Blocked first OMV (oEmbed 401) cleanly falls through to second OMV and caches it")
    func blockedFirstOMVFallsThroughToSecond() async {
        let searchJSON = searchResponse([
            ("blk00000001", "Glass Harbor", ["Nova Atlas"], "3:20", "MUSIC_VIDEO_TYPE_OMV"),
            ("okv00000002", "Glass Harbor", ["Nova Atlas"], "3:25", "MUSIC_VIDEO_TYPE_OMV"),
        ])
        let fetcher = TableFetcher([
            "youtubei/v1/search": (searchJSON, 200),
            "v%3Dblk00000001": ("Unauthorized", 401),
            "v%3Dokv00000002": (#"{"title":"Nova Atlas - Glass Harbor (Official Music Video)","author_name":"NovaAtlasVEVO"}"#, 200),
        ])
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "US" })
        let outcome = await matcher.rankedMatch(title: "Glass Harbor", artist: "Nova Atlas", duration: 200)
        guard case .videos(let videos) = outcome else {
            Issue.record("expected second OMV after 401 on first, got \(outcome)")
            return
        }
        #expect(videos.map(\.id) == ["okv00000002"])
        let requestsAfterFirst = fetcher.requests.count
        // Definitive 401 rejection on first allows clean caching of the verified second OMV.
        #expect(await matcher.rankedMatch(title: "Glass Harbor", artist: "Nova Atlas", duration: 200) == outcome)
        #expect(fetcher.requests.count == requestsAfterFirst)
    }

    @Test("Live and studio editions stay distinct across picks, matcher lookups and clip maps")
    func editionSeparationAcrossPicksMatchesAndMaps() async {
        let store = WallpaperSongStore(fileURL: nil)
        let studioKey = WallpaperSongStore.songKey(title: "Glass Harbor (Studio Version)", artist: "Nova Atlas")
        let liveKey = WallpaperSongStore.songKey(title: "Glass Harbor (Live)", artist: "Nova Atlas")
        let acousticKey = WallpaperSongStore.songKey(title: "Glass Harbor (Acoustic)", artist: "Nova Atlas")
        let remixKey = WallpaperSongStore.songKey(title: "Glass Harbor (Remix)", artist: "Nova Atlas")
        let instrumentalKey = WallpaperSongStore.songKey(title: "Glass Harbor (Instrumental)", artist: "Nova Atlas")
        #expect(Set([studioKey, liveKey, acousticKey, remixKey, instrumentalKey]).count == 5)
        store.setPick("youtube:stu00000001", forSong: studioKey)
        store.setPick("youtube:liv00000001", forSong: liveKey)
        #expect(store.pick(forSong: studioKey) == "youtube:stu00000001")
        #expect(store.pick(forSong: liveKey) == "youtube:liv00000001")

        // A live song must not match a plain studio OMV, and a studio song must not match a live OMV.
        let searchJSON = searchResponse([
            ("stu00000001", "Glass Harbor", ["Nova Atlas"], "3:20", "MUSIC_VIDEO_TYPE_OMV"),
            ("liv00000001", "Glass Harbor (Live at Harbor Hall)", ["Nova Atlas"], "3:22", "MUSIC_VIDEO_TYPE_OMV"),
        ])
        let fetcher = TableFetcher([
            "youtubei/v1/search": (searchJSON, 200),
            "v%3Dstu00000001": (#"{"title":"Nova Atlas - Glass Harbor (Official Music Video)","author_name":"NovaAtlasVEVO"}"#, 200),
            "v%3Dliv00000001": (#"{"title":"Nova Atlas - Glass Harbor (Live at Harbor Hall)","author_name":"NovaAtlasVEVO"}"#, 200),
        ])
        let matcher = YouTubeMusicMatcher(fetcher: fetcher, region: { "US" })
        #expect(await matcher.match(title: "Glass Harbor (Studio Version)", artist: "Nova Atlas", duration: 200)?.id == "stu00000001")
        #expect(await matcher.match(title: "Glass Harbor (Live)", artist: "Nova Atlas", duration: 200)?.id == "liv00000001")
    }
}
