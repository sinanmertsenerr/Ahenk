import AhenkKit
import AppKit

/// Discovers and opens standalone YouTube Music web apps (Search Web Apps and
/// Safari Web Apps) from their verified bundles; never opens a URL through
/// the default browser.
@MainActor
enum DockYouTubeMusic {
    typealias Installation = YouTubeMusicWebApp.Installation

    private static let roots = [
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
        URL(fileURLWithPath: "/Applications", isDirectory: true)
    ]
    private static var cache: (apps: [Installation], expires: ContinuousClock.Instant)?
    private static var pending: [URL?: Task<Bool, Never>] = [:]
    // The brief duplicate check must not retain a user's search text.
    private static var recent: (fingerprint: Int, pid: pid_t, until: ContinuousClock.Instant)?

    static func playback(refresh: Bool = false) -> YouTubeMusicPlayback {
        YouTubeMusicPlayback(installations: installations(refresh: refresh))
    }

    /// Verified identifiers ordered with Search Web Apps before Safari Web Apps.
    static var preferredBundleIdentifiers: [String] {
        let apps = installations()
        let search = apps.filter { $0.kind == .searchWebApp }.map(\.identifier).sorted()
        let safari = apps.filter { $0.kind == .safariWebApp }.map(\.identifier).sorted()
        return search + safari
    }

    /// Reading the source picker or every Now Playing frame must not enumerate
    /// Applications. Refresh lazily, and verify the chosen copy again on open.
    private static func installations(refresh: Bool = false) -> [Installation] {
        if !refresh, let cache, ContinuousClock.now < cache.expires { return cache.apps }
        if refresh { cache = nil }
        let apps = discover(in: roots, registered: registered)
        cache = (apps, .now.advanced(by: .seconds(60)))
        return apps
    }

    private static func registered(_ identifier: String, _ url: URL) -> Bool {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier).contains {
            $0.standardizedFileURL.path == url.standardizedFileURL.path
        }
    }

    /// Roots are ordered user-first. Names are only a tie breaker; web apps
    /// may be renamed without changing their identity.
    static func discover(in roots: [URL], registered: (String, URL) -> Bool) -> [Installation] {
        YouTubeMusicWebApp.discover(in: roots, registered: registered)
    }

    private static func installation(at app: URL, registered: (String, URL) -> Bool) -> Installation? {
        YouTubeMusicWebApp.installation(at: app, registered: registered)
    }

    static func verifiedIdentifier(in info: [String: Any]) -> String? {
        YouTubeMusicWebApp.verifiedIdentifier(in: info)
    }

    static func accepts(_ url: URL) -> Bool {
        YouTubeMusicWebApp.accepts(url)
    }

    /// True means the request was accepted by the selected installation.
    /// Only Now Playing can establish whether the site actually started audio.
    @discardableResult
    static func open(_ url: URL? = nil, activate: Bool = true) async -> Bool {
        guard !Task.isCancelled, url.map(accepts) ?? true else { return false }
        let target = url.flatMap { $0.path.isEmpty || $0.path == "/" ? nil : $0 }
        if let task = pending[target] { return await task.value }
        let task = Task { await deliver(target, activate: activate) }
        pending[target] = task
        defer { pending[target] = nil }
        return await task.value
    }

    private static func deliver(_ target: URL?, activate: Bool) async -> Bool {
        // A Dock app can be replaced while another verified copy remains.
        // Resolve the destination afresh even on a positive cache hit.
        let apps = installations(refresh: true)
        guard !apps.isEmpty else { return false }
        let running = apps.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0.identifier) }
        func instance(_ app: Installation) -> NSRunningApplication? {
            running.first {
                !$0.isTerminated && $0.bundleIdentifier == app.identifier
                    && $0.bundleURL?.standardizedFileURL.path == app.url.standardizedFileURL.path
            }
        }
        guard let chosen = YouTubeMusicWebApp.preferredInstallation(
                from: apps,
                isActive: { instance($0)?.isActive == true },
                isRunning: { instance($0) != nil }
              ),
              installation(at: chosen.url, registered: registered) == chosen
        else {
            cache = nil
            return false
        }

        // Activating an existing app, or a repeated click on the same link,
        // should not send it a second navigation event.
        if let app = instance(chosen) {
            let duplicate = recent.map {
                $0.fingerprint == target?.hashValue && $0.pid == app.processIdentifier && ContinuousClock.now < $0.until
            } ?? false
            if target == nil || duplicate {
                if !activate || app.isActive || app.activate(options: []) { return true }
                if duplicate { cache = nil; return false }
            }
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activate
        config.createsNewApplicationInstance = false
        config.allowsRunningApplicationSubstitution = false
        config.addsToRecentItems = false
        config.promptsUserIfNeeded = false
        do {
            let app: NSRunningApplication
            if let target {
                app = try await NSWorkspace.shared.open([target], withApplicationAt: chosen.url, configuration: config)
            } else {
                app = try await NSWorkspace.shared.openApplication(at: chosen.url, configuration: config)
            }
            guard app.bundleIdentifier == chosen.identifier,
                  app.bundleURL?.standardizedFileURL.path == chosen.url.standardizedFileURL.path else {
                cache = nil
                return false
            }
            if let target {
                recent = (target.hashValue, app.processIdentifier, .now.advanced(by: .seconds(1)))
            }
            return true
        } catch {
            cache = nil
            return false
        }
    }
}
