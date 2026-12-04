// Cloud Archive — a small macOS front end for the cloud-archive / cloud-restore scripts.
// All archiving logic (encryption, verification, safe deletion) stays in the scripts;
// this app only lists the archive, starts jobs, and shows their progress.

import SwiftUI
import AppKit
import UserNotifications

// MARK: - Model

struct ArchiveItem: Identifiable, Hashable {
    var id: String { name }
    let name: String
    var isDir: Bool
    var size: Int64 = 0
    var files: Int = 0
    var modified: Date = .distantPast
}

struct LsEntry: Decodable {
    let Path: String
    let Size: Int64
    let ModTime: String
    let IsDir: Bool
}

enum JobKind {
    case archive(URL, keepLocal: Bool)
    case restore(String, into: URL)
}

struct Job: Identifiable {
    let id = UUID()
    let kind: JobKind

    var title: String {
        switch kind {
        case .archive(let url, _): return "Archiving \(url.lastPathComponent)"
        case .restore(let name, _): return "Restoring \(name)"
        }
    }
}

struct Outcome {
    let success: Bool
    let message: String
    var reveal: URL? = nil
}

// MARK: - Running the scripts

enum Scripts {
    static var dir: String {
        let configured = Bundle.main.object(forInfoDictionaryKey: "CAScriptsDir") as? String
        return configured ?? NSString(string: "~/cloud-archive/bin").expandingTildeInPath
    }
    static var available: Bool {
        FileManager.default.isExecutableFile(atPath: dir + "/cloud-archive")
    }
}

final class ScriptRunner: @unchecked Sendable {
    private var process: Process?
    private let lock = NSLock()

    struct Result { let status: Int32; let stdout: Data; let lines: [String] }

    /// Runs a script; stderr (status lines, rclone stats) is streamed line by line to `onLine`.
    func run(_ tool: String, _ args: [String], onLine: @escaping @Sendable (String) -> Void) async -> Result {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: self.runBlocking(tool, args, onLine: onLine))
            }
        }
    }

    private func runBlocking(_ tool: String, _ args: [String], onLine: @escaping (String) -> Void) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Scripts.dir).appendingPathComponent(tool)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        // Apps launched from Finder get a minimal PATH; rclone lives in Homebrew.
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        env["CLOUD_ARCHIVE_UI"] = "1"
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice

        do { try p.run() } catch {
            let msg = "ERROR: Could not start \(tool): \(error.localizedDescription)"
            onLine(msg)
            return Result(status: -1, stdout: Data(), lines: [msg])
        }
        lock.withLock { process = p }

        var stdout = Data()
        var lines: [String] = []
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            stdout = out.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        var buffer = Data()
        while true {
            let chunk = err.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...nl)
                lines.append(line)
                onLine(line)
            }
        }
        if !buffer.isEmpty {
            let line = String(decoding: buffer, as: UTF8.self)
            lines.append(line)
            onLine(line)
        }
        group.wait()
        p.waitUntilExit()
        lock.withLock { process = nil }
        return Result(status: p.terminationStatus, stdout: stdout, lines: lines)
    }

    /// Same effect as Ctrl-C in Terminal: stop rclone, then let the script clean up.
    func cancel() {
        guard let p = lock.withLock({ process }), p.isRunning else { return }
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-INT", "-P", String(p.processIdentifier)]
        try? pkill.run()
        pkill.waitUntilExit()
        p.interrupt()
    }
}

// MARK: - Store

@MainActor @Observable
final class Store {
    static let shared = Store()
    var items: [ArchiveItem] = []
    var incomplete: [String] = []
    var loading = false
    var loadError: String?
    var needsSetup = false
    var search = ""

    var queue: [Job] = []
    var current: Job?
    var progress: Double?
    var status = ""
    var outcome: Outcome?
    var log: [String] = []

    var pendingArchive: [URL] = []

    // View state (kept here so the app builds with the Command Line Tools alone)
    var selection: ArchiveItem.ID?
    var sortOrder = [KeyPathComparator(\ArchiveItem.modified, order: .reverse)]
    var showLog = false
    var dropTargeted = false

    private let runner = ScriptRunner()
    var busy: Bool { current != nil }
    /// Once the archive is verified and local deletion has begun, stopping would only leave a half-deleted folder.
    var cancellable: Bool { busy && !status.hasPrefix("Deleting") && !status.hasPrefix("Cancelling") }

    // MARK: Listing

    func refresh() async {
        guard Scripts.available else {
            needsSetup = true
            loadError = "Scripts not found in \(Scripts.dir)."
            return
        }
        loading = true
        defer { loading = false }
        let result = await runner.run("cloud-archive", ["--list-json"]) { _ in }
        if result.status != 0 {
            let message = result.lines.last { $0.hasPrefix("ERROR:") }?
                .replacingOccurrences(of: "ERROR: ", with: "") ?? result.lines.last ?? "Unknown error"
            needsSetup = message.contains("cloud-archive-setup")
            loadError = message
            return
        }
        needsSetup = false
        loadError = nil
        let entries = (try? JSONDecoder().decode([LsEntry].self, from: result.stdout)) ?? []
        (items, incomplete) = Self.aggregate(entries)
    }

    /// Collapses the recursive listing into one row per top-level archived item.
    static func aggregate(_ entries: [LsEntry]) -> ([ArchiveItem], [String]) {
        var byName: [String: ArchiveItem] = [:]
        var pending = Set<String>()
        for e in entries {
            let parts = e.Path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard let top = parts.first else { continue }
            if top == ".incomplete" {
                // rclone's in-flight temp files look like "name.1a2b3c4d.partial"
                if parts.count > 1 {
                    pending.insert(parts[1].replacingOccurrences(
                        of: #"\.[0-9a-f]{8}\.partial$"#, with: "", options: .regularExpression))
                }
                continue
            }
            if top.hasPrefix(".selftest-") { continue }
            var item = byName[top] ?? ArchiveItem(name: top, isDir: parts.count > 1 || e.IsDir)
            if parts.count == 1 { item.isDir = e.IsDir }
            if !e.IsDir {
                item.size += e.Size
                item.files += 1
            }
            item.modified = max(item.modified, parseDate(e.ModTime))
            byName[top] = item
        }
        return (Array(byName.values), pending.sorted())
    }

    private static func parseDate(_ s: String) -> Date {
        // rclone emits nanosecond fractions, which ISO8601DateFormatter can't parse.
        let trimmed = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601DateFormatter().date(from: trimmed) ?? .distantPast
    }

    // MARK: Starting jobs

    func requestArchive(_ urls: [URL]) {
        let files = urls.filter { $0.isFileURL }
        guard !files.isEmpty else { return }
        pendingArchive = files
    }

    func confirmArchive(keepLocal: Bool) {
        for url in pendingArchive { enqueue(Job(kind: .archive(url, keepLocal: keepLocal))) }
        pendingArchive = []
    }

    func chooseFilesToArchive() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Archive"
        panel.message = "Choose files or folders to move into the encrypted archive"
        if panel.runModal() == .OK { requestArchive(panel.urls) }
    }

    func chooseRestore(_ item: ArchiveItem) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Restore Here"
        panel.message = "Choose where to restore “\(item.name)”"
        panel.directoryURL = Self.lastRestoreDir
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        Self.lastRestoreDir = dir
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent(item.name).path) {
            outcome = Outcome(success: false, message: "“\(item.name)” already exists in \(dir.lastPathComponent). Nothing was overwritten.")
            return
        }
        enqueue(Job(kind: .restore(item.name, into: dir)))
    }

    private static var lastRestoreDir: URL {
        get {
            if let path = UserDefaults.standard.string(forKey: "lastRestoreDir") { return URL(fileURLWithPath: path) }
            let burp = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("BurpProjects")
            return FileManager.default.fileExists(atPath: burp.path)
                ? burp : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        }
        set { UserDefaults.standard.set(newValue.path, forKey: "lastRestoreDir") }
    }

    func enqueue(_ job: Job) {
        queue.append(job)
        if !busy { Task { await drain() } }
    }

    func cancelCurrent() {
        status = "Cancelling…"
        let runner = self.runner
        DispatchQueue.global().async { runner.cancel() }
    }

    func cancelQueued() { queue.removeAll() }

    // MARK: Running jobs

    private func drain() async {
        while !queue.isEmpty {
            let job = queue.removeFirst()
            current = job
            progress = nil
            status = "Starting…"
            log = []
            outcome = await run(job)
            current = nil
            notify(outcome!)
            await refresh()
        }
    }

    private func run(_ job: Job) async -> Outcome {
        let tool: String, args: [String]
        var reveal: URL?
        switch job.kind {
        case .archive(let url, let keep):
            tool = "cloud-archive"
            args = keep ? ["--keep", url.path] : [url.path]
        case .restore(let name, let dir):
            tool = "cloud-restore"
            args = [name, dir.path]
            reveal = dir.appendingPathComponent(name)
        }
        let result = await runner.run(tool, args) { line in
            Task { @MainActor in self.handle(line) }
        }
        if result.status == 0 {
            let done = result.lines.last { $0.hasPrefix("✔ ") }.map { String($0.dropFirst(2)) } ?? "Done"
            let message: String
            switch job.kind {
            case .archive(let url, let keep):
                message = keep ? "Archived \(url.lastPathComponent) (local copy kept)"
                               : "Archived \(url.lastPathComponent) — local copy removed"
            case .restore: message = done
            }
            return Outcome(success: true, message: message, reveal: reveal)
        }
        let error = result.lines.last { $0.hasPrefix("ERROR:") }?
            .replacingOccurrences(of: "ERROR: ", with: "") ?? "Failed (exit \(result.status))."
        return Outcome(success: false, message: error)
    }

    private func handle(_ line: String) {
        log.append(line)
        if let r = line.range(of: #"(\d{1,3})%,"#, options: .regularExpression),
           let pct = Double(line[r].dropLast(2)) {
            progress = pct / 100
            if let stats = line.range(of: #"NOTICE:\s*"#, options: .regularExpression) {
                status = String(line[stats.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
        } else if line.hasPrefix("==> ") {
            status = String(line.dropFirst(4))
            if status.hasPrefix("Verifying") || status.hasPrefix("Re-verifying") { progress = nil }
        } else if line.hasPrefix("✔ ") {
            status = String(line.dropFirst(2))
        }
    }

    private func notify(_ outcome: Outcome) {
        // Only when the app is in the background, and only inside a real .app bundle.
        guard let app = NSApp, !app.isActive, Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = outcome.success ? "Cloud Archive" : "Cloud Archive — failed"
        content.body = outcome.message
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func openSetupInTerminal() {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-archive-setup.command")
        let body = """
        #!/bin/bash
        clear
        '\(Scripts.dir)/cloud-archive-setup'
        echo
        read -r -p "Done. Return to Cloud Archive and click “Check Again”. Press Enter to close."
        """
        try? body.write(to: script, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        NSWorkspace.shared.open(script)
    }
}

// MARK: - Views

struct ContentView: View {
    @Environment(Store.self) private var store

    var body: some View {
        Group {
            if store.needsSetup { SetupView() } else { MainView() }
        }
        .task { await store.refresh() }
    }
}

struct MainView: View {
    @Environment(Store.self) private var store

    private var rows: [ArchiveItem] {
        let q = store.search.trimmingCharacters(in: .whitespaces)
        return store.items
            .filter { q.isEmpty || $0.name.localizedCaseInsensitiveContains(q) }
            .sorted(using: store.sortOrder)
    }

    var body: some View {
        let bound = Bindable(store)
        VStack(spacing: 0) {
            DropZone()
                .padding([.horizontal, .top], 16)
                .padding(.bottom, 12)

            if !store.incomplete.isEmpty {
                Label("Unfinished uploads: \(store.incomplete.joined(separator: ", ")). Archive the same item again to resume.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }

            table
            Divider()
            StatusBar()
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .searchable(text: bound.search, placement: .toolbar, prompt: "Search archive")
        .toolbar {
            ToolbarItemGroup {
                Button { Task { await store.refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .disabled(store.loading)
                    .help("Reload the archive list")
                Button { store.chooseFilesToArchive() } label: { Label("Archive…", systemImage: "plus") }
                    .help("Choose files or folders to archive")
            }
        }
        .confirmationDialog(archiveQuestion, isPresented: Binding(
            get: { !store.pendingArchive.isEmpty },
            set: { if !$0 { store.pendingArchive = [] } })
        ) {
            Button("Archive and Remove from This Mac") { store.confirmArchive(keepLocal: false) }
            Button("Archive and Keep Local Copy") { store.confirmArchive(keepLocal: true) }
            Button("Cancel", role: .cancel) { store.pendingArchive = [] }
        } message: {
            Text("Each item is encrypted, uploaded to Google Drive and verified. The local copy is removed only after verification succeeds.")
        }
        .sheet(isPresented: bound.showLog) { LogView(lines: store.log) }
    }

    private var archiveQuestion: String {
        let names = store.pendingArchive.map(\.lastPathComponent)
        return names.count == 1 ? "Archive “\(names[0])”?" : "Archive \(names.count) items?"
    }

    @ViewBuilder private var table: some View {
        if let error = store.loadError, store.items.isEmpty {
            ContentUnavailableView {
                Label("Couldn’t load the archive", systemImage: "wifi.exclamationmark")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { Task { await store.refresh() } }
            }
        } else if store.items.isEmpty && store.loading {
            ProgressView("Loading archive…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.items.isEmpty {
            ContentUnavailableView("Archive is empty", systemImage: "archivebox",
                                   description: Text("Drop files or folders above to archive them."))
        } else {
            Table(rows, selection: Bindable(store).selection, sortOrder: Bindable(store).sortOrder) {
                TableColumn("Name", value: \.name) { item in
                    Label(item.name, systemImage: item.isDir ? "folder.fill" : "doc.fill")
                        .labelStyle(TintedIconLabel(isDir: item.isDir))
                }
                TableColumn("Size", value: \.size) { item in
                    Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .width(min: 70, ideal: 90)
                TableColumn("Modified", value: \.modified) { item in
                    Text(item.modified, format: .dateTime.day().month(.abbreviated).year())
                        .foregroundStyle(.secondary)
                }
                .width(min: 90, ideal: 110)
                TableColumn("") { item in
                    Button("Restore…") { store.chooseRestore(item) }
                        .controlSize(.small)
                }
                .width(80)
            }
            .contextMenu(forSelectionType: ArchiveItem.ID.self) { ids in
                if let id = ids.first, let item = store.items.first(where: { $0.id == id }) {
                    Button("Restore “\(item.name)”…") { store.chooseRestore(item) }
                }
            } primaryAction: { ids in
                if let id = ids.first, let item = store.items.first(where: { $0.id == id }) {
                    store.chooseRestore(item)
                }
            }
            .overlay(alignment: .top) {
                if store.loading { ProgressView().controlSize(.small).padding(6) }
            }
        }
    }
}

struct TintedIconLabel: LabelStyle {
    let isDir: Bool
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.foregroundStyle(isDir ? Color.accentColor : .secondary)
            configuration.title
        }
    }
}

struct DropZone: View {
    @Environment(Store.self) private var store
    private var targeted: Bool { store.dropTargeted }

    var body: some View {
        RoundedRectangle(cornerRadius: 12)
            .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            .foregroundStyle(targeted ? Color.accentColor : Color.secondary.opacity(0.45))
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(targeted ? Color.accentColor.opacity(0.08) : Color.secondary.opacity(0.04))
            )
            .overlay {
                VStack(spacing: 6) {
                    Image(systemName: "lock.icloud")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(targeted ? Color.accentColor : .secondary)
                    Text("Drop files or folders here to archive")
                        .font(.headline)
                    Text("Encrypted on this Mac, verified in Google Drive, then removed locally")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding()
            }
            .frame(height: 116)
            .contentShape(Rectangle())
            .onTapGesture { store.chooseFilesToArchive() }
            .dropDestination(for: URL.self) { urls, _ in
                store.requestArchive(urls)
                return true
            } isTargeted: { store.dropTargeted = $0 }
            .animation(.easeOut(duration: 0.12), value: targeted)
    }
}

struct StatusBar: View {
    @Environment(Store.self) private var store

    var body: some View {
        if let job = store.current {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(job.title).font(.headline).lineLimit(1).truncationMode(.middle)
                    if !store.queue.isEmpty {
                        Text("+\(store.queue.count) queued").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Log") { store.showLog = true }.controlSize(.small)
                    Button("Cancel", role: .cancel) { store.cancelCurrent() }
                        .controlSize(.small)
                        .disabled(!store.cancellable)
                        .help(store.cancellable ? "Stop safely; nothing is deleted" : "Upload is verified; finishing cleanup")
                }
                if let p = store.progress {
                    ProgressView(value: p)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                Text(store.status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        } else if let outcome = store.outcome {
            HStack(spacing: 8) {
                Image(systemName: outcome.success ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(outcome.success ? .green : .red)
                Text(outcome.message).lineLimit(2).textSelection(.enabled)
                Spacer()
                if let url = outcome.reveal, outcome.success {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .controlSize(.small)
                }
                if !store.log.isEmpty {
                    Button("Log") { store.showLog = true }.controlSize(.small)
                }
            }
        } else {
            HStack {
                Text("\(store.items.count) item\(store.items.count == 1 ? "" : "s") archived · encrypted in Google Drive")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
        }
    }
}

struct LogView: View {
    let lines: [String]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Log").font(.headline)
            ScrollView {
                Text(lines.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(16)
        .frame(width: 640, height: 400)
    }
}

struct SetupView: View {
    @Environment(Store.self) private var store

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.icloud").font(.system(size: 48, weight: .light)).foregroundStyle(Color.accentColor)
            Text("Set up Cloud Archive").font(.title2.bold())
            VStack(alignment: .leading, spacing: 8) {
                Label("Creates encryption keys in your Keychain", systemImage: "key")
                Label("Signs in to Google Drive in your browser", systemImage: "person.badge.key")
                Label("Runs a short upload/download self-test", systemImage: "checkmark.shield")
            }
            .foregroundStyle(.secondary)
            if let error = store.loadError {
                Text(error).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            HStack {
                Button("Open Setup in Terminal") { store.openSetupInTerminal() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!Scripts.available)
                Button("Check Again") { Task { await store.refresh() } }
            }
            .padding(.top, 4)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var store: Store?

    /// Files dropped on the Dock icon (or `open -a "Cloud Archive" <path>`) go to the archive prompt.
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { Store.shared.requestArchive(urls) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(MainActor.assumeIsolated { store?.busy ?? false })
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let busy = MainActor.assumeIsolated { store?.busy ?? false }
        guard busy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "A transfer is still running"
        alert.informativeText = "Cancel it first, or wait for it to finish. Your files are safe either way."
        alert.addButton(withTitle: "OK")
        alert.runModal()
        return .terminateCancel
    }
}

#if !UI_TEST
@main
struct CloudArchiveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private let store = Store.shared

    var body: some Scene {
        Window("Cloud Archive", id: "main") {
            ContentView()
                .environment(store)
                .frame(minWidth: 600, minHeight: 460)
                .onAppear { delegate.store = store }
        }
        .defaultSize(width: 720, height: 560)
        .defaultPosition(.center)
    }
}
#endif
