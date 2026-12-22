import Foundation

/// Discovers and verifies standalone YouTube Music web apps installed in
/// `~/Applications` or `/Applications`:
/// - Search Dock Web Apps (`com.officecommun.search.webapp.<UUID>`, v1)
/// - Safari Web Apps (`com.apple.Safari.WebApp.<UUID>`)
///
/// Never follows symlinks or aliases out of a root or app bundle.
public enum YouTubeMusicWebApp: Sendable {
    public struct Installation: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case searchWebApp
            case safariWebApp
        }

        public let url: URL
        public let identifier: String
        public let kind: Kind

        public init(url: URL, identifier: String, kind: Kind = .safariWebApp) {
            self.url = url
            self.identifier = identifier
            self.kind = kind
        }
    }

    public struct VerifiedManifest: Equatable, Sendable {
        public let identifier: String
        public let kind: Installation.Kind
        public let executable: String?

        public init(identifier: String, kind: Installation.Kind, executable: String?) {
            self.identifier = identifier
            self.kind = kind
            self.executable = executable
        }
    }

    public static let safariWebApp = "com.apple.Safari.WebApp"
    public static let searchWebApp = "com.officecommun.search.webapp"
    public static let searchHostBundleIdentifier = KnownApps.search
    public static let searchWebAppVersion = 1

    private static let maximumPlistBytes = 1_048_576

    /// Roots are ordered user-first. Names are only a tie breaker; web apps
    /// may be renamed without changing their identity.
    public static func discover(in roots: [URL], registered: (String, URL) -> Bool) -> [Installation] {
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

    /// Verifies a single `.app` bundle on disk. Accepts either a verified
    /// Search Web App (with a real executable inside `Contents/MacOS`) or a
    /// verified Safari Web App (with no `Contents/MacOS`).
    public static func installation(at app: URL, registered: (String, URL) -> Bool) -> Installation? {
        let files = FileManager.default
        guard isRealDirectory(app, files: files) else { return nil }

        let bundleRoot = normalizedPath(app.resolvingSymlinksInPath().standardizedFileURL)
        let bundlePrefix = bundleRoot.hasSuffix("/") ? bundleRoot : bundleRoot + "/"

        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let plist = contents.appendingPathComponent("Info.plist", isDirectory: false)
        guard isStrictlyInsideBundle(contents, prefix: bundlePrefix),
              isStrictlyInsideBundle(plist, prefix: bundlePrefix),
              !isAliasFile(plist)
        else { return nil }

        let resolvedPlist = plist.resolvingSymlinksInPath().standardizedFileURL
        guard isRegularFile(resolvedPlist),
              let size = (try? resolvedPlist.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              size > 0, size <= maximumPlistBytes,
              let data = try? Data(contentsOf: resolvedPlist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let manifest = verifiedManifest(in: info)
        else { return nil }

        let macOSDir = contents.appendingPathComponent("MacOS", isDirectory: true)
        switch manifest.kind {
        case .safariWebApp:
            // Safari's template has no executable of its own. Reject if
            // Contents/MacOS exists at all (including a dangling symlink).
            guard !files.fileExists(atPath: macOSDir.path),
                  (try? files.attributesOfItem(atPath: macOSDir.path)) == nil
            else { return nil }
        case .searchWebApp:
            guard let executable = manifest.executable,
                  isValidExecutableName(executable),
                  isStrictlyInsideBundle(macOSDir, prefix: bundlePrefix)
            else { return nil }
            let executableURL = macOSDir.appendingPathComponent(executable, isDirectory: false)
            guard isStrictlyInsideBundle(executableURL, prefix: bundlePrefix),
                  !isAliasFile(executableURL)
            else { return nil }
            let resolvedExecutable = executableURL.resolvingSymlinksInPath().standardizedFileURL
            guard isRegularFile(resolvedExecutable) else { return nil }
        }

        guard registered(manifest.identifier, app) else { return nil }
        return Installation(url: app, identifier: manifest.identifier, kind: manifest.kind)
    }

    /// Parses and validates either a Search Web App v1 manifest or a Safari
    /// Web App manifest from `Info.plist`.
    public static func verifiedManifest(in info: [String: Any]) -> VerifiedManifest? {
        if let search = verifiedSearchManifest(in: info) { return search }
        if let safari = verifiedSafariManifest(in: info) { return safari }
        return nil
    }

    public static func verifiedIdentifier(in info: [String: Any]) -> String? {
        verifiedManifest(in: info)?.identifier
    }

    /// Chooses which verified installation to deliver a request to:
    /// active running -> any running Search Web App -> any running Safari Web App
    /// -> installed Search Web App -> installed Safari Web App.
    public static func preferredInstallation(
        from apps: [Installation],
        isActive: (Installation) -> Bool,
        isRunning: (Installation) -> Bool
    ) -> Installation? {
        apps.first(where: isActive)
            ?? apps.first(where: { $0.kind == .searchWebApp && isRunning($0) })
            ?? apps.first(where: { $0.kind == .safariWebApp && isRunning($0) })
            ?? apps.first(where: { $0.kind == .searchWebApp })
            ?? apps.first(where: { $0.kind == .safariWebApp })
            ?? apps.first
    }

    public static func accepts(_ url: URL) -> Bool {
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

    // MARK: Manifest validators

    private static func verifiedSearchManifest(in info: [String: Any]) -> VerifiedManifest? {
        guard strictBool(info["SearchWebApp"]) == true,
              strictInt(info["SearchWebAppVersion"]) == searchWebAppVersion,
              info["SearchWebAppHostBundleIdentifier"] as? String == searchHostBundleIdentifier,
              let uuid = info["SearchWebAppUUID"] as? String, UUID(uuidString: uuid) != nil,
              let id = info["CFBundleIdentifier"] as? String, id == searchWebApp + "." + uuid,
              let executable = info["CFBundleExecutable"] as? String, isValidExecutableName(executable),
              let start = info["SearchWebAppStartURL"] as? String, let startURL = URL(string: start),
              let home = components(startURL), isRoot(home),
              home.percentEncodedQuery == nil || home.percentEncodedQuery == "source=pwa"
        else { return nil }
        if let scope = info["SearchWebAppScope"] {
            guard let value = scope as? String,
                  value == "/" || value == "https://music.youtube.com/"
            else { return nil }
        }
        return VerifiedManifest(identifier: id, kind: .searchWebApp, executable: executable)
    }

    private static func verifiedSafariManifest(in info: [String: Any]) -> VerifiedManifest? {
        guard strictBool(info["LSTemplateApplication"]) == true, info["CFBundleExecutable"] == nil,
              let parameters = info["LSTemplateApplicationParameters"] as? [String: Any],
              parameters["CFBundleIdentifier"] as? String == safariWebApp,
              let suffix = parameters["TemplateAppUUID"] as? String, UUID(uuidString: suffix) != nil,
              let id = info["CFBundleIdentifier"] as? String, id == safariWebApp + "." + suffix,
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
                  value == "/" || value == "https://music.youtube.com/"
            else { return nil }
        }
        return VerifiedManifest(identifier: id, kind: .safariWebApp, executable: nil)
    }

    // MARK: Strict helpers

    private static func strictBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func strictInt(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number)
        else { return nil }
        let double = number.doubleValue
        guard double.isFinite, floor(double) == double,
              double >= Double(Int.min), double <= Double(Int.max)
        else { return nil }
        return number.intValue
    }

    private static func isValidExecutableName(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && !name.contains("/")
            && !name.contains("\\")
            && !name.contains("\0")
    }

    private static func isRealDirectory(_ url: URL, files: FileManager) -> Bool {
        guard let attrs = try? files.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeDirectory,
              !isAliasFile(url)
        else { return false }
        return true
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isAliasFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true,
              values.isDirectory != true,
              values.isAliasFile != true,
              values.isSymbolicLink != true
        else { return false }
        return true
    }

    private static func isAliasFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile == true
    }

    private static func normalizedPath(_ url: URL) -> String {
        let path = url.path
        if path.count > 1, path.hasSuffix("/") { return String(path.dropLast()) }
        return path
    }

    private static func isStrictlyInsideBundle(_ url: URL, prefix: String) -> Bool {
        let resolved = normalizedPath(url.resolvingSymlinksInPath().standardizedFileURL)
        return resolved.hasPrefix(prefix) && resolved.count > prefix.count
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
}
