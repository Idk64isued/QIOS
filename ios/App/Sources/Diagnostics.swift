import Darwin
import Foundation

/// Counts frames the guest has drawn (read by the sampler, bumped by the display).
enum PerfStats {
    static var frames = 0
}

/// The process's own memory footprint, as Apple's jetsam counts it. Used during firmware preparation to warn when
/// the phone is close to the per-process limit.
enum MemoryStats {
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.phys_footprint) / (1024 * 1024)
    }
}

/// A log file you can send: Files > On My iPhone > Halcyon > lighttouch.log, rewritten every launch.
/// The emulator's own messages (stderr) land in it too, including the vCPU accounting switched on by IT_VCPU_ACCT.
enum LTMLog {
    private static var started = ProcessInfo.processInfo.systemUptime
    /// The memory warning below is said once a session, not every ten seconds.
    private static var warnedMemory = false
    /// The thermal level the last sample saw, so a change can be said out loud at the moment it happens rather
    /// than left for someone to find by comparing two lines ten seconds apart.
    private static var lastThermal: String?
    /// Levels already explained. The transition is always logged; the paragraph saying what the level means is
    /// said the first time it is reached, so a phone that flaps between two levels does not fill the log.
    private static var explainedThermal: Set<String> = []
    /// Whether the memory ceiling has been named yet. Said once, as soon as the machine can say how much RAM it
    /// is emulating.
    private static var saidBudget = false

    static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("lighttouch.log")
    }

    /// The running device's serial console (Emulator.bootConfig), rewritten every boot.
    static var serialURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("serial.log")
    }

    /// The first part of a log that grew past `partLimit` (the boot, kept whole) and the part just before the one
    /// being written now. Reports carry both, so a session that ran long still shows how it started and how it got
    /// to where it is, and no report is ever more than three parts.
    static var startURL: URL { url.deletingLastPathComponent().appendingPathComponent("lighttouch-start.log") }
    static var earlierURL: URL { url.deletingLastPathComponent().appendingPathComponent("lighttouch-earlier.log") }
    /// Update 80's log reached 458 MB (one line repeated eight million times) and could not be sent.
    static let partLimit: UInt64 = 32 * 1024 * 1024

    static func start() {
        started = ProcessInfo.processInfo.systemUptime
        warnedMemory = false
        lastThermal = nil
        explainedThermal = []
        saidBudget = false
        try? FileManager.default.removeItem(at: startURL)
        try? FileManager.default.removeItem(at: earlierURL)
        _ = freopen(url.path, "w", stderr)
        setvbuf(stderr, nil, _IOLBF, 0)
    }

    /// Starts a new part once the log passes `partLimit`: the first full part becomes lighttouch-start.log, later
    /// ones lighttouch-earlier.log (replacing the one before). Called from the sampler every ten seconds.
    static func splitIfLarge() {
        let fm = FileManager.default
        guard let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value,
              size > partLimit else { return }
        let keep = fm.fileExists(atPath: startURL.path) ? earlierURL : startURL
        fflush(stderr)
        try? fm.removeItem(at: keep)
        guard (try? fm.moveItem(at: url, to: keep)) != nil else { return }
        _ = freopen(url.path, "w", stderr)
        setvbuf(stderr, nil, _IOLBF, 0)
        note("log continues from \(keep.lastPathComponent) (each part stops at \(partLimit >> 20) MB)")
    }

    static func note(_ text: String) {
        let t = ProcessInfo.processInfo.systemUptime - started
        fputs("[ltm \(String(format: "%.1f", t))s] \(text)\n", stderr)
    }

    /// CPU seconds this process has used, all threads.
    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6
            + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
    }

    static var thermal: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// What a thermal level does to the emulator, said once when the phone first reaches it. The reason this is
    /// worth a line of its own: throttling and a slowdown in our own code read identically in the numbers except
    /// for one detail -- under throttling the CPU figure stays where it was while the frame rate falls, because the
    /// clock behind that percentage got slower. Without this line the two are indistinguishable in a report.
    private static func thermalMeaning(_ level: String) -> String? {
        switch level {
        case "fair":
            return "the phone is warm. Nothing is held back yet."
        case "serious":
            return "iOS makes the processor slower from here on, so the frame rate falls while the CPU figure in "
                 + "these lines stays where it was: the percentage is of a slower core. It comes back as the phone "
                 + "cools. Taking it off the charger, closing other apps and letting it rest all help; a game that "
                 + "ran well a minute ago and crawls now is usually this and not the game."
        case "critical":
            return "iOS makes the processor much slower and may close the app to protect the phone. Let it cool "
                 + "down before carrying on."
        case "nominal":
            return "the processor runs at full speed again."
        default:
            return nil     // "unknown": a level this version of iOS has and this app does not know
        }
    }

    /// Writes one line every ten seconds: how much CPU the app is using (100% = one core fully busy) and how many
    /// frames per second the guest draws. A slow boot with low CPU means the emulator is waiting, not computing.
    /// `glMemory` is the share of the footprint the GL bridge holds and `guestRAM` the RAM of the device being
    /// emulated, where the emulator can say (QemuRuntime); `codeCacheMB` is the tb-size this boot was given.
    static func sample(while keepGoing: @escaping () -> Bool,
                       glMemory: @escaping () -> Int? = { nil },
                       guestRAM: @escaping () -> Int? = { nil },
                       codeCacheMB: Int = 0) {
        Task.detached {
            var lastCPU = cpuSeconds()
            var lastWall = Date()
            var lastFrames = PerfStats.frames
            while keepGoing() {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                let cpu = cpuSeconds(), now = Date(), frames = PerfStats.frames
                let wall = max(now.timeIntervalSince(lastWall), 0.001)
                let level = thermal
                // Memory too: iOS kills a process that grows past its limit without a word to the process, and a
                // report that does not carry this number cannot tell that apart from any other sudden stop. The
                // GL share beside it, because one total cannot say whether a process that has grown too big is
                // holding textures -- where the cap and eviction are the answer -- or has grown somewhere else,
                // where lowering the cap only makes the guest draw worse. Left out while it reads zero, which is
                // every line before the first app draws anything.
                let gl = glMemory() ?? 0
                note(String(format: "cpu %.0f%% of one core, %.1f frames/s, %d MB%@, thermal %@, low power %@",
                    (cpu - lastCPU) / wall * 100, Double(frames - lastFrames) / wall, MemoryStats.footprintMB(),
                    gl > 0 ? " (gl \(gl) MB)" : "",
                    level, ProcessInfo.processInfo.isLowPowerModeEnabled ? "ON" : "off"))
                // A change of thermal level, at the moment it happens, rather than left for someone to find by
                // comparing two lines. A phone that was already warm when the emulator started gets the same line
                // on its first sample: starting at `serious` is exactly when the explanation is wanted most.
                var change: String?
                if let before = lastThermal {
                    if before != level { change = "thermal: \(before) to \(level)" }
                } else if level != "nominal" {
                    change = "thermal: already \(level) when this run started"
                }
                if var line = change {
                    // Said the first time the phone reaches a level, including the first time it comes back down:
                    // a run that flaps between two levels every ten seconds reports each change but explains
                    // neither twice. A run that starts at nominal never inserts it here, so the recovery line
                    // still gets its sentence the first time there is something to recover from.
                    if explainedThermal.insert(level).inserted, let why = thermalMeaning(level) {
                        line += " -- " + why
                    }
                    note(line)
                }
                lastThermal = level
                // The ceiling, named once, as soon as the machine can say what it is emulating. Six reports read
                // as a memory leak for want of this: the footprint grew 674 MB in a hundred seconds, which is a
                // 512 MB guest's pages being touched one by one and a 256 MB code cache filling, and both stop.
                // Growth toward a number nobody has written down is indistinguishable from growth without end.
                if !saidBudget, let ram = guestRAM(), ram > 0 {
                    saidBudget = true
                    let cache = codeCacheMB > 0 ? " and the code cache \(codeCacheMB) MB" : ""
                    note("memory: the MB above is this whole app, not the guest. The guest's own RAM is \(ram) MB"
                       + cache + ", and the app is charged for each guest page only once the guest touches it -- "
                       + "so the figure climbs through most of a boot and then levels off near the sum of those, "
                       + "the GL objects, and the app itself. Climbing toward that is expected and is not a leak; "
                       + "climbing well past it, or never levelling off, is worth sending in.")
                }
                lastCPU = cpu; lastWall = now; lastFrames = frames
                splitIfLarge()
                // iOS fights a process this size for memory long before it kills it: the frame rate collapses
                // while the processor still runs. Update 84's run sat at 2.07 GB and stuttered to nothing.
                if MemoryStats.footprintMB() >= 1800 && !warnedMemory {
                    warnedMemory = true
                    note("memory: this app is using \(MemoryStats.footprintMB()) MB. iOS starts taking memory back "
                       + "around here, which shows up as stutter or a freeze. Settings \u{25B8} Code cache \u{25B8} 256 MB "
                       + "is the biggest single saving.")
                }
            }
        }
    }
}
