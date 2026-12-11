import AVFoundation
import Foundation
import os

/// Plays the guest's sound. The emulator exposes its mixer as 44100 Hz stereo S16LE packets
/// (qemu_ios_audio_capture_*), the same feed the Mac app records from; here we play them instead.
///
/// The device is emulated, so its sound arrives at the pace the emulator manages, not at the pace a speaker wants
/// it — on a slow board (the iPod touch 1G with software graphics) it comes in bursts with gaps between them. The
/// first version played whatever had arrived the moment it arrived, so every gap was a click into silence and every
/// burst a click back out: sound that was right, delivered as crackle. This one keeps a small jitter buffer: it
/// waits until it holds a little audio before it plays, waits again whenever it runs dry instead of stuttering
/// sample by sample, fades at both edges so a gap is a gap rather than a click, and trims itself back if it ever
/// starts running late.
///
/// The buffer alone can't help when the emulator makes sound slower than real time, which a warm phone does for
/// minutes on end: it runs dry every few hundred milliseconds however big it is. So playback follows the emulator's
/// pace: a time-pitch unit plays a little slower (same pitch) while the buffer is below its target and back at full
/// speed once it recovers, which turns "stop, start, stop" into sound that is a touch slow but continuous.
final class AudioPlayer: @unchecked Sendable {
    /// The live one, so a report can ask it for the sound it has been playing. Only ever one.
    static weak var shared: AudioPlayer?

    private let qemu: QemuRuntime
    private let engine = AVAudioEngine()

    // A fixed ring of interleaved L,R samples, allocated once: nothing on the audio thread allocates or moves memory.
    private let capacity = 44100 * 2 * 2          // two seconds of stereo, in samples
    private let ring: UnsafeMutablePointer<Int16>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var readIndex = 0                      // samples
    private var count = 0                          // samples buffered

    /// Settings › Smooth sound. Off (the default) keeps the sound in step with the screen: a short buffer, always
    /// at full speed, and a moment of silence when the emulator falls behind. On, it plays a touch slower instead of
    /// running dry, which is smoother but drifts behind the picture (the 86-92% speed in the iOS 5 and 6 logs).
    private let smooth = UserDefaults.standard.bool(forKey: "smoothSound")

    // The jitter buffer, in stereo frames.
    private let startFrames = 44100 * (UserDefaults.standard.bool(forKey: "smoothSound") ? 20 : 8) / 100   // before playing, or resuming after running dry
    /// How much has to be buffered before playing resumes -- `startFrames`, but it grows when that is not enough.
    ///
    /// A fixed threshold assumes the gaps are all about the same size, and on a slow device they are not. The
    /// iPod touch 2G runs at about a tenth of a million instructions a second and hands its audio over in lumps:
    /// the 7 December log alternates between roughly 300 ms buffered and nothing at all, running dry once or
    /// twice every fifteen seconds, with the pace control stretching playback to 86% to cover it. Each of those
    /// is a swallowed moment of music, and refilling to the same 200 ms each time walks straight into the next
    /// one.
    ///
    /// So let the device say how much it needs. Every dry spell raises the refill mark by half, up to 600 ms;
    /// every clean fifteen seconds lowers it back a tenth towards where it started. A device that keeps up never
    /// moves off `startFrames`, because nothing ever runs dry on it. The cost is latency, which for music is
    /// nothing, and the alternative is the sound the person actually hears now.
    private var refillFrames = 0
    private var refillCeiling: Int { 44100 * 60 / 100 }
    private let targetFrames = 44100 * 25 / 100   // where the pace control keeps the buffer (smooth only)
    private let timePitch = AVAudioUnitTimePitch()
    private var rate: Float = 1
    private var dryEvents = 0                      // times it ran dry since the last report (audio thread, under lock)
    private var produced = 0                       // stereo frames the emulator has handed over (under lock)
    private var producedWindow: [Int] = []         // `produced` at each pace tick, the last three seconds of them
    private let lateFrames = 44100 * (UserDefaults.standard.bool(forKey: "smoothSound") ? 45 : 20) / 100     // this much buffered means the sound trails...
    private let trimToFrames = 44100 * (UserDefaults.standard.bool(forKey: "smoothSound") ? 15 : 8) / 100    // ...so drop back to this

    // Audio-thread state.
    private var playing = false
    private var gain: Float = 0
    private let gainStep: Float = 1.0 / 220        // ~5 ms fade
    private var lastLeft: Float = 0
    private var lastRight: Float = 0

    private var running = false

    init(qemu: QemuRuntime) {
        self.qemu = qemu
        ring = UnsafeMutablePointer<Int16>.allocate(capacity: capacity)
        ring.initialize(repeating: 0, count: capacity)
        lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        ring.deallocate()
        lock.deallocate()
    }

    func start() {
        guard !running else { return }
        running = true
        AudioSessionSetup.apply()

        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false)!
        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frames, abl -> OSStatus in
            guard let self else { return noErr }
            let buffers = UnsafeMutableAudioBufferListPointer(abl)
            let left = buffers[0].mData?.assumingMemoryBound(to: Float.self)
            let right = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : nil
            self.render(frames: Int(frames), left: left, right: right)
            return noErr
        }
        engine.attach(node)
        engine.attach(timePitch)
        timePitch.rate = 1
        // The stretcher only works while the emulator is behind; at full speed the sound passes through untouched
        // (stretching at 99% is what made music sound brassy). When it does work, the most overlap: smoothest.
        timePitch.overlap = 32
        timePitch.bypass = true
        engine.connect(node, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        try? engine.start()
        // Turning the microphone on changes the session's category, which stops the engine: start it again.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            guard let self, self.running, !self.engine.isRunning else { return }
            try? self.engine.start()
        }

        let thread = Thread { [weak self] in self?.pump() }
        thread.name = "ltm-audio"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        running = false
        engine.stop()
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
    }

    private var configObserver: NSObjectProtocol?

    // MARK: - Audio thread

    private func render(frames: Int, left: UnsafeMutablePointer<Float>?, right: UnsafeMutablePointer<Float>?) {
        os_unfair_lock_lock(lock)
        if refillFrames == 0 { refillFrames = startFrames }
        if !playing, count / 2 >= refillFrames { playing = true }
        for i in 0..<frames {
            var l: Float
            var r: Float
            if playing, count >= 2 {
                l = Float(ring[readIndex]) / 32768
                r = Float(ring[readIndex + 1]) / 32768
                readIndex = (readIndex + 2) % capacity
                count -= 2
                gain = min(1, gain + gainStep)
                lastLeft = l
                lastRight = r
            } else {
                // Dry. Let the last sample die away rather than dropping to zero (that drop is the click), and
                // wait for the buffer to fill back up before playing again.
                if playing {
                    playing = false
                    dryEvents += 1
                    // Ask for more next time. Grows by half, so a device that is badly behind reaches the
                    // ceiling in four dry spells rather than fifty.
                    refillFrames = min(refillFrames + refillFrames / 2, refillCeiling)
                }
                gain = max(0, gain - gainStep)
                l = lastLeft
                r = lastRight
            }
            left?[i] = l * gain
            right?[i] = r * gain
        }
        os_unfair_lock_unlock(lock)
    }

    // MARK: - Producer

    /// Waits for the VM to come up, starts a capture generation, then moves packets into the ring.
    private func pump() {
        while running && !qemu.ready() { Thread.sleep(forTimeInterval: 0.25) }
        guard running else { return }
        let generation = qemu.audioStart()
        var packet = [UInt8](repeating: 0, count: 16384)
        var lastPace = Date()
        var lastReport = Date()
        while running {
            if Date().timeIntervalSince(lastPace) > 0.1 {
                lastPace = Date()
                pace()
            }
            if Date().timeIntervalSince(lastReport) > 15 {
                lastReport = Date()
                report()
            }
            var seconds = 0.0
            let n = packet.withUnsafeMutableBytes { qemu.audioRead(generation, $0.baseAddress, 16384, &seconds) }
            if n < 0 { break }   // generation expired or failed
            if n == 0 { Thread.sleep(forTimeInterval: 0.005); continue }
            packet.withUnsafeBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                enqueue(samples.baseAddress!, count: Int(n) / 2)
                ScreenRecorder.active?.appendAudio(samples.baseAddress!, count: Int(n) / 2)
            }
        }
        qemu.audioStop(generation)
    }

    /// Ten times a second: set the playback speed to the pace the emulator is actually making sound at.
    ///
    /// It used to chase the buffer instead -- 0.2 of the way to "faster if full, slower if empty" every tenth of a
    /// second -- so the speed never sat still, and a time-stretcher whose speed keeps changing warbles: the sound
    /// came out floaty and thin, which is how it was described. Now the speed follows what the emulator produced over
    /// the last three seconds (a steady number while a game runs), with only a small correction for the buffer,
    /// moves there slowly, and is handed to the stretcher in whole 2% steps so it isn't retuned all the time.
    private func pace() {
        os_unfair_lock_lock(lock)
        let buffered = count / 2
        let isPlaying = playing
        let made = produced
        os_unfair_lock_unlock(lock)
        producedWindow.append(made)
        if producedWindow.count > 31 { producedWindow.removeFirst(producedWindow.count - 31) }
        guard isPlaying, smooth, producedWindow.count >= 11 else { return }
        let seconds = Float(producedWindow.count - 1) / 10
        let measured = Float(made - producedWindow[0]) / (44100 * seconds)
        let error = Float(buffered - targetFrames) / Float(targetFrames)    // -1 empty ... 0 on target ... >0 ahead
        let wanted = max(0.75, min(1.0, measured + 0.05 * error))
        rate += (wanted - rate) * 0.05
        let stepped = (rate * 50).rounded() / 50
        if abs(timePitch.rate - stepped) > 0.001 { timePitch.rate = stepped }
        let bypass = stepped >= 0.98
        if timePitch.bypass != bypass { timePitch.bypass = bypass }
    }

    private func report() {
        os_unfair_lock_lock(lock)
        let dry = dryEvents
        let ms = count / 2 * 1000 / 44100
        dryEvents = 0
        // A clean quarter minute: ease the refill mark back towards where it started.
        if dry == 0, refillFrames > startFrames {
            refillFrames = max(startFrames, refillFrames - refillFrames / 10)
        }
        let refillMS = refillFrames * 1000 / 44100
        let made = produced                 // under the lock: the audio thread writes it
        os_unfair_lock_unlock(lock)
        if dry > 0 || rate < 0.98 {
            // `measured` is how fast the emulator is actually handing sound over, against real time. It decides
            // which problem this is: below about 0.95 and the device simply cannot make sound fast enough, so no
            // buffer saves it; near 1.0 with dry spells anyway means it arrives in lumps, which is what a deeper
            // refill mark is for. Without it the two look identical in the log and the fix is a guess.
            let rateMade = producedWindow.count >= 11
                ? Float(made - producedWindow[0]) / (44100 * Float(producedWindow.count - 1) / 10)
                : 0
            LTMLog.note("[audio] ran dry \(dry)x in 15 s, playing at \(Int(rate * 100))% speed, \(ms) ms buffered"
                + String(format: ", emulator making sound at %.2fx real time, refilling at %d ms", rateMade, refillMS)
                + (dry > 5 ? " \u{2014} the emulator is making sound slower than real time" : ""))
        }
    }

    /// The last ten seconds the emulator's mixer handed over, for a report to write out as a WAV.
    ///
    /// The far end of the sound chain, and the pair to QemuRuntime.decodedAudioWAV(), which is the near end. The
    /// decoder's output is known to be clean -- one failure in a five-minute run -- and the music is still crunchy,
    /// so the fault is somewhere in guest memory, the guest's audio driver, the emulated codec or the mixer, none
    /// of which says anything. Looking at both ends tells us which half to open up, and this is a thing that can
    /// be looked at rather than reasoned about.
    private var tap = [Int16](repeating: 0, count: 44100 * 2 * 10)
    private var tapHead = 0
    private var tapUsed = 0

    /// What the mixer has handed over lately, as a WAV. nil before anything has played.
    func capturedMixerWAV() -> Data? {
        os_unfair_lock_lock(lock)
        // Down to a whole number of stereo frames, so the WAV never ends on half a frame.
        let used = tapUsed & ~1, head = tapHead
        var pcm = [Int16](repeating: 0, count: used)
        if used > 0 {
            let start = (head + tap.count - used) % tap.count
            for i in 0..<used { pcm[i] = tap[(start + i) % tap.count] }
        }
        os_unfair_lock_unlock(lock)
        guard used > 0 else { return nil }
        let bytes = pcm.withUnsafeBufferPointer { Data(buffer: $0) }
        return Self.wav(bytes, rate: 44100, channels: 2)
    }

    /// Wraps interleaved S16 little-endian samples in a WAV header.
    static func wav(_ pcm: Data, rate: UInt32, channels: UInt32) -> Data {
        var out = Data()
        func le32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func le16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        let byteRate = rate * channels * 2
        out.append(contentsOf: Array("RIFF".utf8)); le32(UInt32(36 + pcm.count))
        out.append(contentsOf: Array("WAVEfmt ".utf8)); le32(16)
        le16(1)                                   // PCM
        le16(UInt16(channels)); le32(rate); le32(byteRate)
        le16(UInt16(channels * 2))                // block align
        le16(16)                                  // bits a sample
        out.append(contentsOf: Array("data".utf8)); le32(UInt32(pcm.count))
        out.append(pcm)
        return out
    }

    private func enqueue(_ samples: UnsafePointer<Int16>, count incoming: Int) {
        guard incoming > 0 else { return }
        os_unfair_lock_lock(lock)
        // Two block copies rather than a modulo per sample: this runs on the path that feeds the audio unit, for
        // every sample the emulator produces, and the thing it was added to help diagnose is a sound problem.
        // Exactly the same ring as writing one sample at a time, including where the head lands: keep the last
        // `kept` samples, starting at the slot the per-sample loop would have started them at.
        let kept = min(incoming, tap.count)
        let start = ((tapHead + incoming - kept) % tap.count + tap.count) % tap.count
        let first = min(kept, tap.count - start)
        tap.withUnsafeMutableBufferPointer { ring in
            let src = samples + (incoming - kept)
            ring.baseAddress!.advanced(by: start).update(from: src, count: first)
            if first < kept {
                ring.baseAddress!.update(from: src + first, count: kept - first)
            }
        }
        tapHead = (tapHead + incoming) % tap.count
        tapUsed = min(tapUsed + incoming, tap.count)
        // Never hold more than the ring: drop the oldest to make room.
        let overflow = count + incoming - capacity
        if overflow > 0 {
            let drop = (overflow + 1) & ~1
            readIndex = (readIndex + drop) % capacity
            count -= drop
        }
        var writeIndex = (readIndex + count) % capacity
        for i in 0..<incoming {
            ring[writeIndex] = samples[i]
            writeIndex = (writeIndex + 1) % capacity
        }
        count += incoming
        produced += incoming / 2
        // Running late: more than half a second queued means the sound now trails the screen. Catch up.
        if count / 2 > lateFrames {
            let drop = count - trimToFrames * 2
            readIndex = (readIndex + drop) % capacity
            count -= drop
        }
        os_unfair_lock_unlock(lock)
    }
}
