import Foundation
import AVFoundation
import ObjCCatch

/// Runs `body`, turning an Objective-C exception it raises into a Swift error.
/// AVFAudio raises (rather than throws) on some recoverable conditions —
/// installTap with a format the hardware just switched away from — and an
/// uncaught NSException aborts the whole app.
func catchingObjC<T>(_ what: String, _ body: () throws -> T) throws -> T {
    var result: Result<T, Error>?
    if let e = PTCatchObjCException({ result = Result { try body() } }) {
        throw NSError(domain: "GRCWhisper", code: 30, userInfo: [
            NSLocalizedDescriptionKey: "\(what): \(e.reason ?? e.name.rawValue)"])
    }
    return try result!.get()  // the block ran to the end, so result is set
}

/// Always-warm microphone capture with a pre-roll ring buffer.
///
/// The engine runs continuously so the ~500ms macOS mic spin-up never eats the
/// first syllable (the classic "missing first words" problem in this app class). While idle,
/// buffers land in a short ring; at key-down `beginHold()` stops trimming the ring
/// (so nothing is lost while the speech analyzer spins up), and `beginRecording`
/// flushes the ring to the consumer then streams live buffers.
final class AudioCapture {
    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "grc-whisper.audio")
    private var ring: [AVAudioPCMBuffer] = []
    private var ringDuration: Double = 0
    private let preRollSeconds: Double
    /// While false (between beginHold and beginRecording/endRecording) the ring grows unbounded.
    private var trimRing = true
    private var streaming = false
    private var consumer: ((AVAudioPCMBuffer) -> Void)?
    private var observerInstalled = false
    private(set) var currentFormat: AVAudioFormat?

    /// Smoothed input level 0...1 for the overlay meter.
    /// Per-slice peak amplitudes (0.06...1), several per buffer, for the live waveform.
    var onLevels: (([Float]) -> Void)?

    init(preRollSeconds: Double = 1.0) {
        self.preRollSeconds = preRollSeconds
    }

    static func requestMicPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func start() throws {
        let input = engine.inputNode
        // The HARDWARE format, not outputFormat(forBus:). Mid device switch (a
        // Bluetooth headset dropping to 16 kHz call mode when a meeting app opens
        // the mic) the output side can still report the old 48 kHz, and a tap in
        // that format raises "Failed to create tap due to format mismatch" — an
        // NSException that aborted the app on most restarts (Dec 2026).
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "GRCWhisper", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No usable audio input device"])
        }
        currentFormat = format
        try catchingObjC("audio tap") {
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                self?.handle(buffer: buffer)
            }
        }
        do {
            try catchingObjC("audio engine start") {
                engine.prepare()
                try engine.start()
            }
        } catch {
            input.removeTap(onBus: 0)  // the retry installs a fresh one
            throw error
        }

        // Register exactly once: restart() re-enters start(), and a per-start
        // observer would double the observer count on every device change.
        if !observerInstalled {
            observerInstalled = true
            NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { [weak self] _ in
                self?.queue.async { self?.scheduleRestart(attempt: 1, after: 0.25) }
            }
        }
        log("audio: engine running, input \(Int(format.sampleRate))Hz x\(format.channelCount)ch")
    }

    /// Bumped on every scheduled restart, so a burst of configuration changes
    /// (a device switch posts several) collapses into one restart. Queue-only.
    private var restartGen = 0
    private static let maxRestartAttempts = 6

    /// Restart once the device settles; retried while it is still coming up.
    private func scheduleRestart(attempt: Int, after delay: Double) {
        restartGen += 1
        let gen = restartGen
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, gen == self.restartGen else { return }  // superseded
            self.restart(attempt: attempt)
        }
    }

    private func restart(attempt: Int) {
        log("audio: configuration change, restarting engine" + (attempt > 1 ? " (attempt \(attempt))" : ""))
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        ring.removeAll()
        ringDuration = 0
        do { try start() } catch {
            log("audio: restart failed: \(error.localizedDescription)")
            if attempt < Self.maxRestartAttempts {
                scheduleRestart(attempt: attempt + 1, after: 0.5 * Double(attempt))
            } else {
                log("audio: mic stays off until the next device change")
            }
        }
    }

    private func handle(buffer: AVAudioPCMBuffer) {
        // Copy: the tap's buffer may be reused by Core Audio after we return.
        guard let copy = buffer.deepCopy() else { return }
        let seconds = Double(copy.frameLength) / copy.format.sampleRate

        // Waveform: loudness (RMS) per ~12ms slice, several per buffer. RMS per
        // short slice tracks each syllable so the scrolling bars vary like a real
        // voice waveform. Gain 20 is tuned for real mic input, which runs far
        // quieter than a full-scale file — a lower gain flatlines live speech.
        if streaming, let data = copy.floatChannelData, copy.frameLength > 0 {
            let n = Int(copy.frameLength)
            // Loudest channel per slice, not channel 0: multi-channel input
            // devices (docks, interfaces, aggregates) don't always put the live
            // mic on channel 0 — reading only ch0 flatlined the waveform there.
            let channels = Int(copy.format.channelCount)
            let sliceFrames = max(256, Int(copy.format.sampleRate * 0.012))
            var levels: [Float] = []
            var i = 0
            while i < n {
                let end = min(i + sliceFrames, n)
                var best: Float = 0
                for c in 0..<channels {
                    let p = data[c]
                    var sumSq: Float = 0
                    for j in i..<end { sumSq += p[j] * p[j] }
                    best = max(best, sqrtf(sumSq / Float(max(end - i, 1))))
                }
                levels.append(min(1, max(0.05, best * 20)))
                i = end
            }
            if !levels.isEmpty { onLevels?(levels) }
        }

        queue.async { [self] in
            if streaming {
                consumer?(copy)
            } else {
                ring.append(copy)
                ringDuration += seconds
                if trimRing { trim(to: preRollSeconds) }
            }
        }
    }

    private func trim(to seconds: Double) {
        while ringDuration > seconds, !ring.isEmpty {
            let dropped = ring.removeFirst()
            ringDuration -= Double(dropped.frameLength) / dropped.format.sampleRate
        }
    }

    /// Key-down: keep everything captured from here on, even if the analyzer
    /// takes a while to start — the whole utterance must survive in the ring.
    func beginHold() {
        queue.async { self.trimRing = false }
    }

    /// Begin streaming to `consumer`, starting with the ring contents. Idempotent.
    func beginRecording(consumer: @escaping (AVAudioPCMBuffer) -> Void) {
        queue.async { [self] in
            guard !streaming else { return }
            self.consumer = consumer
            for buffered in ring { consumer(buffered) }
            ring.removeAll()
            ringDuration = 0
            streaming = true
        }
    }

    var isStreaming: Bool {
        queue.sync { streaming }
    }

    func endRecording() {
        queue.async { [self] in
            streaming = false
            consumer = nil
            trimRing = true
            trim(to: preRollSeconds)
        }
    }
}

extension AVAudioPCMBuffer {
    func deepCopy() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else { return nil }
        copy.frameLength = frameLength
        let srcBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        let dstBuffers = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (s, d) in zip(srcBuffers, dstBuffers) {
            guard let sd = s.mData, let dd = d.mData else { continue }
            memcpy(dd, sd, Int(s.mDataByteSize))
        }
        return copy
    }
}
