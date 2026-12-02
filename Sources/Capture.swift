import AVFoundation
import AppKit
import CoreMedia
import ScreenCaptureKit

// Everything is timed on the Mac's host clock so separate files line up in an editor.
func hostNow() -> CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

private let logURL: URL = {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
    return dir.appendingPathComponent("StudioRecorder.log")
}()
private let logQueue = DispatchQueue(label: "studio.log")

func log(_ text: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    let line = "\(stamp) \(text)\n"
    logQueue.async {
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        } else {
            try? line.data(using: .utf8)!.write(to: logURL)
        }
    }
}

// MARK: - One output file (video + optional mic, or mic only)

final class TrackWriter {
    let url: URL
    let label: String
    let hasVideo: Bool
    private let wantsAudio: Bool
    private let bitrate: Int
    private let scaleWithSize: Bool
    private let audioRate: Double
    private let q: DispatchQueue
    private var writer: AVAssetWriter?
    private var vIn: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var aIn: AVAssetWriterInput?
    private var startPTS = CMTime.invalid
    private var lastVideoPTS = CMTime.invalid
    private var lastPixel: CVPixelBuffer?
    private var closed = false
    private var _frames = 0
    private var _audio = 0
    private var _error: String?

    /// `bitrate` is for a 1080p picture. With `scaleWithSize` a bigger picture (4K) gets proportionally more.
    init(url: URL, label: String, hasVideo: Bool, wantsAudio: Bool, bitrate: Int, audioRate: Double, scaleWithSize: Bool = false) {
        self.url = url; self.label = label; self.hasVideo = hasVideo
        self.wantsAudio = wantsAudio; self.bitrate = bitrate; self.scaleWithSize = scaleWithSize
        self.audioRate = (abs(audioRate - 44100) < 1) ? 44100 : 48000
        self.q = DispatchQueue(label: "studio.writer.\(label)")
    }

    var frames: Int { q.sync { _frames } }
    var audioBuffers: Int { q.sync { _audio } }
    var error: String? { q.sync { _error } }

    private func audioSettings() -> [String: Any] {
        [AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1,
         AVSampleRateKey: audioRate, AVEncoderBitRateKey: 128_000]
    }

    private func begin(width: Int, height: Int, at pts: CMTime) {
        do {
            try? FileManager.default.removeItem(at: url)
            let w = try AVAssetWriter(outputURL: url, fileType: hasVideo ? .mov : .m4a)
            if hasVideo {
                let pixels = width * height
                let rate = scaleWithSize && pixels > 2_500_000 ? min(60_000_000, bitrate * pixels / 2_073_600) : bitrate
                let settings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: width, AVVideoHeightKey: height,
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: rate,
                        AVVideoExpectedSourceFrameRateKey: 30,
                        AVVideoMaxKeyFrameIntervalKey: 60,
                        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    ],
                ]
                let v = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
                v.expectsMediaDataInRealTime = true
                guard w.canAdd(v) else { throw NSError(domain: "studio", code: 1, userInfo: [NSLocalizedDescriptionKey: "video input refused"]) }
                w.add(v)
                vIn = v
                adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: v, sourcePixelBufferAttributes: nil)
            }
            if wantsAudio {
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings())
                a.expectsMediaDataInRealTime = true
                if w.canAdd(a) { w.add(a); aIn = a }
            }
            guard w.startWriting() else { throw w.error ?? NSError(domain: "studio", code: 2) }
            w.startSession(atSourceTime: pts)
            writer = w
            startPTS = pts
            log("writer started: \(label) \(width)x\(height)")
        } catch {
            _error = error.localizedDescription
            closed = true
            log("writer FAILED \(label): \(error)")
        }
    }

    func appendVideo(_ pixel: CVPixelBuffer, pts: CMTime) {
        q.async {
            guard !self.closed, self.hasVideo else { return }
            if self.writer == nil {
                self.begin(width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel), at: pts)
            }
            guard let w = self.writer, w.status == .writing, let v = self.vIn, let ad = self.adaptor else { return }
            if self.lastVideoPTS.isValid && pts <= self.lastVideoPTS { return }
            guard v.isReadyForMoreMediaData else { return }
            if ad.append(pixel, withPresentationTime: pts) {
                self._frames += 1
                self.lastVideoPTS = pts
                self.lastPixel = pixel
            } else if let e = w.error {
                self._error = e.localizedDescription
                log("append video failed \(self.label): \(e)")
            }
        }
    }

    /// `sb` must be mono PCM already stamped on the host clock.
    func appendAudio(_ sb: CMSampleBuffer) {
        q.async {
            guard !self.closed, self.wantsAudio else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            if self.writer == nil {
                if self.hasVideo { return }           // wait for the first picture
                self.begin(width: 0, height: 0, at: pts)
            }
            guard let w = self.writer, w.status == .writing, let a = self.aIn else { return }
            if pts < self.startPTS { return }
            guard a.isReadyForMoreMediaData else { return }
            if a.append(sb) { self._audio += 1 }
        }
    }

    func finish(_ done: @escaping (Bool) -> Void) {
        q.async {
            self.closed = true
            guard let w = self.writer, w.status == .writing else { done(false); return }
            // Hold the last picture to the stop time so a still screen keeps its full length.
            if let px = self.lastPixel, let ad = self.adaptor, let v = self.vIn, v.isReadyForMoreMediaData {
                let now = hostNow()
                if CMTimeGetSeconds(CMTimeSubtract(now, self.lastVideoPTS)) > 0.05 {
                    _ = ad.append(px, withPresentationTime: now)
                }
            }
            self.lastPixel = nil
            self.vIn?.markAsFinished()
            self.aIn?.markAsFinished()
            w.finishWriting {
                log("writer finished: \(self.label) status=\(w.status.rawValue) frames=\(self._frames) audio=\(self._audio)")
                done(w.status == .completed)
            }
        }
    }
}

// MARK: - Microphone (one tap shared by every file)

final class AudioTap: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let q = DispatchQueue(label: "studio.audio")
    private let sessionQ = DispatchQueue(label: "studio.audio.session")
    private var input: AVCaptureDeviceInput?
    private let lock = NSLock()
    private var sinks: [TrackWriter] = []
    private var _channel = 0
    private var _peak: Float = 0
    private var lastLevelPost = CFAbsoluteTimeGetCurrent()
    private var windowPeak: Float = 0
    private(set) var deviceID: String?
    private(set) var sampleRate: Double = 48000
    /// (level 0...1, number of inputs on the device) — called on the main thread.
    var onLevel: ((Float, Int) -> Void)?

    var channel: Int {
        get { lock.lock(); defer { lock.unlock() }; return _channel }
        set { lock.lock(); _channel = newValue; lock.unlock() }
    }
    var peak: Float { lock.lock(); defer { lock.unlock() }; return _peak }
    func resetPeak() { lock.lock(); _peak = 0; lock.unlock() }
    var isRunning: Bool { session.isRunning }

    func start(device: AVCaptureDevice) {
        sessionQ.async {
            if self.deviceID == device.uniqueID, self.session.isRunning { return }
            self.session.beginConfiguration()
            if let old = self.input { self.session.removeInput(old); self.input = nil }
            do {
                let inp = try AVCaptureDeviceInput(device: device)
                if self.session.canAddInput(inp) { self.session.addInput(inp); self.input = inp }
            } catch { log("mic input failed: \(error)") }
            if !self.session.outputs.contains(self.output) {
                self.output.audioSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
                ]
                self.output.setSampleBufferDelegate(self, queue: self.q)
                if self.session.canAddOutput(self.output) { self.session.addOutput(self.output) }
            }
            self.session.commitConfiguration()
            self.deviceID = device.uniqueID
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(device.activeFormat.formatDescription)?.pointee {
                self.sampleRate = asbd.mSampleRate
            }
            if !self.session.isRunning { self.session.startRunning() }
            log("mic started: \(device.localizedName)")
        }
    }

    func stop() {
        sessionQ.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    /// Plays what this device hears out of the Mac's sound output (to listen along on headphones).
    private var preview: AVCaptureAudioPreviewOutput?
    func setMonitor(_ on: Bool) {
        sessionQ.async {
            if on, self.preview == nil {
                let p = AVCaptureAudioPreviewOutput()
                p.volume = 1
                self.session.beginConfiguration()
                if self.session.canAddOutput(p) { self.session.addOutput(p); self.preview = p }
                self.session.commitConfiguration()
                log("monitor on: \(self.preview != nil)")
            } else if !on, let p = self.preview {
                self.session.beginConfiguration(); self.session.removeOutput(p); self.session.commitConfiguration()
                self.preview = nil
                log("monitor off")
            }
        }
    }

    func add(_ w: TrackWriter) { lock.lock(); sinks.append(w); lock.unlock() }
    func removeAllSinks() { lock.lock(); sinks.removeAll(); lock.unlock() }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let fmt = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee else { return }
        let n = CMSampleBufferGetNumSamples(sb)
        guard n > 0 else { return }
        let chCount = Int(asbd.mChannelsPerFrame)
        lock.lock(); let want = _channel; let targets = sinks; lock.unlock()
        let ch = (want >= 0 && want < chCount) ? want : 0

        var need = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: &need, bufferListOut: nil, bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        guard need > 0 else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: need, alignment: 16)
        defer { raw.deallocate() }
        let abl = raw.assumingMemoryBound(to: AudioBufferList.self)
        var block: CMBlockBuffer?
        let st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil, bufferListOut: abl, bufferListSize: need, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block)
        guard st == noErr else { return }
        let bufs = UnsafeMutableAudioBufferListPointer(abl)
        let planar = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let bits = Int(asbd.mBitsPerChannel)
        let bufIndex = planar ? min(ch, bufs.count - 1) : 0
        guard let data = bufs[bufIndex].mData else { return }
        let stride = planar ? 1 : chCount
        let offset = planar ? 0 : ch

        var mono = [Float](repeating: 0, count: n)
        var pk: Float = 0
        if isFloat && bits == 32 {
            let p = data.assumingMemoryBound(to: Float.self)
            for i in 0..<n { let v = p[i * stride + offset]; mono[i] = v; let a = abs(v); if a > pk { pk = a } }
        } else if bits == 16 {
            let p = data.assumingMemoryBound(to: Int16.self)
            for i in 0..<n { let v = Float(p[i * stride + offset]) / 32768; mono[i] = v; let a = abs(v); if a > pk { pk = a } }
        } else if bits == 32 {
            let p = data.assumingMemoryBound(to: Int32.self)
            for i in 0..<n { let v = Float(p[i * stride + offset]) / 2147483648; mono[i] = v; let a = abs(v); if a > pk { pk = a } }
        } else { return }

        lock.lock(); if pk > _peak { _peak = pk }; lock.unlock()
        if pk > windowPeak { windowPeak = pk }
        let nowT = CFAbsoluteTimeGetCurrent()
        if nowT - lastLevelPost > 0.06 {
            let lv = windowPeak; windowPeak = 0; lastLevelPost = nowT
            DispatchQueue.main.async { self.onLevel?(lv, chCount) }
        }
        guard !targets.isEmpty else { return }

        var pts = CMSampleBufferGetPresentationTimeStamp(sb)
        if let clock = session.synchronizationClock {
            pts = CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock())
        }
        guard let out = AudioTap.monoBuffer(mono, rate: asbd.mSampleRate, pts: pts) else { return }
        for w in targets { w.appendAudio(out) }
    }

    static func monoBuffer(_ samples: [Float], rate: Double, pts: CMTime) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var fmt: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt) == noErr, let fmt else { return nil }
        let bytes = samples.count * 4
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block else { return nil }
        let ok = samples.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes) }
        guard ok == noErr else { return nil }
        var sb: CMSampleBuffer?
        let pts48 = CMTimeConvertScale(pts, timescale: CMTimeScale(rate), method: .default)
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fmt, sampleCount: samples.count, presentationTimeStamp: pts48, packetDescriptions: nil, sampleBufferOut: &sb) == noErr else { return nil }
        return sb
    }
}

// MARK: - Camera

final class CameraSource: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, Identifiable {
    let device: AVCaptureDevice
    let id: String
    let name: String
    let isPhone: Bool
    /// OBS's virtual camera: the finished picture with the background already in place.
    let isOBS: Bool
    let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let q: DispatchQueue
    private let sessionQ: DispatchQueue
    private let lock = NSLock()
    private var writer: TrackWriter?
    private var configured = false

    init(device: AVCaptureDevice) {
        self.device = device
        self.id = "cam:" + device.uniqueID
        self.isOBS = device.localizedName.lowercased().contains("obs")
        self.name = isOBS ? "OBS (with background)" : device.localizedName
        self.isPhone = device.deviceType == .continuityCamera
            || device.modelID.hasPrefix("iPhone") || device.localizedName.contains("iPhone")
        self.q = DispatchQueue(label: "studio.cam.\(device.uniqueID)")
        self.sessionQ = DispatchQueue(label: "studio.cam.session.\(device.uniqueID)")
    }

    var isExternal: Bool { device.deviceType == .external && !isPhone && !isOBS }
    /// True when the camera cannot give a picture right now (MacBook lid closed).
    var isAsleep: Bool { device.isSuspended }

    func start() {
        sessionQ.async {
            if !self.configured {
                self.session.beginConfiguration()
                // Take 4K when the source offers it (OBS with a 4K canvas), else the best it has.
                let widest = self.device.formats.map { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width }.max() ?? 0
                if widest >= 3840, self.session.canSetSessionPreset(.hd4K3840x2160) { self.session.sessionPreset = .hd4K3840x2160 }
                else { self.session.sessionPreset = .high }
                do {
                    let inp = try AVCaptureDeviceInput(device: self.device)
                    if self.session.canAddInput(inp) { self.session.addInput(inp) }
                } catch { log("camera input failed \(self.name): \(error)") }
                self.output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
                self.output.alwaysDiscardsLateVideoFrames = true
                self.output.setSampleBufferDelegate(self, queue: self.q)
                if self.session.canAddOutput(self.output) { self.session.addOutput(self.output) }
                self.session.commitConfiguration()
                self.configured = true
            }
            if !self.session.isRunning { self.session.startRunning(); log("camera started: \(self.name)") }
        }
    }

    func stop() {
        sessionQ.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    func setWriter(_ w: TrackWriter?) { lock.lock(); writer = w; lock.unlock() }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        lock.lock(); let w = writer; lock.unlock()
        guard let w, let px = CMSampleBufferGetImageBuffer(sb) else { return }
        var pts = CMSampleBufferGetPresentationTimeStamp(sb)
        if let clock = session.synchronizationClock {
            pts = CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock())
        }
        w.appendVideo(px, pts: pts)
    }
}

// MARK: - Screen

struct ScreenItem: Identifiable {
    let id: String
    let name: String
    let display: SCDisplay
    var thumb: NSImage?
}

struct WindowItem: Identifiable {
    let id: String
    let title: String
    let app: String
    let bundleID: String
    let window: SCWindow
    var thumb: NSImage?
    let icon: NSImage?

    var name: String { title.isEmpty ? app : "\(app) - \(title)" }
}

/// Records one screen or one app window.
final class ScreenSource: NSObject, SCStreamOutput, SCStreamDelegate {
    let name: String
    private let filter: SCContentFilter
    private let size: (Int, Int)
    private var stream: SCStream?
    private let q: DispatchQueue
    private let lock = NSLock()
    private var writer: TrackWriter?

    init(name: String, filter: SCContentFilter, size: (Int, Int)) {
        self.name = name; self.filter = filter; self.size = size
        self.q = DispatchQueue(label: "studio.screen.\(name)")
    }

    convenience init(item: ScreenItem) {
        self.init(name: item.name, filter: SCContentFilter(display: item.display, excludingWindows: []),
                  size: ScreenSource.pixelSize(item.display))
    }

    convenience init(window: WindowItem) {
        let f = SCContentFilter(desktopIndependentWindow: window.window)
        let scale = CGFloat(f.pointPixelScale)
        self.init(name: window.name, filter: f,
                  size: ScreenSource.fit(Int(f.contentRect.width * scale), Int(f.contentRect.height * scale)))
    }

    static func fit(_ width: Int, _ height: Int) -> (Int, Int) {
        var w = max(64, width), h = max(64, height)
        while w > 4096 { w /= 2; h /= 2 }      // H.264 width limit
        return (w & ~1, h & ~1)
    }

    static func pixelSize(_ d: SCDisplay) -> (Int, Int) {
        var w = d.width, h = d.height
        if let mode = CGDisplayCopyDisplayMode(d.displayID) { w = mode.pixelWidth; h = mode.pixelHeight }
        return fit(w, h)
    }

    func start(writer w: TrackWriter) async throws {
        setWriter(w)
        let cfg = SCStreamConfiguration()
        cfg.width = size.0; cfg.height = size.1
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.queueDepth = 6
        cfg.showsCursor = true
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        try await s.startCapture()
        stream = s
        log("screen started: \(name) \(size.0)x\(size.1)")
    }

    func stop() async {
        setWriter(nil)
        if let s = stream { try? await s.stopCapture() }
        stream = nil
    }

    private func setWriter(_ w: TrackWriter?) { lock.lock(); writer = w; lock.unlock() }
    private func currentWriter() -> TrackWriter? { lock.lock(); defer { lock.unlock() }; return writer }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid else { return }
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = arr.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let px = CMSampleBufferGetImageBuffer(sb) else { return }
        currentWriter()?.appendVideo(px, pts: CMSampleBufferGetPresentationTimeStamp(sb))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("screen stream stopped \(name): \(error)")
    }
}
