import SwiftUI
import UIKit
import UniformTypeIdentifiers

// Apps and Files on the running guest, over the guest agent (no USB). Works best on a jailbroken device, where the
// agent can read /Applications and /var; a stock device can still list what the agent sees and launch apps by id.

// MARK: - Apps

@MainActor
final class AppsModel: ObservableObject {
    @Published var apps: [GuestAgent.GuestApp] = []
    @Published var loading = false
    @Published var error: String?

    let agent: GuestAgent

    init(agent: GuestAgent) { self.agent = agent }

    func reload() {
        guard !loading else { return }
        loading = true
        error = nil
        Task {
            // Apps installed from here (and from the App Store, on 2.x and later) are in MobileInstallation's cache,
            // which the agent can read on any device; a jailbroken one also has its /Applications listed.
            var list = await agent.installedUserApps()
            if agent.hasShell {
                let system = await agent.listApps()
                let known = Set(list.map { $0.bundleID })
                let extra = system.filter { !known.contains($0.bundleID) }
                list += extra
            }
            self.apps = list
            if list.isEmpty {
                self.error = "No apps installed yet. Install an .ipa or get one from the Legacy Store."
            }
            self.loading = false
        }
    }

    func launch(_ app: GuestAgent.GuestApp) async {
        if app.bundleID.isEmpty {
            self.error = "This app has no bundle id; Halcyon can't launch it by name."
            return
        }
        _ = await agent.launchApp(bundleID: app.bundleID)
    }

    @Published var busy: String?
    /// What went wrong with the last removal, shown above the list (error is for an empty one).
    @Published var note: String?

    /// Removes the app (GuestAgent.uninstallApp). The Home screen restarts on the way, which takes a few seconds.
    func delete(_ app: GuestAgent.GuestApp) async {
        guard busy == nil else { return }
        busy = "Removing \(app.name)\u{2026} The Home screen restarts on the way."
        let problem = await agent.uninstallApp(app)
        busy = nil
        note = problem
        reload()
    }
}

struct AppsBrowserView: View {
    @StateObject private var model: AppsModel
    let onDismiss: () -> Void

    init(agent: GuestAgent, onDismiss: @escaping () -> Void) {
        _model = StateObject(wrappedValue: AppsModel(agent: agent))
        self.onDismiss = onDismiss
    }

    var body: some View {
        NavigationView {
            ZStack {
                LTBackground()
                content
            }
            .navigationTitle("Apps on the Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { onDismiss() }.foregroundStyle(Theme.accent)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { model.reload() } label: { Image(systemName: "arrow.clockwise") }
                        .foregroundStyle(Theme.accent)
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear { model.reload() }
    }

    @ViewBuilder private var content: some View {
        if let busy = model.busy {
            VStack(spacing: 10) {
                ProgressView().tint(Theme.accent)
                Text(busy).font(.system(size: 12, design: .rounded)).foregroundStyle(Theme.secondaryText)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            }
        } else if model.loading && model.apps.isEmpty {
            VStack(spacing: 10) {
                ProgressView().tint(Theme.accent)
                Text("Reading /Applications\u{2026}").font(.system(size: 12, design: .rounded)).foregroundStyle(Theme.secondaryText)
            }
        } else if model.apps.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "tray").font(.system(size: 36)).foregroundStyle(Theme.secondaryText)
                Text(model.error ?? "No apps found.").font(.system(size: 13, design: .rounded)).foregroundStyle(Theme.secondaryText)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 6) {
                    if let note = model.note {
                        Text(note).font(.system(size: 12, design: .rounded)).foregroundStyle(Theme.warning)
                            .multilineTextAlignment(.center).padding(.bottom, 4)
                    }
                    ForEach(model.apps) { app in appRow(app) }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
    }

    private func appRow(_ app: GuestAgent.GuestApp) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "app.fill")
                .font(.system(size: 20))
                .foregroundStyle(Theme.accent)
                .frame(width: 36, height: 36)
                .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.system(size: 14, weight: .semibold, design: .rounded)).foregroundStyle(Theme.primaryText)
                Text(app.bundleID.isEmpty ? app.path : app.bundleID)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            Menu {
                Button {
                    Task { await model.launch(app) }
                } label: { Label("Launch", systemImage: "arrow.up.forward.app") }
                    .disabled(app.bundleID.isEmpty)
                Button(role: .destructive) {
                    Task { await model.delete(app) }
                } label: { Label("Delete", systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 20)).foregroundStyle(Theme.accent)
                    .frame(width: 34, height: 34)
            }
        }
        .padding(10)
        .background(Theme.ink.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Files

@MainActor
final class FilesModel: ObservableObject {
    @Published var path = "/"
    @Published var entries: [GuestAgent.GuestFile] = []
    @Published var loading = false
    @Published var error: String?
    /// Narrows the list to names containing this. Cleared when the folder changes.
    @Published var filter = ""

    let agent: GuestAgent

    init(agent: GuestAgent) { self.agent = agent }

    func load(_ path: String) {
        if path != self.path { filter = "" }
        self.path = path
        loading = true
        error = nil
        Task {
            // A folder is listed by running `ls` inside the device, and that comes back empty both when the folder
            // really is empty and when the guest was too busy or too freshly awake to answer in time. The two used
            // to look identical, so one slow answer left the browser showing "Empty folder" until it was closed and
            // opened again. Ask a few times before believing it.
            var list = await agent.listDirectory(path)
            var attempt = 0
            while list.isEmpty && attempt < 3 && agent.hasShell {
                attempt += 1
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard self.path == path else { return }   // moved on while waiting
                list = await agent.listDirectory(path)
            }
            guard self.path == path else { return }
            entries = list
            let live = agent.status == .alive
            if !agent.hasShell {
                error = "The guest doesn\u{2019}t have shell tools. Jailbreak it to browse its filesystem."
            } else if list.isEmpty && !live {
                error = "The device isn\u{2019}t answering. Wake it, give it a moment, then try again."
            } else if list.isEmpty {
                error = "Empty folder, or the agent couldn\u{2019}t read it."
            }
            loading = false
        }
    }

    func parent() {
        guard path != "/" else { return }
        let url = URL(fileURLWithPath: path)
        load(url.deletingLastPathComponent().path)
    }

    func open(_ entry: GuestAgent.GuestFile) {
        guard entry.isDirectory else { return }
        let next = (path as NSString).appendingPathComponent(entry.name)
        load(next)
    }

    func delete(_ entry: GuestAgent.GuestFile) async {
        let target = (path as NSString).appendingPathComponent(entry.name)
        _ = entry.isDirectory ? await agent.spawn(argv: ["/bin/rm", "-rf", target]) : nil
        if !entry.isDirectory { _ = await agent.unlink(path: target) }
        load(path)
    }

    /// What the list shows: everything, or the names that match what was typed. The filter is over this folder
    /// only -- the agent lists one folder at a time, and walking the whole device to search it would take longer
    /// than anyone would wait on hardware this slow.
    var shown: [GuestAgent.GuestFile] {
        let wanted = filter.trimmingCharacters(in: .whitespaces)
        return wanted.isEmpty ? entries : entries.filter { $0.name.localizedCaseInsensitiveContains(wanted) }
    }

    /// A copy of one of the device's files in this phone's temporary folder, ready for the share sheet: the way
    /// to get a file off the device and look at it, or send it on.
    func export(_ entry: GuestAgent.GuestFile) async -> URL? {
        let target = (path as NSString).appendingPathComponent(entry.name)
        guard let data = await agent.getFile(target) else { return nil }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(entry.name)
        do {
            try data.write(to: out, options: .atomic)
            return out
        } catch {
            return nil
        }
    }

    /// Put a file from this phone into the folder being shown. Returns what went wrong, or nil.
    func add(_ local: URL) async -> String? {
        let target = (path as NSString).appendingPathComponent(local.lastPathComponent)
        let ok = await agent.putFile(localURL: local, guestPath: target, mode: "0644")
        load(path)
        return ok ? nil : "Couldn\u{2019}t write \(local.lastPathComponent) into \(path)."
    }
}

struct FilesBrowserView: View {
    @StateObject private var model: FilesModel
    let onDismiss: () -> Void
    /// A file copied off the device, waiting for the share sheet.
    @State private var shareItem: ShareItem?
    @State private var importing = false
    /// What is happening right now, while it happens: copying a file either way takes a moment on this hardware.
    @State private var busy: String?

    init(agent: GuestAgent, onDismiss: @escaping () -> Void) {
        _model = StateObject(wrappedValue: FilesModel(agent: agent))
        self.onDismiss = onDismiss
    }

    var body: some View {
        NavigationView {
            ZStack {
                LTBackground()
                VStack(spacing: 0) {
                    pathBar
                    searchBar
                    if let busy {
                        Text(busy)
                            .font(.system(size: 11, design: .rounded))
                            .foregroundStyle(Theme.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16).padding(.bottom, 6)
                    }
                    content
                }
            }
            .navigationTitle("Files on the Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { onDismiss() }.foregroundStyle(Theme.accent)
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 14) {
                        Button { importing = true } label: { Image(systemName: "plus") }
                        Button { model.load(model.path) } label: { Image(systemName: "arrow.clockwise") }
                    }
                    .foregroundStyle(Theme.accent)
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear { model.load("/") }
        .sheet(item: $shareItem) { item in ActivityView(items: [item.url]) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let picked = urls.first else { return }
            Task {
                // A file handed over by the picker lives outside this app until it is opened for reading.
                let scoped = picked.startAccessingSecurityScopedResource()
                defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
                busy = "Copying \(picked.lastPathComponent) onto the device\u{2026}"
                let failure = await model.add(picked)
                busy = nil
                if let failure { model.error = failure }
            }
        }
    }

    private var pathBar: some View {
        HStack(spacing: 10) {
            Button { model.parent() } label: {
                Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(model.path == "/" ? Theme.tertiaryText : Theme.accent)
                    .padding(8).background(Theme.ink.opacity(0.08), in: Circle())
            }
            .disabled(model.path == "/")
            Text(model.path)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Theme.primaryText.opacity(0.75))
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(1).truncationMode(.head)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    @ViewBuilder private var content: some View {
        if model.loading && model.entries.isEmpty {
            Spacer()
            ProgressView().tint(Theme.accent)
            Spacer()
        } else if model.entries.isEmpty {
            Spacer()
            VStack(spacing: 14) {
                Text(model.error ?? "Empty.").font(.system(size: 13, design: .rounded))
                    .foregroundStyle(Theme.secondaryText).multilineTextAlignment(.center).padding(.horizontal, 24)
                // Without this the only way out of a folder that answered badly was to close the browser and open
                // it again, which is how it was found.
                Button { model.load(model.path) } label: {
                    Label("Try again", systemImage: "arrow.clockwise")
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(Theme.ink.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    if model.shown.isEmpty {
                        Text("Nothing here matches \u{201C}\(model.filter)\u{201D}.")
                            .font(.system(size: 13, design: .rounded))
                            .foregroundStyle(Theme.secondaryText)
                            .padding(.top, 24)
                    }
                    ForEach(model.shown) { entry in entryRow(entry) }
                }
                .padding(.horizontal, 16).padding(.bottom, 20)
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 12))
                .foregroundStyle(Theme.tertiaryText)
            TextField("Filter this folder", text: $model.filter)
                .font(.system(size: 13, design: .rounded))
                .foregroundStyle(Theme.primaryText)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            if !model.filter.isEmpty {
                Button { model.filter = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 13))
                        .foregroundStyle(Theme.tertiaryText)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Theme.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, 16).padding(.bottom, 8)
    }

    private func entryRow(_ entry: GuestAgent.GuestFile) -> some View {
        Button { model.open(entry) } label: {
            HStack(spacing: 12) {
                Image(systemName: entry.isDirectory ? "folder.fill" : "doc")
                    .foregroundStyle(entry.isDirectory ? Theme.accent : Theme.secondaryText)
                    .frame(width: 22)
                Text(entry.name).font(.system(size: 13, design: .rounded)).foregroundStyle(Theme.primaryText)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                if !entry.isDirectory && entry.size > 0 {
                    Text(Transfer.format(entry.size))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Theme.secondaryText)
                }
                if entry.isDirectory {
                    Image(systemName: "chevron.right").font(.system(size: 11)).foregroundStyle(Theme.tertiaryText)
                }
            }
            .padding(.vertical, 10).padding(.horizontal, 12)
            .background(Theme.ink.opacity(0.03), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // A context menu, not swipeActions: those only work inside a List, and this is a LazyVStack, so the
        // delete that used to live there could never be reached.
        .contextMenu {
            if !entry.isDirectory {
                Button {
                    Task {
                        busy = "Copying \(entry.name) off the device\u{2026}"
                        let copied = await model.export(entry)
                        busy = nil
                        if let copied {
                            shareItem = ShareItem(url: copied)
                        } else {
                            model.error = "Couldn\u{2019}t read \(entry.name) off the device."
                        }
                    }
                } label: { Label("Export\u{2026}", systemImage: "square.and.arrow.up") }
            }
            Button(role: .destructive) {
                Task { await model.delete(entry) }
            } label: { Label("Delete", systemImage: "trash") }
        }
    }
}

// MARK: - Help

struct HelpView: View {
    let onDismiss: () -> Void
    var body: some View {
        NavigationView {
            ZStack {
                LTBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        section("JIT", symbol: "bolt.fill",
                            "Halcyon runs the guest through a JIT translator. Enable it first with StikDebug "
                            + "(script universal.js) or in LiveContainer (Launch with JIT). Without it the app falls back to "
                            + "the interpreter, which is many times slower.")
                        section("Add a device", symbol: "plus.circle",
                            "Add Device downloads the Mac release once (about 390 MB) and takes the boot ROMs and the "
                            + "ready-made iPod touch out of it. From there you can either boot that iPod or prepare a "
                            + "different version from its catalog IPSW, on the phone.")
                        section("Running", symbol: "iphone",
                            "The emulator shows the device's screen. Tap the home circle to go home, the power icon to "
                            + "wake or sleep, and the \u{2026} menu for extra actions. iPhone volume buttons raise and lower "
                            + "the guest's volume; the hardware keyboard, if you have one, types into the focused field.")
                        section("Views", symbol: "square.on.square",
                            "Three ways to look at the device: with the device around the screen, a plain screen on a dark "
                            + "stage, or full-screen with only the home button (tap the \u{22EF} in the corner to bring back "
                            + "the rest). Switch in the \u{2026} menu.")
                        section("Apps", symbol: "bag",
                            "Legacy Store lists apps that run on this device and installs them. Apps on the device shows what "
                            + "is installed and can launch or remove them, with or without a jailbreak.")
                        section("Save & quit", symbol: "tray.and.arrow.down",
                            "The emulator can save its full state before closing; the next launch restores it in seconds. "
                            + "If the device uses live GL state (the home screen), save may refuse\u{2014}go into an app first.")
                        section("Known limits", symbol: "exclamationmark.triangle",
                            "Preparing iOS 4 or iPad firmware needs a helper process iOS can\u{2019}t start; those devices "
                            + "stay Mac-only. The USB install path for IPAs is still a probe\u{2014}on this phone they go in "
                            + "through the guest agent.")
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Help")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { onDismiss() }.foregroundStyle(Theme.accent)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func section(_ title: String, symbol: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.primaryText)
            Text(body)
                .font(.system(size: 12, design: .rounded))
                .foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(Theme.ink.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Carrier, calls and messages (the emulated baseband)

/// The iPhones carry a fake cellular modem the emulator drives by property name, so the carrier in the status bar,
/// the signal, an incoming call and an incoming text are all real to the guest rather than a picture of one. An
/// iPod touch has no modem, which is why this screen only appears for a phone.
struct CarrierEditor: View {
    let agent: GuestAgent?
    @ObservedObject var modem: ModemController
    let onDismiss: () -> Void

    @State private var carrier = UserDefaults.standard.string(forKey: "carrier") ?? "Halcyon"
    @State private var bars = UserDefaults.standard.object(forKey: "carrierBars") as? Int ?? 4
    @State private var callNumber = UserDefaults.standard.string(forKey: "callNumber") ?? "+15551234567"
    @State private var textNumber = UserDefaults.standard.string(forKey: "textNumber") ?? "+15551234567"
    @State private var textBody = "hello world from 2007!"
    /// Seconds to wait before the call or the text arrives; 0 is "now", which is what the buttons always did.
    @State private var delay = UserDefaults.standard.integer(forKey: "modemDelay")
    @State private var message = ""
    @State private var busy = false
    @StateObject private var keyboard = KeyboardInset()

    var body: some View {
        NavigationView {
            ZStack {
                LTBackground()
                ScrollView {
                    VStack(spacing: 18) {
                        header
                        networkCard
                        if modem.isAvailable {
                            callCard
                            textCard
                        } else {
                            unavailableCard
                        }
                        if !message.isEmpty {
                            Text(message)
                                .font(.system(size: 12, design: .rounded))
                                .foregroundStyle(Theme.secondaryText)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                        }
                        Spacer(minLength: 24)
                    }
                    .padding(.top, 12)
                    .padding(.bottom, keyboard.height)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("Carrier")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { onDismiss() }.foregroundStyle(Theme.accent)
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear { modem.startPolling() }
        .onDisappear { modem.stopPolling() }
    }

    // MARK: Pieces

    private var header: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().fill(Theme.accentGlow).frame(width: 80, height: 80).blur(radius: 26)
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 32, weight: .thin))
                    .foregroundStyle(Theme.primaryText.opacity(0.9))
            }
            Text(modem.status?.summary ?? "No modem on this device")
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(Theme.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
    }

    private var networkCard: some View {
        card("NETWORK", icon: "dot.radiowaves.up.forward") {
            field("Name in the status bar", text: $carrier)
            HStack {
                Text("Signal")
                    .font(.system(size: 13, design: .rounded))
                    .foregroundStyle(Theme.secondaryText)
                Spacer()
                ForEach(1...5, id: \.self) { step in
                    Button {
                        bars = step
                        UserDefaults.standard.set(step, forKey: "carrierBars")
                        if modem.isAvailable { _ = modem.setSignal(bars: step) }
                    } label: {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(step <= bars ? Theme.ink.opacity(0.9) : Theme.ink.opacity(0.16))
                            .frame(width: 7, height: CGFloat(6 + step * 3))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 2)
            Button {
                apply()
            } label: {
                Text(busy ? "Applying\u{2026}" : "Apply")
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.onAccent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(busy || carrier.isEmpty)
            .padding(.top, 4)
        }
    }

    private var callCard: some View {
        card("CALLING", icon: "phone.fill") {
            field("Calling from", text: $callNumber, keyboard: .phonePad)
            delayPicker
            countdown()
            HStack(spacing: 10) {
                action(delay == 0 ? "Ring the device" : "Ring in \(ModemController.spell(delay))",
                       icon: "phone.arrow.down.left", tint: Theme.accent) {
                    UserDefaults.standard.set(callNumber, forKey: "callNumber")
                    message = modem.schedule(.init(kind: .call, number: callNumber, delay: delay))
                }
                action("Hang up", icon: "phone.down.fill", tint: Theme.ink.opacity(0.12)) {
                    message = modem.hangUpRemotely()
                }
            }
            action("Answer from the other end", icon: "phone.fill", tint: Theme.ink.opacity(0.12)) {
                message = modem.answerRemotely()
            }
            Text("The device has to be on the network before it can ring. Answer on the device itself, or use the button above to have the caller pick up. Set a delay and the 2007 phone rings itself while you put this one down.")
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(Theme.secondaryText)
        }
    }

    private var textCard: some View {
        card("TEXTING", icon: "message.fill") {
            field("From", text: $textNumber, keyboard: .phonePad)
            field("Message", text: $textBody)
            delayPicker
            countdown()
            action(delay == 0 ? "Send to the device" : "Send in \(ModemController.spell(delay))",
                   icon: "paperplane.fill", tint: Theme.accent) {
                UserDefaults.standard.set(textNumber, forKey: "textNumber")
                message = modem.schedule(.init(kind: .text(textBody), number: textNumber, delay: delay))
            }
        }
    }

    private var unavailableCard: some View {
        card("CALLS AND MESSAGES", icon: "exclamationmark.circle") {
            Text("This device has no modem, so calls and texts aren\u{2019}t available. The name above is still written to the device for its status bar.")
                .font(.system(size: 12, design: .rounded))
                .foregroundStyle(Theme.secondaryText)
        }
    }

    // MARK: Building blocks

    @ViewBuilder
    /// When it should arrive. 0 keeps the old behaviour, so the plain button is still one tap.
    private var delayPicker: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("When")
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(Theme.secondaryText)
            Picker("When", selection: $delay) {
                Text("Now").tag(0)
                Text("15s").tag(15)
                Text("30s").tag(30)
                Text("1m").tag(60)
                Text("5m").tag(300)
            }
            .pickerStyle(.segmented)
            .onChange(of: delay) { seconds in UserDefaults.standard.set(seconds, forKey: "modemDelay") }
        }
    }

    /// The countdown, while something is waiting to arrive. There is only ever one of these at a time, so both
    /// cards show the same one.
    @ViewBuilder
    private func countdown() -> some View {
        if let waiting = modem.alarm {
            HStack(spacing: 8) {
                Image(systemName: waiting.isCall ? "phone.arrow.down.left" : "message.fill")
                    .font(.system(size: 12, weight: .semibold))
                Text("\(waiting.isCall ? "Ringing" : "Texting") \(waiting.number) in "
                     + ModemController.spell(modem.secondsLeft))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                Spacer(minLength: 0)
                Button("Cancel") { message = modem.cancelAlarm() }
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
            }
            .foregroundStyle(Theme.primaryText)
            .padding(10)
            .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func card<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon)
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(Theme.secondaryText)
            content()
        }
        .padding(14)
        .background(Theme.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 18)
    }

    private func field(_ title: String, text: Binding<String>, keyboard: UIKeyboardType = .default) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(Theme.secondaryText)
            TextField("", text: text)
                .textFieldStyle(.plain)
                .keyboardType(keyboard)
                .autocorrectionDisabled()
                .font(.system(size: 15, design: .rounded))
                .foregroundStyle(Theme.primaryText)
                .padding(10)
                .background(Theme.ink.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func action(_ title: String, icon: String, tint: Color, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Label(title, systemImage: icon)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundStyle(tint == Theme.accent ? Theme.onAccent : Theme.primaryText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(tint, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!modem.isAvailable)
    }

    // MARK: Applying the carrier

    /// Sets it on the modem now (the status bar changes within a second) and, where the agent can write files,
    /// also leaves it in the device's preferences so it survives a reboot.
    private func apply() {
        UserDefaults.standard.set(carrier, forKey: "carrier")
        if modem.isAvailable, modem.setCarrier(carrier) {
            _ = modem.setSignal(bars: bars)
            _ = modem.setRegistered(true)
            modem.refresh()
            message = "Applied. The status bar updates in a moment."
        } else {
            message = "Saved. The new carrier shows up after the next reboot."
        }
        if let agent, agent.hasShell {
            busy = true
            Task {
                let plist = ["carrierName": carrier] as NSDictionary
                let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
                if let data {
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("carrier.plist")
                    try? data.write(to: tmp)
                    _ = await agent.putFile(
                        localURL: tmp,
                        guestPath: "/var/mobile/Library/Preferences/com.apple.carrier.plist")
                    try? FileManager.default.removeItem(at: tmp)
                }
                busy = false
            }
        }
    }
}

/// Lifts a scrolling form above the software keyboard.
@MainActor
final class KeyboardInset: ObservableObject {
    @Published var height: CGFloat = 0
    private var observers: [NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { note in
            let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
            let screen = UIScreen.main.bounds.height
            let visible = max(0, screen - frame.origin.y)
            Task { @MainActor in self.height = visible }
        })
        observers.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in self.height = 0 }
        })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }
}
