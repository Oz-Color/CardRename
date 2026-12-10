import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct LabrollClip: Identifiable {
    enum State: Equatable { case waiting, working, done, failed(String) }

    let id = UUID()
    var url: URL
    let originalName: String
    let size: Int64
    let recorded: Date?                       // MP4/MOV header date, else file creation date
    let random = NameScheme.randomCharacters()
    var state = State.waiting
    var newName = ""
    var renamedInPlace = false   // done by "Rename only": Undo gives it its original name back
    var number = 0               // Clip #: a proxy shares its clip's number
    var position = 0             // place in shooting order, restored when proxy detection is off
    var proxy = false
}

/// The clips of one card (or of one drop), renamed under one labroll.
struct LabrollRoll: Identifiable {
    let id = UUID()
    var labroll: String
    var camID: String
    let source: String
    var clips: [LabrollClip]

    var size: Int64 { clips.reduce(0) { $0 + $1.size } }
    var proxies: Int { clips.filter(\.proxy).count }
    var pending: [LabrollClip] { clips.filter { $0.state != .done } }
    var canUndo: Bool { clips.contains(where: \.renamedInPlace) }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Labroll window state: rolls waiting to be copied or renamed, and the job that runs them.
@MainActor
final class LabrollStore: ObservableObject {

    static let shared = LabrollStore()

    private let store = UserDefaults.standard

    @Published var nextLabroll: String { didSet { store.set(nextLabroll, forKey: "labrollNext") } }
    @Published var camID: String { didSet { store.set(camID, forKey: "labrollCamID") } }
    /// Next reel number per camera letter (A: 3 -> A003), for cards without reel ID whose clips carry a letter.
    @Published var cameraReels: [String: Int] { didSet { store.set(cameraReels, forKey: "cameraReels") } }
    /// Last clip number seen per camera letter (CAM_E_0013 numbering, which goes on across cards): gap check.
    @Published var cameraClips: [String: Int] { didSet { store.set(cameraClips, forKey: "cameraClips") } }
    /// Camera type per letter (A: VENICE, B: FX3), for the Camera type token; none by default.
    func cameraType(_ letter: String) -> String { cameraTypes[letter] ?? "" }
    @Published var cameraTypes: [String: String] { didSet { store.set(cameraTypes, forKey: "cameraTypes") } }
    @Published var newCameraLetter = ""   // Settings field for adding a camera
    @Published var destination: String { didSet { store.set(destination, forKey: "labrollDestination") } }
    @Published var renameOnly: Bool { didSet { store.set(renameOnly, forKey: "labrollRenameOnly") } }
    @Published var ignoreMXF: Bool { didSet { store.set(ignoreMXF, forKey: "labrollIgnoreMXF") } }
    /// Proxies told from full-resolution clips: listed after them, sharing their Clip #, Raw/Proxy token.
    @Published var detectProxies: Bool { didSet { store.set(detectProxies, forKey: "detectProxies"); resortProxies() } }
    /// Words that mark a proxy clip's name or folder, comma separated.
    @Published var proxyMarkers: String { didSet { store.set(proxyMarkers, forKey: "proxyMarkers"); resortProxies() } }
    /// Raw/Proxy token: written for full-resolution clips and for proxies.
    @Published var rawWord: String { didSet { store.set(rawWord, forKey: "rawWord") } }
    @Published var proxyWord: String { didSet { store.set(proxyWord, forKey: "proxyWord") } }
    /// Raw and proxy names for the token, nil when proxies aren't detected.
    var proxyWords: (raw: String, proxy: String)? { detectProxies ? (rawWord, proxyWord) : nil }
    @Published var clipScheme: NameScheme { didSet { save(clipScheme, "clipScheme") } }
    @Published var cardScheme: NameScheme { didSet { save(cardScheme, "cardScheme") } }
    @Published var namingOpen: Bool { didSet { store.set(namingOpen, forKey: "labrollNamingOpen") } }
    @Published var rolls: [LabrollRoll] = []
    @Published private(set) var running = false
    @Published private(set) var progress = 0.0
    @Published private(set) var status = ""
    @Published private(set) var loading = 0

    /// Set by AppDelegate: shows the Labroll window.
    var openWindow: (() -> Void)?

    let clipsLogURL = Engine.logURL.deletingLastPathComponent().appendingPathComponent("CardRename-clips.log")
    private var cancel = CancelFlag()
    private var doneBytes: Int64 = 0
    private var totalBytes: Int64 = 0

    init() {
        nextLabroll = store.string(forKey: "labrollNext") ?? "A001"
        camID = store.string(forKey: "labrollCamID") ?? ""
        cameraReels = store.dictionary(forKey: "cameraReels") as? [String: Int] ?? [:]
        cameraClips = store.dictionary(forKey: "cameraClips") as? [String: Int] ?? [:]
        cameraTypes = store.dictionary(forKey: "cameraTypes") as? [String: String] ?? [:]
        destination = store.string(forKey: "labrollDestination") ?? ""
        renameOnly = store.bool(forKey: "labrollRenameOnly")
        ignoreMXF = store.object(forKey: "labrollIgnoreMXF") as? Bool ?? true
        detectProxies = store.bool(forKey: "detectProxies")
        proxyMarkers = store.string(forKey: "proxyMarkers") ?? "Proxy, S03"
        rawWord = store.string(forKey: "rawWord") ?? "RAW"
        proxyWord = store.string(forKey: "proxyWord") ?? "Proxy"
        clipScheme = Self.load("clipScheme") ?? .clipDefault
        cardScheme = Self.load("cardScheme") ?? .cardDefault
        namingOpen = store.bool(forKey: "labrollNamingOpen")
    }

    private static func load(_ key: String) -> NameScheme? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(NameScheme.self, from: $0) }
    }

    private func save(_ scheme: NameScheme, _ key: String) {
        store.set(try? JSONEncoder().encode(scheme), forKey: key)
    }

    /// Next labroll for a new card or drop; the counter moves on.
    func reserveLabroll() -> String {
        let labroll = nextLabroll.trimmingCharacters(in: .whitespaces)
        nextLabroll = Labroll.next(labroll)
        return labroll
    }

    /// A card was named after `labroll` (`suggested` if the name was edited): move the counter on
    /// from it, unless it was changed meanwhile.
    func consume(_ labroll: String, suggested: String? = nil) {
        if nextLabroll.trimmingCharacters(in: .whitespaces) == (suggested ?? labroll) { nextLabroll = Labroll.next(labroll) }
    }

    /// Next reel of camera `letter`: E004.
    func nextReel(for letter: String) -> String { letter + String(format: "%03d", cameraReels[letter] ?? 1) }

    /// A card of camera `letter` got reel `number` (named after it, or carrying it): the next one follows.
    func reelUsed(_ letter: String, _ number: Int) {
        cameraReels[letter] = max(cameraReels[letter] ?? 1, number + 1)
    }

    /// Settings: a camera added by hand starts at reel 001.
    func addCamera() {
        let letter = newCameraLetter.uppercased().filter { ("A"..."Z").contains(String($0)) }.prefix(2)   // A, or AA
        newCameraLetter = ""
        guard !letter.isEmpty, cameraReels[String(letter)] == nil else { return }
        cameraReels[String(letter)] = 1
    }

    func removeCamera(_ letter: String) {
        cameraReels[letter] = nil
        cameraClips[letter] = nil
        cameraTypes[letter] = nil
    }

    /// List the clips under `urls` as a new roll. Without `labroll`, the next one is reserved.
    func add(_ urls: [URL], source: String, labroll: String? = nil, camID: String? = nil) {
        let ignoreMXF = ignoreMXF
        loading += 1
        Task.detached {
            let found = Labroll.clips(in: urls, ignoreMXF: ignoreMXF)
            let clips = found.enumerated().map { position, url in
                LabrollClip(url: url, originalName: url.lastPathComponent,
                            size: Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0),
                            recorded: Labroll.recordingDate(url), position: position)
            }
            await MainActor.run { self.added(clips, source: source, labroll: labroll, camID: camID) }
        }
    }

    private func added(_ clips: [LabrollClip], source: String, labroll: String?, camID: String?) {
        loading -= 1
        let listed = Set(rolls.flatMap { $0.clips.map(\.url.path) })
        let new = clips.filter { !listed.contains($0.url.path) }
        guard !new.isEmpty else {
            status = clips.isEmpty ? "No MP4 or MOV clip in \(source)." : "\(source) is already listed."
            return
        }
        rolls.append(LabrollRoll(labroll: labroll ?? reserveLabroll(), camID: camID ?? self.camID,
                                 source: source, clips: sortProxies(new)))
        status = "\(source): \(new.count) clips listed."
    }

    private func resortProxies() {
        guard !running else { return }
        for r in rolls.indices { rolls[r].clips = sortProxies(rolls[r].clips) }
    }

    /// Clips numbered in order; with proxy detection, proxies flagged and listed after the
    /// full-resolution clips. Off, clips go back to their file order (by path).
    private func sortProxies(_ clips: [LabrollClip]) -> [LabrollClip] {
        guard detectProxies else {
            var out = clips.sorted { $0.position < $1.position }
            for i in out.indices { out[i].number = i + 1; out[i].proxy = false }
            return out
        }
        let found = Labroll.proxyNumbers(
            clips.map { ($0.url.deletingLastPathComponent().appendingPathComponent($0.originalName).path, $0.size) },
            markers: proxyMarkers.split(separator: ",").map(String.init))
        var out = clips
        for i in out.indices { (out[i].number, out[i].proxy) = found[i] }
        return out.filter { !$0.proxy } + out.filter(\.proxy)
    }

    func drop(_ providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                if let data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    lock.withLock { urls.append(url) }
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            guard !urls.isEmpty else { return }
            let name = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items"
            MainActor.assumeIsolated { self.add(urls.sorted { $0.path < $1.path }, source: name) }
        }
        return true
    }

    func chooseClips() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "Clips or folders (a whole card works too)"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        add(urls, source: urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items")
    }

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url { destination = url.path }
    }

    func remove(_ roll: LabrollRoll) {
        guard !running else { return }
        rolls.removeAll { $0.id == roll.id }
    }

    func clearDone() {
        guard !running else { return }
        rolls.removeAll { $0.pending.isEmpty }
    }

    /// Name the clip will get, shown before the job starts.
    func preview(_ roll: LabrollRoll, _ clip: LabrollClip) -> String {
        if !clip.newName.isEmpty { return clip.newName }
        return Self.clipName(clipScheme, roll, clip, today: Date(), words: proxyWords)
    }

    nonisolated static func clipName(_ scheme: NameScheme, _ roll: LabrollRoll, _ clip: LabrollClip,
                                     today: Date, words: (raw: String, proxy: String)?) -> String {
        let date = scheme.dateSource == .recording ? clip.recorded ?? today : today
        let values = NameScheme.Values(labroll: roll.labroll, clip: clip.number, date: date, cam: roll.camID,
                                       name: (clip.originalName as NSString).deletingPathExtension, random: clip.random,
                                       proxy: words.map { clip.proxy ? $0.proxy : $0.raw } ?? "")
        return scheme.clipName(values, extension: clip.url.pathExtension)
    }

    var canStart: Bool { !running && loading == 0 && rolls.contains { !$0.pending.isEmpty } }

    // MARK: - Job

    func start() {
        guard canStart else { return }
        let renameOnly = renameOnly
        let destination = URL(fileURLWithPath: (destination as NSString).expandingTildeInPath)
        if !renameOnly {
            var isFolder: ObjCBool = false
            guard !self.destination.isEmpty,
                  FileManager.default.fileExists(atPath: destination.path, isDirectory: &isFolder), isFolder.boolValue else {
                status = "Choose an existing destination folder first."
                return
            }
        }
        for roll in rolls where roll.labroll.trimmingCharacters(in: .whitespaces).isEmpty {
            status = "Give every roll a reel (\(roll.source) has none)."
            return
        }

        running = true
        cancel = CancelFlag()
        doneBytes = 0
        totalBytes = rolls.reduce(0) { $0 + $1.pending.reduce(0) { $0 + $1.size } }
        progress = 0
        status = renameOnly ? "Renaming…" : "Copying…"
        let jobs = rolls
        let flag = cancel
        let logURL = clipsLogURL
        let scheme = clipScheme
        let words = proxyWords

        Task.detached {
            let today = Date()
            var done = 0
            var failed = 0
            for roll in jobs {
                var lines: [(old: String, new: String, hash: String)] = []
                let start = Date()
                for clip in roll.clips where clip.state != .done {
                    if flag.isSet { break }
                    let newName = Self.clipName(scheme, roll, clip, today: today, words: words)
                    await self.update(roll.id, clip.id) { $0.state = .working; $0.newName = newName }
                    do {
                        if renameOnly {
                            let url = try Labroll.renameInPlace(clip.url, to: newName)
                            await self.update(roll.id, clip.id) { $0.url = url; $0.state = .done; $0.renamedInPlace = true }
                            await self.advance(clip.size)
                            lines.append((clip.originalName, newName, ""))
                        } else {
                            let hash = try Labroll.copyVerified(
                                clip.url, to: destination.appendingPathComponent(newName),
                                progress: { bytes in Task { @MainActor in self.advance(Int64(bytes)) } },
                                cancelled: { flag.isSet })
                            await self.update(roll.id, clip.id) { $0.state = .done }
                            lines.append((clip.originalName, newName, hash))
                        }
                        done += 1
                    } catch Labroll.Failure.cancelled {
                        await self.update(roll.id, clip.id) { $0.state = .waiting; $0.newName = "" }
                    } catch {
                        failed += 1
                        await self.update(roll.id, clip.id) { $0.state = .failed(error.localizedDescription) }
                    }
                }
                if !lines.isEmpty {
                    let text = Labroll.logText(start: start, end: Date(), source: roll.source, lines: lines)
                    if renameOnly {
                        Self.append(text + "\n", to: logURL)
                    } else {
                        let stamp = Labroll.day(start, "yyyy-MM-dd_HHmmss")
                        try? text.write(to: destination.appendingPathComponent("\(roll.labroll)_\(stamp).log"),
                                        atomically: true, encoding: .utf8)
                    }
                }
            }
            let (doneCount, failedCount, cancelled) = (done, failed, flag.isSet)
            await MainActor.run { self.finished(done: doneCount, failed: failedCount, cancelled: cancelled) }
        }
    }

    func stop() { cancel.set() }

    /// Clips of `roll` renamed in place get their original names back (never overwriting a file).
    func undoRename(_ roll: LabrollRoll) {
        guard !running, let r = rolls.firstIndex(where: { $0.id == roll.id }) else { return }
        var lines: [(old: String, new: String, hash: String)] = []
        var failed = 0
        for c in rolls[r].clips.indices where rolls[r].clips[c].renamedInPlace {
            let clip = rolls[r].clips[c]
            do {
                rolls[r].clips[c].url = try Labroll.renameInPlace(clip.url, to: clip.originalName)
                rolls[r].clips[c].state = .waiting
                rolls[r].clips[c].newName = ""
                rolls[r].clips[c].renamedInPlace = false
                lines.append((clip.url.lastPathComponent, clip.originalName, ""))
            } catch {
                failed += 1
                rolls[r].clips[c].state = .failed("Undo: \(error.localizedDescription)")
            }
        }
        if !lines.isEmpty {
            Self.append("### UNDO\n" + Labroll.logText(start: Date(), end: Date(), source: roll.source, lines: lines) + "\n", to: clipsLogURL)
        }
        status = "\(lines.count) clip\(lines.count == 1 ? "" : "s") back to \(lines.count == 1 ? "its" : "their") original name"
            + (failed > 0 ? ", \(failed) failed (hover the clip for the reason)." : ".")
    }

    private func update(_ rollID: UUID, _ clipID: UUID, _ change: (inout LabrollClip) -> Void) {
        guard let r = rolls.firstIndex(where: { $0.id == rollID }),
              let c = rolls[r].clips.firstIndex(where: { $0.id == clipID }) else { return }
        change(&rolls[r].clips[c])
    }

    private func advance(_ bytes: Int64) {
        doneBytes += bytes
        progress = totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0
    }

    private func finished(done: Int, failed: Int, cancelled: Bool) {
        running = false
        progress = cancelled ? progress : 1
        let verb = renameOnly ? "renamed" : "copied and verified"
        var text = "\(done) clip\(done == 1 ? "" : "s") \(verb)"
        if failed > 0 { text += ", \(failed) failed (hover the clip for the reason)" }
        if cancelled { text += ". Cancelled: Start again to continue." }
        status = text + "."
    }

    nonisolated private static func append(_ text: String, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - Window

struct LabrollView: View {
    // No @State: it is a macro in the current SDK and the Command Line Tools ship without its plugin.
    @ObservedObject var store: LabrollStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Next reel")
                TextField("A001", text: $store.nextLabroll).frame(width: 70)
                Text("Cam ID")
                TextField("optional", text: $store.camID).frame(width: 90)
                Spacer()
                Toggle("Ignore MXF", isOn: $store.ignoreMXF)
            }

            DisclosureGroup(isExpanded: $store.namingOpen) {
                VStack(alignment: .leading, spacing: 6) {
                    SchemeEditor(title: "Clip names", scheme: $store.clipScheme, standard: .clipDefault,
                                 forClips: true, values: store.exampleValues,
                                 info: "Random characters are drawn once per clip. Cards follow their own scheme: Card naming, in the Card Rename panel under Settings.",
                                 proxyWord: store.proxyWords?.proxy)
                    Toggle("Detect proxies", isOn: $store.detectProxies)
                    if store.detectProxies {
                        HStack(spacing: 4) {
                            Text("Proxy names")
                            InfoButton("A clip is a proxy when its name holds one of these words (comma separated), when it sits in a folder with one of these names or Proxy, Proxies or Sub (Sony), or when it is named like another clip plus a suffix and is under half its size (A2_0002S03 next to A2_0002).\n\nProxies are listed after the other clips and take the Clip # of their clip. The Raw/Proxy token writes the raw name in full-resolution clips and the proxy name in proxies.")
                            TextField("Proxy, S03", text: $store.proxyMarkers)
                        }
                        HStack(spacing: 4) {
                            Text("Raw/Proxy token: raw")
                            TextField("RAW", text: $store.rawWord).frame(width: 80)
                            Text("proxy")
                            TextField("Proxy", text: $store.proxyWord).frame(width: 80)
                        }
                    }
                }
                .padding(.top, 6)
            } label: {
                FoldTitle(title: "Clip naming scheme", isOpen: $store.namingOpen)
            }
            .disabled(store.running)

            HStack(spacing: 4) {
                Picker("Mode", selection: $store.renameOnly) {
                    Text("Copy + rename").tag(false)
                    Text("Rename only, on the card").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(store.running)
                InfoButton("Copy + rename: clips are copied to the destination folder under their new names, each copy checked with xxHash64; the card is left as it is.\n\nRename only: clips are renamed on the card itself, so camera indexes (Sony XML, GoPro LRF/THM) no longer match. Old and new names are kept in ~/Library/Logs/CardRename-clips.log.")
            }

            if !store.renameOnly {
                HStack {
                    TextField("Destination folder", text: $store.destination)
                    Button("Choose…") { store.chooseDestination() }
                }
                .disabled(store.running)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach($store.rolls) { $roll in
                        RollView(roll: $roll, store: store)
                    }
                }
                .padding(8)
            }
            .frame(minHeight: 160)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            .overlay {
                if store.rolls.isEmpty {
                    Text(store.loading > 0 ? "Reading clips…" : "Drop clips or folders here.\nCards without reel ID are added when they are renamed.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: nil) { store.drop($0) }

            HStack {
                Button("Add clips…") { store.chooseClips() }.disabled(store.running)
                Button("Clear done") { store.clearDone() }.disabled(store.running)
                Spacer()
                if store.running || store.loading > 0 {
                    ProgressView(value: store.progress).frame(width: 140)
                }
                Button("Cancel") { store.stop() }.disabled(!store.running)
                Button(store.renameOnly ? "Rename" : "Copy + rename") { store.start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!store.canStart)
            }

            Text(store.status.isEmpty ? " " : store.status)
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(14)
        .frame(minWidth: 600)   // no minHeight: it would hide the content's own height from the window
    }
}

struct RollView: View {
    @Binding var roll: LabrollRoll
    @ObservedObject var store: LabrollStore

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                TextField("Reel", text: $roll.labroll).frame(width: 70)
                TextField("Cam ID", text: $roll.camID).frame(width: 90)
                Text(roll.source).bold()
                Text("\(roll.clips.count) clips\(roll.proxies > 0 ? " (\(roll.proxies) proxies)" : ""), \(ByteCountFormatter.string(fromByteCount: roll.size, countStyle: .file))")
                    .foregroundStyle(.secondary)
                Spacer()
                if roll.canUndo {
                    Button("Undo rename") { store.undoRename(roll) }
                        .controlSize(.small)
                        .help("Give the clips renamed on the card their original names back")
                }
                Button { store.remove(roll) } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.borderless)
                    .help("Remove from the list")
            }
            .disabled(store.running)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    Text("Before")
                    Text("After")
                    Text("Size").gridColumnAlignment(.trailing)
                }
                .font(.caption).foregroundStyle(.secondary)
                ForEach(roll.clips) { clip in
                    GridRow {
                        icon(clip.state)
                        HStack(spacing: 4) {
                            Text(clip.originalName).foregroundStyle(.secondary)
                            if clip.proxy { Text("proxy").font(.caption2).foregroundStyle(.orange) }
                        }
                        .fixedSize()
                        Text(store.preview(roll, clip)).fixedSize()
                        Text(ByteCountFormatter.string(fromByteCount: clip.size, countStyle: .file))
                            .font(.caption).foregroundStyle(.tertiary)
                    }
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(1)
                    .help(failure(clip.state))
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
    }

    @ViewBuilder private func icon(_ state: LabrollClip.State) -> some View {
        switch state {
        case .waiting: Image(systemName: "circle").foregroundStyle(.tertiary)
        case .working: Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.blue)
        case .done:    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:  Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private func failure(_ state: LabrollClip.State) -> String {
        if case .failed(let reason) = state { return reason }
        return ""
    }
}
