import SwiftUI

// Screenshots for the README: the real panel, Labroll and About views, drawn off-screen with demo
// data, light or dark. Run with ./build.sh screens (built with -D SNAPSHOTS, inside a copy of the
// app bundle for its resources). Writes PNGs into the folder given as argument.

@main
struct Screenshots {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.regular)   // an active app draws controls in colour
        guard CommandLine.arguments.count > 1 else { print("usage: Screenshots <folder>"); return }
        let folder = CommandLine.arguments[1]
        let engine = Engine.shared
        let now = Date()
        engine.showDemo([
            RenameEntry(date: now.addingTimeInterval(-300), old: "UNTITLED", new: "A001_20261109_GOPRO", uuid: ""),
            RenameEntry(date: now.addingTimeInterval(-1800), old: "DJI", new: "E003_20261109", uuid: ""),
            RenameEntry(date: now.addingTimeInterval(-5400), old: "NO NAME", new: "D902_20261109", uuid: "", undone: true),
        ])

        func clip(_ name: String, _ gigabytes: Double, _ state: LabrollClip.State, _ number: Int) -> LabrollClip {
            var clip = LabrollClip(url: URL(fileURLWithPath: "/Volumes/A001_20261109_GOPRO/DCIM/100GOPRO/" + name),
                                   originalName: name, size: Int64(gigabytes * 1e9), recorded: now)
            clip.state = state
            clip.number = number
            return clip
        }
        LabrollStore.shared.rolls = [LabrollRoll(labroll: "A001", camID: "GOPRO", source: "A001_20261109_GOPRO", clips: [
            clip("GX010001.MP4", 3.9, .done, 1), clip("GX020001.MP4", 2.1, .done, 2),
            clip("GX010002.MP4", 3.9, .working, 3), clip("GX010003.MP4", 1.4, .waiting, 4),
        ])]

        LabrollStore.shared.cameraReels = ["A": 4, "B": 12, "E": 4]
        shot("panel", PanelView(engine: engine), in: folder)
        shot("panel-dark", PanelView(engine: engine), dark: true, in: folder)
        engine.settingsOpen = true
        shot("settings", PanelView(engine: engine), in: folder)
        engine.settingsOpen = false
        shot("labroll", LabrollView(store: .shared).frame(width: 680, height: 470), in: folder)
        // Sony card with proxies: detection on, naming open.
        let store = LabrollStore.shared
        (store.detectProxies, store.namingOpen) = (true, true)
        func sony(_ name: String, _ gigabytes: Double, _ number: Int, _ proxy: Bool) -> LabrollClip {
            var clip = clip(name, gigabytes, .waiting, number)
            clip.proxy = proxy
            return clip
        }
        store.rolls = [LabrollRoll(labroll: "PU", camID: "", source: "M4ROOT", clips: [
            sony("A2_0002.MP4", 10.1, 1, false), sony("A2_0003.MP4", 18.4, 2, false),
            sony("A2_0002S03.MP4", 1.2, 1, true), sony("A2_0003S03.MP4", 2.3, 2, true),
        ])]
        let template = store.clipScheme.template
        store.clipScheme.template = "{labroll}_{name}_{proxy}"
        shot("proxies", LabrollView(store: store).frame(width: 680, height: 640), in: folder)
        (store.detectProxies, store.namingOpen, store.clipScheme.template) = (false, false, template)
        shot("about", AboutView(), in: folder)
        shot("gap", GapWarningView(card: "UNTITLED", letter: "E", lines: CardScan.gaps(
            letter: "E", reel: nil, nextReel: nil, clips: [13, 14, 16], lastClip: 10)) {}, in: folder)
    }

    @MainActor static func shot<V: View>(_ name: String, _ view: V, dark: Bool = false, in folder: String) {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = appearance
        // Key window, off-screen: controls draw in their active colours (blue switch), not greyed out.
        let window = KeyWindow(contentRect: NSRect(origin: NSPoint(x: -20000, y: 0), size: host.fittingSize),
                               styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = host
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))   // let SwiftUI draw
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(folder)/\(name).png"))
        print("\(name).png \(Int(host.bounds.width))×\(Int(host.bounds.height))")
        window.orderOut(nil)
    }
}

final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}
