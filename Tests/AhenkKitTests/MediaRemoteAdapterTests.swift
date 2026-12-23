import Foundation
import Testing
@testable import AhenkKit

/// Runs the adapter plumbing against small `/bin/sh` scripts that stand in
/// for the perl adapter (same arguments, invented output). Nothing here
/// touches MediaRemote or any real player.
@Suite("MediaRemote adapter process", .serialized)
struct MediaRemoteAdapterTests {
    /// `sh -c <script> adapter <command…>`: the command arrives as $1, $2, …
    private func adapter(_ script: String) -> MediaRemoteAdapter {
        MediaRemoteAdapter(invocation: .init(executable: URL(fileURLWithPath: "/bin/sh"), baseArguments: ["-c", script, "adapter"]))
    }

    private static let musicLine = #"{"type":"data","diff":false,"payload":{"processIdentifier":321,"bundleIdentifier":"com.apple.Music","title":"Glass Harbor","artist":"Nova Atlas","album":"Low Tide Lights","durationMicros":92000000,"elapsedTimeMicros":5000000,"timestampEpochMicros":1782323000000000,"playing":true}}"#
    private static let pauseLine = #"{"type":"data","diff":true,"payload":{"playing":false,"playbackRate":0}}"#

    @Test("The stream decodes every line and ends with the process")
    func stream() async {
        let script = "[ \"$1\" = stream ] || exit 9; printf '%s\\n' '\(Self.musicLine)' '\(Self.pauseLine)'"
        let payloads = await collect(adapter(script).stream(), count: 5, timeout: .seconds(5))
        #expect(payloads.count == 2)
        #expect(payloads.first?.title == "Glass Harbor")
        #expect(payloads.first?.isPlaying == true)
        #expect(payloads.last?.isPlaying == false)
        #expect(payloads.last?.title == "Glass Harbor", "the diff kept the title")
    }

    @Test("Commands report the adapter's exit status")
    func commands() async {
        let reader = adapter("[ \"$1\" = send ] && [ \"$2\" = 2 ] && exit 0; [ \"$1\" = seek ] && [ \"$2\" = 15000000 ] && exit 0; exit 3")
        #expect(await reader.run(.send(.togglePlayPause)))
        #expect(await reader.run(MediaRemoteRequest(.seek(to: 15))!))
        #expect(!(await reader.run(.send(.nextTrack))))
        #expect(reader.runningProcessCount == 0)
    }

    @Test("A hung command is stopped after its timeout")
    func commandTimeout() async {
        let started = Date()
        let ok = await adapter("exec sleep 30").run(.send(.play), timeout: 0.3)
        #expect(!ok)
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test("get returns the payload, or an empty one when nothing plays")
    func current() async throws {
        let playing = adapter("[ \"$1\" = get ] || exit 9; printf '%s\\n' '{\"title\":\"Glass Harbor\",\"artist\":\"Nova Atlas\",\"playing\":true,\"artworkData\":\"AQID\"}'")
        let payload = try #require(await playing.current())
        #expect(payload.title == "Glass Harbor")
        #expect(payload.artworkData == Data([1, 2, 3]))
        let idle = try #require(await adapter("printf 'null\\n'").current())
        #expect(idle.isEmpty)
        #expect(await adapter("exit 1").current() == nil)
    }

    @Test("terminateAll stops a running stream")
    func terminateAll() async {
        let reader = adapter("printf '%s\\n' '\(Self.musicLine)'; exec sleep 30")
        let stream = reader.stream()
        let first = await collect(stream, count: 1)
        #expect(first.first?.title == "Glass Harbor")
        #expect(reader.runningProcessCount == 1)
        reader.terminateAll()
        #expect(reader.runningProcessCount == 0)
    }

    @Test("A missing executable ends the stream at once")
    func missingExecutable() async {
        let reader = MediaRemoteAdapter(invocation: .init(executable: URL(fileURLWithPath: "/nonexistent/perl"), baseArguments: []))
        let items = await collect(reader.stream(), count: 1, timeout: .seconds(2))
        #expect(items.isEmpty)
        #expect(await reader.current() == nil)
    }

    @Test("The provider maps payloads to snapshots and restarts a dead adapter")
    func providerRestarts() async throws {
        let scratch = ScratchDirectory()
        let counter = scratch.url.appendingPathComponent("runs").path
        let reader = adapter("echo run >> '\(counter)'; printf '%s\\n' '\(Self.musicLine)'")
        let provider = MediaRemoteProvider(adapter: reader)
        let snapshots = provider.snapshots()
        provider.start()
        let received = await collect(snapshots, count: 2, timeout: .seconds(5))
        #expect(received.first == .some(nil), "nothing until the adapter speaks")
        let snapshot = try #require(received.last ?? nil)
        #expect(snapshot.track.title == "Glass Harbor")
        #expect(snapshot.track.source == .appleMusic)
        #expect(snapshot.processIdentifier == 321)
        // The script exits right away; the provider starts it again.
        let deadline = Date().addingTimeInterval(5)
        var runs = 0
        while Date() < deadline {
            runs = ((try? String(contentsOfFile: counter, encoding: .utf8)) ?? "").split(separator: "\n").count
            if runs >= 2 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(runs >= 2)
        provider.stop()
        #expect(provider.health == .stopped)
        #expect(reader.runningProcessCount == 0)
    }

    @Test("Owner changes precede metadata and rediscovery remaps the held WebKit report without the bridge")
    func rawOwnerChanges() async throws {
        let search = "com.officecommun.search.webapp.9B7E1C44-2D8F-4A12-8C31-5E9F0A7B2C11"
        let ownerOnly = #"{"type":"data","payload":{"bundleIdentifier":"com.apple.WebKit.GPU","parentApplicationBundleIdentifier":"\#(search)"}}"#
        let owners = Recorder<String>()
        let reader = adapter("printf '%s\\n' '\(ownerOnly)' '\(ownerOnly)' '\(Self.dockLine)'; exec sleep 30")
        let provider = MediaRemoteProvider(adapter: reader, resolver: {
            SourceResolver(youtubeMusic: .init(bundleIdentifiers: Set(owners.values)))
        })
        let changes = provider.ownerUpdates()
        let snapshots = provider.snapshots()
        provider.start()
        defer { provider.stop() }
        #expect(await collect(changes, count: 3) == [nil, search, Self.dockOwner])
        let first = await collect(snapshots, count: 2)
        let raw = try #require(first.last ?? nil)
        #expect(raw.bundleIdentifier == Self.dockOwner && raw.track.source != .youtubeMusic)
        owners.append(Self.dockOwner)
        provider.refreshMapping()
        let remapped = await collect(provider.snapshots(), count: 1)
        #expect((remapped.first ?? nil)?.track.source == .youtubeMusic)
    }

    @Test("Provider commands need a song that supports them")
    func providerCommands() async {
        let scratch = ScratchDirectory()
        let log = scratch.url.appendingPathComponent("commands").path
        let script = """
        if [ "$1" = stream ]; then printf '%s\\n' '\(Self.musicLine)'; exec sleep 30; fi
        echo "$1 $2" >> '\(log)'
        """
        let reader = adapter(script)
        let provider = MediaRemoteProvider(adapter: reader)
        #expect(!(await provider.perform(.pause)), "nothing plays yet")
        let snapshots = provider.snapshots()
        provider.start()
        _ = await collect(snapshots, count: 2)
        #expect(await provider.perform(.pause))
        #expect(await provider.perform(.seek(to: 30)))
        #expect(!(await provider.perform(.setShuffle(true))), "the player published no shuffle mode")
        #expect(!(await provider.perform(.setLiked(false))))
        let commands = ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        #expect(commands == ["send 1", "seek 30000000"])
        provider.stop()
    }

    private static let dockOwner = "com.apple.Safari.WebApp.3F1B997A-1A7F-48CE-8B68-BD4113CB44FD"
    private static let dockSong = #"{"processIdentifier":321,"bundleIdentifier":"com.apple.WebKit.GPU","parentApplicationBundleIdentifier":"\#(dockOwner)","title":"Glass Harbor","artist":"Nova Atlas","album":"Low Tide Lights","uniqueIdentifier":725181,"durationMicros":92000000,"elapsedTimeMicros":5000000,"playing":true}"#
    private static let dockLine = #"{"type":"data","diff":false,"payload":\#(dockSong)}"#

    private func dockProvider(_ script: String) -> MediaRemoteProvider {
        let mapping = SourceResolver(youtubeMusic: YouTubeMusicPlayback(bundleIdentifiers: [Self.dockOwner]))
        return MediaRemoteProvider(adapter: adapter(script), resolver: { mapping })
    }

    @Test("A fresh Dock owner and song are required immediately before sending a system command")
    func verifiedDockCommands() async throws {
        let scratch = ScratchDirectory()
        let commands = scratch.url.appendingPathComponent("commands")
        let reply = scratch.url.appendingPathComponent("now")
        let provider = dockProvider("""
        if [ "$1" = stream ]; then printf '%s\\n' '\(Self.dockLine)'; exec sleep 30; fi
        echo "$*" >> '\(commands.path)'
        if [ "$1" = get ]; then cat '\(reply.path)'; fi
        """)
        let snapshots = provider.snapshots()
        provider.start()
        defer { provider.stop() }
        let received = await collect(snapshots, count: 2)
        let initial = try #require(received.last ?? nil)
        let owner = PlayerID(snapshot: initial)
        #expect(owner.bundleIdentifier == Self.dockOwner && owner.source == .youtubeMusic)
        let input = provider.hubInput
        let other = PlayerID(source: .youtubeMusic, bundleIdentifier: KnownApps.search)
        #expect(await input.perform(.pause, other) == false)
        #expect(!FileManager.default.fileExists(atPath: commands.path))
        // Missing reply, no session, switch to Search/another Safari app,
        // WebKit restart, new song, new artist, or a pause before a toggle.
        #expect(await input.perform(.pause, owner) == false)
        let invalid = [
            "null", "{}",
            Self.dockSong.replacingOccurrences(of: Self.dockOwner, with: KnownApps.search),
            Self.dockSong.replacingOccurrences(of: Self.dockOwner, with: "com.apple.Safari.WebApp.elsewhere"),
            Self.dockSong.replacingOccurrences(of: "321", with: "864"),
            Self.dockSong.replacingOccurrences(of: "Glass Harbor", with: "Silver Branch"),
            Self.dockSong.replacingOccurrences(of: "Nova Atlas", with: "Quiet Lake"),
            Self.dockSong.replacingOccurrences(of: "92000000", with: "123000000"),
            Self.dockSong.replacingOccurrences(of: #""playing":true"#, with: #""playing":false"#),
            Self.dockSong.replacingOccurrences(of: #","playing":true"#, with: "")
        ]
        for value in invalid {
            try value.write(to: reply, atomically: true, encoding: .utf8)
            #expect(await input.perform(.togglePlayPause, owner) == false)
        }
        let blocked = Self.dockSong.replacingOccurrences(of: #""playing":true"#, with: #""playing":true,"prohibitsSkip":true"#)
        try blocked.write(to: reply, atomically: true, encoding: .utf8)
        #expect(await input.perform(.next, owner) == false)
        // Natural progress or a different opaque session number is harmless.
        let same = Self.dockSong.replacingOccurrences(of: "5000000", with: "6700000")
            .replacingOccurrences(of: "725181", with: "871930")
        try same.write(to: reply, atomically: true, encoding: .utf8)
        #expect(await input.perform(.pause, owner))
        let calls = try String(contentsOf: commands, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(calls == Array(repeating: "get --micros --no-artwork", count: invalid.count + 3) + ["send 1"])
    }

    @Test("A newer stream update vetoes a stale one-off reply")
    func changedDuringDockCheck() async throws {
        let scratch = ScratchDirectory()
        let start = scratch.url.appendingPathComponent("reading")
        let finish = scratch.url.appendingPathComponent("reply")
        let sent = scratch.url.appendingPathComponent("sent")
        let provider = dockProvider("""
        case "$1" in
          stream)
            printf '%s\\n' '\(Self.dockLine)'
            while [ ! -f '\(start.path)' ]; do sleep 0.01; done
            printf '%s\\n' '\(Self.pauseLine)'
            exec sleep 30 ;;
          get)
            touch '\(start.path)'
            while [ ! -f '\(finish.path)' ]; do sleep 0.01; done
            printf '%s\\n' '\(Self.dockSong)' ;;
          *) echo "$*" > '\(sent.path)' ;;
        esac
        """)
        let initial = provider.snapshots()
        provider.start()
        defer { provider.stop() }
        let started = await collect(initial, count: 2)
        #expect((started.last ?? nil)?.isPlaying == true)
        let updates = provider.snapshots()
        async let checked = provider.perform(.togglePlayPause)
        let changed = await collect(updates, count: 2)
        #expect((changed.last ?? nil)?.isPlaying == false)
        try Data().write(to: finish)
        #expect(await checked == false)
        #expect(!FileManager.default.fileExists(atPath: sent.path))
    }

    @Test("A verified Dock installation leaves ordinary applications on the existing one-command path")
    func otherSourcesKeepTheirFastPath() async throws {
        for bundle in [KnownApps.appleMusic, KnownApps.spotify, KnownApps.search] {
            let scratch = ScratchDirectory()
            let commands = scratch.url.appendingPathComponent("commands")
            let line = Self.musicLine.replacingOccurrences(of: KnownApps.appleMusic, with: bundle)
            let provider = dockProvider("""
            if [ "$1" = stream ]; then printf '%s\\n' '\(line)'; exec sleep 30; fi
            echo "$*" >> '\(commands.path)'
            """)
            let snapshots = provider.snapshots()
            provider.start()
            defer { provider.stop() }
            _ = await collect(snapshots, count: 2)
            #expect(await provider.perform(.pause))
            let log = try String(contentsOf: commands, encoding: .utf8)
            #expect(log == "send 1\n")
        }
    }
}
