import Foundation
import Testing
@testable import AhenkKit

@Suite("Search Web App lifecycle and routing")
struct SearchWebAppLifecycleTests {
    private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let webAppID = "com.officecommun.search.webapp.9B7E1C44-2D8F-4A12-8C31-5E9F0A7B2C11"
    private let safariAppID = "com.apple.Safari.WebApp.ED5C1DEE-C38C-4AAA-B6AC-01B760144108"

    private func report(
        tabKey: String,
        browserTabID: Int,
        connectionID: Int,
        bundle: String,
        playing: Bool = true,
        capabilities: Set<BridgeCapability> = [.playPause, .volume, .clip]
    ) -> BrowserTabReport {
        var tab = BrowserTabReport(
            tabID: tabKey,
            browserBundleIdentifier: bundle,
            site: .youtubeMusic,
            title: "Lake Aurora",
            artist: "North Garden",
            duration: 214,
            elapsedTime: 10,
            isPlaying: playing,
            sampledAt: t0
        )
        tab.browserTabID = browserTabID
        tab.connectionID = connectionID
        tab.bridgeCapabilities = capabilities
        return tab
    }

    @Test("BrowserPlaybackPolicy pins to exact active player instance even with identical numeric tab IDs")
    func exactActiveInstanceSelection() {
        let searchTab = report(tabKey: "search/42", browserTabID: 42, connectionID: 1, bundle: KnownApps.search, playing: true)
        let webAppTab = report(tabKey: "webapp/42", browserTabID: 42, connectionID: 2, bundle: webAppID, playing: true)
        let secondWebAppTab = report(tabKey: "webapp/99", browserTabID: 99, connectionID: 2, bundle: webAppID, playing: false)

        let activeSearch = PlayerID(source: .youtubeMusic, bundleIdentifier: KnownApps.search, instance: "search/42")
        #expect(BrowserPlaybackPolicy.route(for: .youtubeMusic, tabs: [searchTab, webAppTab], connections: [1, 2], active: activeSearch) == .tab(connection: 1, tabID: 42))

        let activeWebApp = PlayerID(source: .youtubeMusic, bundleIdentifier: webAppID, instance: "webapp/99")
        #expect(BrowserPlaybackPolicy.route(for: .youtubeMusic, tabs: [searchTab, webAppTab, secondWebAppTab], connections: [1, 2], active: activeWebApp) == .tab(connection: 2, tabID: 99))

        // If the active instance disappeared, never silently route to another tab or open a new tab.
        let missing = PlayerID(source: .youtubeMusic, bundleIdentifier: webAppID, instance: "webapp/404")
        #expect(BrowserPlaybackPolicy.route(for: .youtubeMusic, tabs: [webAppTab], connections: [2], active: missing) == .noExtension)
    }

    @Test("BridgeRegistry emits tabsChanged when a reconnecting profile replaces an identified connection with tabs")
    func reconnectRefreshesConnectionID() {
        var registry = BridgeRegistry(appVersion: "1.0.0")
        let process = BridgeBrowserProcess(processIdentifier: 801, bundleIdentifier: webAppID)
        let hello = BridgeInbound.hello(BridgeHello(
            protocolVersion: 1, minimumProtocolVersion: 1, extensionVersion: "1.7.6",
            browser: BridgeBrowser(name: "Search"), profile: "webapp"
        ))
        let tab = BridgeTab(
            tabID: 42, site: "youtubeMusic", title: "Lake Aurora", artist: "North Garden",
            sampledAt: t0.timeIntervalSince1970 * 1000, state: .playing, capabilities: [.playPause, .clip]
        )

        registry.opened(1, at: t0)
        _ = registry.received(hello, from: 1, at: t0)
        _ = registry.identified(1, as: process)
        _ = registry.received(.tabs([tab]), from: 1, at: t0)
        #expect(registry.reports(now: t0).first?.connectionID == 1)

        registry.opened(2, at: t0 + 5)
        let effects = registry.received(hello, from: 2, at: t0 + 5)
        #expect(effects.contains(.tabsChanged))
        #expect(registry.reports(now: t0 + 5).first?.connectionID == 2)
        #expect(registry.locate(tabKey: "webapp/42")! == (2, 42))
    }

    @Test("BridgeAccess isolates standalone web apps from .anyBrowser and Safari Web App captions when both exist")
    func strictWebAppIsolation() {
        #expect(!YouTubeMusicPlayback.BridgeAccess.anyBrowser.allows(bundleIdentifier: webAppID))
        #expect(!YouTubeMusicPlayback.BridgeAccess.anyBrowser.allows(bundleIdentifier: safariAppID))
        #expect(YouTubeMusicPlayback.BridgeAccess.anyBrowser.allows(bundleIdentifier: KnownApps.search))
        #expect(YouTubeMusicPlayback.BridgeAccess.anyBrowser.allows(bundleIdentifier: nil))

        let both = YouTubeMusicPlayback(installations: [
            YouTubeMusicWebApp.Installation(url: URL(fileURLWithPath: "/Applications/YTM Safari.app"), identifier: safariAppID, kind: .safariWebApp),
            YouTubeMusicWebApp.Installation(url: URL(fileURLWithPath: "/Applications/YTM Search.app"), identifier: webAppID, kind: .searchWebApp),
        ])
        let activeSafari = PlayerID(source: .youtubeMusic, bundleIdentifier: safariAppID)
        #expect(both.allowedBridgeBundles(for: .youtubeMusic, intent: .captions, active: activeSafari, pinned: true) == .denied)
        #expect(both.allowedBridgeBundles(for: .youtubeMusic, intent: .captions, active: activeSafari, pinned: false) == .denied)
        let activeSearchApp = PlayerID(source: .youtubeMusic, bundleIdentifier: webAppID, instance: "webapp/42")
        #expect(both.allowedBridgeBundles(for: .youtubeMusic, intent: .captions, active: activeSearchApp, pinned: true) == .only([webAppID]))
    }
}
