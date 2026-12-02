import AVFoundation
import AppKit
import SwiftUI

// MARK: - Small on-screen notice

enum HUD {
    private static var window: NSPanel?
    private static var token = 0

    static func show(_ text: String, symbol: String, tint: NSColor, seconds: Double = 2.6) {
        DispatchQueue.main.async {
            window?.orderOut(nil)
            let view = NSHostingView(rootView:
                HStack(spacing: 10) {
                    Image(systemName: symbol).font(.system(size: 18, weight: .semibold)).foregroundColor(Color(tint))
                    Text(text).font(.system(size: 14, weight: .medium)).foregroundColor(.white).lineLimit(2)
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.black.opacity(0.86)))
            )
            let size = view.fittingSize
            let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
            p.level = .statusBar; p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.contentView = view
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
            if let f = screen?.visibleFrame {
                p.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.maxY - size.height - 24))
            }
            p.orderFrontRegardless()
            window = p
            token += 1
            let mine = token
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                if mine == token { window?.orderOut(nil); window = nil }
            }
        }
    }
}

// MARK: - Picker window

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class PanelController: NSObject, NSWindowDelegate {
    static let shared = PanelController()
    private var panel: KeyPanel?
    private var thumbTimer: Timer?

    var isVisible: Bool { panel?.isVisible ?? false }

    func toggle() { isVisible ? close() : open() }

    func open() {
        let s = Studio.shared
        if panel == nil {
            let p = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            p.title = "Hero Cam"
            p.titlebarAppearsTransparent = true
            p.isMovableByWindowBackground = true
            p.level = .floating
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            p.delegate = self
            p.contentView = NSHostingView(rootView: PanelView())
            panel = p
        }
        s.panelVisible = true
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        AVCaptureDevice.requestAccess(for: .video) { _ in
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async {
                    s.refreshSources {
                        s.loadLastSelection()
                        s.startPreviews()
                    }
                }
            }
        }
        if let p = panel {
            p.layoutIfNeeded()
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
            if let f = screen?.visibleFrame {
                let size = p.frame.size
                p.setFrameOrigin(NSPoint(x: f.midX - size.width / 2, y: f.midY - size.height / 2))
            }
            NSApp.activate(ignoringOtherApps: true)
            p.makeKeyAndOrderFront(nil)
        }
        thumbTimer?.invalidate()
        thumbTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in Studio.shared.refreshThumbnails() }
    }

    func close() {
        panel?.orderOut(nil)
        didClose()
    }

    private func didClose() {
        thumbTimer?.invalidate(); thumbTimer = nil
        Studio.shared.panelVisible = false
        Studio.shared.stopPreviews()
    }

    func windowWillClose(_ notification: Notification) { didClose() }
}

// MARK: - Views

struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.backgroundColor = NSColor.black.cgColor
        v.layer = layer
        v.wantsLayer = true
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct SourceCard<Content: View>: View {
    let title: String
    let symbol: String
    let selected: Bool
    var height: CGFloat = 104
    let action: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topTrailing) {
                // The picture is an overlay so a very wide screen can't stretch the card.
                Color.black
                    .frame(maxWidth: .infinity).frame(height: height)
                    .overlay(content())
                    .clipped()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(selected ? Color.white : Color.white.opacity(0.7), selected ? Color.red : Color.clear)
                    .shadow(radius: 2)
                    .padding(7)
            }
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 11)).foregroundColor(.secondary)
                Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1)
            }
            .padding(.horizontal, 9).padding(.vertical, 7)
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? Color.red : Color.primary.opacity(0.12), lineWidth: selected ? 2.5 : 1))
        .opacity(selected ? 1 : 0.72)
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
    }
}

struct LevelMeter: View {
    let level: Float
    var body: some View {
        GeometryReader { geo in
            let db = level > 0.0001 ? 20 * log10(Double(level)) : -80
            let frac = max(0, min(1, (db + 54) / 54))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(frac > 0.94 ? Color.red : (frac > 0.75 ? Color.yellow : Color.green))
                    .frame(width: max(3, geo.size.width * frac))
            }
        }
        .frame(height: 8)
    }
}

struct PanelView: View {
    @ObservedObject var s = Studio.shared
    @State private var showLights = false
    @State private var email = ""
    @State private var password = ""
    @State private var search = ""
    private let windowColumns = [GridItem(.adaptive(minimum: 132, maximum: 180), spacing: 10)]
    private let columns = [GridItem(.adaptive(minimum: 168, maximum: 240), spacing: 12)]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("What do you want to record?").font(.system(size: 18, weight: .semibold))
                Spacer()
                Text("\(s.selected.count) picked").font(.system(size: 12)).foregroundColor(.secondary)
            }
            .padding(.top, 14)

            HStack(spacing: 12) {
                Button { s.phoneReaction() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "iphone.gen3").font(.system(size: 22))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("iPhone reaction").font(.system(size: 13, weight: .semibold))
                            Text("Opens iPhone Mirroring and records it, its sound, your camera and mic. F14")
                                .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.14)))
                }
                .buttonStyle(.plain)
                Button { s.pickWindowByClick() } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "cursorarrow.click.2").font(.system(size: 22))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Click a window").font(.system(size: 13, weight: .semibold))
                            Text("This hides, you click any window, it comes back with that window and its sound picked.")
                                .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.07)))
                }
                .buttonStyle(.plain)
            }

            label("Cameras")
            if s.cameras.isEmpty {
                Text("No camera found.").font(.system(size: 12)).foregroundColor(.secondary)
            } else {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                    ForEach(s.cameras) { cam in
                        SourceCard(title: cam.name, symbol: cam.isPhone ? "iphone" : (cam.isOBS ? "person.crop.rectangle.fill" : "video.fill"),
                                   selected: s.selected.contains(cam.id), action: { if !cam.isAsleep { s.toggle(cam.id) } }) {
                            if cam.isPhone && !s.selected.contains(cam.id) {
                                VStack(spacing: 4) {
                                    Image(systemName: "iphone").font(.system(size: 26)).foregroundColor(.white.opacity(0.6))
                                    Text("Tick to wake the iPhone").font(.system(size: 10)).foregroundColor(.white.opacity(0.6))
                                }
                            } else if !s.selected.contains(cam.id) {
                                // Not ticked: no live preview, so an open picker does not keep every camera running.
                                VStack(spacing: 4) {
                                    Image(systemName: "video.slash").font(.system(size: 22)).foregroundColor(.white.opacity(0.5))
                                    Text("Tick to preview").font(.system(size: 10)).foregroundColor(.white.opacity(0.6))
                                }
                            } else if cam.isAsleep {
                                VStack(spacing: 4) {
                                    Image(systemName: "laptopcomputer").font(.system(size: 26)).foregroundColor(.white.opacity(0.6))
                                    Text("Open the MacBook lid to use this").font(.system(size: 10)).foregroundColor(.white.opacity(0.6))
                                }
                            } else {
                                CameraPreview(session: cam.session)
                            }
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                label("Screens")
                Spacer()
                if s.screenPermission && s.screens.count > 1 {
                    quick("All") { s.screens.forEach { s.selected.insert($0.id) } }
                    quick("None") { s.screens.forEach { s.selected.remove($0.id) } }
                }
            }
            if !s.screenPermission {
                HStack(spacing: 10) {
                    Image(systemName: "lock.fill").foregroundColor(.orange)
                    Text("Screen recording is not allowed yet for Hero Cam.").font(.system(size: 12))
                    Button("Open settings") {
                        CGRequestScreenCaptureAccess()
                        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(u) }
                    }
                }
            } else {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                    ForEach(s.screens) { scr in
                        SourceCard(title: scr.name, symbol: "display",
                                   selected: s.selected.contains(scr.id), action: { s.toggle(scr.id) }) {
                            if let img = scr.thumb {
                                Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                            } else {
                                Image(systemName: "display").font(.system(size: 26)).foregroundColor(.white.opacity(0.5))
                            }
                        }
                    }
                }

                HStack(spacing: 8) {
                    label("Windows")
                    Text(windowCountText).font(.system(size: 11)).foregroundColor(.secondary)
                    Spacer()
                    if pickedWindows > 0 {
                        quick("Clear") { s.selected = s.selected.filter { !$0.hasPrefix("win:") } }
                    }
                    TextField("Search apps and windows", text: $search)
                        .textFieldStyle(.roundedBorder).font(.system(size: 12)).frame(width: 210)
                    Button { s.refreshSources { s.refreshWindowThumbnails() } } label: { Image(systemName: "arrow.clockwise") }
                        .help("Refresh the list of open windows")
                }
                if shownWindows.isEmpty {
                    Text(search.isEmpty ? "No open windows found." : "No window matches \"\(search)\".")
                        .font(.system(size: 12)).foregroundColor(.secondary).frame(height: 40)
                } else {
                    ScrollView {
                        LazyVGrid(columns: windowColumns, alignment: .leading, spacing: 10) {
                            ForEach(shownWindows) { w in
                                SourceCard(title: w.title.isEmpty ? w.app : w.title, symbol: "macwindow",
                                           selected: s.selected.contains(w.id), height: 78, action: { s.toggle(w.id) }) {
                                    ZStack(alignment: .bottomLeading) {
                                        if let img = w.thumb {
                                            Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                        } else {
                                            Color.black
                                        }
                                        if let icon = w.icon {
                                            Image(nsImage: icon).resizable().frame(width: 22, height: 22).padding(5)
                                        }
                                    }
                                }
                                .help(w.name)
                            }
                        }
                        .padding(3)
                    }
                    .frame(height: shownWindows.count > 4 ? 236 : 122)
                }
            }

            label("Sound and lights")
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Toggle(isOn: Binding(get: { s.selected.contains("mic") }, set: { _ in s.toggle("mic") })) {
                        Label("Microphone", systemImage: "mic.fill").font(.system(size: 13, weight: .medium))
                    }
                    .toggleStyle(.checkbox)
                    Picker("", selection: Binding(get: { s.micID }, set: { s.setMic($0) })) {
                        Text("Mac default (\(AVCaptureDevice.default(for: .audio)?.localizedName ?? "none"))").tag("")
                        ForEach(s.mics, id: \.uniqueID) { m in Text(m.localizedName).tag(m.uniqueID) }
                    }
                    .labelsHidden().frame(width: 230)
                    if s.micChannelCount > 1 {
                        Picker("", selection: Binding(get: { min(s.micChannel, s.micChannelCount - 1) }, set: { s.setChannel($0) })) {
                            ForEach(0..<s.micChannelCount, id: \.self) { i in Text("Input \(i + 1)").tag(i) }
                        }
                        .labelsHidden().frame(width: 92)
                    }
                    LevelMeter(level: s.micLevel)
                }
                HStack(spacing: 10) {
                    Toggle(isOn: Binding(get: { s.recordSound }, set: { s.setRecordSound($0) })) {
                        Label("Window / screen sound", systemImage: "speaker.wave.2.fill").font(.system(size: 13, weight: .medium))
                    }
                    .toggleStyle(.checkbox)
                    Text(soundSummary).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1).frame(width: 230, alignment: .leading)
                    LevelMeter(level: s.recordSound ? s.soundLevel : 0)
                }
                if s.cameras.contains(where: { $0.name.lowercased().contains("blackmagic") }) {
                    HStack(spacing: 10) {
                        Toggle(isOn: Binding(get: { s.hearATEM }, set: { s.setHearATEM($0) })) {
                            Label("Hear the ATEM sound", systemImage: "speaker.wave.2.fill").font(.system(size: 13, weight: .medium))
                        }
                        .toggleStyle(.checkbox)
                        Text(s.atemLevel > 0.003 ? "Hearing the ATEM" : "ATEM: quiet right now")
                            .font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1).frame(width: 230, alignment: .leading)
                        LevelMeter(level: s.atemLevel)
                    }
                }
                Text("A picked window records just that app's sound; a screen records everything the Mac plays. Saved as its own file. Browser tabs: only the tab showing in each window is listed, so drag a tab out to its own window to pick it.")
                    .font(.system(size: 11)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Toggle(isOn: Binding(get: { s.lightsWithRecording }, set: { s.lightsWithRecording = $0; s.saveLightPrefs() })) {
                        Label("Turn on the lights", systemImage: "lightbulb.fill").font(.system(size: 13, weight: .medium))
                    }
                    .toggleStyle(.checkbox)
                    Text(lightsSummary).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(1)
                    Spacer()
                    Button(showLights ? "Done" : "Set up lights") { showLights.toggle(); if showLights { email = s.kasaEmail } }
                }
                if showLights { lightsSetup }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))

            Divider()
            HStack(spacing: 10) {
                Menu("Save as one-press key") {
                    ForEach(["F17", "F18"], id: \.self) { k in
                        Button("\(k)  (now: \(s.describe(s.selection(for: k))))") { s.savePreset(k) }
                    }
                }
                .frame(width: 190)
                Text("F16 opens this and stops a recording. F15 marks a good moment while recording.").font(.system(size: 11)).foregroundColor(.secondary)
                Spacer()
                Button("Cancel") { PanelController.shared.close() }.keyboardShortcut(.cancelAction)
                Button {
                    let ids = s.selected
                    PanelController.shared.close()
                    s.start(ids)
                } label: {
                    Label("Record", systemImage: "record.circle.fill").font(.system(size: 13, weight: .semibold)).padding(.horizontal, 6)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent).tint(.red)
                .disabled(s.selected.isEmpty)
            }
            .padding(.bottom, 14)
        }
        .padding(.horizontal, 20)
        .frame(width: 760)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func label(_ t: String) -> some View {
        Text(t.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary).tracking(0.8)
    }

    private func quick(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.link).font(.system(size: 11))
    }

    private var soundSummary: String {
        if !s.recordSound { return "Off" }
        if s.soundName.isEmpty { return "Pick a window or screen above" }
        return s.soundLevel > 0.003 ? "Hearing \(s.soundName)" : "\(s.soundName): quiet right now"
    }

    private var pickedWindows: Int { s.selected.filter { $0.hasPrefix("win:") }.count }

    private var windowCountText: String {
        pickedWindows > 0 ? "\(pickedWindows) picked of \(s.windows.count) open" : "\(s.windows.count) open"
    }

    /// Picked windows first, then the rest; filtered by the search box.
    private var shownWindows: [WindowItem] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let list = q.isEmpty ? s.windows : s.windows.filter { $0.name.lowercased().contains(q) }
        return list.filter { s.selected.contains($0.id) } + list.filter { !s.selected.contains($0.id) }
    }

    private var lightsSummary: String {
        let names = s.outlets.filter { s.lightOutlets.contains($0.id) }.map(\.name)
        return names.isEmpty ? "No lights chosen yet" : names.joined(separator: ", ")
    }

    private var lightsSetup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sign in with the same email and password you use in the Kasa app. The password is kept in this Mac's Keychain.")
                .font(.system(size: 11)).foregroundColor(.secondary)
            HStack(spacing: 8) {
                TextField("Kasa email", text: $email).textFieldStyle(.roundedBorder).frame(width: 220)
                SecureField("Kasa password", text: $password).textFieldStyle(.roundedBorder).frame(width: 180)
                Button("Find my lights") { s.connectKasa(email: email, password: password); password = "" }
                    .disabled(s.lightsBusy)
                if s.lightsBusy { ProgressView().controlSize(.small) }
            }
            if !s.lightsStatus.isEmpty {
                Text(s.lightsStatus).font(.system(size: 11)).foregroundColor(.secondary)
            }
            if !s.outlets.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading, spacing: 6) {
                    ForEach(s.outlets) { o in
                        Toggle(o.name, isOn: Binding(
                            get: { s.lightOutlets.contains(o.id) },
                            set: { on in
                                if on { s.lightOutlets.insert(o.id) } else { s.lightOutlets.remove(o.id) }
                                s.saveLightPrefs()
                            }))
                        .toggleStyle(.checkbox).font(.system(size: 12))
                    }
                }
                HStack(spacing: 10) {
                    Toggle("Turn them off when recording stops", isOn: Binding(get: { s.lightsOffAtStop }, set: { s.lightsOffAtStop = $0; s.saveLightPrefs() }))
                        .toggleStyle(.checkbox).font(.system(size: 12))
                    Spacer()
                    Button("Test on") { s.setLights(on: true) }
                    Button("Test off") { s.setLights(on: false) }
                }
                Divider()
                Text("F19 switches the whole office: if anything is on it all goes off, if it is all off it all comes on. Untick anything F19 should leave alone.")
                    .font(.system(size: 11)).foregroundColor(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading, spacing: 6) {
                    ForEach(s.outlets) { o in
                        Toggle(o.name, isOn: Binding(
                            get: { !s.officeSkip.contains(o.id) },
                            set: { on in
                                if on { s.officeSkip.remove(o.id) } else { s.officeSkip.insert(o.id) }
                                s.saveLightPrefs()
                            }))
                        .toggleStyle(.checkbox).font(.system(size: 12))
                    }
                }
            }
        }
        .padding(.top, 2)
    }
}
