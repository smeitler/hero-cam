import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// The sound a picked window (its app) or screen (everything the Mac plays) is making.
/// Runs while the picker is open, to drive the level meter, and while recording, when it also
/// writes "Sound - <name>.m4a" on the same clock as the other files. Hero Cam's own
/// sounds are left out.
final class SoundTap: NSObject, SCStreamOutput, SCStreamDelegate {
    let name: String
    private let filter: SCContentFilter
    private var stream: SCStream?
    private let q = DispatchQueue(label: "studio.sound")
    private let lock = NSLock()
    private var writer: TrackWriter?
    private var _peak: Float = 0
    private var windowPeak: Float = 0
    private var lastPost = CFAbsoluteTimeGetCurrent()
    /// Level 0...1, about 15 times a second, on the main thread.
    var onLevel: ((Float) -> Void)?

    init(name: String, filter: SCContentFilter) {
        self.name = name; self.filter = filter
    }

    var peak: Float { lock.lock(); defer { lock.unlock() }; return _peak }
    private var alignTo: CMTime = .invalid
    /// `startAt` = the recording's start on the host clock. The file is padded with silence back to it,
    /// so it lines up with the camera and mic files even though the sound stream takes a moment to start.
    func setWriter(_ w: TrackWriter?, startAt: CMTime = .invalid) {
        lock.lock(); writer = w; alignTo = w == nil ? .invalid : startAt; lock.unlock()
    }

    func start() async throws {
        let cfg = SCStreamConfiguration()
        cfg.capturesAudio = true
        cfg.excludesCurrentProcessAudio = true
        cfg.sampleRate = 48000
        cfg.channelCount = 2
        // The picture is not used here (the screen/window recorder has its own stream); keep it tiny.
        cfg.width = 2; cfg.height = 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: q)
        try await s.startCapture()
        stream = s
        log("sound started: \(name)")
    }

    func stop() async {
        setWriter(nil)
        if let s = stream { try? await s.stopCapture() }
        stream = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sb.isValid,
              let fmt = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32 else { return }
        let n = CMSampleBufferGetNumSamples(sb)
        guard n > 0 else { return }
        var need = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: &need, bufferListOut: nil, bufferListSize: 0,
                                                                blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        guard need > 0 else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: need, alignment: 16)
        defer { raw.deallocate() }
        let abl = raw.assumingMemoryBound(to: AudioBufferList.self)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil, bufferListOut: abl, bufferListSize: need,
                                                                      blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                      flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                                                                      blockBufferOut: &block) == noErr else { return }
        let bufs = UnsafeMutableAudioBufferListPointer(abl)
        let ch = Int(asbd.mChannelsPerFrame)
        let planar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        var mono = [Float](repeating: 0, count: n)
        var pk: Float = 0
        if planar {
            let used = bufs.compactMap { $0.mData?.assumingMemoryBound(to: Float.self) }
            guard !used.isEmpty else { return }
            for i in 0..<n {
                var v: Float = 0
                for p in used { v += p[i] }
                v /= Float(used.count); mono[i] = v
                if abs(v) > pk { pk = abs(v) }
            }
        } else {
            guard let p = bufs[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            for i in 0..<n {
                var v: Float = 0
                for c in 0..<ch { v += p[i * ch + c] }
                v /= Float(max(1, ch)); mono[i] = v
                if abs(v) > pk { pk = abs(v) }
            }
        }
        lock.lock(); if pk > _peak { _peak = pk }; let w = writer; let pad = alignTo; alignTo = .invalid; lock.unlock()
        if pk > windowPeak { windowPeak = pk }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastPost > 0.06 {
            let lv = windowPeak; windowPeak = 0; lastPost = now
            DispatchQueue.main.async { self.onLevel?(lv) }
        }
        // ScreenCaptureKit stamps audio on the host clock, the same clock every other file uses.
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        if let w, pad.isValid {
            let gap = CMTimeGetSeconds(CMTimeSubtract(pts, pad))
            if gap > 0.02 && gap < 30 {
                let count = Int(gap * asbd.mSampleRate)
                var at = 0
                while at < count {   // silence in 1-second pieces, stamped back to the recording's start
                    let k = min(Int(asbd.mSampleRate), count - at)
                    let t = CMTimeAdd(pad, CMTime(seconds: Double(at) / asbd.mSampleRate, preferredTimescale: CMTimeScale(asbd.mSampleRate)))
                    if let sil = AudioTap.monoBuffer([Float](repeating: 0, count: k), rate: asbd.mSampleRate, pts: t) { w.appendAudio(sil) }
                    at += k
                }
            }
        }
        if let w, let out = AudioTap.monoBuffer(mono, rate: asbd.mSampleRate, pts: pts) {
            w.appendAudio(out)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("sound stream stopped \(name): \(error)")
    }
}
