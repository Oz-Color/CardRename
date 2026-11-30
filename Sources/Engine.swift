import AppKit
import Combine
import ServiceManagement
import UserNotifications

struct RenameEntry: Identifiable, Equatable {
    let date: Date
    let old: String
    let new: String
    let uuid: String
    var undone = false

    var id: String { "\(date.timeIntervalSince1970)-\(new)" }

    var timeLabel: String {
        let format = DateFormatter()
        format.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "MMM d, HH:mm"
        return format.string(from: date)
    }
}

/// Watches mounts, renames cards, keeps the history and handles undo.
@MainActor
final class Engine: NSObject, ObservableObject, UNUserNotificationCenterDelegate {

    static let shared = Engine()

    private let store = UserDefaults.standard

    @Published var enabled: Bool { didSet { store.set(enabled, forKey: "enabled") } }
    @Published var defaultNames: String { didSet { store.set(defaultNames, forKey: "defaultNames"); refreshPreviews() } }
    /// Cards without reel ID: true asks with the scheme's name filled in, false names them directly.
    @Published var askWhenNoReel: Bool { didSet { store.set(askWhenNoReel, forKey: "askWhenNoReel") } }
    @Published var showMenuBarIcon: Bool { didSet { store.set(showMenuBarIcon, forKey: "showMenuBarIcon") } }
    @Published var ejectAfterRename: Bool { didSet { store.set(ejectAfterRename, forKey: "ejectAfterRename") } }
    /// Cards without reel ID: once renamed (or inserted again after the eject), offer to rename their clips.
    @Published var offerClipRename: Bool { didSet { store.set(offerClipRename, forKey: "offerClipRename") } }
    /// Warn when a reel or clips of a camera look missing (CardScan.gaps).
    @Published var warnGaps: Bool { didSet { store.set(warnGaps, forKey: "warnGaps") } }
    @Published var recentOpen: Bool { didSet { store.set(recentOpen, forKey: "recentOpen") } }
    /// Panel rows of the default-named cards: suggested name (same one the rename uses), or what stops it.
    @Published private(set) var suggestedNames: [String: String] = [:]
    @Published private(set) var cardNotes: [String: String] = [:]
    @Published var editedNames: [String: String] = [:]
    private var previewing = Set<String>()
    private var watchers = Set<AnyCancellable>()
    @Published var settingsOpen = false   // Settings section of the panel, menu bar and window alike
    @Published private(set) var recent: [RenameEntry] = []
    @Published private(set) var mountedNames = Set<String>()
    @Published private(set) var busy = false
    /// Cards being read, renamed or ejected, and what is happening, shown in the panel.
    @Published private(set) var working = Set<String>()
    @Published private(set) var activity: String?
    /// Scanned cards of the panel rows, and the camera letter chosen there for a card without reel ID.
    @Published private(set) var previewPlans: [String: Plan] = [:]
    @Published private(set) var chosenLetters: [String: String] = [:]

    /// CARDRENAME_LOG overrides it, as in rename_card.sh.
    nonisolated static let logURL = ProcessInfo.processInfo.environment["CARDRENAME_LOG"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/CardRename.log")
    var logURL: URL { Self.logURL }
    private let ignoreURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CardRename/undone.txt")
    private var inProgress = Set<String>()
    private var notificationsAllowed = false

    private var defaultNameList: [String] { defaultNames.split(separator: ",").map(String.init) }

    #if SNAPSHOTS
    /// Demo history for ./build.sh screens, shown as if the cards were still mounted.
    func showDemo(_ entries: [RenameEntry]) {
        recent = entries
        mountedNames = Set(entries.map(\.new) + ["UNTITLED"])
        suggestedNames = ["UNTITLED": "A002_RQWZ"]
    }
    #endif

    override init() {
        enabled = store.object(forKey: "enabled") as? Bool ?? true
        defaultNames = store.string(forKey: "defaultNames") ?? "UNTITLED, NO NAME, NONAME, DJI"
        askWhenNoReel = store.object(forKey: "askWhenNoReel") as? Bool ?? true
        showMenuBarIcon = store.object(forKey: "showMenuBarIcon") as? Bool ?? true
        ejectAfterRename = store.object(forKey: "ejectAfterRename") as? Bool ?? false
        offerClipRename = store.object(forKey: "offerClipRename") as? Bool ?? true
        recentOpen = store.object(forKey: "recentOpen") as? Bool ?? true
        warnGaps = store.object(forKey: "warnGaps") as? Bool ?? true
        super.init()
        // A new scheme, next labroll or Cam ID changes the suggested names.
        let labroll = LabrollStore.shared
        labroll.$cardScheme.map { _ in () }.merge(with: labroll.$nextLabroll.map { _ in () }, labroll.$camID.map { _ in () },
                                                  labroll.$cameraReels.map { _ in () }, labroll.$cameraTypes.map { _ in () })
            .dropFirst(5)
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] in self?.refreshPreviews(again: true) }
            .store(in: &watchers)
        loadLog()
        loadOpenAtLogin()
        refreshMounted()
        setUpNotifications()

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] note in
            let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            Task { @MainActor in
                self?.refreshMounted()
                if let url { self?.labrollCardMounted(url) }
                if let url, self?.enabled == true { await self?.process(url, auto: true) }
            }
        }
        for name in [NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshMounted() }
            }
        }
    }

    // MARK: - Renaming

    /// Mounted volumes still carrying a default name (UNTITLED, NO NAME...), listed in the panel.
    var defaultNamedCards: [String] { mountedNames.filter { CardScan.isDefaultName($0, defaults: defaultNameList) }.sorted() }

    /// Rename every mounted card that still has a default name.
    func renameNow() async {
        let cards = defaultNamedCards
        if cards.isEmpty {
            alert("No card to rename", "No mounted volume has a default name (\(defaultNames)).")
            return
        }
        for card in cards { await rename(card) }
    }

    /// The name in the card's panel row (suggested or edited); without one, the usual dialog.
    func rename(_ card: String) async {
        let name = shownName(card).trimmingCharacters(in: .whitespaces)
        await process(URL(fileURLWithPath: "/Volumes/\(card)"), auto: false, name: name.isEmpty ? nil : name,
                      letter: chosenLetters[card])
    }

    func shownName(_ card: String) -> String { editedNames[card] ?? suggestedNames[card] ?? "" }

    /// Scan default-named cards for their panel rows; `again` after a scheme change (edits kept).
    private func refreshPreviews(again: Bool = false) {
        let cards = Set(defaultNamedCards)
        for dict in [\Engine.suggestedNames, \Engine.cardNotes] as [ReferenceWritableKeyPath<Engine, [String: String]>] {
            self[keyPath: dict] = self[keyPath: dict].filter { cards.contains($0.key) }
        }
        editedNames = editedNames.filter { cards.contains($0.key) }
        previewPlans = previewPlans.filter { cards.contains($0.key) }
        chosenLetters = chosenLetters.filter { cards.contains($0.key) }
        for card in cards where (again || suggestedNames[card] == nil && cardNotes[card] == nil) && !previewing.contains(card) {
            previewing.insert(card)
            Task {
                let plan = await plan(URL(fileURLWithPath: "/Volumes/\(card)"))
                previewing.remove(card)
                guard defaultNamedCards.contains(card), var plan else { return }
                if let letter = chosenLetters[card], case .noReel = plan.proposal { plan = named(plan, letter: letter) }
                previewPlans[card] = plan
                switch plan.proposal {
                case .reel, .noReel: suggestedNames[card] = plan.name; cardNotes[card] = nil
                case .multipleReels(let reels): cardNotes[card] = "More than one reel ID: \(reels.joined(separator: " ")). Not renamed."
                case .noClips: cardNotes[card] = "No video clip found."
                case .unreadable: cardNotes[card] = "Card Rename can't read it: allow Removable Volumes in System Settings > Privacy & Security."
                }
            }
        }
    }

    /// What a card would be named, worked out without renaming it.
    struct Plan {
        let info: VolumeInfo
        let maxLength: Int
        let proposal: CardScan.Proposal
        let isCard: Bool
        let camera: String        // camera found on the card (GOPRO, FX3, CARD...)
        let oldestClip: Date?
        let random: String        // drawn once, so the name shown is the name given
        let detectedLetter: String   // camera letter most clips carry, "" when none
        let clips: [Int]          // clip numbers of that camera on the card
        var letter = ""           // camera letter used: detected, or chosen for a card without reel ID
        var name = ""             // from the card scheme, "" when nothing to rename
        var labrollCard: (labroll: String, camera: String)?   // card without reel ID named after its reel
    }

    private func plan(_ volume: URL) async -> Plan? {
        guard let info = VolumeInfo(path: volume.path) else { return nil }
        let maxLength = CardScan.maxLabelLength(fsType: info.fsType)
        let scheme = LabrollStore.shared.cardScheme
        let needsClipDate = scheme.dateSource == .recording && scheme.uses("date")
        let (isCard, proposal, camera, oldestClip, letter, clips) = await Task.detached {
            let proposal = CardScan.analyze(root: volume, maxLength: maxLength)
            var camera = ""
            var oldestClip: Date?
            var letter = ""
            var clips: [Int] = []
            switch proposal {
            case .reel, .noReel:
                let files = CardScan.mediaFiles(in: volume)
                camera = CardScan.cameraTag(root: volume, files: files)
                if needsClipDate { oldestClip = files.compactMap(Labroll.recordingDate).min() }
                let names = files.map(\.lastPathComponent)
                letter = CardScan.dominantCameraLetter(in: names) ?? ""
                clips = CardScan.clipNumbers(in: names, letter: letter)
            default:
                break
            }
            return (proposal == .unreadable || CardScan.looksLikeCard(volume), proposal, camera, oldestClip, letter, clips)
        }.value
        let plan = Plan(info: info, maxLength: maxLength, proposal: proposal, isCard: isCard, camera: camera,
                        oldestClip: oldestClip, random: NameScheme.randomCharacters(), detectedLetter: letter, clips: clips)
        return named(plan, letter: letter)
    }

    /// The card's name with camera `letter` (the detected one, or one chosen for a card without reel ID).
    func named(_ scanned: Plan, letter: String) -> Plan {
        var plan = scanned
        plan.letter = letter
        plan.name = ""
        plan.labrollCard = nil
        let store = LabrollStore.shared
        let scheme = store.cardScheme
        func type(_ letter: String) -> String { letter.isEmpty ? "" : store.cameraType(letter).trimmingCharacters(in: .whitespaces) }
        switch plan.proposal {
        case .reel(let reel):
            // The card scheme with the reel ID as labroll: D902, D902_261103... No camera when only the
            // generic CARD was found (ARRI, RED...). {type}: the type given to the reel's camera letter.
            let reelLetter = CardScan.reelNumber(reel)?.letter ?? letter
            let values = NameScheme.Values(labroll: reel, date: plan.oldestClip ?? Date(),
                                           cam: plan.camera == "CARD" ? "" : plan.camera,
                                           random: plan.random, type: type(reelLetter), letter: letter)
            plan.name = scheme.cardName(values, maxLength: plan.maxLength)
        case .noReel(let suggestion):
            // A001_GOPRO: same reel as the clips will get in the Clip renamer. With a camera letter
            // (CAM_E_0013: camera E, clip 13, or chosen) the camera's next reel (E004) instead of the
            // next reel field. MODEL_YYMMDD only when that field is empty.
            plan.name = suggestion
            let labroll = letter.isEmpty ? store.nextLabroll.trimmingCharacters(in: .whitespaces) : store.nextReel(for: letter)
            if !labroll.isEmpty || scheme.uses("letter") {
                let camID = store.camID.trimmingCharacters(in: .whitespaces)
                let card = (labroll: labroll, camera: camID.isEmpty ? plan.camera : camID)
                let values = NameScheme.Values(labroll: card.labroll, date: plan.oldestClip ?? Date(), cam: card.camera,
                                               random: plan.random, type: type(letter), letter: letter)
                plan.name = scheme.cardName(values, maxLength: plan.maxLength)
                // Only a card named after the reel takes it from the counter ({letter} CAM doesn't).
                if scheme.uses("labroll") && !labroll.isEmpty { plan.labrollCard = card }
            }
        default:
            break
        }
        return plan
    }

    /// `auto`: started by a mount, stay silent unless a card is renamed or something is wrong.
    /// `name`: the name shown in the panel, used as is (no dialog). `letter`: camera letter chosen in
    /// the panel for a card without reel ID ("" for none).
    func process(_ volume: URL, auto: Bool, name: String? = nil, letter: String? = nil) async {
        let path = volume.path
        let current = volume.lastPathComponent
        guard path.hasPrefix("/Volumes/"),
              CardScan.isDefaultName(current, defaults: defaultNameList),
              !inProgress.contains(path) else { return }

        let uuid = (try? volume.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString ?? ""
        if auto && ignoredUUIDs().contains(uuid) { return }   // renaming was undone on this card

        inProgress.insert(path)
        working.insert(current)
        activity = "Reading \(current)…"
        defer {
            inProgress.remove(path)
            working.remove(current)
            if working.isEmpty { activity = nil }
        }

        busy = true
        let found = await plan(volume)
        busy = false
        guard var plan = found else { return }
        if let letter, case .noReel = plan.proposal, letter != plan.letter { plan = named(plan, letter: letter) }
        let info = plan.info, maxLength = plan.maxLength

        if auto && !plan.isCard { return }   // a USB stick or a disk image, not a camera card

        // Reel and clips of the card's camera, against the last card of that camera.
        var reel: (letter: String, number: Int)?
        if case .reel(let id) = plan.proposal { reel = CardScan.reelNumber(id) }
        let gapLetter = reel?.letter ?? plan.letter
        if warnGaps, !gapLetter.isEmpty {
            let lines = CardScan.gaps(letter: gapLetter, reel: reel?.number,
                                      nextReel: LabrollStore.shared.cameraReels[gapLetter],
                                      clips: gapLetter == plan.detectedLetter ? plan.clips : [],
                                      lastClip: LabrollStore.shared.cameraClips[gapLetter])
            if !lines.isEmpty { GapWarning.show(card: current, letter: gapLetter, lines: lines) }
        }

        var newName: String
        switch plan.proposal {
        case .unreadable:
            alert("Cannot read \(current)",
                  "macOS does not let Card Rename read this card.\nIn System Settings > Privacy & Security > Files and Folders, allow Removable Volumes for Card Rename, then mount the card again.")
            return
        case .noClips:
            if !auto { alert("Nothing to rename", "No video clip found on \(current).") }
            return
        case .multipleReels(let reels):
            alert("\(current) holds more than one reel ID",
                  "\(reels.joined(separator: " "))\nNothing renamed. Check the card before offloading.")
            return
        case .reel:
            newName = name.map { CardScan.cleanName($0, maxLength: maxLength) } ?? plan.name
        case .noReel:
            if let name {
                newName = CardScan.cleanName(name, maxLength: maxLength)
            } else if askWhenNoReel {
                // No reel ID: the dialog also asks which camera it is, and its name follows the choice.
                guard let answer = askName(current: current, plan: plan) else { return }
                plan = answer.plan
                newName = CardScan.cleanName(answer.name, maxLength: maxLength)
            } else {
                newName = plan.name
            }
        }

        let labrollCard = plan.labrollCard
        if newName.isEmpty { alert("Empty name", "Nothing renamed on \(current)."); return }
        if newName == current { return }

        // Two volumes with the same name: macOS mounts the second one as "E003 1", and
        // offload apps can then copy from the wrong card.
        if mountedNames.contains(newName) {
            guard confirm("A volume named \(newName) is already mounted",
                          "Renaming \(current) to \(newName) gives two cards with the same name; macOS will mount this one as \"\(newName) 1\". Eject the other \(newName) first, or rename anyway.",
                          button: "Rename anyway") else { return }
        }

        activity = "Renaming \(current) to \(newName)…"
        let result = await diskutilRename(info.device, to: newName)
        guard result.ok else {
            alert("Rename failed for \(current)", result.output)
            return
        }

        let entry = RenameEntry(date: Date(), old: current, new: newName, uuid: uuid)
        recent.insert(entry, at: 0)
        appendLog(entry, undo: false)

        // The camera's counters go on from this card: next reel, last clip.
        let labrolls = LabrollStore.shared
        if let reel { labrolls.reelUsed(reel.letter, reel.number) }
        if reel == nil, !plan.detectedLetter.isEmpty, let last = plan.clips.last {
            labrolls.cameraClips[plan.detectedLetter] = max(labrolls.cameraClips[plan.detectedLetter] ?? 0, last)
        }

        if var card = labrollCard {
            // Name edited in the dialog (B004_RQWZ): its labroll is used, and the counter goes on from it.
            if !newName.hasPrefix(card.labroll), let typed = Labroll.leading(newName) { card.labroll = typed.uppercased() }
            if !plan.letter.isEmpty, let used = CardScan.reelNumber(card.labroll) {
                labrolls.reelUsed(used.letter, used.number)   // E004 -> camera E's next reel is E005
            } else {
                labrolls.consume(card.labroll, suggested: labrollCard?.labroll)
            }
            rememberLabrollCard(uuid, labroll: card.labroll, camera: card.camera, waitingForMount: ejectAfterRename)
            if !ejectAfterRename {
                offerLabroll(URL(fileURLWithPath: "/Volumes/\(newName)"), labroll: card.labroll, camera: card.camera)
            }
        }

        guard ejectAfterRename else { notifyRenamed(entry); return }
        activity = "Ejecting \(newName)…"
        let eject = await diskutil(["eject", Self.wholeDisk(info.device)])
        if eject.ok {
            notify("Card renamed \(newName) and ejected", "Please remove it and insert it again.")
        } else {
            notifyRenamed(entry)
            alert("\(newName) was renamed but not ejected", "Eject it from Finder, then remove it and insert it again.\n\n\(eject.output)")
        }
    }

    // MARK: - Labroll

    /// Cards named after a labroll, by volume UUID: [labroll, camera, "1" while waiting to be inserted again].
    private var labrollCards: [String: [String]] {
        get { store.dictionary(forKey: "labrollCards") as? [String: [String]] ?? [:] }
        set { store.set(newValue, forKey: "labrollCards") }
    }

    private func rememberLabrollCard(_ uuid: String, labroll: String, camera: String, waitingForMount: Bool) {
        guard !uuid.isEmpty else { return }
        labrollCards[uuid] = [labroll, camera, waitingForMount ? "1" : "0"]
    }

    /// A card ejected after its rename is back: list its clips in the Labroll window.
    private func labrollCardMounted(_ volume: URL) {
        guard let uuid = (try? volume.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString,
              let card = labrollCards[uuid], card.count == 3, card[2] == "1" else { return }
        labrollCards[uuid] = [card[0], card[1], "0"]
        offerLabroll(volume, labroll: card[0], camera: card[1])
    }

    /// A card without reel ID is ready (renamed, or inserted again): ask before listing its clips.
    private func offerLabroll(_ volume: URL, labroll: String, camera: String) {
        guard offerClipRename else { return }
        let alert = NSAlert()
        alert.messageText = "Rename the clips of \(volume.lastPathComponent)?"
        alert.informativeText = "Its clips have no reel ID. The Clip renamer lists them as \(labroll)C001, \(labroll)C002…, before and after; nothing is copied or renamed until you click there."
        alert.addButton(withTitle: "Open Clip Renamer")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { sendToLabroll(volume, labroll: labroll, camera: camera) }
    }

    /// "Clips" button of a recent rename.
    func sendToLabroll(_ entry: RenameEntry) {
        let card = labrollCards[entry.uuid]
        if let card, card.count == 3 { labrollCards[entry.uuid] = [card[0], card[1], "0"] }
        sendToLabroll(URL(fileURLWithPath: "/Volumes/\(entry.new)"), labroll: card?.first, camera: card?.dropFirst().first)
    }

    private func sendToLabroll(_ volume: URL, labroll: String?, camera: String?) {
        LabrollStore.shared.add([volume], source: volume.lastPathComponent, labroll: labroll, camID: camera)
        LabrollStore.shared.openWindow?()
    }

    /// /dev/disk4s1 -> /dev/disk4: ejecting the whole card, not only its volume.
    nonisolated static func wholeDisk(_ device: String) -> String {
        device.replacing(try! Regex("s[0-9]+$"), with: "")
    }

    // MARK: - Undo

    func isMounted(_ entry: RenameEntry) -> Bool { mountedNames.contains(entry.new) }

    func undo(id: String) async {
        guard let entry = recent.first(where: { $0.id == id }) else { return }
        await undo(entry)
    }

    /// Give the card its old name back and keep the automation off it until it is reformatted.
    func undo(_ entry: RenameEntry) async {
        guard let index = recent.firstIndex(of: entry), !entry.undone else { return }
        let volume = URL(fileURLWithPath: "/Volumes/\(entry.new)")
        let uuid = (try? volume.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        guard let uuid, entry.uuid.isEmpty || uuid == entry.uuid else {
            alert("Cannot undo", "\(entry.new) is not mounted any more.")
            return
        }

        addIgnoredUUID(uuid)
        let result = await diskutilRename(volume.path, to: entry.old)
        guard result.ok else {
            alert("Undo failed for \(entry.new)", result.output)
            return
        }
        recent[index].undone = true
        appendLog(entry, undo: true)
        notify("Rename undone", "\(entry.new) is \(entry.old) again")
    }

    // MARK: - Settings

    /// Asked of macOS once, off the main thread: SMAppService calls wait on a system service, which
    /// can take seconds just after login. Asked from the panel's drawing, that froze the first clicks.
    @Published private(set) var openAtLogin = false

    private func loadOpenAtLogin() {
        Task.detached {
            let on = SMAppService.mainApp.status == .enabled
            // Registered again from this copy: it may point at another one (a moved app, an old build).
            // Only from /Applications, so a build run from the project folder doesn't take the login item.
            if on, Bundle.main.bundlePath.hasPrefix("/Applications/") { try? SMAppService.mainApp.register() }
            await MainActor.run { self.openAtLogin = on }
        }
    }

    func setOpenAtLogin(_ on: Bool) {
        openAtLogin = on
        Task.detached {
            do {
                if on { try SMAppService.mainApp.register() } else { try await SMAppService.mainApp.unregister() }
            } catch {
                let message = error.localizedDescription
                await MainActor.run {
                    self.openAtLogin = !on
                    self.alert("Open at login", "macOS refused: \(message)\nMove Card Rename to /Applications and try again.")
                }
            }
        }
    }

    func openLog() {
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        NSWorkspace.shared.open(logURL)
    }

    // MARK: - Helpers

    private func refreshMounted() {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        mountedNames = Set(volumes.filter { $0.path.hasPrefix("/Volumes/") }.map(\.lastPathComponent))
        refreshPreviews()
    }

    private func diskutilRename(_ target: String, to name: String) async -> (ok: Bool, output: String) {
        await diskutil(["rename", target, name])
    }

    private func diskutil(_ arguments: [String]) async -> (ok: Bool, output: String) {
        await Task.detached {
            let task = Process()
            let pipe = Pipe()
            task.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
            task.arguments = arguments
            task.standardOutput = pipe
            task.standardError = pipe
            do { try task.run() } catch { return (false, error.localizedDescription) }
            let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            task.waitUntilExit()
            return (task.terminationStatus == 0, output)
        }.value
    }

    /// Name dialog for a card without reel ID, with its camera letter: changing the letter refills
    /// the name (that camera's next reel and type). Returns the name typed and the plan for the letter.
    private func askName(current: String, plan: Plan) -> (name: String, plan: Plan)? {
        let alert = NSAlert()
        alert.messageText = "No reel ID in the clip names on \(current)"
        alert.informativeText = "Camera, and name for this card (max \(plan.maxLength) characters):"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = plan.name
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 30, width: 260, height: 26))
        for (title, letter) in letterChoices() {
            popup.addItem(withTitle: title)
            popup.lastItem?.representedObject = letter
        }
        popup.selectItem(at: max(0, popup.indexOfItem(withRepresentedObject: plan.letter)))
        var chosen = plan
        let chooser = LetterChooser { [unowned self] letter in
            chosen = self.named(plan, letter: letter)
            field.stringValue = chosen.name
        }
        popup.target = chooser
        popup.action = #selector(LetterChooser.changed(_:))
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 58))
        box.addSubview(popup)
        box.addSubview(field)
        alert.accessoryView = box
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Skip")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        let rename = alert.runModal() == .alertFirstButtonReturn
        return withExtendedLifetime(chooser) { rename ? (field.stringValue, chosen) : nil }
    }

    /// "No camera letter", then A to Z, with the next reel and type of the cameras already set up.
    func letterChoices() -> [(title: String, letter: String)] {
        let store = LabrollStore.shared
        // A to Z, then two-letter cameras (AA, AB...) already set up.
        let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init) + store.cameraReels.keys.filter { $0.count == 2 }.sorted()
        return [("No camera letter", "")] + letters.map { letter in
            guard store.cameraReels[letter] != nil else { return ("Camera \(letter)", letter) }
            let type = store.cameraType(letter).isEmpty ? "" : " · \(store.cameraType(letter))"
            return ("Camera \(letter): next \(store.nextReel(for: letter))\(type)", letter)
        }
    }

    /// Panel: camera letter picked for a card without reel ID; its name follows.
    func choose(_ letter: String, for card: String) {
        guard let plan = previewPlans[card] else { return }
        chosenLetters[card] = letter
        editedNames[card] = nil
        let renamed = named(plan, letter: letter)
        previewPlans[card] = renamed
        suggestedNames[card] = renamed.name
    }

    private func confirm(_ title: String, _ text: String, button: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Skip")
        alert.addButton(withTitle: button)
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func alert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: - Log (same format as rename_card.sh: date, old, new, UUID, [undo])

    private static let logDate: DateFormatter = {
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return format
    }()

    /// Recent renames emptied; the log keeps them, they are just not listed again.
    func clearRecent() {
        recent = []
        store.set(Date(), forKey: "recentClearedAt")
    }

    private func loadLog() {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return }
        var entries: [RenameEntry] = []
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 3, let date = Self.logDate.date(from: f[0]) else { continue }
            let uuid = f.count > 3 ? f[3] : ""
            if f.count > 4 && f[4] == "undo" {
                // undo line: old and new are swapped
                if let i = entries.lastIndex(where: { $0.new == f[1] && $0.old == f[2] && !$0.undone }) {
                    entries[i].undone = true
                }
            } else {
                entries.append(RenameEntry(date: date, old: f[1], new: f[2], uuid: uuid))
            }
        }
        let cleared = store.object(forKey: "recentClearedAt") as? Date ?? .distantPast
        recent = Array(entries.filter { $0.date > cleared }.suffix(20).reversed())
    }

    private func appendLog(_ entry: RenameEntry, undo: Bool) {
        let fields = undo
            ? [Self.logDate.string(from: Date()), entry.new, entry.old, entry.uuid, "undo"]
            : [Self.logDate.string(from: entry.date), entry.old, entry.new, entry.uuid]
        let line = fields.joined(separator: "\t") + "\n"
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? line.write(to: logURL, atomically: true, encoding: .utf8)
        }
    }

    private func ignoredUUIDs() -> Set<String> {
        let text = (try? String(contentsOf: ignoreURL, encoding: .utf8)) ?? ""
        return Set(text.split(separator: "\n").map(String.init))
    }

    private func addIgnoredUUID(_ uuid: String) {
        guard !uuid.isEmpty, !ignoredUUIDs().contains(uuid) else { return }
        try? FileManager.default.createDirectory(at: ignoreURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = ((try? String(contentsOf: ignoreURL, encoding: .utf8)) ?? "") + uuid + "\n"
        try? text.write(to: ignoreURL, atomically: true, encoding: .utf8)
    }

    // MARK: - Notifications

    private func setUpNotifications() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let undo = UNNotificationAction(identifier: "UNDO", title: "Undo", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "RENAMED", actions: [undo], intentIdentifiers: [], options: []),
        ])
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor in self.notificationsAllowed = granted }
        }
    }

    private func notifyRenamed(_ entry: RenameEntry) {
        guard notificationsAllowed else {
            // no notifications: ask right away instead
            let alert = NSAlert()
            alert.messageText = "Card \(entry.old) renamed \(entry.new)"
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Undo")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertSecondButtonReturn { Task { await undo(entry) } }
            return
        }
        notify("Card renamed \(entry.new)", "\(entry.old) is now \(entry.new). Eject and reinsert it before offloading.",
               undoID: entry.id)
    }

    private func notify(_ title: String, _ body: String, undoID: String? = nil) {
        guard notificationsAllowed else { alert(title, body); return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let undoID {
            content.categoryIdentifier = "RENAMED"
            content.userInfo = ["entry": undoID]
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["entry"] as? String
        if response.actionIdentifier == "UNDO", let id {
            Task { @MainActor in await Engine.shared.undo(id: id) }
        }
        completionHandler()
    }
}
