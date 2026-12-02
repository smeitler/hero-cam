import AVFoundation
import AppKit
import ScreenCaptureKit
import Security

// MARK: - Kasa lights

struct Outlet: Identifiable, Hashable {
    let id: String
    let name: String
    let device: String
    var on: Bool
}

enum Keychain {
    static let service = "com.ceohero.studiorecorder.kasa"
    static func set(_ password: String, account: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = password.data(using: .utf8)!
        SecItemAdd(add as CFDictionary, nil)
    }
    static func get(account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
}

enum Lights {
    static let python: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let spots = ["Library/Application Support/pipx/venvs/python-kasa/bin/python",
                     ".local/pipx/venvs/python-kasa/bin/python",
                     ".local/share/pipx/venvs/python-kasa/bin/python"]
        return spots.map { home.appendingPathComponent($0).path }
            .first { FileManager.default.isExecutableFile(atPath: $0) } ?? ""
    }()
    private static let q = DispatchQueue(label: "studio.lights")

    /// Runs the helper off the main thread; `done` is called on the main thread with the parsed reply.
    static func run(_ args: [String], done: @escaping ([String: Any]) -> Void) {
        let d = UserDefaults.standard
        let email = d.string(forKey: "kasaEmail") ?? ""
        let hosts = d.string(forKey: "kasaHosts") ?? "{}"
        q.async {
            var reply: [String: Any] = ["ok": false, "error": "The Kasa helper is not installed."]
            if FileManager.default.isExecutableFile(atPath: python),
               let script = Bundle.main.path(forResource: "lights", ofType: "py") {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: python)
                p.arguments = [script] + args
                var env = ProcessInfo.processInfo.environment
                env["KASA_HOSTS"] = hosts
                if !email.isEmpty, let pw = Keychain.get(account: email) {
                    env["KASA_USERNAME"] = email
                    env["KASA_PASSWORD"] = pw
                }
                p.environment = env
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = Pipe()
                do {
                    try p.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    if let line = String(data: data, encoding: .utf8)?.split(separator: "\n").last,
                       let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] {
                        reply = obj
                    } else {
                        reply = ["ok": false, "error": "The lights did not answer."]
                    }
                } catch {
                    reply = ["ok": false, "error": error.localizedDescription]
                }
            }
            if let h = reply["hosts"] as? [String: String], !h.isEmpty {
                var merged = (try? JSONSerialization.jsonObject(with: Data(hosts.utf8)) as? [String: String]) ?? [:]
                merged.merge(h) { _, new in new }
                if let data = try? JSONSerialization.data(withJSONObject: merged), let s = String(data: data, encoding: .utf8) {
                    UserDefaults.standard.set(s, forKey: "kasaHosts")
                }
            }
            log("lights \(args.first ?? "") -> ok=\(reply["ok"] ?? "?") \(reply["error"] ?? "")")
            DispatchQueue.main.async { done(reply) }
        }
    }
}

// MARK: - The studio

final class Studio: ObservableObject {
    static let shared = Studio()
    private let defaults = UserDefaults.standard

    @Published var cameras: [CameraSource] = []
    @Published var screens: [ScreenItem] = []
    @Published var windows: [WindowItem] = []
    @Published var mics: [AVCaptureDevice] = []
    @Published var selected: Set<String> = []
    @Published var micID: String = ""            // "" = the Mac's current input
    @Published var micChannel: Int = 0
    @Published var micChannelCount: Int = 1
    @Published var micLevel: Float = 0
    @Published var recording = false
    @Published var startedAt: Date?
    @Published var recordingLabels: [String] = []
    /// F15 "Mark it": seconds into the recording, pressed right after a good moment. Saved as Marks.json
    /// in the session folder on every press; the auto-cutter cuts a clip around each one first.
    @Published var marks: [Double] = []
    @Published var screenPermission = true
    @Published var lightsWithRecording = false
    @Published var lightsOffAtStop = true
    @Published var outlets: [Outlet] = []
    @Published var lightOutlets: Set<String> = []
    /// Outlets the F19 office switch leaves alone (everything else on the Kasa is switched).
    @Published var officeSkip: Set<String> = []
    private var officeBusy = false
    @Published var lightsStatus = ""
    @Published var lightsBusy = false
    @Published var kasaEmail = ""
    /// Also record the sound of the picked window (that app) or screen (everything the Mac plays).
    @Published var recordSound = true
    /// Play the ATEM's sound (the phone) out of the Mac while recording, to hear it on headphones.
    @Published var hearATEM = true
    @Published var soundLevel: Float = 0
    /// Live level of the ATEM's sound (the phone), for its meter.
    @Published var atemLevel: Float = 0
    @Published var soundName = ""
    /// True for a second after any sound arrives while recording (drives the menu bar speaker).
    var soundLive: Bool { CFAbsoluteTimeGetCurrent() - lastSoundAt < 1.2 }
    private var lastSoundAt: CFAbsoluteTime = 0
    private var soundTap: SoundTap?
    private var soundKey = ""

    let tap = AudioTap()
    /// The ATEM's own USB sound (what its HDMI inputs carry, e.g. a phone plugged into it), saved as
    /// "Sound - ATEM.m4a" when the Blackmagic camera is recorded and no window/screen sound is picked.
    let atemTap = AudioTap()
    private var atemSoundOn = false
    private var writers: [TrackWriter] = []
    private var liveScreens: [ScreenSource] = []
    private var liveCameras: [CameraSource] = []
    private var lightsWereTurnedOn = false
    private(set) var lastFolder: URL?
    var panelVisible = false { didSet { if panelVisible != oldValue { updateATEMMonitor() } } }
    /// After Stop, ask "Send this recording to Claude?" (off for --selftest runs).
    var askToSend = true
    var onStateChange: (() -> Void)?

    private init() {
        micID = defaults.string(forKey: "micID") ?? ""
        micChannel = defaults.integer(forKey: "micChannel")
        lightsWithRecording = defaults.bool(forKey: "lightsWithRecording")
        lightsOffAtStop = defaults.object(forKey: "lightsOffAtStop") as? Bool ?? true
        lightOutlets = Set(defaults.stringArray(forKey: "lightOutlets") ?? [])
        officeSkip = Set(defaults.stringArray(forKey: "officeSkip") ?? [])
        kasaEmail = defaults.string(forKey: "kasaEmail") ?? ""
        recordSound = defaults.object(forKey: "recordSound") as? Bool ?? true
        hearATEM = defaults.object(forKey: "hearATEM") as? Bool ?? true
        if let saved = defaults.array(forKey: "outletCache") as? [[String: String]] {
            outlets = saved.compactMap { o in
                guard let id = o["id"], let n = o["name"] else { return nil }
                return Outlet(id: id, name: n, device: o["device"] ?? "", on: false)
            }
        }
        tap.channel = micChannel
        tap.onLevel = { [weak self] level, count in
            guard let self else { return }
            self.micLevel = max(level, self.micLevel * 0.82)
            if self.micChannelCount != count { self.micChannelCount = count }
        }
        atemTap.onLevel = { [weak self] level, _ in
            guard let self else { return }
            self.atemLevel = max(level, self.atemLevel * 0.82)
            if level > 0.003, self.atemSoundOn { self.lastSoundAt = CFAbsoluteTimeGetCurrent() }   // green speaker by the clock
        }
    }

    /// A folder that arrived from the phone becomes "the last recording" (Show recordings opens it).
    func noteArrival(_ folder: URL) { lastFolder = folder }

    // MARK: Sources

    var recordingsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/Hero Cam")
    }

    func refreshSources(_ done: (() -> Void)? = nil) {
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external, .continuityCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
            .devices.filter { !$0.localizedName.lowercased().contains("virtual") || $0.localizedName.lowercased().contains("obs") }
        var next: [CameraSource] = []
        for d in found {
            next.append(cameras.first { $0.device.uniqueID == d.uniqueID } ?? CameraSource(device: d))
        }
        // External cameras first (Blackmagic), then the Mac, then the iPhone.
        next.sort { rank($0) < rank($1) }
        for old in cameras where !next.contains(where: { $0 === old }) { old.stop() }
        cameras = next

        var seen = Set<String>()
        mics = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.filter { seen.insert($0.uniqueID).inserted }

        Task {
            var items: [ScreenItem] = []
            var wins: [WindowItem] = []
            var allowed = true
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                var counts: [String: Int] = [:]
                let displays = content.displays.sorted { $0.frame.minX < $1.frame.minX }
                for d in displays {
                    var name = NSScreen.screens.first {
                        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d.displayID
                    }?.localizedName ?? "Screen"
                    counts[name, default: 0] += 1
                    if counts[name]! > 1 { name += " (\(counts[name]!))" }
                    let old = self.screens.first { $0.id == "screen:\(d.displayID)" }
                    items.append(ScreenItem(id: "screen:\(d.displayID)", name: name, display: d, thumb: old?.thumb))
                }
                let me = Bundle.main.bundleIdentifier
                for w in content.windows {
                    guard w.isOnScreen, w.windowLayer == 0, w.frame.width >= 240, w.frame.height >= 160,
                          let app = w.owningApplication, app.bundleIdentifier != me, !app.applicationName.isEmpty else { continue }
                    let id = "win:\(w.windowID)"
                    let old = self.windows.first { $0.id == id }
                    wins.append(WindowItem(id: id, title: (w.title ?? "").trimmingCharacters(in: .whitespaces),
                                           app: app.applicationName, bundleID: app.bundleIdentifier, window: w, thumb: old?.thumb,
                                           icon: old?.icon ?? NSRunningApplication(processIdentifier: app.processID)?.icon))
                }
                wins.sort { ($0.app.lowercased(), $0.title) < ($1.app.lowercased(), $1.title) }
            } catch {
                allowed = false
                log("screen list failed: \(error)")
            }
            await MainActor.run {
                self.screens = items
                self.windows = wins
                let openWindows = Set(wins.map(\.id))
                self.selected = self.selected.filter { !$0.hasPrefix("win:") || openWindows.contains($0) }
                self.screenPermission = allowed
                done?()
            }
        }
    }

    private func rank(_ c: CameraSource) -> Int { c.isExternal ? 0 : (c.isOBS ? 1 : (c.isPhone ? 3 : 2)) }

    func refreshThumbnails() {
        for item in screens {
            Task {
                let filter = SCContentFilter(display: item.display, excludingWindows: [])
                let cfg = SCStreamConfiguration()
                cfg.width = 480
                cfg.height = max(2, Int(480.0 * Double(item.display.height) / Double(max(1, item.display.width))))
                guard let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return }
                let img = NSImage(cgImage: cg, size: .zero)
                await MainActor.run {
                    if let i = self.screens.firstIndex(where: { $0.id == item.id }) { self.screens[i].thumb = img }
                }
            }
        }
    }

    func refreshWindowThumbnails() {
        for item in windows {
            Task {
                let filter = SCContentFilter(desktopIndependentWindow: item.window)
                let cfg = SCStreamConfiguration()
                cfg.width = 360
                cfg.height = max(2, Int(360.0 * Double(item.window.frame.height) / Double(max(1, item.window.frame.width))))
                guard let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) else { return }
                let img = NSImage(cgImage: cg, size: .zero)
                await MainActor.run {
                    if let i = self.windows.firstIndex(where: { $0.id == item.id }) { self.windows[i].thumb = img }
                }
            }
        }
    }

    var liveIDs: Set<String> { Set(cameras.map(\.id) + screens.map(\.id) + windows.map(\.id) + ["mic"]) }

    var currentMic: AVCaptureDevice? {
        if !micID.isEmpty, let d = mics.first(where: { $0.uniqueID == micID }) { return d }
        return AVCaptureDevice.default(for: .audio)
    }

    func setMic(_ id: String) {
        micID = id
        defaults.set(id, forKey: "micID")
        if tap.isRunning || panelVisible, let d = currentMic { tap.start(device: d) }
    }

    func setChannel(_ c: Int) {
        micChannel = c
        tap.channel = c
        defaults.set(c, forKey: "micChannel")
    }

    // MARK: Previews (while the panel is open)

    func startPreviews() {
        // Only ticked cameras run while the picker is open (each live 4K preview costs a lot of CPU).
        for c in cameras { selected.contains(c.id) ? c.start() : c.stop() }
        if let d = currentMic { tap.start(device: d) }
        refreshThumbnails()
        refreshWindowThumbnails()
        updateSound()
    }

    func stopPreviews() {
        guard !recording else { return }
        cameras.forEach { $0.stop() }
        tap.stop()
        micLevel = 0
        stopSound()
    }

    // MARK: Window / screen sound

    /// Which picked source's sound to take: the first picked window (just that app), else the first picked screen.
    func soundSource(_ ids: Set<String>) -> (key: String, name: String, filter: SCContentFilter)? {
        if let w = windows.first(where: { ids.contains($0.id) }) {
            return (w.id, w.app, SCContentFilter(desktopIndependentWindow: w.window))
        }
        if let d = screens.first(where: { ids.contains($0.id) }) {
            return (d.id, "Mac (\(d.name))", SCContentFilter(display: d.display, excludingWindows: []))
        }
        return nil
    }

    func setHearATEM(_ on: Bool) {
        hearATEM = on
        defaults.set(on, forKey: "hearATEM")
        updateATEMMonitor()
        onStateChange?()
    }

    var atemAudioDevice: AVCaptureDevice? {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.first(where: { $0.localizedName.lowercased().contains("blackmagic") })
    }

    /// "Hear the ATEM sound": plays the ATEM (phone) out of the Mac the whole time Hero Cam runs,
    /// recording or not. Called at launch, when devices come and go, and after each recording.
    func updateATEMMonitor() {
        if hearATEM || panelVisible, let dev = atemAudioDevice, dev.uniqueID != currentMic?.uniqueID {
            atemTap.channel = 0
            atemTap.start(device: dev)          // runs while the picker is open too, so its meter moves
            atemTap.setMonitor(hearATEM)
        } else if !atemSoundOn {
            atemTap.setMonitor(false)
            atemTap.stop()
            atemLevel = 0
        } else {
            atemTap.setMonitor(hearATEM)
        }
    }

    func setRecordSound(_ on: Bool) {
        recordSound = on
        defaults.set(on, forKey: "recordSound")
        updateSound()
    }

    /// Keeps the sound tap pointed at the current pick (picker open or recording), so the meter is live.
    func updateSound() {
        guard recordSound, panelVisible || recording, let src = soundSource(selected) else {
            if !recording { stopSound() }
            if soundSource(selected) == nil { soundName = "" }
            return
        }
        soundName = src.name
        if soundKey == src.key, soundTap != nil { return }
        stopSound()
        let t = SoundTap(name: src.name, filter: src.filter)
        t.onLevel = { [weak self] lv in
            guard let self else { return }
            self.soundLevel = max(lv, self.soundLevel * 0.82)
            if lv > 0.003 { self.lastSoundAt = CFAbsoluteTimeGetCurrent() }
        }
        soundTap = t; soundKey = src.key
        Task {
            do { try await t.start() }
            catch {
                log("sound start failed \(src.name): \(error)")
                await MainActor.run { if self.soundTap === t { self.soundTap = nil; self.soundKey = "" } }
            }
        }
    }

    func stopSound() {
        if let t = soundTap { Task { await t.stop() } }
        soundTap = nil; soundKey = ""; soundLevel = 0
    }

    /// Opens OBS in the background with its virtual camera running. Returns true if it had to be opened.
    @discardableResult
    func ensureOBS() -> Bool {
        let bundle = "com.obsproject.obs-studio"
        guard NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return false }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.arguments = ["--startvirtualcam"]
        cfg.activates = false
        cfg.hides = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, err in
            if let err { log("could not open OBS: \(err)") }
        }
        log("opened OBS with its virtual camera")
        return true
    }

    func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
        if selected.contains(id), cameras.first(where: { $0.id == id })?.isOBS == true { ensureOBS() }
        if id.hasPrefix("win:") || id.hasPrefix("screen:") { updateSound() }
        if let cam = cameras.first(where: { $0.id == id }), panelVisible, !recording {
            selected.contains(id) ? cam.start() : cam.stop()
        }
    }

    // MARK: Shortcuts

    func defaultSelection(for key: String) -> Set<String> {
        switch key {
        case "F18": return ["mic"]
        case "F19", "ALL":
            var s: Set<String> = ["mic"]
            cameras.filter { !$0.isPhone && !$0.isAsleep }.forEach { s.insert($0.id) }
            screens.forEach { s.insert($0.id) }
            return s
        default:
            var s: Set<String> = ["mic"]
            if let c = cameras.first(where: { !$0.isPhone && !$0.isAsleep && !$0.isOBS }) { s.insert(c.id) }
            return s
        }
    }

    func selection(for key: String) -> Set<String> {
        if let saved = (defaults.dictionary(forKey: "presets") as? [String: [String]])?[key] {
            var s = Set(saved).intersection(liveIDs)
            // A saved window is remembered by its app: use that app's biggest open window.
            for token in saved where token.hasPrefix("winapp:") {
                let bundle = String(token.dropFirst(7))
                let best = windows.filter { $0.bundleID == bundle }
                    .max { $0.window.frame.width * $0.window.frame.height < $1.window.frame.width * $1.window.frame.height }
                if let best { s.insert(best.id) }
            }
            if !s.isEmpty { return s }
        }
        return defaultSelection(for: key)
    }

    func savePreset(_ key: String) {
        var all = (defaults.dictionary(forKey: "presets") as? [String: [String]]) ?? [:]
        all[key] = selected.map { id in
            if let w = windows.first(where: { $0.id == id }) { return "winapp:" + w.bundleID }
            return id
        }
        defaults.set(all, forKey: "presets")
        HUD.show("\(key) now records: \(describe(selected))", symbol: "keyboard", tint: .systemBlue)
    }

    func loadLastSelection() {
        if let last = defaults.stringArray(forKey: "lastSelection") {
            selected = Set(last).intersection(liveIDs)
        }
        for c in cameras where c.isAsleep { selected.remove(c.id) }
        if selected.isEmpty { selected = defaultSelection(for: "F17") }
    }

    func describe(_ ids: Set<String>) -> String {
        var parts: [String] = []
        parts += cameras.filter { ids.contains($0.id) }.map(\.name)
        parts += screens.filter { ids.contains($0.id) }.map(\.name)
        parts += windows.filter { ids.contains($0.id) }.map { $0.app + " window" }
        if ids.contains("mic") { parts.append("Mic") }
        return parts.isEmpty ? "nothing" : parts.joined(separator: ", ")
    }

    // MARK: Record

    private func safe(_ s: String) -> String {
        // No path characters, and no emoji (window titles like "Meet [speaker emoji]" carry them).
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            let p = u.properties
            if p.isEmojiPresentation || (p.isEmoji && u.value > 0x2000) { continue }
            out.append("/:\\?%*|\"<>".unicodeScalars.contains(u) ? "-" : u)
        }
        return String(out).trimmingCharacters(in: .whitespaces)
    }

    func start(_ ids: Set<String>) {
        guard !recording else { return }
        let cams = cameras.filter { ids.contains($0.id) && !$0.isAsleep }
        let scrs = screens.filter { ids.contains($0.id) }
        let wins = windows.filter { ids.contains($0.id) }
        let useMic = ids.contains("mic") && currentMic != nil
        guard !cams.isEmpty || !scrs.isEmpty || !wins.isEmpty || useMic else {
            HUD.show("Nothing to record. Pick at least one source.", symbol: "exclamationmark.triangle.fill", tint: .systemOrange)
            NSSound(named: "Basso")?.play()
            return
        }
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let folder = recordingsRoot.appendingPathComponent(f.string(from: Date()))
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch {
            HUD.show("Could not create the recordings folder.", symbol: "exclamationmark.triangle.fill", tint: .systemRed)
            return
        }
        lastFolder = folder
        defaults.set(Array(ids), forKey: "lastSelection")

        if useMic, let mic = currentMic { tap.start(device: mic) }
        tap.resetPeak()
        let rate = tap.sampleRate
        writers = []; liveScreens = []; liveCameras = cams
        var obsWasClosed = false
        var labels: [String] = []

        for c in cams {
            let w = TrackWriter(url: folder.appendingPathComponent("Camera - \(safe(c.name)).mov"), label: c.name,
                                hasVideo: true, wantsAudio: useMic, bitrate: 14_000_000, audioRate: rate, scaleWithSize: true)
            if c.isOBS { obsWasClosed = ensureOBS() || obsWasClosed }
            c.start(); c.setWriter(w)
            if useMic { tap.add(w) }
            writers.append(w); labels.append(c.name)
        }
        var captures: [(file: String, label: String, source: ScreenSource)] = []
        for s in scrs { captures.append(("Screen - \(safe(s.name))", s.name, ScreenSource(item: s))) }
        for win in wins {
            let short = String(safe(win.name).prefix(60))
            captures.append(("Window - \(short)", win.app + " window", ScreenSource(window: win)))
        }
        var usedNames = Set<String>()
        for c in captures {
            var file = c.file
            var n = 2
            while !usedNames.insert(file).inserted { file = "\(c.file) \(n)"; n += 1 }
            let w = TrackWriter(url: folder.appendingPathComponent(file + ".mov"), label: c.label,
                                hasVideo: true, wantsAudio: useMic, bitrate: 18_000_000, audioRate: rate)
            let src = c.source
            liveScreens.append(src)
            if useMic { tap.add(w) }
            writers.append(w); labels.append(c.label)
            Task {
                do { try await src.start(writer: w) }
                catch {
                    log("capture start failed \(c.label): \(error)")
                    await MainActor.run {
                        HUD.show("Could not record \(c.label). Check Screen Recording permission.", symbol: "exclamationmark.triangle.fill", tint: .systemRed)
                    }
                }
            }
        }
        let recStart = hostNow()
        var soundWriter: TrackWriter?
        if recordSound, let src = soundSource(ids) {
            let w = TrackWriter(url: folder.appendingPathComponent("Sound - \(safe(src.name)).m4a"), label: "\(src.name) sound",
                                hasVideo: false, wantsAudio: true, bitrate: 0, audioRate: 48000)
            writers.append(w); labels.append("\(src.name) sound")
            soundWriter = w
            if soundKey != src.key || soundTap == nil {
                stopSound()
                let t = SoundTap(name: src.name, filter: src.filter)
                t.onLevel = { [weak self] lv in
                    guard let self else { return }
                    self.soundLevel = max(lv, self.soundLevel * 0.82)
                    if lv > 0.003 { self.lastSoundAt = CFAbsoluteTimeGetCurrent() }
                }
                soundTap = t; soundKey = src.key; soundName = src.name
                t.setWriter(w, startAt: recStart)
                Task {
                    do { try await t.start() }
                    catch {
                        log("sound start failed \(src.name): \(error)")
                        await MainActor.run { HUD.show("Could not record the sound of \(src.name).", symbol: "speaker.slash.fill", tint: .systemOrange) }
                    }
                }
            } else {
                soundTap?.setWriter(w, startAt: recStart)
            }
        }
        if recordSound, soundWriter == nil, cams.contains(where: { $0.name.lowercased().contains("blackmagic") }),
           let dev = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.first(where: { $0.localizedName.lowercased().contains("blackmagic") }),
           dev.uniqueID != currentMic?.uniqueID {
            let w = TrackWriter(url: folder.appendingPathComponent("Sound - ATEM.m4a"), label: "ATEM sound",
                                hasVideo: false, wantsAudio: true, bitrate: 0, audioRate: 48000)
            atemTap.channel = 0
            atemTap.start(device: dev)
            atemTap.add(w)
            atemTap.setMonitor(hearATEM)
            atemSoundOn = true
            writers.append(w); labels.append("ATEM sound")
        }
        if useMic {
            let w = TrackWriter(url: folder.appendingPathComponent("Voice.m4a"), label: "Voice",
                                hasVideo: false, wantsAudio: true, bitrate: 0, audioRate: rate)
            tap.add(w); writers.append(w); labels.append("Mic")
        }
        for c in cameras where !cams.contains(where: { $0 === c }) { c.stop() }
        if !useMic { tap.stop() }

        recording = true
        startedAt = Date()
        marks = []
        recordingLabels = labels
        NSSound(named: "Tink")?.play()
        HUD.show("Recording: " + labels.joined(separator: ", "), symbol: "record.circle.fill", tint: .systemRed)
        log("RECORD start -> \(folder.lastPathComponent): \(labels)")
        onStateChange?()

        if lightsWithRecording, !lightOutlets.isEmpty {
            lightsWereTurnedOn = true
            Lights.run(["on"] + Array(lightOutlets)) { r in
                if r["ok"] as? Bool != true {
                    HUD.show("Lights: \(r["error"] as? String ?? "did not switch on")", symbol: "lightbulb.slash", tint: .systemOrange)
                }
            }
        }

        let started = startedAt
        DispatchQueue.main.asyncAfter(deadline: .now() + (obsWasClosed ? 15 : 3.5)) { [weak self] in
            guard let self, self.recording, self.startedAt == started else { return }
            var problems: [String] = []
            for w in self.writers where w.hasVideo && w.frames == 0 { problems.append("No picture from \(w.label)") }
            if let sw = soundWriter, sw.audioBuffers == 0 {
                HUD.show("No sound from \(self.soundName) yet. It records once something plays.", symbol: "speaker.slash.fill", tint: .systemYellow, seconds: 5)
            }
            if useMic && self.tap.peak < 0.002 { problems.append("The mic is silent (input \(self.micChannel + 1))") }
            if !problems.isEmpty {
                NSSound(named: "Basso")?.play()
                HUD.show(problems.joined(separator: "  ·  "), symbol: "exclamationmark.triangle.fill", tint: .systemOrange, seconds: 6)
                log("WARN \(problems)")
            }
        }
    }

    // MARK: One-click sources

    static let mirroringBundle = "com.apple.ScreenContinuity"
    private var clickMonitor: Any?
    private var clickToken = 0

    /// F14 / "iPhone reaction": opens iPhone Mirroring and records that window (picture + its sound)
    /// with the main camera and the mic. The phone has to be locked and nearby for Mirroring to connect.
    func phoneReaction() {
        guard !recording else { return }
        if PanelController.shared.isVisible { PanelController.shared.close() }
        if !recordSound { setRecordSound(true) }
        HUD.show("Opening iPhone Mirroring…", symbol: "iphone", tint: .systemBlue, seconds: 4)
        let app = URL(fileURLWithPath: "/System/Applications/iPhone Mirroring.app")
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration()) { _, err in
            if let err { log("iPhone Mirroring open failed: \(err)") }
        }
        waitForMirroring(tries: 0)
    }

    private func waitForMirroring(tries: Int) {
        refreshSources {
            guard !self.recording else { return }
            let mirror = self.windows.filter { $0.bundleID == Studio.mirroringBundle }
                .max { $0.window.frame.width * $0.window.frame.height < $1.window.frame.width * $1.window.frame.height }
            guard let mirror else {
                if tries < 20 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.waitForMirroring(tries: tries + 1) }
                } else {
                    NSSound(named: "Basso")?.play()
                    HUD.show("iPhone Mirroring did not open. Lock the phone, keep it near the Mac, then try again.",
                             symbol: "iphone.slash", tint: .systemOrange, seconds: 7)
                }
                return
            }
            // The F17 cameras (the iPhone camera can't run while the phone is mirrored), the mic, the phone window.
            let phoneCams = Set(self.cameras.filter { $0.isPhone }.map(\.id))
            var ids = self.selection(for: "F17").filter { !$0.hasPrefix("win:") && !$0.hasPrefix("screen:") && !phoneCams.contains($0) }
            if !ids.contains(where: { id in self.cameras.contains { $0.id == id } }),
               let c = self.cameras.first(where: { !$0.isPhone && !$0.isAsleep && !$0.isOBS }) { ids.insert(c.id) }
            ids.insert("mic")
            ids.insert(mirror.id)
            log("PHONE REACTION -> \(self.describe(ids))")
            // Give Mirroring a moment to finish connecting so the first frames are the phone, not the connect screen.
            DispatchQueue.main.asyncAfter(deadline: .now() + (tries == 0 ? 0.3 : 2)) {
                guard !self.recording else { return }
                self.start(ids)
            }
        }
    }

    /// "Click a window": hides the picker, the next click picks the window under the mouse,
    /// then the picker comes back with that window (and its sound) ticked.
    func pickWindowByClick() {
        if PanelController.shared.isVisible { PanelController.shared.close() }
        HUD.show("Click the window you want to record", symbol: "cursorarrow.click.2", tint: .systemBlue, seconds: 15)
        clickToken += 1
        let mine = clickToken
        if let m = clickMonitor { NSEvent.removeMonitor(m) }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            guard let self else { return }
            let p = NSEvent.mouseLocation
            if let m = self.clickMonitor { NSEvent.removeMonitor(m); self.clickMonitor = nil }
            self.clickToken += 1
            // Let the click land first, then look up what is under it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.pickWindow(at: p) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.clickToken == mine else { return }
            if let m = self.clickMonitor { NSEvent.removeMonitor(m); self.clickMonitor = nil }
            HUD.show("No window picked", symbol: "xmark.circle", tint: .systemGray)
            PanelController.shared.open()
        }
    }

    /// The front-most normal window under a point (AppKit screen coordinates).
    func windowID(at p: NSPoint) -> CGWindowID? {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let q = CGPoint(x: p.x, y: top - p.y)                // window bounds use top-left coordinates
        let me = getpid()
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowOwnerPID as String] as? Int32) != me,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let id = w[kCGWindowNumber as String] as? CGWindowID else { continue }
            if CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0).contains(q) { return id }
        }
        return nil
    }

    private func pickWindow(at p: NSPoint) {
        let id = windowID(at: p)
        refreshSources {
            if let id, let w = self.windows.first(where: { $0.id == "win:\(id)" }) {
                self.selected = self.selected.filter { !$0.hasPrefix("win:") && !$0.hasPrefix("screen:") }
                self.selected.insert(w.id)
                self.selected.insert("mic")
                self.defaults.set(Array(self.selected), forKey: "lastSelection")   // the picker reopens with this pick
                if !self.recordSound { self.setRecordSound(true) }
                log("CLICK PICK \(w.name)")
                HUD.show("Picked \(w.app) (picture and sound)", symbol: "checkmark.circle.fill", tint: .systemGreen)
            } else {
                HUD.show("That is not a window Hero Cam can record. Try again.", symbol: "exclamationmark.triangle.fill", tint: .systemOrange)
            }
            PanelController.shared.open()
            self.updateSound()
        }
    }

    /// F15 while recording: remember this moment as a highlight.
    func mark() {
        guard recording, let t = startedAt, let folder = lastFolder else {
            HUD.show("F15 marks a good moment while recording", symbol: "star", tint: .systemGray)
            return
        }
        let s = (Date().timeIntervalSince(t) * 10).rounded() / 10
        marks.append(s)
        let body: [String: Any] = ["marks": marks, "note": "seconds from the start of the recording, pressed just after a moment Steve liked"]
        if let data = try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted]) {
            try? data.write(to: folder.appendingPathComponent("Marks.json"))
        }
        let clock = String(format: "%d:%02d", Int(s) / 60, Int(s) % 60)
        HUD.show("Marked \(marks.count) at \(clock)", symbol: "star.fill", tint: .systemYellow, seconds: 1.5)
        log("MARK \(marks.count) at \(s)s")
        onStateChange?()
    }

    func stop() {
        guard recording else { return }
        recording = false
        let finishing = writers
        writers = []
        tap.removeAllSinks()
        if atemSoundOn { atemTap.removeAllSinks(); atemSoundOn = false; updateATEMMonitor() }
        liveCameras.forEach { $0.setWriter(nil) }
        let screensToStop = liveScreens
        liveScreens = []
        soundTap?.setWriter(nil)
        if !panelVisible { stopSound() }
        Task { for s in screensToStop { await s.stop() } }

        let group = DispatchGroup()
        var saved = 0
        let lock = NSLock()
        for w in finishing {
            group.enter()
            w.finish { ok in
                if ok { lock.lock(); saved += 1; lock.unlock() }
                group.leave()
            }
        }
        NSSound(named: "Pop")?.play()
        startedAt = nil
        onStateChange?()
        group.notify(queue: .main) {
            if !self.panelVisible { self.cameras.forEach { $0.stop() }; self.tap.stop() }
            self.liveCameras = []
            let failed = finishing.count - saved
            if failed == 0 {
                HUD.show("Saved \(saved) file\(saved == 1 ? "" : "s") to Movies / Hero Cam", symbol: "checkmark.circle.fill", tint: .systemGreen)
            } else {
                NSSound(named: "Basso")?.play()
                HUD.show("Saved \(saved), but \(failed) file\(failed == 1 ? "" : "s") did not record", symbol: "exclamationmark.triangle.fill", tint: .systemOrange, seconds: 6)
            }
            log("RECORD stop: saved=\(saved) failed=\(failed)")
            self.onStateChange?()
            if saved > 0, self.askToSend, let folder = self.lastFolder {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { Uploader.ask(folder: folder) }
            }
        }
        if lightsWereTurnedOn, lightsOffAtStop, !lightOutlets.isEmpty {
            Lights.run(["off"] + Array(lightOutlets)) { _ in }
        }
        lightsWereTurnedOn = false
    }

    // MARK: Lights settings

    func saveLightPrefs() {
        defaults.set(lightsWithRecording, forKey: "lightsWithRecording")
        defaults.set(lightsOffAtStop, forKey: "lightsOffAtStop")
        defaults.set(Array(lightOutlets), forKey: "lightOutlets")
        defaults.set(Array(officeSkip), forKey: "officeSkip")
    }

    func connectKasa(email: String, password: String) {
        let e = email.trimmingCharacters(in: .whitespaces)
        if !e.isEmpty {
            kasaEmail = e
            defaults.set(e, forKey: "kasaEmail")
            if !password.isEmpty { Keychain.set(password, account: e) }
        }
        findOutlets()
    }

    func findOutlets() {
        lightsBusy = true
        lightsStatus = "Looking for your lights…"
        Lights.run(["list"]) { r in
            self.lightsBusy = false
            guard r["ok"] as? Bool == true, let list = r["outlets"] as? [[String: Any]] else {
                self.lightsStatus = r["error"] as? String ?? "Could not find the lights."
                return
            }
            self.outlets = list.compactMap { o in
                guard let id = o["id"] as? String, let n = o["name"] as? String else { return nil }
                return Outlet(id: id, name: n, device: o["device"] as? String ?? "", on: o["on"] as? Bool ?? false)
            }
            self.defaults.set(self.outlets.map { ["id": $0.id, "name": $0.name, "device": $0.device] }, forKey: "outletCache")
            self.lightsStatus = "Found \(self.outlets.count). Tick the ones that are your lights."
        }
    }

    /// F19: the whole office. Anything on -> all off; all off -> all on.
    func toggleOffice() {
        let ids = outlets.map(\.id).filter { !officeSkip.contains($0) }
        guard !ids.isEmpty else {
            HUD.show("Office switch is not set up. Open the panel, Set up lights.", symbol: "power", tint: .systemOrange)
            return
        }
        guard !officeBusy else { return }
        officeBusy = true
        Lights.run(["toggle"] + ids) { r in
            self.officeBusy = false
            if r["ok"] as? Bool == true, let on = r["on"] as? Bool {
                HUD.show(on ? "Office on" : "Office off", symbol: "power", tint: on ? .systemYellow : .systemGray)
            } else {
                HUD.show("Office: \(r["error"] as? String ?? "no answer")", symbol: "power", tint: .systemOrange)
            }
        }
    }

    func setLights(on: Bool) {
        guard !lightOutlets.isEmpty else {
            HUD.show("No lights chosen yet. Open the panel and set up Lights.", symbol: "lightbulb", tint: .systemOrange)
            return
        }
        Lights.run([on ? "on" : "off"] + Array(lightOutlets)) { r in
            if r["ok"] as? Bool == true {
                HUD.show(on ? "Lights on" : "Lights off", symbol: on ? "lightbulb.fill" : "lightbulb", tint: .systemYellow)
            } else {
                HUD.show("Lights: \(r["error"] as? String ?? "no answer")", symbol: "lightbulb.slash", tint: .systemOrange)
            }
        }
    }
}
