import Foundation

/// Bridge to the QEMU guest agent (contrib/it-agent). The agent runs inside the emulated
/// device and communicates over a cp15 tunnel — no USB or network needed. It can put files,
/// launch apps, read the guest's state, and more. We use it to install IPAs and interact
/// with a jailbroken guest that has /bin/mkdir and shell tools.
///
/// Wire format:  request  = "<uuid> <op> <args>\n<base64 body>"
///               result   = "<id> <status>\n<base64>"
///
/// The C API is resolved lazily from the emulator dylib (it may be absent in older builds).
@MainActor
final class GuestAgent: ObservableObject {
    private let qemu: QemuRuntime

    @Published private(set) var status: AgentStatus = .unknown
    @Published private(set) var version: String = ""
    @Published private(set) var ops: [String] = []
    @Published private(set) var hasShell: Bool = false   // /bin/mkdir exists → jailbroken guest
    @Published private(set) var lastLog: String = ""
    @Published private(set) var isBusy: Bool = false
    /// An app install is running (GuestInstaller.swift).
    @Published var isInstalling: Bool = false
    /// The guest's iPhone OS version (the device's lock file), which decides where an app goes.
    var guestVersion: String?
    /// lt-mkdirs is in the guest for this session.
    var helperReady = false
    /// Set when lt-mkdirs cannot be used on this guest: it could not be written (iOS 7 mounts /usr read-only) or
    /// it is killed the moment it runs (iPhone OS 2 does that, exit 137). Only ever set on a jailbroken guest,
    /// which has a real mkdir and chown to use instead.
    var helperUnusable = false
    /// Whether the check for the guest's own tools has run at least once, so its answer is said once, not hourly.
    private var shellChecked = false
    /// Where lt-mkdirs actually went. Its usual place is on the system volume, which iOS 7 mounts read-only.
    var helperPath = GuestHelperBinary.guestPath
    /// lt-unpack is in the guest (GuestInstaller.ensureUnpacker).
    var unpackReady = false
    /// lt-install is in the guest (GuestInstaller.ensureInstaller).
    var installReady = false
    /// lt-notify is in the guest (GuestInstaller.ensureNotifier).
    var notifyReady = false
    /// Apps this boot has already asked iOS to rebuild its list for. The rebuild takes the app list away for a few
    /// seconds, so it is attempted once per app and never in a loop.
    var rebuildTried: Set<String> = []
    /// The app list has been reported this boot (GuestInstaller.reportAppListOncePerBoot).
    var appListReported = false
    /// The last crash report read off the device (GuestCrashes), so each one is logged once. Kept across boots: an
    /// old report is not news again just because the device restarted.
    var lastCrashSeen: String?
    /// The app that was last seen in front, so a change is said once rather than every few seconds.
    var frontmostSeen: String?
    /// When it came to the front, so an app that goes straight back to the Home screen can be named as such.
    var frontmostSince: Date?
    /// Simulated location (GuestLocation): where this phone last was, what the device was last told this boot,
    /// whether lt-locate is in place, and whether this iOS turned the simulation down (then it isn't tried again
    /// until the next boot).
    var pendingLocation: (latitude: Double, longitude: Double)?
    var locationSent: (latitude: Double, longitude: Double)?
    var locateReady = false
    var locationRefused = false
    /// This device's installd has already turned an app down this boot, so the next install skips it and copies the
    /// app in by hand straight away (GuestInstaller). Cleared when a fresh agent says hello.
    var installdRefuses = false
    /// installd's dyld restriction marker has been looked at this boot (GuestInstallD), so a second refusal
    /// doesn't read and rewrite the same binary again.
    var installdRestrictionTried = false
    /// lt-install failed before it ever called installd this boot (a code in the -2…-8 range: a framework that
    /// wouldn't load, or no path in argv). installd is not the thing that said no, so none of the things that are
    /// worth doing about a refusal \u{2014} rewriting its dyld marker, probing AppSync \u{2014} are worth doing here.
    var installdNeverReached = false
    /// installd's job has been looked at this boot (GuestInstallD), so it is put back once and not every install.
    var installdJobChecked = false
    /// The end of the queue of installs and imports: each waits for the one before it (one at a time, so two never
    /// write into the guest at once).
    var jobTail: Task<Void, Never>?

    /// Runs `work` after every install or import queued before it has finished.
    func oneAtATime<T>(_ work: @escaping @MainActor () async throws -> T) async throws -> T {
        let previous = jobTail
        let job = Task { @MainActor () async throws -> T in
            _ = await previous?.value
            return try await work()
        }
        jobTail = Task { _ = try? await job.value }
        return try await job.value
    }

    enum AgentStatus: String {
        case unknown   = "unknown"
        case absent    = "absent"
        case alive     = "alive"
        case stale     = "stale"
    }

    init(qemu: QemuRuntime) {
        self.qemu = qemu
    }

    // MARK: - C API wrappers (resolved from QemuRuntime)

    private func agentRequest(_ request: String) -> Bool {
        guard let fn = qemu.agentRequest else { return false }
        return request.withCString { fn($0) }
    }

    private func agentCancel(_ id: String) {
        guard let fn = qemu.agentCancel else { return }
        id.withCString { fn($0) }
    }

    private func agentResult() -> String? {
        guard let fn = qemu.agentResult, let freeResult = qemu.agentFreeResult else { return nil }
        guard let ptr = fn() else { return nil }
        let result = String(cString: ptr)
        freeResult(ptr)
        return result
    }

    private func agentStatusRaw() -> Int32 {
        guard let fn = qemu.agentStatus else { return -1 }
        return fn()
    }

    // MARK: - Public operations

    /// Polls the agent status and runs a ping to discover version + ops.
    /// probe() is called every few seconds until the agent answers, so a "not here yet" is only logged once.
    private var loggedAbsent = false

    func probe() async {
        let raw = agentStatusRaw()
        switch raw {
        case 0:
            status = .absent
            if !loggedAbsent { loggedAbsent = true; log("Agent not running in guest yet; still watching") }
            return
        case 1: status = .alive
        case 2: status = .stale; if !loggedAbsent { loggedAbsent = true; log("Agent stale") }; return
        default:
            status = .unknown
            if !loggedAbsent { loggedAbsent = true; log("Agent API not available in this emulator build") }
            return
        }
        loggedAbsent = false

        // Send a ping to get version and supported ops
        let id = UUID().uuidString
        let body = ""  // ping has no body
        let ok = agentRequest("\(id) ping\n\(body)")
        guard ok else { log("ping request failed"); return }

        // Poll for result (up to 5 seconds)
        guard let reply = await pollRaw(id: id, timeout: 5.0) else { log("ping timed out"); return }

        // The body (after the status line) is "it_agent v5\nops ping spawn sync put putpart get ...\n". This used to
        // read the status line as the version, so no op was ever found and every device looked like it had no spawn.
        let lines = (String(data: reply.body, encoding: .utf8) ?? "").components(separatedBy: "\n")
        if let first = lines.first, first.hasPrefix("it_agent") {
            let announced = version != first
            version = first
            if announced { log("Agent: \(first)") }
        }
        if let opsLine = lines.first(where: { $0.hasPrefix("ops ") }) {
            let found = opsLine.dropFirst(4).components(separatedBy: " ").filter { !$0.isEmpty }
            // Written only when it changes. This is the longest line the agent produces and probe() runs every few
            // seconds for the life of the session, so saying it every time filled reports with the same sentence.
            let changed = found != ops
            ops = found
            if changed { log("Ops: \(ops.joined(separator: ", "))") }
        } else if version.hasPrefix("it_agent v1") {
            log("This guest has the first agent, which can only paste. Rebuild the device for app installs.")
        }

        await claimBootIfFresh()
        await lookAround()
    }

    /// Looked at once a session, logged, and nothing else.
    private var lookedAround = false

    /*
     * What is actually on this device at the handful of paths that decide how the network side would have to be
     * built. Written because the alternative was guessing: Purplish gets Weather, Stocks and Maps working on a
     * dead-endpoint iOS by seeding root certificates and standing a server in front of the old hosts, and before
     * any of that is worth writing here it is worth knowing whether this guest keeps those hosts in a file we
     * already know how to write.
     *
     * Four reads, once, all small. The trust store is only sized, never fetched: it is a database and the point
     * is whether it exists, not what is in it.
     */
    private func lookAround() async {
        guard !lookedAround, ops.contains("get") else { return }
        lookedAround = true

        if let hosts = await getFile("/etc/hosts"), let text = String(data: hosts, encoding: .utf8) {
            let real = text.components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.contains("localhost") && !$0.hasPrefix("::1") }
            log("Guest /etc/hosts: \(hosts.count) bytes, \(real.count) entry(ies) beyond localhost")
        } else {
            log("Guest /etc/hosts: not read")
        }

        let geo = "/var/mobile/Library/Caches/GeoServices/networkDefaults.plist"
        if let data = await getFile(geo) {
            if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                let hosts = Self.hostnames(in: plist).sorted()
                log("GeoServices networkDefaults.plist: \(data.count) bytes, keys \(plist.keys.sorted().joined(separator: ", "))")
                if !hosts.isEmpty { log("GeoServices hosts named in it: \(hosts.joined(separator: ", "))") }
            } else {
                log("GeoServices networkDefaults.plist: \(data.count) bytes, not a plist this app can read")
            }
        } else {
            log("GeoServices networkDefaults.plist: not there (or not read)")
        }

        if hasShell {
            for store in ["/private/var/Keychains", "/System/Library/Security/Certificates.bundle/Contents/Resources"] {
                let entries = await listDirectory(store)
                let trust = entries.filter { $0.name.lowercased().contains("trust") || $0.name.hasSuffix(".sqlite3") }
                if !trust.isEmpty {
                    let said = trust.map { "\($0.name) \($0.size)B" }.joined(separator: ", ")
                    log("Trust store in \(store): \(said)")
                }
            }
        }

        for manifest in ["/var/mobile/Media/Downloads/manifest.plist", "/var/mobile/Media/Downloads/manifest"] {
            if let data = await getFile(manifest) {
                log("Downloads manifest \(manifest): \(data.count) bytes")
            }
        }
    }

    /// Every string anywhere in a plist that looks like a host name, for the line above.
    nonisolated static func hostnames(in value: Any) -> Set<String> {
        switch value {
        case let text as String:
            let bare = text.replacingOccurrences(of: "https://", with: "")
                .replacingOccurrences(of: "http://", with: "")
            let host = bare.components(separatedBy: "/").first ?? ""
            let looksLikeAHost = host.contains(".") && !host.contains(" ")
                && host.rangeOfCharacter(from: CharacterSet.letters) != nil
                && host.components(separatedBy: ".").count >= 2
            return looksLikeAHost ? [host] : []
        case let list as [Any]:
            return list.reduce(into: Set<String>()) { $0.formUnion(Self.hostnames(in: $1)) }
        case let dict as [String: Any]:
            return dict.values.reduce(into: Set<String>()) { $0.formUnion(Self.hostnames(in: $1)) }
        default:
            return []
        }
    }

    // MARK: - Connect to iTunes

    /// Where lockdownd keeps the handful of persistent booleans it owns, the brick flag among them.
    private static let dataArk = "/var/root/Library/Lockdown/data_ark.plist"
    /// Posted when the brick flag has just been cleared, so the device can be restarted and the person told why:
    /// it only takes effect on the next boot, and a device still showing "Connect to iTunes" has nothing to lose.
    static let brickFlagCleared = Notification.Name("LightTouchBrickFlagCleared")
    /// How many times this session has written the flag. The repair loop comes round every few seconds, and a
    /// write that didn't stick would otherwise restart the device again, and again, forever. One restart is
    /// allowed; if the flag is still set after it, the second pass says so and leaves the device alone, which is
    /// the difference between a device that is stuck and an app that looks like it is bootlooping the device.
    private var brickFlagWrites = 0
    /// Set once the flag has been read and found already false: nothing more to do on this device, ever.
    private var brickFlagHandled = false

    /// Clears the flag that makes a device sit on "Connect to iTunes" forever, and says whether it changed anything.
    ///
    /// `-BrickState` is not activation: a device can be `Activated` and still be bricked, and this one was. Every
    /// iPod touch leaves the factory bricked and is cleared by the first iTunes handshake over USB. The 1G's recipe
    /// seeds the flag false by hand because that board has no USB at all; the 2G's does not, because the 2G *has*
    /// USB -- and on a phone there is no iTunes at the other end of it, so the flag is never cleared and the device
    /// is unusable. Writing the same false the 1G is given is the same fix, applied a little later.
    ///
    /// Everything else in the dictionary is lockdownd's and is written back untouched: the device's name, its
    /// locale, its activation state. Only the one boolean changes.
    func clearBrickState() async -> Bool {
        if brickFlagHandled { return false }
        guard let data = await getFile(Self.dataArk) else {
            log("Brick flag: couldn\u{2019}t read \(Self.dataArk)")
            return false
        }
        guard var ark = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            log("Brick flag: \(Self.dataArk) isn\u{2019}t a dictionary")
            return false
        }
        guard (ark["-BrickState"] as? Bool) == true else {
            brickFlagHandled = true   // nothing to do on this device; stop reading the file every few seconds
            return false
        }
        if brickFlagWrites > 0 {
            // Written once already this session, and it is back. Either the write never reached the disk or
            // lockdownd rewrote it; restarting again would only do the same thing again.
            brickFlagHandled = true
            log("Brick flag: cleared it once and the device still says it is bricked. Not restarting again \u{2014} "
                + "send this log.")
            return false
        }
        ark["-BrickState"] = false
        // And the other half, which is what keeps it off. The Mac app's lockdown-tz says lockdownd on 2.x sets the
        // flag again at boot "until a paired host sets the time or iTunesHasConnected", and it sets
        // iTunesHasConnected on every legacy iPod (LightTouchServices/Lockdown/lockdown-tz.c). Root-domain keys are
        // stored here as "-Key", like -BrickState itself.
        ark["-iTunesHasConnected"] = true
        guard let out = try? PropertyListSerialization.data(fromPropertyList: ark, format: .binary, options: 0) else {
            return false
        }
        guard await putData(out, guestPath: Self.dataArk, mode: "0600") else {
            log("Brick flag: couldn\u{2019}t write \(Self.dataArk). \(lastLog)")
            return false
        }
        _ = await chown(uid: 0, gid: 0, path: Self.dataArk)
        // The restart that follows is a hard reset: the guest is not asked to shut down, so anything its kernel
        // is still holding in memory is simply gone. A file written a fraction of a second earlier is exactly
        // that -- which is why clearing the flag and restarting left a device that came back bricked, looking for
        // all the world like the fix had done nothing. sync(2) first, and the new value is on the disk the next
        // boot reads. Nothing is counted as an attempt until the flush has happened, so a device whose agent
        // couldn't flush gets another go next time round rather than being given up on.
        if ops.contains("sync"), await sync() == false {
            log("Brick flag: written, but the device wouldn\u{2019}t flush it to storage, so a restart now would "
                + "lose it. Trying again shortly.")
            return false
        }
        // And a moment for the emulated storage to take what the flush handed it.
        try? await Task.sleep(nanoseconds: 500_000_000)
        brickFlagWrites += 1
        log("Brick flag cleared: this device said \u{201C}Connect to iTunes\u{201D} because it was still marked "
            + "bricked. Restarting it: the flag is only read at boot.")
        NotificationCenter.default.post(name: Self.brickFlagCleared, object: nil)
        return true
    }

    /// A file in the guest's /tmp, which a reboot clears.
    private static let bootMarker = "/tmp/.ltm-boot"
    /// Whether this session has decided, without being able to ask /tmp, that it has seen the agent.
    private var assumedBoot = false

    /// Notices a fresh guest boot and forgets everything that was only true of the last one.
    ///
    /// This used to fire on every ping that carried a version line, which was right only because probe() was
    /// called once and then never again: the boot-time repairs got exactly one chance, and a guest that rebooted
    /// (or a SpringBoard restart that took the agent with it) never got them back. probe() now keeps running for
    /// the life of the session, so "a fresh agent said hello" is no longer the same thing as "a fresh boot" --
    /// and clearing installdRefuses on a mere reconnect would make the next install pay for a refusal twice.
    /// /tmp answers it properly: a reboot empties it, so the marker's absence is a new boot and nothing else.
    private func claimBootIfFresh() async {
        guard ops.contains("get"), ops.contains("put") || ops.contains("putpart") else {
            // An agent too old to write files; fall back to once per session, which is what this was before.
            if assumedBoot { return }
            assumedBoot = true
            forgetLastBoot()
            return
        }
        /*
         * Ask more than once, because getFile cannot tell "there is no such file" from "the agent did not
         * answer", and this runs at the exact moment the agent is least likely to answer: just after it
         * reconnected. A SpringBoard restart -- which every install causes, and which a game crashing hard can
         * cause -- takes the agent with it, so one failed read there was being read as a reboot and everything
         * learned about this boot was thrown away. Update 91's log caught it: the marker was rewritten at 213 s
         * while the game that had been in front at 206 s was still in front at 215 s. Nothing had restarted but
         * the agent.
         *
         * A device that really did reboot has no marker, so every attempt fails and this still reaches the right
         * answer a few seconds later.
         */
        for attempt in 0..<3 {
            if await getFile(Self.bootMarker) != nil { return }
            if attempt < 2 { try? await Task.sleep(nanoseconds: 2_000_000_000) }
        }
        log("the device restarted: its /tmp is empty, so what was learned about the last boot no longer applies")
        forgetLastBoot()
        _ = await putData(Data("light touch\n".utf8), guestPath: Self.bootMarker)
    }

    /// /tmp went with the reboot, so whatever was copied there is gone, and every "this device already said no
    /// once this boot" marker belongs to a boot that is over.
    private func forgetLastBoot() {
        toolsInPlace.removeAll()
        notifyReady = false
        rebuildTried.removeAll()
        appListReported = false
        installReady = false
        installdRefuses = false
        installdRestrictionTried = false
        installdNeverReached = false
        installdJobChecked = false
        frontmostSeen = nil         // a new boot starts at SpringBoard again; say what comes to the front first
        frontmostSince = nil
        locateReady = false
        locationSent = nil          // locationd forgets a simulated location at a restart: tell the new boot
        locationRefused = false
    }

    /// Guest tools already copied into the running device, by name. Cleared when a fresh agent says hello.
    private var toolsInPlace: Set<String> = []

    /// Copies a guest tool to a fixed path, once per boot, and gives back that path.
    ///
    /// Importing a batch used to copy itmedia (or itphoto) in again for every single song or photo and delete it
    /// afterwards — an upload and two round trips per item, on top of the item itself. That is most of why a long
    /// import sat on one item looking stuck.
    func ensureGuestTool(_ name: String) async throws -> String {
        let path = "/tmp/ltm-" + name
        if toolsInPlace.contains(name) { return path }
        guard let tool = MacFiles.guestTool(name) else {
            throw InstallFailure(message: "The guest tools have no \(name). Get the Mac files again (Add device \u{203A} Mac files).")
        }
        guard await putFile(localURL: tool, guestPath: path, mode: "0755") else {
            throw InstallFailure(message: "Couldn\u{2019}t put \(name) into the device. \(lastLog)")
        }
        toolsInPlace.insert(name)
        return path
    }

    /// Forgets a copied tool, so the next import puts it back. For when running it fails: the likeliest reason is
    /// that it is no longer there.
    func forgetGuestTool(_ name: String) { toolsInPlace.remove(name) }

    /// The largest body one request can carry: the emulator's IT_AGENT_REQUEST_MAX (256 KiB) less room for the
    /// request line, and base64 expands by four bytes for every three.
    private static let chunkSize = 256 * 1024 - 4097

    /// How many putpart requests are kept in the emulator's queue at once.
    ///
    /// This is where "copying anything takes ages" came from. The guest's daemon polls for work, and when it finds
    /// none it sleeps a quarter of a second before asking again. Sending one chunk, waiting for its reply, and only
    /// then sending the next meant the queue was empty every single time the daemon looked: each 252 KiB chunk cost
    /// its own transfer plus most of that sleep, which pinned every copy — a song, a photo, a 36 MB app bundle — at
    /// about a megabyte a second no matter how fast the link underneath was.
    ///
    /// Keeping a few chunks queued ahead means the daemon always has the next one waiting the moment it finishes the
    /// last, and never sleeps mid-file. The emulator's queue holds 16 items in all (IT_AGENT_QUEUE_MAX, shared with
    /// finished results and with whatever else is talking to the agent), so four leaves plenty of room. The agent
    /// takes one item at a time from the head of that queue, so the chunks still land in the order they were sent.
    private static let putDepth = 4

    /// Put a file into the guest filesystem.
    /// For files over one chunk, uses putpart, a few chunks in flight at a time.
    func putFile(localURL: URL, guestPath: String, mode: String = "0644",
                 progress: ((Int, Int) -> Void)? = nil) async -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: localURL),
            let total = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.intValue
        else {
            log("Cannot read \(localURL.lastPathComponent)"); return false
        }
        defer { try? handle.close() }
        isBusy = true
        defer { isBusy = false }

        let chunkSize = Self.chunkSize

        if total <= chunkSize {
            let data = (try? handle.readToEnd()) ?? Data()
            let id = UUID().uuidString
            let b64 = data.base64EncodedString()
            let ok = agentRequest("\(id) put \(guestPath) \(mode)\n\(b64)")
            guard ok else { log("put request failed"); return false }
            guard let result = await pollResult(id: id, timeout: 30.0) else {
                log("put timed out"); return false
            }
            let success = Self.succeeded(result)
            log(success ? "Put \(guestPath) ok (\(data.count) bytes)" : "Put failed: \(Self.failureText(result))")
            return success
        }

        // Multi-part put, pipelined. `sending` holds the chunks the emulator has taken but not yet answered, oldest
        // first; the loop tops it up to putDepth, then waits for the oldest to come back.
        var sending: [(id: String, end: Int)] = []
        var offset = 0           // the next byte to read
        var done = 0             // bytes the guest has confirmed written
        var announced = 0        // bytes at the last log line
        let step = 4 << 20       // how often the log says where the copy is

        func submit() -> Bool? {
            guard offset < total else { return nil }   // nothing left to send
            let end = min(offset + chunkSize, total)
            guard let chunk = try? handle.read(upToCount: end - offset), chunk.count == end - offset else {
                log("Could not read \(localURL.lastPathComponent) at \(offset)")
                return false
            }
            let id = UUID().uuidString
            let line = "\(id) putpart \(offset) \(end >= total ? 1 : 0) \(mode) \(guestPath)\n"
            guard agentRequest(line + chunk.base64EncodedString()) else { return false }
            sending.append((id, end))
            offset = end
            return true
        }

        while done < total {
            // Fill the queue. A refused request means the emulator's queue is full, not an error: wait for the
            // oldest reply to make room and try again next time round.
            while sending.count < Self.putDepth {
                guard let accepted = submit() else { break }
                if !accepted {
                    guard !sending.isEmpty else {
                        log("putpart failed at offset \(offset): the device wouldn\u{2019}t take it")
                        return false
                    }
                    break
                }
            }
            guard !sending.isEmpty else { break }
            let oldest = sending.removeFirst()
            guard let result = await pollResult(id: oldest.id, timeout: 60.0) else {
                log("putpart timed out at offset \(oldest.end)"); return false
            }
            guard Self.succeeded(result) else {
                log("putpart failed at \(oldest.end): \(Self.failureText(result))"); return false
            }
            done = oldest.end
            progress?(done, total)
            // One line every few megabytes. A line per chunk filled the log with hundreds of near-identical
            // "Uploaded" lines for one app, and each of them was a main-actor write while the copy was running.
            if done - announced >= step || done >= total {
                announced = done
                log("Uploaded \(done)/\(total) bytes")
            }
        }
        guard done == total else {
            log("putpart stopped at \(done)/\(total) bytes"); return false
        }
        log("Put \(guestPath) ok (\(total) bytes, multi-part)")
        return true
    }

    /// Put bytes into the guest filesystem (through a temporary file, so large ones go in parts too).
    func putData(_ data: Data, guestPath: String, mode: String = "0644") async -> Bool {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ltm-put-\(UUID().uuidString)")
        guard (try? data.write(to: temp)) != nil else { return false }
        defer { try? FileManager.default.removeItem(at: temp) }
        return await putFile(localURL: temp, guestPath: guestPath, mode: mode)
    }

    /// Any agent op by its request line ("cadebug 4 4"), with an optional body: its status (negative = -errno) and
    /// reply body, or nil when the agent didn't answer.
    func request(_ line: String, body: Data = Data(), timeout: TimeInterval = 10) async -> (status: Int, body: Data)? {
        let id = UUID().uuidString
        guard agentRequest("\(id) \(line)\n\(body.isEmpty ? "" : body.base64EncodedString())"),
            let reply = await pollRaw(id: id, timeout: timeout)
        else { return nil }
        return (reply.status ?? -1, reply.body)
    }

    /// Spawn a command in the guest. Returns its stdout+stderr, or nil when it could not be started.
    func spawn(argv: [String]) async -> Data? {
        guard let r = await run(argv) else { return nil }
        return r.status < 0 ? nil : r.output
    }

    /// Spawn a command in the guest: its exit status (negative = it never ran: -errno) and its stdout+stderr.
    /// The agent's spawn has no shell; argv[0] has to be an absolute path.
    func run(_ argv: [String], timeout: TimeInterval = 60) async -> (status: Int, output: Data)? {
        let id = UUID().uuidString
        let argStr = argv.joined(separator: "\0") + "\0"
        let b64 = Data(argStr.utf8).base64EncodedString()
        guard agentRequest("\(id) spawn\n\(b64)") else { log("spawn request failed"); return nil }
        guard let reply = await pollRaw(id: id, timeout: timeout) else {
            log("spawn \(argv.first ?? "") timed out"); return nil
        }
        return (reply.status ?? -1, reply.body)
    }

    /// A file from the guest (any size: `get` up to 1 MiB, then `getrange` in pieces). nil if it isn't there.
    func getFile(_ path: String) async -> Data? {
        let id = UUID().uuidString
        guard agentRequest("\(id) get \(path)\n") else { return nil }
        guard let reply = await pollRaw(id: id, timeout: 30) else { return nil }
        if reply.status == 0 { return reply.body }
        guard reply.status == -27 /* EFBIG */ else { return nil }
        var out = Data()
        let piece = 512 * 1024
        while true {
            let rid = UUID().uuidString
            guard agentRequest("\(rid) getrange \(out.count) \(piece) \(path)\n"),
                let part = await pollRaw(id: rid, timeout: 30), part.status == 0
            else { return nil }
            out.append(part.body)
            if part.body.count < piece { return out }
        }
    }

    /// The frontmost app's interface orientation in degrees (0, 90, 180, -90), or nil where the agent can't tell
    /// (it knows SpringBoard's ABI on 3.1.3 only).
    func orientation() async -> Int? {
        guard ops.contains("orientation") else { return nil }
        let id = UUID().uuidString
        guard agentRequest("\(id) orientation\n"), let reply = await pollRaw(id: id, timeout: 2), reply.status == 0
        else { return nil }
        return Int((String(data: reply.body, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Says in the log which app came to the front, whenever that changes.
    ///
    /// The agent has answered `frontmost` all along and nothing ever asked it, so every report left the single
    /// most useful fact out: which game was on screen when the thing being reported happened. Working that out
    /// meant asking, and an answer that costs a round trip is an answer the person pays for.
    func reportFrontmost() async {
        guard ops.contains("frontmost") else { return }
        let id = UUID().uuidString
        guard agentRequest("\(id) frontmost\n"), let reply = await pollRaw(id: id, timeout: 2), reply.status == 0
        else { return }
        let name = (String(data: reply.body, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != frontmostSeen else { return }
        /*
         * An app that is replaced by the Home screen within half a minute of reaching the front did not get
         * closed by anyone: it ended. That is what a crash looks like from out here, and it is worth saying
         * plainly, because the device writes a crash report only sometimes and the frontmost poll is the only
         * other witness.
         */
        let home = "com.apple.springboard"
        if let previous = frontmostSeen, let since = frontmostSince,
           previous.lowercased() != home, name.lowercased() == home {
            let seconds = Date().timeIntervalSince(since)
            if seconds < 30 {
                log(String(format: "%@ went back to the Home screen after %.0f s \u{2014} it ended on its own "
                           + "(a crash looks like this from here)", previous, seconds))
            }
        }
        frontmostSeen = name
        frontmostSince = Date()
        log("in front: \(name)")
        await MainActor.run { DeviceControls.shared?.frontAppChanged(to: name) }
    }

    /// sync(2) in the guest: what it has written reaches its storage, so a kill now leaves a consistent disk.
    @discardableResult
    func sync() async -> Bool {
        guard ops.contains("sync") else { return false }
        let id = UUID().uuidString
        guard agentRequest("\(id) sync\n"), let reply = await pollRaw(id: id, timeout: 10) else { return false }
        return reply.status == 0
    }

    /// Launch a bundle id in the guest.
    func launchApp(bundleID: String) async -> Bool {
        let id = UUID().uuidString
        let ok = agentRequest("\(id) launch \(bundleID)\n")
        guard ok else { log("launch request failed"); return false }
        guard let result = await pollResult(id: id, timeout: 10.0) else {
            log("launch timed out"); return false
        }
        let success = Self.succeeded(result)
        log(success ? "Launched \(bundleID)" : "Launch failed: \(result)")
        return success
    }

    /// Change file ownership in the guest.
    func chown(uid: Int, gid: Int, path: String) async -> Bool {
        let id = UUID().uuidString
        let ok = agentRequest("\(id) chown \(uid) \(gid) \(path)\n")
        guard ok else { return false }
        guard let result = await pollResult(id: id, timeout: 10.0) else { return false }
        return Self.succeeded(result)
    }

    // MARK: - Typing (hardware keyboard bridge)

    /// Type Unicode text into whatever text field has focus in the guest. One `type` request per burst.
    @discardableResult
    func typeText(_ text: String) async -> Bool {
        guard !text.isEmpty else { return true }
        let id = UUID().uuidString
        let encoded = Data(text.utf8).base64EncodedString()
        guard agentRequest("\(id) type\n\(encoded)") else { return false }
        return await pollResult(id: id, timeout: 5.0) != nil
    }

    /// Delete one character in the guest's focused text field.
    @discardableResult
    func backspace() async -> Bool {
        let id = UUID().uuidString
        guard agentRequest("\(id) backspace\n") else { return false }
        return await pollResult(id: id, timeout: 5.0) != nil
    }

    // MARK: - Apps

    struct GuestApp: Identifiable, Hashable {
        let bundleID: String
        let name: String
        let path: String
        var id: String { bundleID.isEmpty ? path : bundleID }
    }

    /// Lists the user apps on the guest (/Applications under 501, roughly). Returns an empty list if the agent
    /// doesn't give us a shell: `/Applications` is on the system volume on 1.x–4.x, we read it via `spawn ls`.
    func listApps() async -> [GuestApp] {
        guard hasShell else { return [] }
        guard let listing = await spawn(argv: ["/bin/ls", "-1", "/Applications"]),
            let text = String(data: listing, encoding: .utf8)
        else { return [] }
        let names = text.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasSuffix(".app") }
        var out: [GuestApp] = []
        for name in names {
            let path = "/Applications/\(name)"
            // Info.plist's CFBundleIdentifier (+ CFBundleDisplayName / CFBundleName) if the shell can read the plist.
            var bundleID = ""
            var display = (name as NSString).deletingPathExtension
            if let plist = await spawn(argv: ["/usr/libexec/PlistBuddy", "-c", "Print :CFBundleIdentifier", "\(path)/Info.plist"]),
                let text = String(data: plist, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                !text.isEmpty, !text.lowercased().contains("error")
            {
                bundleID = text
            }
            if let plist = await spawn(argv: ["/usr/libexec/PlistBuddy", "-c", "Print :CFBundleDisplayName", "\(path)/Info.plist"]),
                let text = String(data: plist, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                !text.isEmpty, !text.lowercased().contains("error")
            {
                display = text
            }
            out.append(GuestApp(bundleID: bundleID, name: display, path: path))
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Removes an installed app folder from /Applications (jailbroken only).
    @discardableResult
    func removeApp(at path: String) async -> Bool {
        guard hasShell else { return false }
        guard let out = await spawn(argv: ["/bin/rm", "-rf", path]) else { return false }
        // `rm -rf` prints nothing on success.
        return out.isEmpty
    }

    // MARK: - Files

    struct GuestFile: Identifiable, Hashable {
        let name: String
        let isDirectory: Bool
        let size: Int64
        var id: String { name + (isDirectory ? "/" : "") }
    }

    /// Lists a directory on the guest with `spawn ls -lA`. Requires shell tools.
    func listDirectory(_ path: String) async -> [GuestFile] {
        guard hasShell else { return [] }
        guard let out = await spawn(argv: ["/bin/ls", "-lAp", path]),
            let text = String(data: out, encoding: .utf8)
        else { return [] }
        var files: [GuestFile] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            // `total 123` or `ls: cannot access...`
            guard parts.count >= 9, let first = parts.first?.first, "-dlbcps".contains(first) else { continue }
            let size = Int64(parts[4]) ?? 0
            let name = parts.dropFirst(8).joined(separator: " ")
            if name.isEmpty { continue }
            let trimmed = name.hasSuffix("/") ? String(name.dropLast()) : name
            files.append(GuestFile(name: trimmed, isDirectory: first == "d" || name.hasSuffix("/"), size: size))
        }
        return files.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// Delete a file in the guest.
    func unlink(path: String) async -> Bool {
        let id = UUID().uuidString
        let ok = agentRequest("\(id) unlink \(path)\n")
        guard ok else { return false }
        guard let result = await pollResult(id: id, timeout: 10.0) else { return false }
        return Self.succeeded(result)
    }

    /// Check whether /bin/mkdir exists (rough proxy for jailbroken with shell tools).
    func checkShellCapabilities() async {
        // Try to spawn /bin/ls /bin/mkdir — if it works, we have shell tools
        guard ops.contains("spawn") else {
            hasShell = false
            log("Agent has no spawn op — cannot check for shell tools")
            return
        }

        if let result = await spawn(argv: ["/bin/ls", "/bin/mkdir"]) {
            let output = String(data: result, encoding: .utf8) ?? ""
            let found = output.contains("mkdir")
            // Said when it changes, not on every pass round the repair loop: the answer is the same all session.
            if found != hasShell || !shellChecked {
                log(found ? "Guest has /bin/mkdir (jailbroken)" : "No /bin/mkdir")
            }
            hasShell = found
            shellChecked = true
        } else {
            if hasShell || !shellChecked { log("Could not check for shell tools") }
            hasShell = false
            shellChecked = true
        }
    }

    // MARK: - IPA install: GuestInstaller.swift (no jailbreak needed)

    // MARK: - Internals

    /// The agent's status line, as its README defines it: 0 is success, a negative number is -errno, anything
    /// else is a child's exit status. Everything here used to look for the words "ok" or "put", which the agent
    /// never sends — so a perfectly good upload came back as "putpart error: 0" and the install gave up.
    static func succeeded(_ result: String) -> Bool {
        let status = (result.components(separatedBy: "\n").first ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let code = Int(status) { return code == 0 }
        return status.hasPrefix("ok")
    }

    /// What went wrong, for the log: the errno where there is one.
    static func failureText(_ result: String) -> String {
        let status = (result.components(separatedBy: "\n").first ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let code = Int(status), code < 0 { return "error \(-code) (\(String(cString: strerror(Int32(-code)))))" }
        return status.isEmpty ? "no answer" : status
    }

    /// Results that arrived for other requests while one was being waited for. `agent-result` hands out whichever
    /// result is ready, so without this a second caller (orientation polling during an install) lost the first one's.
    private var mailbox: [String: (status: Int?, statusText: String, body: Data)] = [:]

    /// Waits for the result of request `id`: its status (the agent's number when it is one) and its decoded body.
    private func pollRaw(id: String, timeout: TimeInterval) async -> (status: Int?, statusText: String, body: Data)? {
        let deadline = Date().addingTimeInterval(timeout)
        var spins = 0
        while Date() < deadline {
            if let mine = mailbox.removeValue(forKey: id) { return mine }
            while let raw = agentResult() {
                // "<id> <status>\n<base64 body>"
                let newline = raw.firstIndex(of: "\n") ?? raw.endIndex
                let header = raw[..<newline].split(separator: " ", maxSplits: 1).map(String.init)
                guard header.count >= 1 else { continue }
                let statusText = header.count > 1 ? header[1].trimmingCharacters(in: .whitespaces) : ""
                let bodyText = newline < raw.endIndex ? String(raw[raw.index(after: newline)...]) : ""
                let body = Data(base64Encoded: bodyText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? Data()
                let entry = (status: Int(statusText), statusText: statusText, body: body)
                if header[0] == id { return entry }
                if mailbox.count < 64 { mailbox[header[0]] = entry }
            }
            // A reply that is already on its way arrives within a few milliseconds, and a copy is hundreds of round
            // trips, so look often at first and back off once it is clear this one is going to take a while.
            spins += 1
            try? await Task.sleep(nanoseconds: spins < 40 ? 5_000_000 : 20_000_000)
        }
        agentCancel(id)
        return nil
    }

    /// The status line and the body as text, for the callers that only check `succeeded`.
    private func pollResult(id: String, timeout: TimeInterval) async -> String? {
        guard let r = await pollRaw(id: id, timeout: timeout) else { return nil }
        let text = String(data: r.body, encoding: .utf8) ?? ""
        return text.isEmpty ? r.statusText : r.statusText + "\n" + text
    }

    func log(_ message: String) {
        lastLog = message
        LTMLog.note("[agent] \(message)")
    }
}
