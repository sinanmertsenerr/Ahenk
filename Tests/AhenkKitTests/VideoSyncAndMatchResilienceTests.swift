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
                #expect((0.88...1.12).contains(r), "micro-slew rate must stay bounded within ±12%")
                if abs(r - 1.0) > 0.001 { slewAdjustments += 1 }
                appliedRate = r
            case .seek:
                slewSeeks += 1
            }
        }
        #expect(slewSeeks == 0, "minor drift must converge via micro-slew without hard seeks")
        #expect(slewAdjustments > 0, "minor drift should trigger bounded micro-slew")
        #expect(abs(videoPos - (10.0 + 59.75)) <= 0.06, "micro-slew should converge inside 50 ms deadband")
        #expect(appliedRate == 1.0, "nominal rate should be restored once inside deadband")

        // 3. MediaRemote clock (-270 ms / +236 ms) never hard-seeks over 60 s (bounded micro-slew only),
        //    and jitter inside MediaRemote's 120 ms deadband stays completely silent (0 seeks, 0 rate changes).
        var mrOsc = VideoSync.Tracking()
        var mrOscSeeks = 0
        for step in 0..<(60 * 4) {
            let elapsed = Double(step) * 0.25
            let error = (step % 8 < 4) ? -0.270 : 0.236
            let target = 10.0 + elapsed
            let action = mrOsc.action(
                time: target + error, target: target, duration: 210, rate: 1.0,
                now: start.addingTimeInterval(elapsed), source: .mediaRemote
            )
            if case .seek = action { mrOscSeeks += 1 }
            if case .setRate(let r) = action {
                #expect((0.88...1.12).contains(r))
            }
        }
        #expect(mrOscSeeks == 0, "MediaRemote oscillating -270/+236 ms drift must never hard-seek")

        var mrQuiet = VideoSync.Tracking()
        for step in 0..<(60 * 4) {
            let elapsed = Double(step) * 0.25
            let error = (step % 8 < 4) ? -0.120 : 0.110
            let target = 10.0 + elapsed
            let action = mrQuiet.action(
                time: target + error, target: target, duration: 210, rate: 1.0,
                now: start.addingTimeInterval(elapsed), source: .mediaRemote
            )
            #expect(action == .none, "MediaRemote jitter inside 120 ms deadband must remain quiet")
        }
    }

    @Test("Fast lock-on from a 44 s offset settles within 80 ms without overshooting +300 ms ahead")
    func fastLockOnFrom44SecondOffsetSettlesWithoutOvershoot() {
        let t0 = Date(timeIntervalSinceReferenceDate: 900_000_000)

        // 1. Fast Apple Silicon decoder (~210 ms seek latency) on both bridge and MediaRemote:
        //    initial lead = 0.25 lands within 40 ms immediately (never +300 ms ahead!).
        for source in [VideoSync.ClockSource.bridge, .mediaRemote] {
            var tracker = VideoSync.Tracking()
            guard case .seek(let firstTarget) = tracker.action(
                time: 0.0, target: 44.0, duration: 210, rate: 1.0, now: t0, source: source, discontinuity: true
            ) else {
                Issue.record("expected initial seek from 44 s offset on \(source)")
                return
            }
            #expect(abs(firstTarget - 44.25) < 0.001)

            // Buffering frames while seeking must NOT wipe landing state.
            #expect(tracker.action(time: nil, target: 44.10, duration: 210, rate: 1.0, now: t0 + 0.10, source: source, buffering: true) == .none)

            // Decoder completes seek in 210 ms, leaving 40 ms residual.
            let landedVideo = firstTarget + (0.50 - 0.21)
            let songTarget = 44.50
            #expect(abs(landedVideo - songTarget) < 0.08, "must settle within < 80 ms without +300 ms overshoot")
            let followUp = tracker.action(time: landedVideo, target: songTarget, duration: 210, rate: 1.0, now: t0 + 0.50, source: source)
            #expect(followUp == .none, "settled within deadband needs no second seek")
        }

        // 2. Slower cold first seek that lands 300 ms off (+0.30 s ahead on MediaRemote, -0.30 s behind on bridge):
        //    calibrates lead AND triggers post-seek rapid settle immediately (not 15 s crawl!).
        var bridgeSlow = VideoSync.Tracking()
        guard case .seek = bridgeSlow.action(
            time: 0.0, target: 44.0, duration: 210, rate: 1.0, now: t0, source: .bridge, discontinuity: true
        ) else {
            Issue.record("expected initial seek on bridge")
            return
        }
        // Buffering at t + 0.20, then landed 300 ms behind at t + 0.50.
        #expect(bridgeSlow.action(time: nil, target: 44.20, duration: 210, rate: 1.0, now: t0 + 0.20, source: .bridge, buffering: true) == .none)
        guard case .seek(let polishPos) = bridgeSlow.action(
            time: 44.20, target: 44.50, duration: 210, rate: 1.0, now: t0 + 0.50, source: .bridge
        ) else {
            Issue.record("expected immediate post-seek rapid snap for 300 ms residual on bridge")
            return
        }
        // Bridge EWMA adds 75% of the measured 300 ms residual.
        #expect(abs(polishPos - 44.975) < 0.001)

        var mrOvershoot = VideoSync.Tracking()
        guard case .seek = mrOvershoot.action(
            time: 0.0, target: 44.0, duration: 210, rate: 1.0, now: t0, source: .mediaRemote, discontinuity: true
        ) else {
            Issue.record("expected initial seek on MediaRemote")
            return
        }
        // Landed 300 ms AHEAD at t + 0.50 -> calibrates MediaRemote lead down to 0.07 and snaps back immediately!
        guard case .seek(let mrPolish) = mrOvershoot.action(
            time: 44.80, target: 44.50, duration: 210, rate: 1.0, now: t0 + 0.50, source: .mediaRemote
        ) else {
            Issue.record("expected immediate post-seek rapid snap for +300 ms overshoot on MediaRemote")
            return
        }
        #expect(abs(mrPolish - 44.57) < 0.001)
    }

    @Test("A 450 ms error snaps immediately via seek on both bridge and MediaRemote clocks")
    func errorOf450MsSnapsViaSeekOnBothClocks() {
        let t0 = Date(timeIntervalSinceReferenceDate: 900_000_000)

        for source in [VideoSync.ClockSource.bridge, .mediaRemote] {
            for delta in [-0.45, 0.45] {
                var tracker = VideoSync.Tracking()
                let action = tracker.action(
                    time: 50.0 + delta, target: 50.0, duration: 210, rate: 1.0, now: t0, source: source
                )
                guard case .seek = action else {
                    Issue.record("expected immediate .seek for \(delta) s error on \(source), got \(action)")
                    return
                }
            }
        }

        // 350 ms snaps immediately on bridge, while staying in micro-slew tier on MediaRemote (< 450 ms).
        var bridge = VideoSync.Tracking()
        guard case .seek = bridge.action(time: 50.35, target: 50.0, duration: 210, rate: 1.0, now: t0, source: .bridge) else {
            Issue.record("expected immediate .seek for 350 ms error on bridge")
            return
        }
        var mr = VideoSync.Tracking()
        #expect(mr.action(time: 50.35, target: 50.0, duration: 210, rate: 1.0, now: t0, source: .mediaRemote) == .none)
        guard case .setRate(let rate) = mr.action(
            time: 50.95, target: 50.60, duration: 210, rate: 1.0, now: t0 + 0.60, source: .mediaRemote
        ) else {
            Issue.record("expected micro-slew .setRate for 350 ms error on MediaRemote")
            return
        }
        #expect(rate < 1.0 && rate >= 0.88)
    }

    @Test("Small 150-250 ms steady-state drift converges smoothly in ~2 s via ±12% slew with zero seeks")
    func smallSteadyStateDriftConvergesFastViaSlew() {
        let t0 = Date(timeIntervalSinceReferenceDate: 900_000_000)

        // Bridge clock: -200 ms drift converges inside 50 ms deadband in <= 2.5 s with 0 seeks.
        var bridge = VideoSync.Tracking()
        var videoPos = 30.0 - 0.200
        var rate = 1.0
        var seeks = 0
        var settledAt: Double?
        for step in 0..<24 {
            let elapsed = Double(step) * 0.25
            let target = 30.0 + elapsed
            if step > 0 { videoPos += 0.25 * rate }
            switch bridge.action(time: videoPos, target: target, duration: 210, rate: 1.0, now: t0 + elapsed, source: .bridge) {
            case .none:
                break
            case .setRate(let r):
                #expect((0.88...1.12).contains(r))
                rate = r
            case .seek:
                seeks += 1
            }
            if settledAt == nil, abs(videoPos - target) <= 0.06, rate == 1.0 {
                settledAt = elapsed
            }
        }
        #expect(seeks == 0)
        #expect(settledAt != nil && settledAt! <= 2.5, "200 ms bridge drift should converge within 2.5 s (actual: \(String(describing: settledAt)))")

        // MediaRemote clock: +240 ms drift converges inside 120 ms deadband in <= 2.25 s with 0 seeks.
        var mr = VideoSync.Tracking()
        var mrPos = 30.0 + 0.240
        var mrRate = 1.0
        var mrSeeks = 0
        var mrSettledAt: Double?
        for step in 0..<24 {
            let elapsed = Double(step) * 0.25
            let target = 30.0 + elapsed
            if step > 0 { mrPos += 0.25 * mrRate }
            switch mr.action(time: mrPos, target: target, duration: 210, rate: 1.0, now: t0 + elapsed, source: .mediaRemote) {
            case .none:
                break
            case .setRate(let r):
                #expect((0.88...1.12).contains(r))
                mrRate = r
            case .seek:
                mrSeeks += 1
            }
            if mrSettledAt == nil, abs(mrPos - target) <= 0.14, mrRate == 1.0 {
                mrSettledAt = elapsed
            }
        }
        #expect(mrSeeks == 0)
        #expect(mrSettledAt != nil && mrSettledAt! <= 2.25, "240 ms MediaRemote drift should converge within 2.25 s (actual: \(String(describing: mrSettledAt)))")
    }

    @Test("VideoSync requires known position, backs off repeated unsuccessful seeks, and resets on discontinuity")
    func videoSyncGuardsAndBackoff() {
        let t0 = Date(timeIntervalSinceReferenceDate: 900_000_000)
        var tracker = VideoSync.Tracking()

        // Unknown position or buffering never triggers a correction.
        #expect(tracker.action(time: nil, target: 20, duration: 200, rate: 1, now: t0) == .none)
        #expect(tracker.action(time: 10, target: nil, duration: 200, rate: 1, now: t0) == .none)
        #expect(tracker.action(time: 10, target: 20, duration: 200, rate: 1, now: t0, buffering: true) == .none)

        // Repeated unsuccessful large-drift seeks back off (2 s, then 6 s) and switch to slewing.
        guard case .seek = tracker.action(time: 5, target: 20, duration: 200, rate: 1, now: t0) else {
            Issue.record("expected initial hard seek")
            return
        }
        #expect(tracker.action(time: 5, target: 21, duration: 200, rate: 1, now: t0 + 1.0) == .setRate(1.16), "slew during 2 s backoff")
        guard case .seek = tracker.action(time: 5, target: 22, duration: 200, rate: 1, now: t0 + 2.0) else {
            Issue.record("expected second seek after 2 s backoff")
            return
        }
        #expect(tracker.action(time: 5, target: 27, duration: 200, rate: 1, now: t0 + 7.0) == .setRate(1.16), "slew during 6 s backoff")
        guard case .seek = tracker.action(time: 5, target: 28, duration: 200, rate: 1, now: t0 + 8.0) else {
            Issue.record("expected third seek after 6 s backoff")
            return
        }
        #expect(tracker.action(time: 5, target: 29, duration: 200, rate: 1, now: t0 + 9) == .setRate(1.16))
        guard case .seek = tracker.action(time: 5, target: 50, duration: 200, rate: 1, now: t0 + 30) else {
            Issue.record("seek budget must replenish without a lock")
            return
        }
        // Explicit discontinuity clears backoff/cap and seeks immediately.
        guard case .seek = tracker.action(time: 5, target: 80, duration: 200, rate: 1, now: t0 + 31.0, discontinuity: true) else {
            Issue.record("discontinuity should reset cap and allow immediate seek")
            return
        }
    }

    @Test("Trap House learns a 947 ms residual and slews through exhausted seek budget")
    func trapHouse() {
        let t0 = Date(timeIntervalSinceReferenceDate: 1234)
        var driver = VideoSync.ClockDriver()
        var rate = 1.0
        func sample(_ elapsed: Double, _ error: Double) -> VideoSync.ClockDriver.Command {
            let target = 15 + elapsed
            return driver.step(time: target + error, target: target, duration: 200, rate: 1,
                               sampledRate: rate, now: t0 + elapsed)
        }
        #expect(sample(0, -5.465) == .seek(position: 15.25, resetRate: 1))
        guard case .seek(let position, _) = sample(1.2, -0.947) else {
            Issue.record("expected a calibrated second cue")
            return
        }
        #expect(abs(position - (16.2 + 0.25 + 0.947 * 0.75)) < 0.0001)
        #expect(sample(2.8, -0.626) == .setRate(1.16))
        rate = 1.16
        guard case .seek = sample(7.3, -0.626) else {
            Issue.record("expected third seek after cooldown")
            return
        }
        rate = 1
        var residual = -0.626
        for tick in 0...32 {
            switch sample(8.9 + Double(tick) * 0.25, residual) {
            case .seek: Issue.record("exhausted budget must slew")
            case .none: break
            case .setRate(let next): rate = next
            }
            if tick == 0 { #expect(rate == 1.16) }
            #expect((0.84...1.16).contains(rate))
            residual += (rate - 1) * 0.25
        }
        #expect(abs(residual) <= 0.05 && rate == 1)
        #expect(driver.corrections == 3)
        guard case .seek = sample(17.2, -4) else { Issue.record("settling must restore seek budget"); return }
    }

    @Test("Repeated ignored seeks escalate, and a moved song cannot bias latency")
    func ignoredSeeks() {
        var tracker = VideoSync.Tracking()
        let t0 = Date(timeIntervalSinceReferenceDate: 1234)
        for t in [0.0, 0.5, 2, 2.5] {
            _ = tracker.action(time: 5 + t, target: 20 + t, duration: 200, rate: 1, now: t0 + t)
        }
        #expect(tracker.needsReacquisition)
        #expect(tracker.lead == 0.25)
        _ = tracker.action(time: 10, target: 50, duration: 200, rate: 1, now: t0 + 3, discontinuity: true)
        _ = tracker.action(time: 50, target: 53, duration: 200, rate: 1, now: t0 + 3.5)
        #expect(!tracker.needsReacquisition && tracker.lead == 0.25)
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
