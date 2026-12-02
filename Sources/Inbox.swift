import AppKit
import Foundation

/// Phone drop folders. On the iPhone: Share > Save to Files > iCloud Drive, then one of two folders:
///   "Hero Cam Inbox"            just bring it to the Mac
///   "Hero Cam Inbox - Cut It"   bring it in AND send it to Claude to cut into shorts (held for approval)
/// Hero Cam checks that folder every few seconds; each finished file is moved into
/// Movies/Hero Cam/"<date time> iPhone"/ so it sits with the other recordings and the
/// auto-cutter can use it (named "Screen - iPhone ..." or "Camera - iPhone ...").
final class PhoneInbox {
    static let shared = PhoneInbox()
    static let folderName = "Hero Cam Inbox"

    let inbox = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/\(PhoneInbox.folderName)")
    let cutInbox = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/\(PhoneInbox.folderName) - Cut It")
    private var timer: Timer?
    private var lastSize: [String: Int] = [:]
    private var asked: Set<String> = []
    private let media: Set<String> = ["mov", "mp4", "m4v", "m4a", "mp3", "wav", "jpg", "jpeg", "png", "heic"]

    func start() {
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: cutInbox, withIntermediateDirectories: true)
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.check(self.inbox, cut: false)
            self.check(self.cutInbox, cut: true)
        }
        log("phone inbox watching: \(inbox.path)")
    }

    private func check(_ inbox: URL, cut: Bool) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: inbox.path) else { return }
        var ready: [URL] = []
        for name in names {
            // Not on this Mac yet: iCloud shows ".<name>.icloud". Ask for it once; it arrives as the real file.
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                if asked.insert(inbox.lastPathComponent + "/" + name).inserted {
                    try? fm.startDownloadingUbiquitousItem(at: inbox.appendingPathComponent(name))
                }
                continue
            }
            if name.hasPrefix(".") { continue }
            let url = inbox.appendingPathComponent(name)
            guard media.contains(url.pathExtension.lowercased()) else { continue }
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadingKey])
            if let st = v?.ubiquitousItemDownloadingStatus, st != .current {
                if asked.insert(inbox.lastPathComponent + "/" + name).inserted { try? fm.startDownloadingUbiquitousItem(at: url) }
                continue
            }
            let size = v?.fileSize ?? 0
            let key = inbox.lastPathComponent + "/" + name
            // Same size on two checks in a row = finished arriving.
            if size > 0, lastSize[key] == size { ready.append(url) }
            lastSize[key] = size
        }
        guard !ready.isEmpty else { return }

        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        var dest = Studio.shared.recordingsRoot.appendingPathComponent(f.string(from: Date()) + " iPhone")
        var copy = 2
        while fm.fileExists(atPath: dest.path) {      // the other drop folder landed in the same second: keep them apart
            dest = Studio.shared.recordingsRoot.appendingPathComponent(f.string(from: Date()) + " iPhone \(copy)"); copy += 1
        }
        do { try fm.createDirectory(at: dest, withIntermediateDirectories: true) } catch { return }
        var moved = 0
        for url in ready.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let ext = url.pathExtension.lowercased()
            let base = url.deletingPathExtension().lastPathComponent
            var name = url.lastPathComponent
            if ["mov", "mp4", "m4v"].contains(ext) {
                let screen = base.lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "_", with: "").contains("screenrecording")
                name = "\(screen ? "Screen" : "Camera") - iPhone \(base).\(ext)"
            }
            var target = dest.appendingPathComponent(name)
            var n = 2
            while fm.fileExists(atPath: target.path) {
                target = dest.appendingPathComponent("\(target.deletingPathExtension().lastPathComponent) \(n).\(ext)"); n += 1
            }
            do {
                try fm.moveItem(at: url, to: target)
                moved += 1
                lastSize[inbox.lastPathComponent + "/" + url.lastPathComponent] = nil
                log("PHONE in: \(url.lastPathComponent) -> \(dest.lastPathComponent)/\(target.lastPathComponent)")
            } catch {
                log("PHONE move failed \(url.lastPathComponent): \(error)")
            }
        }
        if moved == 0 { try? fm.removeItem(at: dest); return }
        Studio.shared.noteArrival(dest)
        NSSound(named: "Glass")?.play()
        guard cut else {
            HUD.show("\(moved) file\(moved == 1 ? "" : "s") from your phone, now in Movies / Hero Cam", symbol: "iphone.and.arrow.forward", tint: .systemGreen, seconds: 5)
            return
        }
        // "Cut It" folder: same as answering "Send to investments" after a recording.
        let list = Uploader.files(in: dest)
        guard !list.isEmpty, let token = Uploader.token else {
            HUD.show("From your phone, but nothing in it can be cut (needs a video or audio file).", symbol: "exclamationmark.triangle.fill", tint: .systemOrange, seconds: 6)
            return
        }
        let total = list.reduce(0) { $0 + Uploader.size($1) }
        HUD.show("From your phone: sending \(Uploader.human(total)) to Claude to cut…", symbol: "arrow.up.circle.fill", tint: .systemBlue, seconds: 4)
        Task {
            do {
                let id = try await Uploader.send(folder: dest, files: list, note: "", token: token, total: total)
                log("PHONE sent \(dest.lastPathComponent) -> request #\(id)")
                await MainActor.run { HUD.show("Phone video sent to Claude: request #\(id) in investments", symbol: "checkmark.circle.fill", tint: .systemGreen, seconds: 5) }
            } catch {
                log("PHONE send failed \(dest.lastPathComponent): \(error)")
                await MainActor.run { HUD.show("Phone video is on the Mac, but sending failed: \(error.localizedDescription)", symbol: "exclamationmark.triangle.fill", tint: .systemRed, seconds: 7) }
            }
        }
    }
}
