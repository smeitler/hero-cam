import AVFoundation
import AppKit
import Carbon.HIToolbox
import ServiceManagement

// MARK: - Global keys (work in any app, no Accessibility permission needed)

enum HotKeys {
    static var handler: ((UInt32) -> Void)?
    private static var refs: [EventHotKeyRef?] = []

    static func install() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async { HotKeys.handler?(id) }
            return noErr
        }, 1, &spec, nil, nil)
    }

    static func register(code: Int, mods: Int = 0, id: UInt32) {
        var ref: EventHotKeyRef?
        let hkid = EventHotKeyID(signature: OSType(0x5354_5244), id: id)
        let st = RegisterEventHotKey(UInt32(code), UInt32(mods), hkid, GetApplicationEventTarget(), 0, &ref)
        if st != noErr { log("hotkey \(id) could not register: \(st)") }
        refs.append(ref)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private var timer: Timer?
    private let studio = Studio.shared

    func applicationDidFinishLaunching(_ note: Notification) {
        let mine = Bundle.main.bundleIdentifier ?? ""
        if NSRunningApplication.runningApplications(withBundleIdentifier: mine).count > 1 { NSApp.terminate(nil); return }

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        render()

        studio.onStateChange = { [weak self] in self?.stateChanged() }

        HotKeys.install()
        HotKeys.handler = { [weak self] id in self?.key(id) }
        HotKeys.register(code: kVK_F16, id: 16)
        HotKeys.register(code: kVK_F17, id: 17)
        HotKeys.register(code: kVK_F18, id: 18)
        HotKeys.register(code: kVK_F19, id: 19)
        HotKeys.register(code: kVK_F15, id: 15)   // Mark it (while recording)
        HotKeys.register(code: kVK_F14, id: 14)   // iPhone reaction (stops it while recording)
        // Same as F15: Control + Option + Command + M
        HotKeys.register(code: kVK_ANSI_M, mods: controlKey | optionKey | cmdKey, id: 15)
        // Same as F16, for keyboards without the F16 key: Control + Option + Command + R
        HotKeys.register(code: kVK_ANSI_R, mods: controlKey | optionKey | cmdKey, id: 16)

        if !UserDefaults.standard.bool(forKey: "loginItemAsked") {
            UserDefaults.standard.set(true, forKey: "loginItemAsked")
            try? SMAppService.mainApp.register()
        }
        log("launched")
        PhoneInbox.shared.start()
        studio.updateATEMMonitor()
        // ATEM plugged in or out: start or stop hearing it.
        for n in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            NotificationCenter.default.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.studio.updateATEMMonitor() }
            }
        }

        let args = CommandLine.arguments
        if args.contains("--panel") { PanelController.shared.open() }
        if let i = args.firstIndex(of: "--lights"), args.count > i + 1 {
            let cmd = args[i + 1]
            let ids = cmd == "list" ? [] : Array(studio.lightOutlets)
            Lights.run([cmd] + ids) { r in
                let names = (r["outlets"] as? [[String: Any]] ?? []).map { "\($0["name"] ?? "?")=\(($0["on"] as? Bool ?? false) ? "on" : "off")" }
                log("LIGHTS \(cmd): ok=\(r["ok"] ?? "?") \(r["error"] ?? "") \(names)")
            }
        }
        // Headless check of the send path: --send-test "<recording folder>" uploads it with no dialog.
        if let i = args.firstIndex(of: "--send-test"), args.count > i + 1 {
            let folder = URL(fileURLWithPath: args[i + 1])
            let list = Uploader.files(in: folder)
            let note = args.count > i + 2 && !args[i + 2].hasPrefix("--") ? args[i + 2] : "Test upload from Claude, please ignore"
            Task {
                guard let token = Uploader.token else { log("SENDTEST no upload key"); return }
                do {
                    let id = try await Uploader.send(folder: folder, files: list, note: note,
                                                     token: token, total: list.reduce(0) { $0 + Uploader.size($1) })
                    log("SENDTEST ok request #\(id) files=\(list.count)")
                } catch { log("SENDTEST failed: \(error)") }
            }
        }
        // Shows the after-Stop question for a folder, as if a recording had just ended.
        if let i = args.firstIndex(of: "--ask-test"), args.count > i + 1 {
            let folder = URL(fileURLWithPath: args[i + 1])
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { Uploader.ask(folder: folder) }
        }
        // --which-window: logs the window under the mouse and whether Hero Cam can record it (checks Click a window).
        if args.contains("--which-window") {
            let id = studio.windowID(at: NSEvent.mouseLocation)
            studio.refreshSources { log("WHICH WINDOW id=\(id.map(String.init) ?? "none") -> \(self.studio.windows.first { $0.id == "win:\(id ?? 0)" }?.name ?? "not recordable")") }
        }
        if let i = args.firstIndex(of: "--selftest") {
            studio.askToSend = false
            let secs = Double(args.count > i + 1 ? args[i + 1] : "") ?? 5
            let key = args.count > i + 2 ? args[i + 2] : "ALL"
            studio.refreshSources {
                var ids = self.studio.selection(for: key)
                if let wi = args.firstIndex(of: "--with-window") {
                    let want = args.count > wi + 1 && !args[wi + 1].hasPrefix("--") ? args[wi + 1].lowercased() : ""
                    if let w = self.studio.windows.first(where: { want.isEmpty || $0.app.lowercased().contains(want) }) { ids.insert(w.id) }
                }
                // --with-camera <name>: add the camera whose name contains this (e.g. blackmagic)
                if let ci = args.firstIndex(of: "--with-camera"), args.count > ci + 1,
                   let c = self.studio.cameras.first(where: { $0.name.lowercased().contains(args[ci + 1].lowercased()) }) { ids.insert(c.id) }
                log("SELFTEST \(key) \(secs)s -> \(self.studio.describe(ids))")
                self.studio.start(ids)
                // --mark-at 2,5 presses Mark it at those seconds (checks the F15 path without a keyboard)
                if let mi = args.firstIndex(of: "--mark-at"), args.count > mi + 1 {
                    for t in args[mi + 1].split(separator: ",").compactMap({ Double($0) }) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + t) { self.studio.mark() }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + secs) {
                    self.studio.stop()
                    // Only the self-test's own recording skips the after-Stop question.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.studio.askToSend = true }
                }
            }
        }
    }

    private func key(_ id: UInt32) {
        if id == 19 { studio.toggleOffice(); return }   // office power, also while recording
        if id == 15 { studio.mark(); return }           // highlight, never stops the recording
        if studio.recording { studio.stop(); return }
        if id == 16 { PanelController.shared.toggle(); return }
        if id == 14 { studio.phoneReaction(); return }
        let name = "F\(id)"
        if PanelController.shared.isVisible { PanelController.shared.close() }
        studio.refreshSources { self.studio.start(self.studio.selection(for: name)) }
    }

    private func stateChanged() {
        timer?.invalidate(); timer = nil
        if studio.recording {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.render() }
        }
        render()
    }

    private func render() {
        guard let button = item.button else { return }
        if studio.recording, let t = studio.startedAt {
            let s = Int(Date().timeIntervalSince(t))
            let clock = s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
            let img = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.white, .systemRed]))
            button.image = img
            let title = NSMutableAttributedString(string: " \(clock)", attributes: [
                .foregroundColor: NSColor.systemRed,
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
            ])
            // Star and count of F15 marks so far.
            if !studio.marks.isEmpty,
               let star = NSImage(systemSymbolName: "star.fill", accessibilityDescription: "Marks")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.systemYellow])) {
                let a = NSTextAttachment(); a.image = star
                title.append(NSAttributedString(string: "  "))
                title.append(NSAttributedString(attachment: a))
                title.append(NSAttributedString(string: "\(studio.marks.count)", attributes: [
                    .foregroundColor: NSColor.systemYellow,
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
                ]))
            }
            // Speaker next to the clock while the window/screen sound is recording: green when sound is coming in.
            if studio.recordingLabels.contains(where: { $0.hasSuffix(" sound") }),
               let spk = NSImage(systemSymbolName: studio.soundLive ? "speaker.wave.2.fill" : "speaker.fill", accessibilityDescription: "Sound")?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [studio.soundLive ? .systemGreen : .systemGray])) {
                let a = NSTextAttachment(); a.image = spk
                title.append(NSAttributedString(string: "  "))
                title.append(NSAttributedString(attachment: a))
            }
            button.attributedTitle = title
        } else {
            let img = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "Hero Cam")
            img?.isTemplate = true
            button.image = img
            button.attributedTitle = NSAttributedString(string: "")
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.target = self
            menu.addItem(i)
            return i
        }
        if studio.recording {
            let head = NSMenuItem(title: "Recording: " + studio.recordingLabels.joined(separator: ", "), action: nil, keyEquivalent: "")
            head.isEnabled = false
            menu.addItem(head)
            _ = add("Mark this moment  (F15)" + (studio.marks.isEmpty ? "" : "  \(studio.marks.count) so far"), #selector(markIt))
            _ = add("Stop recording  (F16, F17 or F18)", #selector(stopRecording))
        } else {
            _ = add("Choose what to record…  (F16)", #selector(openPanel))
            _ = add("iPhone reaction  (F14)", #selector(phoneReaction))
            menu.addItem(.separator())
            for k in ["F17", "F18"] {
                let i = add("\(k):  \(studio.describe(studio.selection(for: k)))", #selector(runPreset(_:)))
                i.representedObject = k
            }
        }
        menu.addItem(.separator())
        let hear = add("Hear the ATEM sound (phone)", #selector(toggleHear))
        hear.state = studio.hearATEM ? .on : .off
        _ = add("Office on / off  (F19)", #selector(officeToggle))
        _ = add("Lights on", #selector(lightsOn))
        _ = add("Lights off", #selector(lightsOff))
        menu.addItem(.separator())
        _ = add("Show recordings", #selector(showRecordings))
        _ = add("Show phone drop folder", #selector(showInbox))
        let login = add("Open at login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        _ = add("Quit Hero Cam", #selector(quit))
    }

    @objc private func openPanel() { PanelController.shared.open() }
    @objc private func stopRecording() { studio.stop() }
    @objc private func markIt() { studio.mark() }
    @objc private func toggleHear() { studio.setHearATEM(!studio.hearATEM) }
    @objc private func phoneReaction() { studio.phoneReaction() }
    @objc private func runPreset(_ sender: NSMenuItem) {
        guard let k = sender.representedObject as? String else { return }
        studio.refreshSources { self.studio.start(self.studio.selection(for: k)) }
    }
    @objc private func officeToggle() { studio.toggleOffice() }
    @objc private func lightsOn() { studio.setLights(on: true) }
    @objc private func lightsOff() { studio.setLights(on: false) }
    @objc private func showRecordings() {
        let root = studio.recordingsRoot
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let last = studio.lastFolder, FileManager.default.fileExists(atPath: last.path) {
            NSWorkspace.shared.activateFileViewerSelecting([last])
        } else {
            NSWorkspace.shared.open(root)
        }
    }
    @objc private func showInbox() { NSWorkspace.shared.open(PhoneInbox.shared.inbox) }
    @objc private func toggleLogin() {
        if SMAppService.mainApp.status == .enabled { try? SMAppService.mainApp.unregister() }
        else { try? SMAppService.mainApp.register() }
    }
    @objc private func quit() {
        if studio.recording {
            studio.stop()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { NSApp.terminate(nil) }
        } else { NSApp.terminate(nil) }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
