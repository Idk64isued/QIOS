import Foundation
import ZIPFoundation

/// Installs an .ipa on a stock guest — no jailbreak, no USB pairing — through the guest agent.
///
/// The Mac app installs over USB (lockdown, AFC, installation_proxy), which on a stock device needs a paired, SSL
/// session this app can't open yet. The agent, though, runs as root inside the guest and can write any file; what a
/// stock image lacks is a way to make folders. So the app brings one: lt-mkdirs (ios/guest-helper), a 456-byte static
/// armv6 program that makes folders and sets their owner. With it the install is done the way installd would leave it:
///
///  - iPhone OS 2 and 3: a container /var/mobile/Applications/<UUID>/ (Documents, Library, tmp, Foo.app) owned by
///    mobile, and the app's entry in MobileInstallation's cache, which SpringBoard and installd list apps from.
///  - iPhone OS 1: Foo.app in /Applications, which SpringBoard scans at start.
///
/// then SpringBoard restarts and shows the icon. Every prepared device boots with cs_enforcement_disable=1 and
/// amfi_allow_any_signature=1, so a decrypted app runs with whatever signature it has.
extension GuestAgent {
    struct InstallFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct InstalledApp {
        let name: String
        let bundleID: String
        let path: String
        let needsRestart: Bool
    }

    static let installationCache = "/var/mobile/Library/Caches/com.apple.mobile.installation.plist"
    /// SpringBoard's own record of which icons sit on which page. Only SpringBoard writes it.
    static let iconState = "/var/mobile/Library/SpringBoard/IconState.plist"

    /// Unpacks `ipa` here, copies its app into the guest, registers it and restarts SpringBoard.
    func installApp(ipa: URL, progress: @escaping (Double, String) -> Void) async throws -> InstalledApp {
        if isInstalling { progress(0, "Waiting for the install before it\u{2026}") }
        return try await oneAtATime { try await self.installAppNow(ipa: ipa, progress: progress) }
    }

    private func installAppNow(ipa: URL, progress: @escaping (Double, String) -> Void) async throws -> InstalledApp {
        guard status == .alive else { throw InstallFailure(message: "The device\u{2019}s agent isn\u{2019}t running yet. Give it a minute after the Home screen appears.") }
        guard ops.contains("spawn"), ops.contains("chown"), ops.contains("put") || ops.contains("putpart") else {
            throw InstallFailure(message: "This device\u{2019}s guest tools are too old to install apps (agent \(version.isEmpty ? "unknown" : version)). Rebuild the device to update them.")
        }
        isInstalling = true
        defer { isInstalling = false }
        let major = Int((guestVersion ?? "3").prefix { $0 != "." }) ?? 3

        // 1. Unpack and read the app.
        progress(0.02, "Unpacking\u{2026}")
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("install-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let bundle = try await Task.detached(priority: .userInitiated) { () -> URL in
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            try FileManager.default.unzipItem(at: ipa, to: work)
            let payload = work.appendingPathComponent("Payload", isDirectory: true)
            let apps = (try? FileManager.default.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)) ?? []
            guard let app = apps.first(where: { $0.pathExtension == "app" }) else {
                throw InstallFailure(message: "There is no app inside this .ipa (no Payload/*.app).")
            }
            return app.resolvingSymlinksInPath()
        }.value
        // The App Store's own copy of the app's icon, beside Payload in most .ipa files, as a PNG with no
        // extension. The last resort for a bundle whose icons live in an asset catalog no iOS here can read.
        let artwork: URL? = ["iTunesArtwork@2x", "iTunesArtwork"]
            .map { work.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }

        let infoData = try Data(contentsOf: bundle.appendingPathComponent("Info.plist"))
        guard var info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
            let bundleID = info["CFBundleIdentifier"] as? String, !bundleID.isEmpty
        else { throw InstallFailure(message: "The app\u{2019}s Info.plist has no bundle identifier.") }
        let executable = info["CFBundleExecutable"] as? String ?? ""
        let appName = bundle.lastPathComponent
        let display = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String ?? (appName as NSString).deletingPathExtension

        // 1a. Whether this device can run it at all. Nothing stops an install here -- the app goes in either way --
        // but an app built only for a newer CPU, or that asks for hardware or an iOS this device doesn't have, quits
        // the instant it opens, and iOS writes no crash report when the CPU is the reason. Say so now.
        let slices = Self.binarySlices(bundle.appendingPathComponent(executable))
        let needs: [String] = {
            if let list = info["UIRequiredDeviceCapabilities"] as? [String] { return list }
            if let dict = info["UIRequiredDeviceCapabilities"] as? [String: Any] {
                return dict.compactMap { key, value in (value as? Bool) == false ? nil : key }.sorted()
            }
            return []
        }()
        log("\(display): code for " + (slices.isEmpty ? "an unknown CPU" : slices.joined(separator: ", "))
            + "; needs iOS " + (info["MinimumOSVersion"] as? String ?? "?")
            + (needs.isEmpty ? "" : "; requires " + needs.joined(separator: ", ")))
        if !slices.isEmpty, !slices.contains(where: { ["armv6", "armv7"].contains($0) }) {
            log("\(display) has no armv7 or armv6 code, which is all the emulated iPhones and iPods run: it will quit "
                + "as soon as it opens. It needs a device with a newer CPU (armv7s is the iPhone 5).")
        }
        if let minimum = info["MinimumOSVersion"] as? String, let have = guestVersion,
            minimum.compare(have, options: .numeric) == .orderedDescending
        {
            log("\(display) needs iOS \(minimum) and this device runs \(have): it is likely to quit as soon as it opens.")
        }
        // 1b. A signature that no longer describes the code, which is what a decrypted App Store app carries.
        // The kernel hashes each page the first time it is touched and refuses one that doesn't match, whatever
        // the boot arguments told AMFI, so such an app is killed before main() and SpringBoard says only
        // "cannot be opened". Signing it again over the code as it actually is puts the binary in the one state
        // that kernel accepts. Only iPhone OS 2 needs this -- 3 and later take cs_enforcement_disable=1 and run
        // a mismatched binary regardless -- so later devices get the finding in the log and nothing else. A
        // signature that still matches is left exactly as it is, entitlements and all, on every version.
        // (GuestCodeSignature.swift has the whole story.)
        let signatures = await Task.detached(priority: .userInitiated) { [bundle, major] in
            Self.mendSignatures(in: bundle, major: major)
        }.value
        for line in signatures { log(line) }

        guard !appName.contains("\n") else { throw InstallFailure(message: "The app\u{2019}s name has a line break in it.") }
        if let minimum = info["MinimumOSVersion"] as? String, let need = Int(minimum.prefix { $0 != "." }), need > major {
            log("\(display) asks for iPhone OS \(minimum); this device runs \(guestVersion ?? "?"). Installing anyway.")
        }
        // Every icon the bundle names, newest form first: CFBundleIcons is iOS 5 and up, CFBundleIconFiles is
        // iPhone OS 3.2 and up, CFBundleIconFile is the original. Used to give the icon a classic name (step 5b)
        // and to say in the log what was declared against what landed (step 8).
        var declaredIcons: [String] = []
        if let icons = info["CFBundleIcons"] as? [String: Any],
            let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
            let files = primary["CFBundleIconFiles"] as? [String] { declaredIcons += files }
        if let files = info["CFBundleIconFiles"] as? [String] { declaredIcons += files }
        if let one = info["CFBundleIconFile"] as? String { declaredIcons.append(one) }
        declaredIcons = declaredIcons.filter { !$0.isEmpty }
        // The Home screen's install icon: the agent's dlicon, which is what actually draws it.
        //
        // installd does NOT put one up by itself. The Mac app raises its own on every install and says so where it
        // cannot -- "without it (the iPad, a v1 agent) installd shows no icon and nothing is lost"
        // (AppInstallPipeline.swift) -- so the dimmed icon that fills as it goes is the host's doing, not
        // SpringBoard's. This app had stopped raising it on iOS 4 and later, which is why installs there show
        // nothing at all.
        let safe = bundleID.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }
        let placeholder = "qemu-install-" + safe
        var raised = false
        // Settled here because it decides whether raising one is safe: see below.
        let minorVersion = Int((guestVersion ?? "0.0").split(separator: ".").dropFirst().first ?? "0") ?? 0
        // iPhone OS 2.1 and later, and iOS 3.1 and later, behind the one setting. The gate used to stop at 3.1 for
        // a reason that no longer holds: lt-install was linked with LC_DYLD_INFO_ONLY, which arrived with iPhone OS
        // 3.1, so below that dyld refused to load it at all ("dyld: unknown required load command 0x80000022", 2.2.1,
        // 10.4.2's Control 2). It is classic-linked now and every dyld these devices ship reads it, so the helper
        // loads on 2.x and the route it opens is available there too. AppSync is the other half and it is already
        // present: the Mac app's catalog bakes it into the iPod touch 2G from 2.1.1, which is that device's first
        // release. A device prepared without it -- the original iPhone, the first iPod touch -- has installd refuse,
        // and the hand-written path below runs exactly as it always has.
        let olderSystem = ((major == 2 && minorVersion >= 1) || (major == 3 && minorVersion >= 1))
            && UserDefaults.standard.bool(forKey: "installdOnThree")
        let tryingInstalld = (olderSystem || major >= 4) && major < 6 && ops.contains("spawn") && !installdRefuses

        /// Puts the icon up, and is awaited rather than fired off: the add and the cancel are two independent agent
        /// requests, and a fast failure below could otherwise run the cancel before the add had landed, leaving an
        /// icon on the Home screen with nothing coming to replace it.
        func raisePlaceholder() async {
            guard !raised, ops.contains("dlicon") else { return }
            let add = await request("dlicon add \(placeholder)" + (safe == bundleID ? " \(bundleID)" : ""))
            raised = add?.status == 0
            if !raised {
                log("Home screen: this device would not take an install icon, so nothing marks the install")
            }
        }

        if ops.contains("dlicon") {
            // Installs before update 52 tagged the placeholder with the bundle ID itself; one of those left standing
            // shadows the app's real icon (a white box, sometimes with a stuck badge), so it goes first.
            _ = await request("dlicon cancel \(placeholder)")
            if safe == bundleID { _ = await request("dlicon cancel \(bundleID)") }
        }
        if tryingInstalld || major <= 3 {
            // Raised wherever something will finish the install properly. On iOS 4 and 5 an app written in by hand
            // used to keep the placeholder's blank white icon for good -- Doodle Jump on 4, Subway Surfers and
            // Netflix on 5 -- because nothing told SpringBoard the download had finished. installd does tell it, so
            // on the route it takes the icon is safe; the hand-written fallback below takes it down itself.
            await raisePlaceholder()
        }
        defer {
            if raised { Task { @MainActor in _ = await self.request("dlicon cancel \(placeholder)") } }
        }

        // 1b. iOS 4 and up: the device's own installer, which is how the Mac app installs and how iTunes did.
        //
        // Everything from step 2 on writes the app in by hand: its folders, its files, and an entry in the app list
        // (or, on 5 and 6, the app list rebuilt from disk). That got apps listed, but on iOS 4 and 5 their icons stayed
        // blank through every fix aimed at them, with the icon files present, readable and uncached, and the app list
        // rebuilt by iOS itself. Upstream never does any of this: "User applications are installed after boot by
        // native MobileInstallation" (FirmwareKit's README), with AppSync baked into installd by preparation so an
        // unsigned app is accepted, which every iOS 4-capable recipe does (appsync: true). So the .ipa goes to installd
        // through lt-install, and installd unpacks, places and registers the app and tells SpringBoard, which draws
        // the icon as it does for any other app. The hand-written path stays below for iOS 2 and 3, where it has
        // always worked, and as the fallback when installd refuses (a device prepared without AppSync, say).
        //
        // Not on iOS 6. There installd has refused every app this way (-1, whatever it was given), and Update 55 —
        // which never asked it — installed eBay on that same device on 22 Nov 2026 with the sequence in step 6 below:
        // "iOS rebuilt its app list with eBay in it", and every earlier app came back with it. That is the route.
        // And, behind a setting, iPhone OS 2.1 and later: the Mac app's catalog bakes AppSync into the iPod touch 2G
        // from 2.1.1 and into the iPhone 3G, 3GS and iPad from 3.x -- not only "iOS 4-capable recipes", as this used
        // to say. This said "from 3.1" because lt-install carried LC_DYLD_INFO_ONLY and no dyld before 3.1 would load
        // it; 10.4.2 made the helpers classic-linked, which every dyld from 1.x reads, so that floor is gone.
        //
        // Which matters most on iPhone OS 2, because there the hand-written path is all there has ever been, and what
        // it cannot do is register an app with the system that owns the registry. That is the same gap that left iOS
        // 4 and 5 with blank icons for apps written in by hand, and installd is what closed it there.
        if tryingInstalld {
            if let installed = try await installThroughInstalld(
                ipa: ipa, bundleID: bundleID, display: display, progress: progress)
            {
                return InstalledApp(name: display, bundleID: bundleID, path: installed, needsRestart: false)
            }
            // installd turned it down. Update 63's report showed AppSync present on the device and named in
            // installd's job, which rules out the explanation this code carried for four updates and points at
            // dyld dropping the insertion instead. If that is what happened, it is fixable here and now, so the
            // marker is renamed and installd gets one more chance before the app is copied in by hand.
            // This used to stop at iOS 4, on the reasoning that upstream only renames the marker from iOS 8 and
            // older installds would not carry it. That reasoning already failed once -- the marker was there on an
            // iOS 6 device -- and on iPhone OS 2 it had never been tested at all, because nothing could reach
            // installd there until 10.4.4. It can now: 2.2.1 answered with the whole staging sequence and then
            // `Error = ApplicationVerificationFailed`, which is installd refusing a signature it has no AppSync to
            // accept. Whether dyld dropped that insertion is exactly what this looks at, and looking costs nothing:
            // a device without the marker is reported and left alone.
            if major >= 2, installdRefuses, !installdRestrictionTried, !installdNeverReached {
                installdRestrictionTried = true
                if await fixInstalldRestriction() {
                    installdRefuses = false
                    progress(0.06, "Trying the device\u{2019}s installer again\u{2026}")
                    if let installed = try await installThroughInstalld(
                        ipa: ipa, bundleID: bundleID, display: display, progress: progress)
                    {
                        log("installd took \(display) once dyld stopped dropping AppSync")
                        return InstalledApp(name: display, bundleID: bundleID, path: installed, needsRestart: false)
                    }
                }
            }
            progress(0.06, "Copying \(display) in by hand\u{2026}")
            // Nothing will tell SpringBoard the download finished now, and an icon left standing here is the bug
            // that took Doodle Jump's and Netflix's icons for good. Down it comes.
            if raised, major >= 4 {
                _ = await request("dlicon cancel \(placeholder)")
                raised = false
                log("Home screen: took the install icon back down \u{2014} this one is being copied in by hand")
            }
        }

        // 2. Where it goes, and who owns it.
        var cache: [String: Any]?
        var cacheFormat = PropertyListSerialization.PropertyListFormat.binary
        if major >= 2, let data = await getFile(Self.installationCache) {
            cache = try? PropertyListSerialization.propertyList(from: data, options: [], format: &cacheFormat) as? [String: Any]
        }
        let uid = major >= 2 ? 501 : 0, gid = major >= 2 ? 501 : 0
        let container: String?
        let appPath: String
        if major >= 2 {
            // An update keeps the app's container, and with it the app's documents and settings.
            let user = cache?["User"] as? [String: Any]
            let entry = user?[bundleID] as? [String: Any]
            var existing = entry?["Container"] as? String
            // Since iOS 5 and 6 write the list themselves (step 6), the entry is in MobileInstallation's shape, and
            // that shape carries Path without always carrying Container. Reading only Container therefore missed an
            // app that was already installed, and a reinstall landed in a brand-new container: two bundles with one
            // bundle ID on disk, which is what put the white box back on iOS 5 after the first install had worked.
            // The container is the bundle's own parent folder, so take it from Path when Container isn't there.
            if existing == nil, let path = entry?["Path"] as? String {
                let root = "/var/mobile/Applications/"
                if path.hasPrefix(root), let slash = path.lastIndex(of: "/") {
                    let parent = String(path[path.startIndex..<slash])
                    if parent.count > root.count { existing = parent }
                }
            }
            let c = existing ?? "/var/mobile/Applications/" + UUID().uuidString
            container = c
            appPath = c + "/" + appName
        } else {
            container = nil
            appPath = "/Applications/" + appName
        }

        // 3. Everything in the bundle: folders first (parents before children), then files with their sizes.
        var folders: [String] = []
        if let c = container { folders += [c, c + "/Documents", c + "/Library", c + "/Library/Preferences", c + "/Library/Caches", c + "/tmp"] }
        folders.append(appPath)
        let walked = Self.walk(bundle: bundle, appPath: appPath, executable: executable)
        folders += walked.folders
        var files = walked.files
        let skipped = walked.skipped
        if skipped > 0 { log("Skipped \(skipped) link(s) in the bundle") }

        // 3b. iTunesMetadata.plist, which a store copy of an app carries at the top of its container and which we
        // have never written. On iPhone OS 2.2.1 there is no installd at all -- itunesstored is the installer --
        // and it opens exactly this file, per container, and gets "No such file or directory". On iOS 6 every
        // built-in /Applications/<App>.app is probed for one as well. Which keys are read is not known, so this is
        // the small set a real one always carries, taken from the bundle being installed rather than invented;
        // identifiers we would have to make up (itemId, artistId) are left out. A file that did not exist before.
        if let c = container, let extra = Self.iTunesMetadata(
            info: info, display: display, bundleID: bundleID, container: c, in: work)
        {
            files.append(extra)
            log("Wrote iTunesMetadata.plist beside the app")
        }
        let totalBytes = max(1, files.reduce(0) { $0 + $1.size })

        // 4. The helper.
        progress(0.06, "Preparing the device\u{2026}")
        try await ensureHelper()

        // 5. The bundle: one archive and lt-unpack where it can (a few large uploads and one call), else file by
        // file. The agent serves one request and sleeps a quarter of a second, and each put fsyncs, so an app of a
        // few hundred files took minutes the old way.
        let packed = await installByArchive(
            folders: folders, files: files, uid: uid, gid: gid, display: display, progress: progress)
        if !packed {
            try await runHelper(uid: uid, gid: gid, paths: folders, what: "make the app\u{2019}s folders")
            var sent = 0
            for file in files {
                let label = "Copying \(display)\u{2026} " + String(format: "%.0f%%", Double(sent) / Double(totalBytes) * 100)
                progress(0.08 + 0.80 * Double(sent) / Double(totalBytes), label)
                guard await putFile(localURL: file.local, guestPath: file.guest, mode: file.executable ? "0755" : "0644") else {
                    throw InstallFailure(message: "Copying \((file.guest as NSString).lastPathComponent) into the device failed. \(lastLog)")
                }
                sent += file.size
            }
            // The agent writes files as root: give them to the app's owner (a path that exists only gets its owner set).
            progress(0.9, "Setting permissions\u{2026}")
            try await runHelper(uid: uid, gid: gid, paths: files.map { $0.guest }, what: "set the app\u{2019}s owner")
        }

        // 5b. An icon under a name this iOS knows how to look for.
        //
        // The blank white tile has outlived three fixes aimed at SpringBoard's icon cache, and the asymmetry says
        // why: the apps that came through with real icons (on iOS 6) are old ones that ship Icon.png, and the ones
        // that stayed blank are modern builds. iOS 4 has never heard of CFBundleIcons (iOS 5 and up) or of
        // asset-catalog names like AppIcon60x60@2x, so for those bundles SpringBoard falls back to looking for
        // Icon.png, doesn't find it, and draws the blank tile — with nothing wrong with the cache at all.
        //
        // So the app's own icon is also copied to the classic names when they are missing. Two small uploads, and
        // the icon becomes resolvable on every version this installs to. Nothing is overwritten: a bundle that
        // already has Icon.png keeps it.
        if container != nil {
            let top = appPath + "/"
            var onDisk: [String: URL] = [:]
            for file in files where file.guest.hasPrefix(top) {
                let name = String(file.guest.dropFirst(top.count))
                // Top level of the .app only: a Resources/Icon.png is not the one SpringBoard reads.
                if name.isEmpty || name.firstIndex(of: "/") != nil { continue }
                onDisk[name] = file.local
            }
            // Prefer what the bundle actually declares, in the order it declares it, and keep the Retina copy
            // for the Retina name. An app that declares one icon gets it under both names; iOS picks the size.
            func bytes(_ name: String) -> Int {
                guard let url = onDisk[name] else { return 0 }
                return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            }
            func pick(retina: Bool) -> URL? {
                // Every file the bundle's declared names point at, that actually landed.
                var declared: Set<String> = []
                for name in declaredIcons {
                    let stem = name.hasSuffix(".png") ? String(name.dropLast(4)) : name
                    for candidate in [name, stem + ".png", stem + "@2x.png"] where onDisk[candidate] != nil {
                        declared.insert(candidate)
                    }
                }
                // Biggest wins, not first. This used to walk declaredIcons in order and take the first name that
                // was on disk, and CFBundleIcons lists its files smallest first — so a modern bundle declaring
                // AppIcon29x29, AppIcon40x40, AppIcon57x57, AppIcon60x60 had its 29-point icon copied to Icon.png
                // and the Home screen drew a 29-pixel picture scaled up to 57, which looks like a bug and is one.
                // These names are all the same artwork at different sizes, so the largest file is the best source
                // whichever name iOS ends up reading, and on a Retina device it is what the @2x name wants.
                let (double, single) = (declared.filter { $0.contains("@2x") }, declared.filter { !$0.contains("@2x") })
                let order = retina ? [double, single] : [single, double]
                for group in order {
                    if let best = group.max(by: { bytes($0) < bytes($1) }), let url = onDisk[best] { return url }
                }
                // Nothing the bundle names is there as a file. A build new enough to keep its icons in an asset
                // catalog (Assets.car) has no loose icon at all, and no iOS this old can read one, so the names in
                // Info.plist point at nothing on any of these devices. Two places still hold a real picture of the
                // app: an icon-looking PNG left at the top of the bundle, and the artwork the App Store wrapped the
                // IPA in. Largest first, since these names are all sizes of the same icon.
                let looksLikeIcon = onDisk.keys.filter {
                    let lower = $0.lowercased()
                    return lower.hasSuffix(".png") && lower.contains("icon")
                }
                if let best = looksLikeIcon.max(by: { bytes($0) < bytes($1) }), let url = onDisk[best] { return url }
                if let art = artwork { return art }
                return nil
            }
            // Icon.png and Icon@2x.png are the iPhone's names. The iPad has its own, Icon-72.png, and iPhone OS
            // 3.2 -- which only ever ran on an iPad -- looks for that one for an iPad-native app before it falls
            // back to anything else. A bundle that keeps its icons in an asset catalog has neither, so the tile
            // comes up blank there for the same reason it did on iOS 4. On an iPhone the extra file is a few
            // kilobytes nothing reads.
            let minor = Int((guestVersion ?? "3.0").split(separator: ".").dropFirst().first ?? "0") ?? 0
            var classics: [(String, Bool)] = [("Icon.png", false), ("Icon@2x.png", true)]
            if major > 3 || (major == 3 && minor >= 2) { classics.append(("Icon-72.png", false)) }
            for (classic, retina) in classics where onDisk[classic] == nil {
                guard let source = pick(retina: retina) else { continue }
                if await putFile(localURL: source, guestPath: top + classic, mode: "0644") {
                    try? await runHelper(uid: uid, gid: gid, paths: [top + classic], what: "set the icon\u{2019}s owner")
                    log("Copied \(source.lastPathComponent) to \(classic) so this iOS can find the icon")
                }
            }
        }

        // 5c. Whether this device's kernel will run the binary at all, asked directly rather than inferred.
        //
        // "The application ... cannot be opened" is all SpringBoard ever says, and it says it for every reason
        // there is. Running the app's own binary separates one of them from the rest: a kernel that refuses a
        // code signature kills the process at its first instruction, which the agent reports as exit 137
        // (SIGKILL) -- the same answer that identified the unsigned helper in DP 4. Any other answer means the
        // binary started, and whatever stops the app is further in. SpringBoard starts it the same way when its
        // icon is tapped, so this asks nothing of the device it is not already being asked.
        if major <= 3, !executable.isEmpty {
            let binary = appPath + "/" + executable
            // First: is what landed the same as what was sent?
            //
            // Air Hockey arrived already signed with SHA-1 and its pages already matched -- the best possible
            // case -- was signed again here anyway, and the kernel still refused its very first page. Both of
            // those signatures were checked against the copy in this phone's temporary folder, and the kernel
            // checks the copy on the device. If those two are not the same bytes, every signature finding so far
            // has been about the wrong file, which would explain a run of conclusions that each looked sound and
            // each turned out to be wrong.
            //
            // So the binary is read back off the device and compared. It costs one download of a few megabytes,
            // once, on the versions where this matters.
            if major <= 2, let local = try? Data(contentsOf: bundle.appendingPathComponent(executable)) {
                if let landed = await getFile(binary) {
                    if landed == local {
                        log("\(display)\u{2019}s binary on the device is byte-for-byte what was sent "
                            + "(\(landed.count) bytes), so its signature is the one this app checked.")
                    } else {
                        log("\(display)\u{2019}s binary on the device is NOT what was sent: \(local.count) bytes "
                            + "went, \(landed.count) came back"
                            + (landed.count == local.count ? ", same length but different contents" : "")
                            + ". Every signature finding so far has been about the copy here, not the one the "
                            + "kernel reads \u{2014} this is the fault.")
                    }
                } else {
                    log("\(display)\u{2019}s binary could not be read back off the device to check what landed.")
                }
            }
            // Where the kernel's own console has got to, so only what this probe causes is read back afterwards.
            let mark = Self.serialLength()
            // Twenty-five seconds, not eight. The refusal does arrive -- it was in the console all along -- but
            // about twelve seconds after the spawn, because the kernel only checks the main binary's first page
            // when dyld finally jumps to it, and dyld on a 0.2 Minsn/s device takes a while to get there. The
            // eight-second probe gave up first and then read a console that had nothing in it yet, and reported
            // that as "the kernel says nothing". It was the instrument, twice.
            let probe = await run([binary], timeout: 25)
            // The console is a file the emulator writes as it goes; a line written at the instant of the kill can
            // still be in flight when the probe gives up. DP 9 read it immediately and saw nothing, while the
            // console did in the end carry exactly the refusal it was looking for.
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            let refused = Self.serialSaid("INVALID PAGE", after: mark)
            if refused {
                log("\(display)\u{2019}s binary was refused by the kernel: its console says CODESIGNING ... "
                    + "INVALID PAGE for the page the app starts on. That is the whole reason it will not open.")
            } else if let probe, probe.status == 137 {
                log("\(display)\u{2019}s binary was killed the instant it started (exit 137, SIGKILL), which on "
                    + "this device means its code signature was refused.")
            } else if let probe, probe.status < 0 {
                log("\(display)\u{2019}s binary could not be started at all: "
                    + String(cString: strerror(Int32(-probe.status))) + ".")
            } else if let probe {
                log("\(display)\u{2019}s binary starts and the kernel allows it (exit \(probe.status) run on its "
                    + "own, which an app with no Home screen behind it is expected to do).")
            } else {
                // Eight seconds and no answer. This used to be reported as "still running, so the kernel allows
                // it", which was a guess dressed as a finding: the console showed the page being refused moments
                // after each one. Now the console is read, and when it says nothing either way, so does this.
                log("\(display)\u{2019}s binary did not answer in 8 seconds and the kernel console says nothing "
                    + "about it, so this says nothing either: it may be running, it may be stuck.")
            }
        }

        // 5d. A control, because every reading of 5c so far has been of one thing with nothing to compare it to.
        //
        // `lt-mkdirs` is a program this device is known to run: it is ad-hoc signed with SHA-1 by build.py, it
        // lives in /usr/local/bin, and every folder in this install was made by it minutes ago. Copy that exact
        // file into the app's own folder and run it from there. Two outcomes, pointing opposite ways:
        //
        //   it runs       -- a signed program is fine inside an app container, so whatever the kernel objects to
        //                    is in the app's own binary and not in where it sits or who owns it.
        //   it is refused -- the same bytes that work in /usr/local/bin are refused here, so the objection is to
        //                    the place, not the program, and no amount of re-signing an app will ever help.
        //
        // The second would explain everything at a stroke: three signatures judged sound, all three refused.
        if major <= 2, !appPath.isEmpty {
            let control = appPath + "/ltm-control"
            if let helper = await getFile(helperPath), await putData(helper, guestPath: control, mode: "0755") {
                let mark = Self.serialLength()
                // The folder it is asked to make goes in /tmp, not in the bundle: lt-mkdirs makes a directory,
                // and `unlink` cannot take one away again, so one left here would stay inside the app for good.
                let ran = await run([control, String(uid), String(gid), "/tmp/ltm-control-made"], timeout: 10)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                let refused = Self.serialSaid("INVALID PAGE", after: mark)
                if refused {
                    log("Control: lt-mkdirs, the signed program this device has been running all along, is "
                        + "refused by the kernel when it sits inside the app\u{2019}s folder. So the objection is "
                        + "to where the program is, not to the program \u{2014} re-signing an app cannot fix that.")
                } else if let ran, ran.status == 0 {
                    log("Control: lt-mkdirs runs from inside the app\u{2019}s folder (exit 0). A signed program is "
                        + "fine there, so whatever the kernel objects to is in the app\u{2019}s own binary.")
                } else {
                    log("Control: lt-mkdirs inside the app\u{2019}s folder answered "
                        + (ran.map { "exit \($0.status)" } ?? "nothing") + ", and the console said nothing. "
                        + "Inconclusive.")
                }
                _ = await unlink(path: control)
            } else {
                log("Control: couldn\u{2019}t place lt-mkdirs inside the app\u{2019}s folder to compare against.")
            }

            // A second control. lt-mkdirs runs there, so a signed static program in an app's folder is fine. The
            // app is dynamically linked and reached through dyld, so lt-notify -- this app's own dynamically linked
            // helper -- is run from the same place.
            //
            // Until 10.3 this control was not what it said. lt-notify went into the guest with no signature at all
            // (build.py signed only lt-locate), so "lt-mkdirs runs and lt-notify is refused" compared a signed
            // static program with an unsigned dynamic one, and was read as "dynamic is refused". It is signed now,
            // exactly like lt-mkdirs, which leaves dyld as the only difference -- and dyld here means two things:
            // going through dyld at all, and the 3.1 binding format (LC_DYLD_INFO_ONLY) build.py lays out, which
            // upstream's own fit check says 2.x and 3.0 dyld cannot read. dyld says so on stderr when that is it.
            if await ensureNotifier() {
                let dyn = appPath + "/ltm-control-dyld"
                // This build's own copy, not whatever an older version left in the guest.
                let helper = GuestNotifyBinary.data
                if await putData(helper, guestPath: dyn, mode: "0755") {
                    let signed = MachOSignature.hasSignature(helper)
                    let mark = Self.serialLength()
                    let ran = await run([dyn, "com.apple.mobile.installation_cache_changed"], timeout: 25)
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    let said = String(decoding: ran?.output ?? Data(), as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let what = "lt-notify (dynamically linked, " + (signed ? "signed like lt-mkdirs" : "unsigned") + ")"
                    if said.contains("dyld") {
                        log("Control 2: \(what) was stopped by dyld itself: \u{201C}\(said)\u{201D}. That is the "
                            + "binding format, not the signature: this helper needs the classic layout 2.x dyld reads.")
                    } else if Self.serialSaid("INVALID PAGE", after: mark) {
                        log("Control 2: \(what) is refused by the kernel's page check. Signed the same way as a "
                            + "static program that runs, so it is the trip through dyld that is refused.")
                    } else if let ran, ran.status == 0 {
                        log("Control 2: \(what) runs (exit 0" + (said.isEmpty ? "" : ", said \u{201C}\(said)\u{201D}")
                            + "). A signed dynamically linked program is fine on this version, so lt-install can "
                            + "run here too, and the app\u{2019}s own binary is the odd one out.")
                    } else {
                        log("Control 2: \(what) answered " + (ran.map { "exit \($0.status)" } ?? "nothing")
                            + (said.isEmpty ? " and said nothing" : ", said \u{201C}\(said)\u{201D}")
                            + ", and the console did not complain.")
                    }
                    _ = await unlink(path: dyn)

                    // Control 3: the same helper with its signature lifted out. Before 10.3 this could never run --
                    // there was no signature to strip, and it was skipped without a word. Signed against unsigned,
                    // everything else identical, says whether iPhone OS 2 wants a signature on a dyld program.
                    let bare = appPath + "/ltm-control-bare"
                    let local = FileManager.default.temporaryDirectory
                        .appendingPathComponent("ltm-bare-\(UUID().uuidString)")
                    var stripped: Data?
                    if (try? helper.write(to: local)) != nil, ((try? MachOSignature.strip(local)) ?? 0) > 0 {
                        stripped = try? Data(contentsOf: local)
                    }
                    if let stripped, await putData(stripped, guestPath: bare, mode: "0755") {
                        let mark = Self.serialLength()
                        let ran = await run([bare, "com.apple.mobile.installation_cache_changed"], timeout: 25)
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        let said = String(decoding: ran?.output ?? Data(), as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let outcome: String
                        if said.contains("dyld") { outcome = "stopped by dyld: \u{201C}\(said)\u{201D}" }
                        else if Self.serialSaid("INVALID PAGE", after: mark) { outcome = "refused by the page check" }
                        else if let ran { outcome = "exit \(ran.status)" + (said.isEmpty ? "" : ", said \u{201C}\(said)\u{201D}") }
                        else { outcome = "no answer, and the console did not complain" }
                        log("Control 3: the same helper with no signature: \(outcome). Compare with Control 2.")
                        _ = await unlink(path: bare)
                    } else {
                        log("Control 3: skipped \u{2014} the helper had no signature to take off.")
                    }
                    try? FileManager.default.removeItem(at: local)
                }
            }
        }

        // 6. Register it. iPhone OS 2 and 3 take our word for it: an entry written into the cache by hand is listed
        // and drawn. iOS 4, 5 and 6 don't. iOS 5 drew the icon blank, iOS 6 never put the app on the Home screen at
        // all, and iOS 4 listed the app under its right name and drew the blank tile beside it — however the entry
        // was shaped (placeholders skipped, sequence numbers bumped, icon caches cleared).
        //
        // iOS 4 took four updates to place because the obvious causes were all ruled out one at a time, each by its
        // own evidence: the bundle declares Icon.png, both Icon.png and Icon@2x.png are in the guest at full size,
        // and the device has no SpringBoard icon cache to have gone stale (the install says so now). An app whose
        // icon is right there, readable and uncached, and which still draws blank, is not an app with an icon
        // problem — it is an app iOS never really registered, exactly as on 5 and 6. The entry is enough to get a
        // name onto the Home screen and not enough to get an icon drawn.
        //
        // From iOS 4 up this used to take the cache away and let MobileInstallation rebuild it from the app folders
        // as the Home screen started (the jailbreak-era "delete the plist" fix), on the theory that only an entry
        // iOS had written itself would draw an icon. It did get icons drawn — and on iOS 6 it bricked the session.
        //
        // The order was the problem. The cache went, then SpringBoard was restarted, and only then did step 9 wait
        // half a minute for the rebuild. On a device where MobileInstallation doesn't rebuild (iOS 6 here: "No
        // rebuilt app list after 30 seconds"), SpringBoard came up with no app list at all, fell over, was restarted
        // by launchd, fell over again — the boot loop after an install, with the app never arriving. Putting the old
        // cache back thirty seconds later was far too late: the Home screen was already looping.
        //
        // The icons were never the cache's doing anyway. Step 5b — the app's own icon copied to Icon.png and
        // Icon@2x.png, the names every one of these iOS versions actually looks for — is what put real icons on the
        // Home screen, and it runs whichever way the app was registered. So the gamble is gone: the entry is written
        // by hand, the device always has a complete, valid app list, and there is no window in which it has none.
        //
        // iOS 6 is the exception, and Update 55 is why. Its log on 22 Nov 2026, on a device every later update had
        // failed on: cache deleted, installd stopped, SpringBoard stopped (not unloaded), and 17 seconds later "iOS
        // rebuilt its app list with eBay in it" — with every app installed before it showing up too. The rebuild
        // that "never happens on iOS 6" was being prevented by what came after 55: SpringBoard unloaded and loaded
        // instead of stopped, installd left running with the old list in memory, and six seconds of waiting. So iOS
        // 6 takes 55's steps exactly, and the hand-written list goes back only if no rebuild arrives in 30 seconds.
        var needsRestart = false
        let rebuildLikeUpdate55 = major >= 6 && container != nil && cache != nil
        if rebuildLikeUpdate55 {
            progress(0.94, "Registering \(display)\u{2026}")
            _ = await unlink(path: Self.installationCache)
        } else if major >= 2, let container {
            progress(0.94, "Registering \(display)\u{2026}")
            if let cache {
                try await registerByHand(cache: cache, format: cacheFormat, info: info, bundleID: bundleID,
                    appPath: appPath, container: container, work: work)
            } else {
                // No cache to add to: installd builds a new one from the folders at its next start.
                log("No installation cache on this device; the next start rebuilds it")
                needsRestart = true
            }
        }

        // 7. The "Waiting…" placeholder goes now, while this SpringBoard is still the one that raised it. Dropped
        // only after the restart (as it was), it reached a SpringBoard that was still starting: iOS 4 keeps a
        // download placeholder for that bundle ID across the restart, and showed it in place of the app's own icon,
        // blank, from then on.
        if raised {
            _ = await request("dlicon cancel \(placeholder)")
            raised = false
        }

        // 8. SpringBoard (and installd, which keeps its own copy of the cache) start again and list it. SpringBoard's
        // icon caches have to go while SpringBoard is not running: it holds the same cache in memory and writes it
        // back out, so deleting the files under a live SpringBoard (as this did) bought nothing — an icon it had once
        // drawn blank came back blank. Unload keeps launchd from restarting it, the files stay gone, and the Home
        // screen that comes back up has nothing cached and draws every icon from the app bundles.
        // What the bundle says its icon is, and what of that actually reached the guest. A blank icon is either
        // a stale cache (cleared below), an icon iOS can't find, or one that never got copied, and nothing in
        // the log has ever said which.
        if major >= 4 {
            // What SpringBoard looks for when the bundle names nothing.
            let declared = declaredIcons.isEmpty ? ["Icon"] : declaredIcons + ["Icon"]
            log("Icon names in Info.plist: " + (declaredIcons.isEmpty ? "none declared" : declaredIcons.joined(separator: ", ")))
            var found: [String] = []
            for name in Set(declared).sorted() {
                let stem = name.hasSuffix(".png") ? String(name.dropLast(4)) : name
                for candidate in Set([name, stem + ".png", stem + "@2x.png"]).sorted() {
                    if let data = await getFile(appPath + "/" + candidate) {
                        found.append("\(candidate) (\(data.count) B)")
                    }
                }
            }
            log(found.isEmpty
                ? "None of those icon files is in the installed bundle — that is why the icon is blank"
                : "Icon files in the guest: " + found.joined(separator: ", "))
        }

        // 7b. uicache, where the device has it.
        //
        // On iOS 6 an entry written into the installation cache by hand gets the app listed — reading the cache back
        // finds it — and still leaves the Home screen without an icon, because SpringBoard builds its icon list from
        // its own record of what is installed rather than from that file, and nothing has told it to look again.
        // uicache is the jailbreak tool for exactly that: it walks the installed apps and rebuilds the record. It
        // only exists on a jailbroken device, which is also the only kind that can be checked for here, so it is
        // used where it is present and skipped quietly where it isn't.
        if major >= 4, hasShell, !rebuildLikeUpdate55 {
            var found = false
            defer {
                if !found {
                    log("uicache isn\u{2019}t on this device (it comes with uikittools from Cydia). Without it the "
                        + "app is installed and listed but the Home screen may not draw its icon until a restart.")
                }
            }
            for tool in ["/usr/bin/uicache", "/usr/bin/uikittools-uicache"] {
                guard let listed = await spawn(argv: ["/bin/ls", tool]),
                    String(decoding: listed, as: UTF8.self).contains(tool)
                else { continue }
                found = true
                progress(0.96, "Rebuilding the Home screen\u{2019}s app list\u{2026}")
                let r = await run([tool], timeout: 240)
                log(r?.status == 0
                    ? "uicache rebuilt the Home screen\u{2019}s app list"
                    : "uicache did not finish (\(r.map { "exit \($0.status)" } ?? "no answer")); "
                      + "the icon may not appear until the device restarts")
                break
            }
        }

        progress(0.97, "Restarting the Home screen\u{2026}")
        _ = await sync()
        if major >= 2 { _ = await run(["/bin/launchctl", "stop", "com.apple.mobile.installd"], timeout: 15) }
        var cleared = false
        if rebuildLikeUpdate55 {
            // Update 55's step 8, as it was: icon caches deleted with SpringBoard running, then a plain stop, which
            // launchd answers by starting it again at once.
            for base in ["icons", "smallicons", "spotlight"] {
                for scale in ["", "@2x"] {
                    for ext in ["", ".plist"] {
                        _ = await unlink(path: "/var/mobile/Library/Caches/com.apple.springboard-imagecache-" + base + scale + ext)
                    }
                }
            }
            _ = await sync()
        } else if major >= 4 {
            let plist = "/System/Library/LaunchDaemons/com.apple.SpringBoard.plist"
            let unloaded = await run(["/bin/launchctl", "unload", plist], timeout: 20)
            cleared = (unloaded?.status ?? -1) == 0
            if !cleared { log("Could not hold the Home screen down to clear its icon caches; clearing them anyway") }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            // Every name SpringBoard uses across iOS 4-6: on a Retina device (the iPhone 4) the caches are the
            // @2x files, which is why deleting only the plain names left once-blank icons blank forever.
            var removed: [String] = []
            for base in ["icons", "smallicons", "spotlight"] {
                for scale in ["", "@2x"] {
                    for ext in ["", ".plist"] {
                        let name = "com.apple.springboard-imagecache-" + base + scale + ext
                        if await unlink(path: "/var/mobile/Library/Caches/" + name) { removed.append(name) }
                    }
                }
            }
            // Which caches were actually there. A blank icon that survives this says the cache was not the
            // culprit (or is not under one of these names), and that is worth knowing from the log rather
            // than from another round of guessing.
            log(removed.isEmpty
                ? "No SpringBoard icon cache to clear (the blank icon is not a stale cache)"
                : "Cleared \(removed.count) icon cache file(s): " + removed.joined(separator: ", "))
            _ = await sync()
            if cleared {
                let loaded = await run(["/bin/launchctl", "load", plist], timeout: 20)
                if (loaded?.status ?? -1) != 0 {
                    log("The Home screen did not start again by itself; restart the device to bring it back")
                    needsRestart = true
                }
            }
        }
        if !cleared {
            let respring = await run(["/bin/launchctl", "stop", "com.apple.SpringBoard"], timeout: 15)
            if respring == nil || (respring?.status ?? -1) < 0 { needsRestart = true }
        }

        // 9. The app list, read back now that the Home screen has restarted. Nothing is being waited for here — the
        // entry was written before the restart — so this only confirms it survived, and says so plainly if it
        // didn't, which is the one case worth a rebuild of the device rather than another install.
        if rebuildLikeUpdate55, let cache, let container {
            // Update 55's step 9: wait for the rebuilt list and check this app is in it.
            progress(0.98, "Waiting for iOS to list \(display)\u{2026}")
            var state = "missing"
            for _ in 0..<15 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let data = await getFile(Self.installationCache) else { continue }
                state = "rebuilt"
                if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                    (plist["User"] as? [String: Any])?[bundleID] != nil
                {
                    state = "listed"
                    break
                }
            }
            switch state {
            case "listed":
                log("iOS rebuilt its app list with \(display) in it")
            case "rebuilt":
                log("iOS rebuilt its app list WITHOUT \(display): it read \(appPath) and left the app out. Send this log.")
                needsRestart = true
            default:
                log("No rebuilt app list after 30 seconds; putting the old one back, \(display) added by hand")
                try? await registerByHand(cache: cache, format: cacheFormat, info: info, bundleID: bundleID,
                    appPath: appPath, container: container, work: work)
                needsRestart = true
            }
        } else if major >= 2, container != nil {
            progress(0.98, "Checking \(display) is listed\u{2026}")
            var listed = false
            for attempt in 0..<5 {
                if attempt > 0 { try? await Task.sleep(nanoseconds: 2_000_000_000) }
                guard let data = await getFile(Self.installationCache),
                    let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
                else { continue }
                if (plist["User"] as? [String: Any])?[bundleID] != nil {
                    listed = true
                    break
                }
            }
            if listed {
                log("\(display) is in the device\u{2019}s app list")
                // Listed and still no icon is the other half of "installs don't work", and on a device with no
                // jailbreak there is no uicache to fall back on. If SpringBoard is rejecting the entry we wrote,
                // the entries iOS wrote itself say what it wants.
                if major >= 4 { await compareInstallationEntry(bundleID: bundleID) }
                // And whether SpringBoard put it anywhere. IconState is SpringBoard's own record of what sits on
                // which page; it writes it, nothing else does. An app that is in the installation cache and never
                // reaches IconState is one SpringBoard read and declined to place — which is a different problem
                // from one it never heard about, and the Home screen looks identical either way.
                if major >= 4, let state = await getFile(Self.iconState) {
                    let placed = state.range(of: Data(bundleID.utf8)) != nil
                    log(placed
                        ? "SpringBoard has \(display) in its icon layout"
                        : "SpringBoard\u{2019}s icon layout does NOT mention \(display); asking iOS to rebuild its "
                          + "app list from the folders on disk instead")
                    if !placed, major >= 4 {
                        needsRestart = await rebuildAppList(bundleID: bundleID, display: display) || needsRestart
                    }
                }
            } else {
                log("\(display) is on the device at \(appPath) but its app list no longer has the entry "
                    + "(iOS rewrote the list). Restart the device; if the icon is still missing, send this log.")
                needsRestart = true
            }
        }
        log("Installed \(display) (\(bundleID)) at \(appPath)")
        // 10. Anything the device has already said about this app, out of its own log.
        //
        // DP 7 settled that the kernel is happy with DoodleJump: its signature matches, and its binary was still
        // running eight seconds after being started by hand. So "The application ... cannot be opened" is
        // SpringBoard's own refusal, and SpringBoard says nothing on screen but that sentence. It does report
        // through ASL, which this app can already read -- that is where installd's refusal reason was found --
        // so an earlier failed tap is still in today's store and can be read back now, without launching
        // anything. Today and yesterday only; the store is named by date.
        if major <= 3, !executable.isEmpty {
            let said = await guestSaid(mentioning: executable, onOrAfter: Date())
            if said.isEmpty {
                log("The device\u{2019}s own log has said nothing about \(executable).")
            } else {
                log("What the device has said about \(executable) \u{2014} " + said)
            }
        }
        // 11. Ask the device to open it, and say whether its kernel ever saw the binary.
        //
        // On iPhone OS 2 the app is installed, listed, signed with SHA-1 over its real code, byte-for-byte on the
        // device, armv6, and asks for a version this device is -- and it does not open when tapped. Every one of
        // those facts came out of lighttouch.log. What that log cannot say is whether SpringBoard ever got as far
        // as executing the binary, and serial.log can: the kernel names the container of each process it starts
        // ("Builtin profile: container", "Container: /private/var/mobile/Applications/..."), and it says
        // separately whether AMFI let an invalid signature through and whether a page then failed its hash.
        //
        // So: note how long serial.log is, ask the device to launch the app, wait, and report only what the
        // kernel said after that point. Three readings, and they do not overlap:
        //
        //   * the app's own container appears        -> it was executed; a failure after this is the app's own
        //   * CODESIGNING ... INVALID PAGE appears   -> the page check killed it, signature work is not done
        //   * neither appears                        -> SpringBoard never executed it, and the app list or
        //                                               LaunchServices is where to look, not the signature
        if major <= 2, ops.contains("launch") {
            var before: UInt64 = 0
            if let handle = try? FileHandle(forReadingFrom: LTMLog.serialURL) {
                before = (try? handle.seekToEnd()) ?? 0
                try? handle.close()
            }
            let asked = await launchApp(bundleID: bundleID)
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            var fresh = ""
            var grew = 0
            if let handle = try? FileHandle(forReadingFrom: LTMLog.serialURL) {
                try? handle.seek(toOffset: before)
                let data = (try? handle.readToEnd()) ?? Data()
                try? handle.close()
                grew = data.count
                fresh = String(decoding: data, as: UTF8.self)
            }
            // The kernel prints the container one character short -- every one in the 6 December serial log is 35
            // characters where a UUID is 36 -- so this matches on a prefix. 24 is well inside the truncation and
            // long enough that two containers cannot collide.
            let container = URL(fileURLWithPath: appPath).deletingLastPathComponent().lastPathComponent
            let stem = String(container.prefix(24))
            let ran = stem.count >= 24 && fresh.contains(stem)
            let pageKilled = fresh.contains("INVALID PAGE")
            let permitted = fresh.contains("AMFI: Invalid signature but permitting execution")
            log("Asked the device to open \(display): the request \(asked ? "went through" : "was refused")."
                + " In the \(grew) bytes its kernel wrote after that: "
                + (ran
                   ? "the binary WAS executed (its container \(container) appears), so what stops it is inside the "
                     + "app or just after exec, not the app list"
                   : "no sign of the binary being executed, so SpringBoard did not get that far \u{2014} the app "
                     + "list or LaunchServices is the place to look, not the signature")
                + (pageKilled ? ". A page failed its hash (CODESIGNING ... INVALID PAGE), so the signature work "
                   + "is not finished after all" : "")
                + (permitted ? ". AMFI let an invalid signature through, so amfi_allow_any_signature does work "
                   + "on this version" : ""))
        }
        progress(1, "Installed")
        return InstalledApp(name: display, bundleID: bundleID, path: appPath, needsRestart: needsRestart)
    }

    /// The pre-iOS-5 registration: the app's entry, built from its Info.plist, written into the installation
    /// cache by hand (and, where the cache counts its changes, the next SequenceNumber and a fresh CacheGUID,
    /// as installd would). Also the safety net when iOS 5/6 doesn't rebuild a taken-away cache.
    private func registerByHand(
        cache: [String: Any], format: PropertyListSerialization.PropertyListFormat, info: [String: Any],
        bundleID: String, appPath: String, container: String, work: URL
    ) async throws {
        var cache = cache
        var user = cache["User"] as? [String: Any] ?? [:]

        // Shape the entry the way THIS iOS shapes its own.
        //
        // Until now the app's whole Info.plist went in: 47 keys against the 19 iOS writes, carrying things no app
        // list has any use for (BuildMachineOSBuild, CFBundleSignature, CFBundleDocumentTypes). The app was listed —
        // reading the cache back always found it — and the Home screen stayed empty even once uicache had run,
        // which is the tool whose entire job is to make SpringBoard look again. An entry that is found but drawn by
        // nothing is an entry SpringBoard is reading and rejecting, and the only shape known to be right is the one
        // iOS used itself, on this device, for its own apps. So that is the template: the keys an entry iOS wrote
        // actually has, plus the handful SpringBoard needs to name and draw a third-party app, plus the four only
        // an installer can know. Everything else is dropped.
        var info = Self.shapedEntry(info, like: cache, log: { self.log($0) })
        info["Path"] = appPath
        info["Container"] = container
        info["ApplicationType"] = "User"
        info["EnvironmentVariables"] = ["CFFIXED_USER_HOME": container, "HOME": container, "TMPDIR": container + "/tmp"]
        if let sequence = (cache["SequenceNumber"] as? NSNumber)?.intValue {
            let next = sequence + 1
            cache["SequenceNumber"] = next
            info["SequenceNumber"] = next
            log("Installation cache sequence \(sequence) \u{2192} \(next)")
        }
        if cache["CacheGUID"] != nil { cache["CacheGUID"] = UUID().uuidString }
        user[bundleID] = info
        cache["User"] = user
        let data = try PropertyListSerialization.data(
            fromPropertyList: cache, format: format == .xml ? .xml : .binary, options: 0)
        let tmp = work.appendingPathComponent("installation.plist")
        try data.write(to: tmp)
        guard await putFile(localURL: tmp, guestPath: Self.installationCache, mode: "0644") else {
            throw InstallFailure(message: "The app is on the device but could not be registered. \(lastLog)")
        }
        _ = await chown(uid: 501, gid: 501, path: Self.installationCache)
        await sync()
        await announceInstall(bundleID: bundleID)
    }

    /// Tells the rest of the device that an app has appeared.
    ///
    /// This is the step the hand-written path has always been missing, and it is why an app whose files, icons and
    /// installation-cache entry are all correct still leaves the Home screen empty. SpringBoard does not read that
    /// plist — it asks installd, which keeps the app list in memory. A cache this app rewrote behind installd's
    /// back is a cache installd has never read, so SpringBoard is answered out of a list that predates the install
    /// and quite correctly places no icon. The log said as much and I read it the other way round for three
    /// updates: "it read the app list and declined to place it" was wrong. It never saw the app list.
    ///
    /// installd ends a real install by posting a Darwin notification, and that is the only reason anything else
    /// re-reads. iOS 4 and 5 never needed this from us because there installd does the install itself. So the same
    /// notifications go out by hand, through lt-notify.
    private func announceInstall(bundleID: String) async {
        guard ops.contains("spawn") else { return }
        guard await ensureNotifier() else { return }
        let names = [
            "com.apple.mobile.application_installed",
            "com.apple.LaunchServices.applicationRegistered",
            "com.apple.mobile.installation_cache_changed",
        ]
        let out = await run([GuestNotifyBinary.guestPath] + names, timeout: 60)
        let text = out.map { String(decoding: $0.output, as: UTF8.self) } ?? ""
        let said = text.split(separator: "\n").map(String.init)
            .filter { $0.hasPrefix("lt-notify: ") }
            .map { $0.dropFirst("lt-notify: ".count).trimmingCharacters(in: .whitespaces) }
        log(said.isEmpty
            ? "Told the device about \(bundleID), but lt-notify said nothing"
                + (text.isEmpty ? "" : ": " + text.trimmingCharacters(in: .whitespacesAndNewlines))
            : "Told the device an app was installed: " + said.joined(separator: ", ")
                + " (0 means the notification went out)")
    }



    /// Which third-party apps the device's app list holds, said once per boot.
    ///
    /// The hand-installed app is in the list when the install finishes, and the Home screen still doesn't show it
    /// after a full reboot. That leaves two very different possibilities: iOS read the list at boot and threw our
    /// entry out (so it is gone from the file afterwards), or the entry survives and SpringBoard looks somewhere
    /// else. This line tells them apart without anyone having to guess.
    func reportAppListOncePerBoot() async {
        guard !appListReported, ops.contains("get") else { return }
        appListReported = true
        guard let data = await getFile(Self.installationCache),
            let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                as? [String: Any]
        else {
            log("App list at boot: could not be read")
            return
        }
        let user = (plist["User"] as? [String: Any]).map { Array($0.keys).sorted() } ?? []
        log("App list at boot: \(user.count) installed app(s)"
            + (user.isEmpty ? "" : ": " + user.prefix(40).joined(separator: ", ")))
    }

    /// installd's own status dictionaries, out of what lt-install's callback printed with CFShow.
    ///
    /// CFShow prints a dictionary as `<CFString ...>{contents = "Error"} = <CFString ...>{contents = "..."}` per
    /// entry; numbers come out as `value = N`. This keeps the key = value pairs and drops the addresses, so the log
    /// reads `Error = ApplicationVerificationFailed; ErrorDescription = ...` rather than a page of CF noise. Nil if
    /// the callback printed nothing (an older lt-install, or a device without CFShow).
    static func installdStatus(in output: String) -> String? {
        var pairs: [String] = []
        for line in output.split(separator: "\n") {
            let values = line.components(separatedBy: "contents = \"").dropFirst()
                .compactMap { $0.split(separator: "\"", maxSplits: 1).first.map(String.init) }
            let number = line.range(of: "value = ").map { line[$0.upperBound...]
                .prefix { $0.isNumber || $0 == "-" || $0 == "+" || $0 == "." } }
            if values.count >= 2 {
                pairs.append("\(values[0]) = \(values[1])")
            } else if values.count == 1, let number, !number.isEmpty {
                pairs.append("\(values[0]) = \(number)")
            }
        }
        // Progress dictionaries repeat (PercentComplete, Status); keep each distinct line once, in order.
        var seen = Set<String>()
        let unique = pairs.filter { seen.insert($0).inserted }
        return unique.isEmpty ? nil : "installd said: " + unique.joined(separator: "; ")
    }

    /// Takes the Home screen down and brings it back, so whatever it reads at startup it reads again.
    ///
    /// launchctl is on a stock device even though the shell tools are not, which is how the install has always
    /// restarted SpringBoard; the device's own syslog shows the job being stopped.
    private func restartSpringBoard() async {
        let plist = "/System/Library/LaunchDaemons/com.apple.SpringBoard.plist"
        _ = await run(["/bin/launchctl", "unload", plist], timeout: 20)
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        _ = await run(["/bin/launchctl", "load", plist], timeout: 20)
    }

    /// Asks iOS to write the app list itself, the way it did before update 61.
    ///
    /// Until 61 every install from iOS 4 up took the installation cache away and let MobileInstallation rebuild it
    /// from the app folders on disk as the Home screen started — the jailbreak-era "delete the plist" fix. It drew
    /// icons. It was removed because of how it failed: the cache went, SpringBoard restarted, and only thirty
    /// seconds later did anything check. On a device where the rebuild never came, SpringBoard came up with no app
    /// list at all, fell over, was restarted by launchd and fell over again — a boot loop with the app never
    /// arriving, and the old cache put back long after the Home screen was already looping.
    ///
    /// Nothing was wrong with the rebuild. What was wrong was the thirty seconds, and having nothing to put back.
    /// Both are gone now: by the time this runs the device already has a complete, valid, hand-written app list
    /// with this app in it, so there is a known-good copy to restore; this keeps it in memory, polls twice a
    /// second instead of once every two, and restores it after six seconds rather than thirty. Six seconds is less
    /// than one SpringBoard launch, so the worst case is one restart rather than a loop — and the device ends up
    /// exactly where it started, which is installed-but-no-icon rather than bricked.
    ///
    /// It only runs when SpringBoard has already read the hand-written list and declined to place the app, which
    /// on iOS 4 and 5 never happens because installd does the install there. Returns true if the device should be
    /// restarted.
    private func rebuildAppList(bundleID: String, display: String) async -> Bool {
        guard let ours = await getFile(Self.installationCache), !ours.isEmpty else {
            log("No app list to put back, so not risking the rebuild")
            return false
        }
        guard rebuildTried.insert(bundleID).inserted else { return false }

        func putBack(_ why: String) async {
            if await putData(ours, guestPath: Self.installationCache, mode: "0644") {
                _ = await chown(uid: 501, gid: 501, path: Self.installationCache)
                await sync()
                log("\(why); the app list this app wrote is back, with \(display) in it")
            } else {
                log("\(why); AND THE APP LIST COULD NOT BE PUT BACK \u{2014} restart the device. \(lastLog)")
            }
        }

        guard await unlink(path: Self.installationCache) else {
            log("Could not take the app list away, so the rebuild was not attempted")
            return false
        }
        await sync()
        await restartSpringBoard()

        // Twice a second for six seconds. The rebuild, when it comes, comes as the Home screen starts.
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let data = await getFile(Self.installationCache), !data.isEmpty else { continue }
            guard let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any]
            else { continue }
            if (plist["User"] as? [String: Any])?[bundleID] != nil {
                log("iOS rebuilt its app list and put \(display) in it \u{2014} this is the entry it wanted all "
                    + "along, written by iOS rather than by us")
                return false
            }
            await putBack("iOS rebuilt the app list and left \(display) out")
            return true
        }
        await putBack("iOS did not rebuild the app list in six seconds")
        return true
    }

    /// Keys SpringBoard needs for a third-party app whether or not iOS's own entries carry them: its identity, its
    /// name, and where its icon is. A System app's entry has no CFBundleIcons because system icons come from
    /// elsewhere, and dropping them from a User entry would trade a missing app for a blank one.
    static let entryCoreKeys: Set<String> = [
        "CFBundleIdentifier", "CFBundleExecutable", "CFBundleName", "CFBundleDisplayName",
        "CFBundleVersion", "CFBundleShortVersionString", "CFBundleIconFile", "CFBundleIconFiles",
        "CFBundleIcons", "CFBundleSupportedPlatforms", "MinimumOSVersion", "UIDeviceFamily"
    ]

    /// `info` cut down to the keys an entry on this device actually carries.
    ///
    /// The template is an entry iOS wrote itself — a User one if installd has ever placed an app here, otherwise
    /// the richest System one, which is every device. With no template at all (an empty or unreadable cache)
    /// nothing is dropped, because a guess at the shape is worse than the shape we have been using.
    static func shapedEntry(_ info: [String: Any], like cache: [String: Any], log: (String) -> Void) -> [String: Any] {
        func richest(_ section: Any?) -> [String: Any]? {
            (section as? [String: Any])?.values.compactMap { $0 as? [String: Any] }
                .max(by: { $0.keys.count < $1.keys.count })
        }
        guard let template = richest(cache["User"]) ?? richest(cache["System"]), template.count >= 6 else {
            log("App list entry: no entry of iOS's own to copy the shape from; writing the Info.plist as it is")
            return info
        }
        let wanted = Set(template.keys).union(entryCoreKeys)
        let kept = info.filter { wanted.contains($0.key) }
        log("App list entry: shaped like iOS's own (\(template.keys.count) keys: "
            + template.keys.sorted().joined(separator: ", ") + "). Ours: \(info.count) keys in, \(kept.count) kept.")
        log(entryDifference(ours: kept, theirs: template))
        return kept
    }

    /// Our app-list entry set beside one iOS wrote itself, key by key.
    ///
    /// A count was all this said before -- "21 keys, ours kept 16" -- and a count cannot say WHICH, which is the
    /// only part that matters now. 10.5's launch probe established that the binary is never executed, so the app
    /// list or whatever reads it is where the fault is and the signature is not; a key iOS writes that we do not,
    /// or one whose value is a different type from the one iOS uses, is the most likely reason the launch never
    /// gets as far as exec.
    ///
    /// Four of these are filled in after shaping -- Path, Container, ApplicationType, EnvironmentVariables -- so
    /// they are named rather than reported missing, since at this point they legitimately are.
    static func entryDifference(ours: [String: Any], theirs: [String: Any]) -> String {
        let addedLater: Set<String> = ["Path", "Container", "ApplicationType", "EnvironmentVariables"]
        func kind(_ v: Any) -> String {
            switch v {
            case is String: return "string"
            case is NSNumber where (v as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } == true:
                return "boolean"
            case is NSNumber: return "number"
            case is [Any]: return "array"
            case is [String: Any]: return "dictionary"
            case is Data: return "data"
            case is Date: return "date"
            default: return "\(type(of: v))"
            }
        }
        let missing = theirs.keys.filter { ours[$0] == nil && !addedLater.contains($0) }.sorted()
        let later = theirs.keys.filter { ours[$0] == nil && addedLater.contains($0) }.sorted()
        let extra = ours.keys.filter { theirs[$0] == nil }.sorted()
        let mismatched = ours.keys.compactMap { key -> String? in
            guard let mine = ours[key], let yours = theirs[key] else { return nil }
            let a = kind(mine), b = kind(yours)
            return a == b ? nil : "\(key) (ours \(a), theirs \(b))"
        }.sorted()

        var parts: [String] = []
        parts.append(missing.isEmpty
            ? "nothing iOS writes is missing from ours"
            : "iOS writes these and we do not: " + missing.joined(separator: ", "))
        if !later.isEmpty {
            parts.append("filled in after this point: " + later.joined(separator: ", "))
        }
        if !mismatched.isEmpty {
            parts.append("different type from iOS's: " + mismatched.joined(separator: ", "))
        }
        if !extra.isEmpty {
            parts.append("ours has these and iOS's does not: " + extra.joined(separator: ", "))
        }
        return "App list entry vs iOS's own: " + parts.joined(separator: "; ")
    }

    /// Mends the code signature of every Mach-O in the bundle whose pages no longer match it -- on iPhone OS 2,
    /// which is the only version that refuses to run one -- and says what it found either way. Nothing at all to
    /// say is the usual case.
    ///
    /// Done to the unpacked copy in this install's own temporary folder, so the .ipa the person chose is never
    /// touched and both ways of copying a bundle in (one archive, or file by file) send the mended binary.
    nonisolated static func mendSignatures(in bundle: URL, major: Int) -> [String] {
        var lines: [String] = []
        var mended = 0
        var unsigned: [String] = []
        var encrypted: [String] = []
        // What was found, said whether or not anything was done about it. Saying nothing when nothing needs
        // mending reads exactly like not having looked, and that cost a round trip: an app installed under DP 6
        // still would not open and the log had not one word about its signature, so there was no way to tell
        // whether it had been judged fine or never examined.
        var seen: [String] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let walker = FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: keys) else {
            return []
        }
        while let url = walker.nextObject() as? URL {
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
            // Four bytes decide whether this is code at all, so the bundle's artwork and plists cost one read each.
            guard let head = try? FileHandle(forReadingFrom: url) else { continue }
            let magic = (try? head.read(upToCount: 4)) ?? Data()
            try? head.close()
            guard magic.count == 4 else { continue }
            let word = magic.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let known: Set<UInt32> = [0xCAFE_BABE, 0xCAFE_BABF, 0xFEED_FACE, 0xFEED_FACF, 0xCEFA_EDFE, 0xCFFA_EDFE]
            guard known.contains(word) else { continue }

            let report = MachOSignature.inspect(url)
            let name = url.lastPathComponent
            seen.append("\(name): \(report.description)")
            if report.stillEncrypted { encrypted.append(name) }
            if report.states.contains(.unsigned) { unsigned.append(name) }
            // Two different ways a signature can be one this device cannot meet.
            //
            // The obvious one is a signature that no longer matches its code, which is what a decrypted app
            // carries. The other took three guesses to find: a CodeDirectory built from SHA-256. That verifies
            // perfectly here -- "signature matches the code" is exactly what DP 7 reported for DoodleJump, and
            // DoodleJump was killed at its first page anyway -- because the kernel doing the real checking was
            // built in 2008 and knows only SHA-1. It hashes the page with SHA-1, compares it against a SHA-256
            // hash, and of course they differ. A signature nothing can satisfy.
            //
            // Both are mended the same way and the new signature is SHA-1, which is all that kernel can read.
            // iPhone OS 3 and everything after it honour cs_enforcement_disable=1, which every device here boots
            // with, and run a binary the kernel dislikes without complaint. There a finding is worth saying out
            // loud and nothing more: touching a binary that already works could only make it worse.
            guard major <= 2 else {
                if report.isStale || report.needsSHA1 {
                    lines.append("\(name): \(report.description). This device runs it anyway, so it is left "
                        + "as it is.")
                }
                continue
            }
            // On iPhone OS 2 every signature is replaced, whatever it looked like on the way in, because the
            // question "is this signature acceptable to that kernel" has now been got wrong twice by reasoning
            // about it. Ours is one it can definitely read, and the apps it replaces do not run as they are.
            let why = report.isStale
                ? "its signature no longer matched its code, which is what a decrypted app carries"
                : report.needsSHA1
                    ? "its signature is built from SHA-256, which this kernel cannot hash \u{2014} it checks with "
                        + "SHA-1, so nothing could ever match"
                    : "iPhone OS 2 is the one version that refuses a signature it cannot verify itself"
            if ((try? MachOSignature.resign(url, force: true)) ?? 0) > 0 {
                mended += 1
                lines.append("\(name): \(report.description). Signed again with SHA-1 over the code as it "
                    + "actually is, because \(why).")
            } else {
                lines.append("\(name): \(report.description), and it could not be replaced.")
            }
        }
        // Not mended, because making a signature where there was none means finding room for a load command in a
        // header somebody else laid out. Said plainly instead, because on iPhone OS 2 this is fatal and looks
        // exactly like every other reason an app won't open.
        if major <= 2, !unsigned.isEmpty {
            lines.append("No code signature at all: \(unsigned.joined(separator: ", ")). iPhone OS \(major) "
                + "refuses to run an unsigned program, so this app will not open on this device. Later ones will.")
        }
        if !encrypted.isEmpty {
            lines.append("Still FairPlay-encrypted: \(encrypted.joined(separator: ", ")). Only the device the app "
                + "was bought on can undo that, so this copy will not open however it is installed.")
        }
        if mended > 1 { lines.append("Signed \(mended) binaries in the bundle again.") }
        if seen.isEmpty {
            lines.append("No Mach-O binary found anywhere in this bundle, which should be impossible for an app.")
        } else {
            lines.append("Code in this bundle: " + seen.prefix(6).joined(separator: "; ")
                + (seen.count > 6 ? "; and \(seen.count - 6) more" : ""))
        }
        return lines
    }

    /// How much the running device has written to its serial console so far.
    nonisolated static func serialLength() -> Int {
        (try? FileManager.default.attributesOfItem(atPath: LTMLog.serialURL.path)[.size] as? NSNumber)?.intValue ?? 0
    }

    /// Whether the console has said `needle` since it was `mark` bytes long. The kernel reports a refused code
    /// signature here and nowhere else -- no crash report, nothing in ASL, and all SpringBoard says is that the
    /// app cannot be opened -- so this is the one place an answer exists.
    nonisolated static func serialSaid(_ needle: String, after mark: Int) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: LTMLog.serialURL) else { return false }
        defer { try? handle.close() }
        try? handle.seek(toOffset: UInt64(max(0, mark)))
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return false }
        return String(decoding: data, as: UTF8.self).contains(needle)
    }

    typealias BundleFile = (local: URL, guest: String, size: Int, executable: Bool)

    /// The bundle's folders and files, as guest paths under `appPath` (links are skipped: the agent can't make them).
    /// The container's `iTunesMetadata.plist`, written into `work` and returned as one more file to upload.
    /// Returns nil if it cannot be serialized or written, which is never fatal: the install carries on without it.
    nonisolated static func iTunesMetadata(
        info: [String: Any], display: String, bundleID: String, container: String, in work: URL
    ) -> BundleFile? {
        var meta: [String: Any] = [
            "kind": "software",
            "fileExtension": "ipa",
            "softwareVersionBundleId": bundleID,
            "bundleDisplayName": display,
            "itemName": display,
            "playlistName": display,
        ]
        if let short = info["CFBundleShortVersionString"] as? String { meta["bundleShortVersionString"] = short }
        if let version = info["CFBundleVersion"] as? String { meta["bundleVersion"] = version }
        let url = work.appendingPathComponent("iTunesMetadata.plist")
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: meta, format: .xml, options: 0), (try? data.write(to: url)) != nil
        else { return nil }
        return (url, container + "/iTunesMetadata.plist", data.count, false)
    }

    nonisolated static func walk(bundle: URL, appPath: String, executable: String)
        -> (folders: [String], files: [BundleFile], skipped: Int)
    {
        var folders: [String] = []
        var files: [BundleFile] = []
        var skipped = 0
        let base = bundle.path
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: keys) else {
            return ([], [], 0)
        }
        while let url = walker.nextObject() as? URL {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let full = url.resolvingSymlinksInPath().path
            guard full.hasPrefix(base) else { continue }
            let relative = String(full.dropFirst(base.count))
            if relative.isEmpty { continue }
            if relative.contains("\n") || values?.isSymbolicLink == true {
                skipped += 1
                continue
            }
            if values?.isDirectory == true {
                folders.append(appPath + relative)
            } else {
                let isExec = relative == "/" + executable || FileManager.default.isExecutableFile(atPath: url.path)
                files.append((url, appPath + relative, values?.fileSize ?? 0, isExec))
            }
        }
        return (folders, files, skipped)
    }

    /// Where the archive waits in the guest while lt-unpack reads it (it unlinks it when done).
    static let archiveGuestPath = "/tmp/lt-install.ltpk"

    /// The fast path: the bundle packed here (InstallPack), sent as one file, written by lt-unpack in the guest with
    /// the owner set and one sync. false (after cleaning up) if any step fails, and the caller goes file by file.
    func installByArchive(
        folders: [String], files: [BundleFile], uid: Int, gid: Int, display: String,
        progress: @escaping (Double, String) -> Void
    ) async -> Bool {
        guard ops.contains("putpart"), ops.contains("spawn"), await ensureUnpacker() else { return false }
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("lt-install-\(UUID().uuidString).ltpk")
        defer { try? FileManager.default.removeItem(at: local) }
        progress(0.08, "Packing \(display)\u{2026}")
        do {
            try await Task.detached(priority: .userInitiated) {
                try InstallPack.write(folders: folders, files: files, to: local)
            }.value
        } catch {
            log("Packing failed (\(error.localizedDescription)); copying file by file")
            return false
        }
        let started = Date()
        let sent = await putFile(localURL: local, guestPath: Self.archiveGuestPath, mode: "0600") { done, total in
            let fraction = Double(done) / Double(max(total, 1))
            progress(0.1 + 0.75 * fraction, "Copying \(display)\u{2026} " + String(format: "%.0f%%", fraction * 100))
        }
        guard sent else {
            log("Sending the archive failed; copying file by file")
            _ = await request("unlink \(Self.archiveGuestPath)")
            return false
        }
        progress(0.86, "Unpacking \(display)\u{2026}")
        guard let r = await run([GuestUnpackBinary.guestPath, String(uid), String(gid), Self.archiveGuestPath], timeout: 600)
        else {
            log("lt-unpack didn\u{2019}t answer; copying file by file")
            _ = await request("unlink \(Self.archiveGuestPath)")
            return false
        }
        guard r.status == 0 else {
            log("lt-unpack failed (exit \(r.status): \(r.status == 2 ? "bad archive" : r.status == 3 ? "a file could not be written" : "error")); copying file by file")
            _ = await request("unlink \(Self.archiveGuestPath)")
            return false
        }
        log("Installed \(files.count) files and \(folders.count) folders from one archive in \(Int(Date().timeIntervalSince(started))) s")
        return true
    }

    /// Where an .ipa waits for installd.
    ///
    /// PublicStaging is iOS's own staging directory — the one AFC exposes and the one every tool that has ever
    /// driven this API (ideviceinstaller, iTunes) copies a package into before asking for it by name. This used to
    /// use a folder of our own under /var/mobile/Media, which is the same volume and the same owner, and installd
    /// refused every time. Update 66's timing is what made that suspicious: the refusal came **one second** after
    /// lt-install started, on a 21 MB package that cannot even be unzipped in a second on an emulated CPU, so
    /// installd was turning it down before looking inside it — the shape of a path check, not a signature check.
    static let installStaging = "/var/mobile/Media/PublicStaging"
    /// What AFC (and so installation_proxy) calls that folder: paths there are relative to /var/mobile/Media.
    static let mediaRoot = "/var/mobile/Media/"
    /// Where lt-install looks for the path when argv reaches it empty. lt-install.S has this spelled out as a
    /// string, so the two must agree: change one and change the other.
    static let installPathFile = installStaging + "/lt-install.path"

    /// Hands the .ipa to installd (lt-install: MobileInstallationInstall). The app's path once installd has listed
    /// it, or nil when this way didn't work, after saying why, so the caller can install it by hand instead.
    private func installThroughInstalld(
        ipa: URL, bundleID: String, display: String, progress: @escaping (Double, String) -> Void
    ) async throws -> String? {
        progress(0.06, "Preparing the device\u{2026}")
        guard (try? await ensureHelper()) != nil,
            (try? await runHelper(uid: 501, gid: 501, paths: [Self.installStaging],
                what: "make the install folder")) != nil,
            await ensureInstaller()
        else {
            log("installd: the install helpers didn\u{2019}t go in; installing \(display) by hand")
            return nil
        }
        let staged = Self.installStaging + "/" + UUID().uuidString + ".ipa"
        let sent = await putFile(localURL: ipa, guestPath: staged, mode: "0644") { done, total in
            let fraction = Double(done) / Double(max(total, 1))
            progress(0.08 + 0.72 * fraction, "Copying \(display)\u{2026} " + String(format: "%.0f%%", fraction * 100))
        }
        defer {
            Task { @MainActor in
                _ = await self.unlink(path: staged)
                _ = await self.unlink(path: Self.installPathFile)
            }
        }
        guard sent else {
            log("installd: the .ipa didn\u{2019}t copy in; installing \(display) by hand")
            return nil
        }
        try? await runHelper(uid: 501, gid: 501, paths: [staged], what: "hand the .ipa to mobile")
        try Task.checkCancellation()

        // installd unzips, checks (AppSync answers the signature check), places and registers the app. A big app
        // takes it a while on an emulated CPU, so the wait is long; the agent's spawn reports when it has finished.
        progress(0.82, "Installing \(display)\u{2026}")
        // Give installd somewhere to write before asking it for anything, so a refusal leaves its own words behind.
        // installd's job goes back the way the device shipped it before we ask it for anything. Update 64 had
        // rewritten it to capture a stderr installd never writes to, and left a system daemon running from our
        // edit; that is the last thing in this path this app changed and did not control.
        await restoreInstalldJob()
        let started = Date()
        // Two spellings of the same file. installd is handed an absolute path here, but the API has always been
        // driven through installation_proxy, which passes a path relative to /var/mobile/Media ("PublicStaging/
        // foo.ipa") — and a path check that only accepts the relative form would look exactly like what update 66
        // saw. A refusal costs about a second, so both are tried rather than guessed between.
        // The same path, written where lt-install can read it for itself. lt-install takes the path on the command
        // line when it has one, and reads this file when it doesn't: whether argv survives dyld's hand-off into a
        // dynamically linked program with an LC_UNIXTHREAD entry is the one thing in this path nobody has measured,
        // and a one-line file costs nothing next to a refusal that costs an update. If argv does arrive this file is
        // never opened; if it doesn't, the install still happens and lt-install prints a line saying so.
        _ = await putData(Data((staged + "\n").utf8), guestPath: Self.installPathFile, mode: "0644")
        var result = await run([GuestInstallBinary.guestPath, staged], timeout: 900)
        var output = result.map { String(decoding: $0.output, as: UTF8.self) } ?? ""
        func answer(_ text: String) -> Int? {
            text.split(separator: "\n").last { $0.hasPrefix("lt-install: ") }
                .flatMap { Int($0.dropFirst("lt-install: ".count).trimmingCharacters(in: .whitespaces)) }
        }
        // Codes lt-install prints when it never got as far as installd. Separating them from -1 is the whole point
        // of update 69: MobileInstallationInstall returns -1 for a refusal, and lt-install used to print -1 for a
        // missing argument too, so five updates read "installd turned it down" off a line that may have meant
        // "lt-install was handed no path". Nothing downstream of these codes is worth doing.
        let neverReachedInstalld: Set<Int> = [-2, -3, -4, -5, -6, -7, -8]
        // Then as mobile, if root was refused.
        //
        // The same lt-install, the same .ipa and the same options install fine on iOS 4 and 5 and are refused on
        // 6 — so none of the marshalling is wrong, and the one thing this has never varied is who is asking. The
        // agent spawns as root; iTunes installs through installation_proxy as mobile, which owns the staged
        // package and its container. iOS 6 is the release that tightened installd. Root is tried first because
        // that is what 4 and 5 already accept, so nothing that works today changes.
        if let first = answer(output), first != 0, !neverReachedInstalld.contains(first) {
            log("installd: turned it down as root (\(first)); asking again as mobile, which is who "
                + "installation_proxy is when iTunes installs")
            let asMobile = await run([GuestInstallBinary.guestPath, staged, "501"], timeout: 900)
            let mobileText = asMobile.map { String(decoding: $0.output, as: UTF8.self) } ?? ""
            if answer(mobileText) == 0 {
                log("installd took it as mobile. Root was the whole problem.")
                result = asMobile
                output = mobileText
            } else if let code = answer(mobileText) {
                log("installd: and turned it down as mobile too (\(code))")
            }
        }
        if let first = answer(output), first != 0, !neverReachedInstalld.contains(first),
            staged.hasPrefix(Self.mediaRoot)
        {
            let relative = String(staged.dropFirst(Self.mediaRoot.count))
            log("installd: turned down the absolute path (\(answer(output).map(String.init) ?? "?")); "
                + "asking again as \(relative), the way installation_proxy does")
            _ = await putData(Data((relative + "\n").utf8), guestPath: Self.installPathFile, mode: "0644")
            let again = await run([GuestInstallBinary.guestPath, relative], timeout: 900)
            let againText = again.map { String(decoding: $0.output, as: UTF8.self) } ?? ""
            if answer(againText) == 0 {
                result = again
                output = againText
            } else if answer(againText) != nil {
                log("installd: and turned down the relative path too (\(answer(againText).map(String.init) ?? "?"))")
            }
        }
        let code = answer(output)
        guard let code else {
            log("installd: no answer from lt-install (\(result.map { "status \($0.status)" } ?? "timed out")"
                + (output.isEmpty ? "" : ": " + output.trimmingCharacters(in: .whitespacesAndNewlines))
                + "); installing \(display) by hand")
            return nil
        }
        guard code == 0 else {
            let why: String
            switch code {
            case -2, -3: why = "a system framework it needs would not load"
            case -4, -5: why = "this iOS has no MobileInstallationInstall"
            case -6: why = "the path could not be passed on"
            case -7: why = "lt-install was started with no path at all \u{2014} installd was never called, so every "
                + "earlier refusal that read as installd\u{2019}s may have been this instead. argv is not reaching "
                + "the program through dyld\u{2019}s hand-off"
            case -8: why = "lt-install was handed a null path \u{2014} installd was never called"
            default: why = "installd turned it down (the usual reason is an unsigned app on a device whose installd "
                + "didn\u{2019}t get AppSync, but installd does not say which)"
            }
            // Everything lt-install printed, not just the code: installd's own words are the only way to tell a
            // signature refusal from a malformed .ipa or a full disk, and without them every failure has read as
            // "no AppSync" whether or not that was true.
            let detail = Self.installdStatus(in: output) ?? output
                .split(separator: "\n")
                .filter { !$0.hasPrefix("lt-install: ") }
                .joined(separator: " / ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // installd's own words, out of ASL — the one place they have ever been. Pointing its stderr at a file
            // caught nothing across three updates because installd does not use stderr.
            let said = await installdSaid(onOrAfter: started.addingTimeInterval(-120))
            log("installd: \(display) not installed, code \(code): \(why)"
                + (detail.isEmpty ? "" : " — lt-install said: " + detail)
                + (said.isEmpty ? " — and nothing in ASL mentions it, so either installd never ran at all or its "
                                + "store is somewhere this build doesn\u{2019}t look"
                                : " — ASL has this: " + said)
                + "; installing it by hand instead")
            // Whether AppSync is actually on this device, since "no AppSync" is the thing everyone assumes and
            // nobody has checked. Preparation is supposed to put libappsync.dylib on the system volume and name it
            // in installd's job so dyld inserts it. Both halves are files the agent can read, so read them: if the
            // dylib is missing, preparation didn't bake it; if it is there and the job doesn't name it, the job
            // edit didn't take; if both are right, AppSync is innocent and installd refused for some other reason
            // entirely — which is worth knowing before another update is spent on the wrong suspect.
            if !neverReachedInstalld.contains(code) {
                let dylib = await getFile("/usr/lib/libappsync.dylib")
                var named = false
                var jobFound = false
                // Why it could not be read, not just that it could not. "installd's job could not be read" on
                // 2.2.1 left two possibilities standing -- the job is somewhere else on that version, or it is
                // there and will not parse -- and they want different answers. So: which paths were tried, what
                // each one did, and if none of them worked, what IS in LaunchDaemons with "install" in its name.
                var tried: [String] = []
                for job in ["com.apple.mobile.installd", "com.apple.installd"] {
                    let path = "/System/Library/LaunchDaemons/\(job).plist"
                    guard let data = await getFile(path) else {
                        tried.append("\(job): no such file")
                        continue
                    }
                    guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
                        as? [String: Any]
                    else {
                        tried.append("\(job): \(data.count) bytes that would not parse as a plist")
                        continue
                    }
                    jobFound = true
                    let env = plist["EnvironmentVariables"] as? [String: String] ?? [:]
                    if (env["DYLD_INSERT_LIBRARIES"] ?? "").contains("libappsync") { named = true }
                    break
                }
                if !jobFound {
                    var detail = tried.joined(separator: "; ")
                    let daemons = await listDirectory("/System/Library/LaunchDaemons")
                        .map(\.name).filter { $0.localizedCaseInsensitiveContains("install") }
                    detail += daemons.isEmpty
                        ? ". Nothing in LaunchDaemons has \u{201C}install\u{201D} in its name, so on this version "
                            + "installd is started some other way and there is no job to carry the insertion"
                        : ". LaunchDaemons does hold: " + daemons.sorted().joined(separator: ", ")
                    log("installd\u{2019}s job: \(detail)")
                }
                log("AppSync on this device: libappsync.dylib \(dylib == nil ? "MISSING" : "present (\(dylib!.count) bytes)"), "
                    + "installd's job \(jobFound ? (named ? "names it" : "does NOT name it") : "could not be read")"
                    + (dylib != nil && named
                       ? " \u{2014} so AppSync is baked in and installd refused for another reason; send this log."
                       : " \u{2014} that is why it was refused. Rebuilding the device should fix it."))
            }
            // Don't pay for this twice. The next app this session goes straight to the hand install instead of
            // copying a whole .ipa in first only to be turned down again — that upload is half the time a big
            // install takes, and it was being spent on a refusal that never changes within a boot.
            installdRefuses = true
            if neverReachedInstalld.contains(code) { installdNeverReached = true }
            return nil
        }
        // installd has written the app list before it answers: the entry says where the app went.
        var path = "(installed by installd)"
        if let data = await getFile(Self.installationCache),
            let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
            let entry = (plist["User"] as? [String: Any])?[bundleID] as? [String: Any],
            let listed = entry["Path"] as? String
        {
            path = listed
        }
        log("installd installed \(display) (\(bundleID)) at \(path) in \(Int(Date().timeIntervalSince(started))) s")
        progress(1, "Installed \(display)")
        return path
    }

    /// Puts lt-install into the guest once per session; false if it can't.
    func ensureInstaller() async -> Bool {
        if installReady { return true }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("lt-install")
        guard (try? GuestInstallBinary.data.write(to: tmp)) != nil else { return false }
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard await putFile(localURL: tmp, guestPath: GuestInstallBinary.guestPath, mode: "0755") else {
            log("Could not put lt-install into the device")
            return false
        }
        installReady = true
        return true
    }

    /// Puts lt-notify into the guest once per session; false if it can't.
    func ensureNotifier() async -> Bool {
        if notifyReady { return true }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("lt-notify")
        guard (try? GuestNotifyBinary.data.write(to: tmp)) != nil else { return false }
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard await putFile(localURL: tmp, guestPath: GuestNotifyBinary.guestPath, mode: "0755") else {
            log("Could not put lt-notify into the device")
            return false
        }
        notifyReady = true
        return true
    }

    /// Puts lt-unpack into the guest once per session; false if it can't.
    func ensureUnpacker() async -> Bool {
        if unpackReady { return true }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("lt-unpack")
        guard (try? GuestUnpackBinary.data.write(to: tmp)) != nil else { return false }
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard await putFile(localURL: tmp, guestPath: GuestUnpackBinary.guestPath, mode: "0755") else {
            log("Could not put lt-unpack into the device; copying file by file")
            return false
        }
        unpackReady = true
        return true
    }

    /// The writable volume, for a helper whose usual home will not take it: iOS 7 mounts the system volume
    /// read-only, and nothing about these programs depends on living in /usr/local/bin.
    static let writableHelperDirectory = "/var/tmp"

    /// Puts one helper into the guest and says where it landed, or nil if nowhere would take it.
    func placeHelper(_ data: Data, named name: String, preferred: String) async -> String? {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        guard (try? data.write(to: tmp)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: tmp) }
        if await putFile(localURL: tmp, guestPath: preferred, mode: "0755") { return preferred }
        let elsewhere = Self.writableHelperDirectory + "/" + name
        guard await putFile(localURL: tmp, guestPath: elsewhere, mode: "0755") else { return nil }
        log("\(name) went to \(elsewhere): its usual place is read-only on this device")
        return elsewhere
    }

    /// Puts lt-mkdirs into the guest once per session.
    ///
    /// A stock guest has no way to make a folder, which is the whole reason this helper exists. Two guests will
    /// not have it, though, and both can manage without: iOS 7 mounts the volume it lives on read-only, so it
    /// cannot be written at all, and iPhone OS 2 kills it the moment it runs. Both of those devices are
    /// jailbroken in practice, and a jailbroken guest has a real `mkdir` -- so rather than fail the install, note
    /// that the helper is unusable and let runHelper use the device's own tools.
    func ensureHelper() async throws {
        if helperReady || helperUnusable { return }
        if let landed = await placeHelper(GuestHelperBinary.data, named: "lt-mkdirs",
                                          preferred: GuestHelperBinary.guestPath) {
            helperPath = landed
            helperReady = true
            return
        }
        if hasShell {
            helperUnusable = true
            log("The install helper couldn\u{2019}t be written, so the device\u{2019}s own mkdir will be used: \(lastLog)")
            return
        }
        throw InstallFailure(message: "Could not put the install helper into the device. \(lastLog)")
    }

    /// Makes the folders and sets the owner with the guest's own tools, for the devices lt-mkdirs cannot serve.
    ///
    /// `mkdir -p` makes what is missing and refuses, harmlessly, the paths that are already files -- its result is
    /// deliberately ignored, because the owner is what actually matters and that goes through the agent's own
    /// chown, which needs nothing installed in the guest at all.
    private func makeWithGuestTools(uid: Int, gid: Int, paths: [String]) async -> Bool {
        _ = await spawn(argv: ["/bin/mkdir", "-p"] + paths)
        var all = true
        for path in paths {
            let owned = await chown(uid: uid, gid: gid, path: path)
            if !owned { all = false }
        }
        return all
    }

    /// lt-mkdirs UID GID PATH..., in batches the agent takes: its spawn holds at most 64 arguments (agent-ops.h
    /// MAXARGS, the helper and its two numbers included) and a request at most 256 KiB.
    func runHelper(uid: Int, gid: Int, paths: [String], what: String) async throws {
        var batch: [String] = []
        var bytes = 0
        func flush() async throws {
            guard !batch.isEmpty else { return }
            // The helper could not be put there at all (iOS 7's read-only volume): go straight to the guest's own.
            if helperUnusable {
                guard await makeWithGuestTools(uid: uid, gid: gid, paths: batch) else {
                    throw InstallFailure(message: "The device couldn\u{2019}t \(what).")
                }
                batch.removeAll()
                bytes = 0
                return
            }
            let r = await run([helperPath, String(uid), String(gid)] + batch, timeout: 60)
            if let r, r.status == 0 {
                batch.removeAll()
                bytes = 0
                return
            }
            // It is there and it did not work -- iPhone OS 2 kills it outright (exit 137, SIGKILL). A jailbroken
            // guest has a real mkdir, so use that rather than fail: the first time this happens it is remembered,
            // so the rest of the install does not keep trying a helper this device will not run.
            let reason = r.map { $0.status < 0 ? String(cString: strerror(Int32(-$0.status))) : "exit \($0.status)" }
                ?? "no answer"
            if hasShell, await makeWithGuestTools(uid: uid, gid: gid, paths: batch) {
                if !helperUnusable {
                    helperUnusable = true
                    log("lt-mkdirs failed (\(reason)); using the device\u{2019}s own mkdir and chown instead")
                }
                batch.removeAll()
                bytes = 0
                return
            }
            log("lt-mkdirs failed: \(reason)")
            throw InstallFailure(message: "The device couldn\u{2019}t \(what) (\(reason)).")
        }
        for path in paths {
            batch.append(path)
            bytes += path.utf8.count + 1
            if batch.count >= 60 || bytes > 96 * 1024 { try await flush() }
        }
        try await flush()
    }

    /// The user apps the device lists, from MobileInstallation's cache (iPhone OS 2 and later; no jailbreak needed).
    /// Takes an app off the device. Nil when it is gone from the device's app list, or what went wrong.
    ///
    /// A device without a jailbreak has no `rm`, so the bundle's Info.plist and executable go (the agent can unlink
    /// files), which is what makes a folder an app; the rest of its files stay where they are. Then the app list: on
    /// iOS 5 and 6 iOS rebuilds it from the folders on disk, exactly as an install does since Update 75 (the list
    /// taken away, installd and SpringBoard stopped, the rebuilt list checked), and the old list minus this app goes
    /// back if no rebuild comes; on earlier versions the entry is taken out by hand. A jailbroken device removes the
    /// whole folder with `rm -rf` first.
    func uninstallApp(_ app: GuestApp) async -> String? {
        guard status == .alive, ops.contains("unlink"), ops.contains("get") else {
            return "The device\u{2019}s agent isn\u{2019}t running yet."
        }
        guard !app.bundleID.isEmpty, app.path.hasSuffix(".app") else { return "Halcyon doesn\u{2019}t know where this app is." }
        let major = Int((guestVersion ?? "3").prefix { $0 != "." }) ?? 3
        log("Removing \(app.name) (\(app.bundleID)) at \(app.path)")

        // 1. The bundle.
        if hasShell {
            let parent = (app.path as NSString).deletingLastPathComponent
            let target = parent.hasPrefix("/var/mobile/Applications/") && parent.count > "/var/mobile/Applications/".count
                ? parent : app.path
            _ = await spawn(argv: ["/bin/rm", "-rf", target])
        } else {
            var executable = ((app.path as NSString).lastPathComponent as NSString).deletingPathExtension
            if let data = await getFile(app.path + "/Info.plist"),
                let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                let name = info["CFBundleExecutable"] as? String, !name.isEmpty
            {
                executable = name
            }
            _ = await unlink(path: app.path + "/" + executable)
            _ = await unlink(path: app.path + "/Info.plist")
        }
        _ = await sync()

        // 2. The app list.
        guard major >= 2 else { return nil }      // iPhone OS 1 scans /Applications at start
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let data = await getFile(Self.installationCache),
            var cache = try? PropertyListSerialization.propertyList(from: data, options: [], format: &format) as? [String: Any]
        else { return "The app\u{2019}s files are gone, but the device\u{2019}s app list couldn\u{2019}t be read. Restart the device." }
        var user = cache["User"] as? [String: Any] ?? [:]
        user[app.bundleID] = nil
        cache["User"] = user
        guard let without = try? PropertyListSerialization.data(fromPropertyList: cache, format: format, options: 0) else {
            return "The app list couldn\u{2019}t be rewritten. Restart the device."
        }
        func putBack() async -> Bool {
            guard await putData(without, guestPath: Self.installationCache, mode: "0644") else { return false }
            _ = await chown(uid: 501, gid: 501, path: Self.installationCache)
            _ = await sync()
            return true
        }
        if major >= 5 {
            _ = await unlink(path: Self.installationCache)
            for base in ["icons", "smallicons", "spotlight"] {
                for scale in ["", "@2x"] {
                    for ext in ["", ".plist"] {
                        _ = await unlink(path: "/var/mobile/Library/Caches/com.apple.springboard-imagecache-" + base + scale + ext)
                    }
                }
            }
            _ = await sync()
            _ = await run(["/bin/launchctl", "stop", "com.apple.mobile.installd"], timeout: 15)
            _ = await run(["/bin/launchctl", "stop", "com.apple.SpringBoard"], timeout: 15)
            for _ in 0..<15 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let rebuilt = await getFile(Self.installationCache),
                    let list = try? PropertyListSerialization.propertyList(from: rebuilt, format: nil) as? [String: Any]
                else { continue }
                if (list["User"] as? [String: Any])?[app.bundleID] == nil {
                    log("iOS rebuilt its app list without \(app.name): removed")
                    return nil
                }
                log("iOS rebuilt its app list and \(app.name) is still in it; taking it out by hand")
                return await putBack() ? nil : "Couldn\u{2019}t update the app list. Restart the device."
            }
            log("No rebuilt app list after 30 seconds; putting the old one back without \(app.name)")
            guard await putBack() else { return "Couldn\u{2019}t put the app list back. Restart the device." }
            _ = await run(["/bin/launchctl", "stop", "com.apple.SpringBoard"], timeout: 15)
            return nil
        }
        guard await putBack() else { return "Couldn\u{2019}t update the app list. Restart the device." }
        _ = await run(["/bin/launchctl", "stop", "com.apple.mobile.installd"], timeout: 15)
        _ = await run(["/bin/launchctl", "stop", "com.apple.SpringBoard"], timeout: 15)
        log("Removed \(app.name) from the app list")
        return nil
    }

    func installedUserApps() async -> [GuestApp] {
        guard let data = await getFile(Self.installationCache),
            let cache = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let user = cache["User"] as? [String: Any]
        else { return [] }
        return user.compactMap { id, value in
            guard let entry = value as? [String: Any] else { return nil }
            let path = entry["Path"] as? String ?? ""
            let name = entry["CFBundleDisplayName"] as? String ?? entry["CFBundleName"] as? String
                ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            return GuestApp(bundleID: id, name: name, path: path)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

/// The archive lt-unpack reads (ios/guest-helper/lt-unpack.S), little-endian: "LTPK1\0\0\0", then records of type
/// (1 folder, 2 file, 0 end), mode, path length, data length, the NUL-terminated path padded to 4 bytes and a file's
/// bytes padded to 4 bytes. Folders come first, parents before children, as the walk lists them. Streamed to disk, so
/// a large app is never in memory whole.
enum InstallPack {
    static let magic = Data("LTPK1\u{0}\u{0}\u{0}".utf8)

    static func write(folders: [String], files: [GuestAgent.BundleFile], to url: URL) throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: url.path, contents: nil) else {
            throw GuestAgent.InstallFailure(message: "Couldn\u{2019}t make the install archive.")
        }
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        func u32(_ v: Int) -> Data {
            var x = UInt32(truncatingIfNeeded: v).littleEndian
            return Data(bytes: &x, count: 4)
        }
        func record(_ type: Int, _ mode: Int, _ path: String, _ length: Int) throws {
            var p = Data(path.utf8)
            p.append(0)
            while p.count % 4 != 0 { p.append(0) }
            guard p.count <= 1024 else {
                throw GuestAgent.InstallFailure(message: "A path in the app is too long for the device: \(path)")
            }
            try out.write(contentsOf: u32(type) + u32(mode) + u32(p.count) + u32(length) + p)
        }
        try out.write(contentsOf: magic)
        for folder in folders { try record(1, 0o755, folder, 0) }
        for file in files {
            let size = (try fm.attributesOfItem(atPath: file.local.path)[.size] as? NSNumber)?.intValue ?? 0
            try record(2, file.executable ? 0o755 : 0o644, file.guest, size)
            let input = try FileHandle(forReadingFrom: file.local)
            defer { try? input.close() }
            var copied = 0
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try out.write(contentsOf: chunk)
                copied += chunk.count
            }
            guard copied == size else {
                throw GuestAgent.InstallFailure(message: "\(file.local.lastPathComponent) changed while it was packed.")
            }
            let pad = (4 - size % 4) % 4
            if pad > 0 { try out.write(contentsOf: Data(count: pad)) }
        }
        try out.write(contentsOf: u32(0) + u32(0) + u32(0) + u32(0))
    }
}
