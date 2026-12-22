import AppKit

/// Both apps use the same standalone Safari installation. Discover its UUID
/// from the public app bundle; never open a URL through the default browser.
@MainActor
enum DockYouTubeMusic {
    struct Installation: Equatable {
        let url: URL
        let identifier: String
    }

    private static let webApp = "com.apple.Safari.WebApp"
    private static let roots = [
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true),
        URL(fileURLWithPath: "/Applications", isDirectory: true)
    ]
    private static var cache: (apps: [Installation], expires: ContinuousClock.Instant)?
    private static var pending: [URL?: Task<Bool, Never>] = [:]
    // The brief duplicate check must not retain a user's search text.
    private static var recent: (fingerprint: Int, pid: pid_t, until: ContinuousClock.Instant)?

    static var bundleIdentifiers: Set<String> { Set(installations().map(\.identifier)) }
    static var isInstalled: Bool { !installations().isEmpty }

    static func refreshInstallation() -> Bool { !installations(refresh: true).isEmpty }

    /// Reading the source picker or every Now Playing frame must not enumerate
    /// Applications. Refresh lazily, and verify the chosen copy again on open.
    private static func installations(refresh: Bool = false) -> [Installation] {
        if !refresh, let cache, ContinuousClock.now < cache.expires { return cache.apps }
        let apps = discover(in: roots, registered: registered)
        cache = (apps, .now.advanced(by: .seconds(60)))
        return apps
    }

    private static func registered(_ identifier: String, _ url: URL) -> Bool {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier).contains {
            $0.standardizedFileURL.path == url.standardizedFileURL.path
        }
    }

    /// Roots are ordered user-first. Names are only a tie breaker; Safari lets
    /// the owner rename an installed web app without changing its identity.
    static func discover(in roots: [URL], registered: (String, URL) -> Bool) -> [Installation] {
        let files = FileManager.default
        var result: [Installation] = []
        for root in roots {
            guard let children = try? files.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            for app in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                where app.pathExtension.lowercased() == "app" {
                guard let install = installation(at: app, registered: registered),
                      !result.contains(where: { $0.identifier == install.identifier })
                else { continue }
                result.append(install)
            }
        }
        return result
    }

    private static func installation(at app: URL, registered: (String, URL) -> Bool) -> Installation? {
        // Safari's template has no executable of its own. Skip ordinary apps
        // without parsing their plists, and never follow aliases out of a root.
        let plist = app.appendingPathComponent("Contents/Info.plist", isDirectory: false)
        guard !FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/MacOS", isDirectory: true).path),
              plist.resolvingSymlinksInPath().path == plist.standardizedFileURL.path,
              let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let identifier = verifiedIdentifier(in: info), registered(identifier, app)
        else { return nil }
        return Installation(url: app, identifier: identifier)
    }

    static func verifiedIdentifier(in info: [String: Any]) -> String? {
        guard info["LSTemplateApplication"] as? Bool == true, info["CFBundleExecutable"] == nil,
              let parameters = info["LSTemplateApplicationParameters"] as? [String: Any],
              parameters["CFBundleIdentifier"] as? String == webApp,
              let suffix = parameters["TemplateAppUUID"] as? String, UUID(uuidString: suffix) != nil,
              let id = info["CFBundleIdentifier"] as? String, id == webApp + "." + suffix,
              let address = info["WKManifestURL"] as? String, let manifestURL = URL(string: address),
              let source = components(manifestURL), source.percentEncodedPath == "/manifest.webmanifest",
              source.percentEncodedQuery == nil,
              let manifest = info["Manifest"] as? [String: Any],
              let start = manifest["start_url"] as? String, let startURL = URL(string: start),
              let home = components(startURL), isRoot(home),
              home.percentEncodedQuery == nil || home.percentEncodedQuery == "source=pwa"
        else { return nil }
        if let scope = manifest["scope"] {
            guard let value = scope as? String,
                  value == "/" || value == "https://music.youtube.com/" else { return nil }
        }
        return id
    }

    private static func components(_ url: URL) -> URLComponents? {
        guard url.baseURL == nil, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.percentEncodedHost?.lowercased() == "music.youtube.com",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              url.absoluteString.dropFirst("https://".count).prefix(while: { !"/?#".contains($0) })
                .lowercased() == "music.youtube.com"
        else { return nil }
        return parts
    }

    private static func isRoot(_ parts: URLComponents) -> Bool {
        parts.percentEncodedPath.isEmpty || parts.percentEncodedPath == "/"
    }

    static func accepts(_ url: URL) -> Bool {
        guard let parts = components(url) else { return false }
        if isRoot(parts) { return parts.percentEncodedQuery == nil }
        guard let items = parts.queryItems, items.count == 1,
              let item = items.first, let value = item.value, !value.isEmpty else { return false }
        switch (parts.percentEncodedPath, item.name) {
        case ("/watch", "v"), ("/playlist", "list"):
            guard item.name != "v" || value.utf8.count == 11 else { return false }
            return value.unicodeScalars.allSatisfy { scalar in
                scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_")
            }
        case ("/search", "q"):
            return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !value.unicodeScalars.contains { $0.properties.generalCategory == .control }
        default: return false
        }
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
        let apps = installations(refresh: cache?.apps.isEmpty == true)
        guard !apps.isEmpty else { return false }
        let running = apps.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0.identifier) }
        func instance(_ app: Installation) -> NSRunningApplication? {
            running.first {
                !$0.isTerminated && $0.bundleIdentifier == app.identifier
                    && $0.bundleURL?.standardizedFileURL.path == app.url.standardizedFileURL.path
            }
        }
        guard let chosen = apps.first(where: { instance($0)?.isActive == true })
                ?? apps.first(where: { instance($0) != nil }) ?? apps.first,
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
                if duplicate { return false }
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
            guard app.bundleIdentifier == chosen.identifier else { return false }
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
