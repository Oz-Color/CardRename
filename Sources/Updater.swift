import AppKit
import UserNotifications

/// Asks GitHub for the latest release once a day, and when the panel opens (at most hourly).
/// A newer version shows "Update available" in the panel, with one notification per version, and can
/// be installed in place, with a browser download when that isn't possible.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()
    static let latestRelease = URL(string: "https://api.github.com/repos/Oz-Color/CardRename/releases/latest")!

    struct Release: Equatable {
        let version: String
        let download: URL
        var notes = ""   // the release's description (Markdown), shown as its changelog
    }

    @Published private(set) var available: Release?
    @Published private(set) var installing = false
    @Published private(set) var installProblem: String?
    @Published private(set) var checkResult = ""   // shown next to "Check for updates" in Settings
    var canInstall: Bool { UpdateInstaller.canReplaceSelf }
    private var lastCheck = Date.distantPast
    private var timer: Timer?

    private var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    func start() {
        // First launch of a newer version (installed by an update or by hand): its changelog.
        let last = UserDefaults.standard.string(forKey: "lastRunVersion")
        UserDefaults.standard.set(current, forKey: "lastRunVersion")
        if let last, Self.isNewer(current, than: last) {
            let version = current
            Task { if let notes = await Self.notes(for: version) { Changelog.show(version: version, notes: notes) } }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { _ in
            Task { @MainActor in await Updater.shared.check() }
        }
        Task { await check() }
    }

    func checkIfStale() {
        if Date().timeIntervalSince(lastCheck) > 3600 { Task { await check() } }
    }

    /// "Check for updates" in Settings or the app menu: says the outcome, even when up to date.
    func checkNow() async {
        checkResult = "Checking…"
        checkResult = await check() ? (available.map { "\($0.version) available" } ?? "Up to date (\(current))")
            : "GitHub couldn't be reached"
    }

    @discardableResult
    func check() async -> Bool {
        lastCheck = Date()
        var request = URLRequest(url: Self.latestRelease)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("CardRename", forHTTPHeaderField: "User-Agent")
        // Offline, rate-limited or no release yet: try again at the next check.
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let release = Self.parse(data) else { return false }
        available = Self.isNewer(release.version, than: current) ? release : nil
        if let available { notifyOnce(available) }
        return true
    }

    /// Description of release `version` (tag v1.11, or 1.11).
    static func notes(for version: String) async -> String? {
        let releases = latestRelease.deletingLastPathComponent().appendingPathComponent("tags")
        for tag in ["v\(version)", version] {
            var request = URLRequest(url: releases.appendingPathComponent(tag))
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("CardRename", forHTTPHeaderField: "User-Agent")
            if let (data, response) = try? await URLSession.shared.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200, let release = parse(data) {
                return release.notes
            }
        }
        return nil
    }

    /// The browser downloads the DMG, so macOS checks the notarized app when it is first opened.
    func download() {
        if let url = available?.download { NSWorkspace.shared.open(url) }
    }

    /// Downloads, checks and swaps in the new version, then quits so the helper can open it.
    func install() {
        guard let release = available, !installing else { return }
        guard canInstall else { return download() }
        installing = true
        installProblem = nil
        Task {
            do {
                try await UpdateInstaller.install(from: release.download, newerThan: current)
                NSApp.terminate(nil)
            } catch {
                installing = false
                installProblem = "Couldn't install: \(error.localizedDescription). Use Download instead."
            }
        }
    }

    /// Version and DMG link of a GitHub "latest release" answer (the release page if it has no DMG).
    nonisolated static func parse(_ data: Data) -> Release? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { return nil }
        let assets = json["assets"] as? [[String: Any]] ?? []
        let dmg = assets.first { ($0["name"] as? String)?.hasSuffix(".dmg") == true }?["browser_download_url"] as? String
        guard let link = dmg ?? json["html_url"] as? String, let url = URL(string: link) else { return nil }
        return Release(version: tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV")), download: url,
                       notes: json["body"] as? String ?? "")
    }

    /// Compares numerically: 1.10 is newer than 1.9.
    nonisolated static func isNewer(_ version: String, than other: String) -> Bool {
        // Leading digits of each part: a local build 1.10b counts as 1.10.
        func parts(_ v: String) -> [Int] { v.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 } }
        let a = parts(version), b = parts(other)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    private func notifyOnce(_ release: Release) {
        guard UserDefaults.standard.string(forKey: "notifiedUpdate") != release.version else { return }
        UserDefaults.standard.set(release.version, forKey: "notifiedUpdate")
        let content = UNMutableNotificationContent()
        content.title = "Card Rename \(release.version) is available"
        content.body = "Open the Card Rename menu to install it."
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "update-\(release.version)", content: content, trigger: nil))
    }
}
