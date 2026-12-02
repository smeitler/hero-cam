import AppKit
import Foundation
import Security

/// After a recording stops: "Send this to Claude?" Yes sends every file in the session
/// folder to the investments app (investments.ceohero.com, CEO Hero's Input list) as one
/// social request, in 50 MB parts so multi-GB recordings go up fine.
/// The upload key lives in the Keychain (service com.ceohero.studiorecorder.upload).
enum Uploader {
    static let base = URL(string: "https://studio-upload.YOUR-SUBDOMAIN.workers.dev/")!
    static let service = "com.ceohero.studiorecorder.upload"
    static let partSize = 50 * 1024 * 1024
    static var busy = false

    /// The upload key, read through Apple's own `security` tool. Asking the Keychain directly ties the
    /// permission to this exact build of the app, so a rebuild can bring up a password box that blocks
    /// the upload; `security` never changes, so it never asks again.
    static var token: String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", service, "-a", "investments", "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let t = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? nil : t
    }

    static func files(in folder: URL) -> [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return all.filter { ["mov", "m4a", "mp4"].contains($0.pathExtension.lowercased()) && size($0) > 0 }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func size(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    static func human(_ bytes: Int) -> String {
        let f = ByteCountFormatter(); f.countStyle = .file
        return f.string(fromByteCount: Int64(bytes))
    }

    /// Shown on the main thread right after the files are saved.
    static func ask(folder: URL) {
        let list = files(in: folder)
        guard !list.isEmpty, !busy else { return }
        let total = list.reduce(0) { $0 + size($1) }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "What should happen to this recording?"
        alert.informativeText = "\(list.count) file\(list.count == 1 ? "" : "s"), \(human(total)), saved in Movies > Hero Cam > \(folder.lastPathComponent).\n\nSend: Claude cuts it into shorts and they wait for your approval in the investments app. Keep: it stays on this Mac only. Delete: it goes to the Trash."
        let box = NSStackView(frame: NSRect(x: 0, y: 0, width: 340, height: 60))
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 8
        let note = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        note.placeholderString = "What should Claude make from it? (optional)"
        note.widthAnchor.constraint(equalToConstant: 340).isActive = true
        let show = NSButton(title: "Show it in Finder", target: FolderOpener.shared, action: #selector(FolderOpener.open))
        show.bezelStyle = .rounded
        FolderOpener.shared.folder = folder
        box.addArrangedSubview(note)
        box.addArrangedSubview(show)
        alert.accessoryView = box
        alert.addButton(withTitle: "Send to investments")
        alert.addButton(withTitle: "Keep it")
        alert.addButton(withTitle: "Delete it")
        alert.window.initialFirstResponder = note
        let choice = alert.runModal()
        if choice == .alertSecondButtonReturn {
            log("KEPT \(folder.lastPathComponent)")
            HUD.show("Kept in Movies / Hero Cam / \(folder.lastPathComponent)", symbol: "tray.full.fill", tint: .systemGreen, seconds: 4)
            return
        }
        if choice == .alertThirdButtonReturn {
            NSWorkspace.shared.recycle([folder]) { _, err in
                DispatchQueue.main.async {
                    if let err {
                        log("DELETE failed \(folder.lastPathComponent): \(err)")
                        HUD.show("Could not move it to the Trash.", symbol: "exclamationmark.triangle.fill", tint: .systemOrange)
                    } else {
                        log("TRASHED \(folder.lastPathComponent)")
                        HUD.show("Moved to the Trash", symbol: "trash.fill", tint: .systemGray)
                    }
                }
            }
            return
        }
        guard choice == .alertFirstButtonReturn else { return }
        guard let token else {
            NSSound(named: "Basso")?.play()
            HUD.show("Sending is not set up yet (no upload key in the Keychain).", symbol: "exclamationmark.triangle.fill", tint: .systemOrange, seconds: 6)
            return
        }
        busy = true
        let text = note.stringValue
        HUD.show("Sending \(human(total)) to Claude…", symbol: "arrow.up.circle.fill", tint: .systemBlue)
        Task {
            do {
                let id = try await send(folder: folder, files: list, note: text, token: token, total: total)
                await MainActor.run {
                    busy = false
                    NSSound(named: "Glass")?.play()
                    HUD.show("Sent to Claude: request #\(id) in investments", symbol: "checkmark.circle.fill", tint: .systemGreen, seconds: 5)
                }
                log("UPLOAD done \(folder.lastPathComponent) -> request #\(id)")
            } catch {
                log("UPLOAD failed \(folder.lastPathComponent): \(error)")
                await MainActor.run {
                    busy = false
                    NSSound(named: "Basso")?.play()
                    HUD.show("Could not send it: \(error.localizedDescription)", symbol: "exclamationmark.triangle.fill", tint: .systemRed, seconds: 7)
                }
            }
        }
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func call(_ body: [String: Any], token: String) async throws -> [String: Any] {
        var req = URLRequest(url: base)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await run(req)
    }

    private static func run(_ req: URLRequest, tries: Int = 3) async throws -> [String: Any] {
        var last: Error = Failure(message: "no answer")
        for attempt in 1...tries {
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                if code == 200, obj["ok"] as? Bool == true { return obj }
                last = Failure(message: obj["error"] as? String ?? "server said \(code)")
                if code == 401 || code == 400 || code == 404 { break }
            } catch { last = error }
            try? await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
        }
        throw last
    }

    static func send(folder: URL, files: [URL], note: String, token: String, total: Int) async throws -> Int {
        let r = try await call(["op": "request", "folder": folder.lastPathComponent, "note": note], token: token)
        guard let id = r["id"] as? Int else { throw Failure(message: "no request id") }
        var sent = 0
        var lastShown = 0
        for file in files {
            let ctype = file.pathExtension.lowercased() == "m4a" ? "audio/mp4"
                : file.pathExtension.lowercased() == "mp4" ? "video/mp4" : "video/quicktime"
            let b = try await call(["op": "begin", "request_id": id, "filename": file.lastPathComponent,
                                    "content_type": ctype], token: token)
            guard let key = b["key"] as? String, let uploadId = b["upload_id"] as? String else {
                throw Failure(message: "upload did not start")
            }
            let fh = try FileHandle(forReadingFrom: file)
            defer { try? fh.close() }
            var parts: [[String: Any]] = []
            var n = 1
            do {
                while let chunk = try fh.read(upToCount: partSize), !chunk.isEmpty {
                    var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
                    c.queryItems = [URLQueryItem(name: "op", value: "part"), URLQueryItem(name: "key", value: key),
                                    URLQueryItem(name: "upload_id", value: uploadId), URLQueryItem(name: "n", value: String(n))]
                    var req = URLRequest(url: c.url!)
                    req.httpMethod = "PUT"
                    req.timeoutInterval = 600
                    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                    req.httpBody = chunk
                    let p = try await run(req)
                    guard let etag = p["etag"] as? String else { throw Failure(message: "a part did not save") }
                    parts.append(["partNumber": n, "etag": etag])
                    n += 1
                    sent += chunk.count
                    let pct = total > 0 ? sent * 100 / total : 100
                    if pct - lastShown >= 20 && pct < 100 {
                        lastShown = pct
                        await MainActor.run { HUD.show("Sending to Claude… \(pct)%", symbol: "arrow.up.circle.fill", tint: .systemBlue) }
                    }
                }
                _ = try await call(["op": "finish", "request_id": id, "key": key, "upload_id": uploadId, "parts": parts,
                                    "filename": file.lastPathComponent, "content_type": ctype, "size": size(file)], token: token)
            } catch {
                _ = try? await call(["op": "abort", "request_id": id, "key": key, "upload_id": uploadId], token: token)
                throw error
            }
            log("UPLOAD file \(file.lastPathComponent) parts=\(parts.count)")
        }
        return id
    }
}

/// "Show it in Finder" inside the after-Stop question: opens the recording's folder without closing the question.
final class FolderOpener: NSObject {
    static let shared = FolderOpener()
    var folder: URL?
    @objc func open() {
        guard let folder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }
}
