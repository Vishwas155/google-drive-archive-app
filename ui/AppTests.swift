// Headless test driver for the app's Store (built by tests/run-app-tests.sh with -D UI_TEST).
// Exercises the same code paths the buttons use, against whatever archive the
// CLOUD_ARCHIVE_* environment points at. Run with RCLONE_BWLIMIT set so transfers are slow enough to observe.

import AppKit

@MainActor var failures = 0
@MainActor func check(_ name: String, _ ok: Bool) {
    print(ok ? "  PASS \(name)" : "  FAIL \(name)")
    if !ok { failures += 1 }
}

@MainActor func waitIdle(_ store: Store, timeout: TimeInterval = 120) async {
    let deadline = Date().addingTimeInterval(timeout)
    while (store.busy || !store.queue.isEmpty || store.loading) && Date() < deadline {
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
}

@MainActor func waitBusy(_ store: Store) async {
    while !store.busy { try? await Task.sleep(nanoseconds: 20_000_000) }
}

@main
struct AppTests {
    @MainActor static func main() async {
        let work = URL(fileURLWithPath: CommandLine.arguments[1])
        let restoreDir = URL(fileURLWithPath: CommandLine.arguments[2])
        let store = Store.shared
        let fm = FileManager.default

        print("1. Listing")
        await store.refresh()
        check("no load error", store.loadError == nil && !store.needsSetup)
        let names = Set(store.items.map(\.name))
        check("lists archived items", names.isSuperset(of: ["client-a.burp", "client-b-engagement", "acme-retest.burp"]))
        let folder = store.items.first { $0.name == "client-b-engagement" }
        check("folder aggregated (2 files, size summed)", folder?.isDir == true && folder?.files == 2 && (folder?.size ?? 0) > 3_000_000)
        check("staging hidden from list", !names.contains(".incomplete"))

        print("2. Archive job with progress")
        let file = work.appendingPathComponent("ui-test.burp")
        try! Data(count: 12_000_000).write(to: file)
        var sawProgress = false
        store.enqueue(Job(kind: .archive(file, keepLocal: false)))
        await waitBusy(store)
        let deadline = Date().addingTimeInterval(60)
        while store.busy && Date() < deadline {
            if let p = store.progress, p > 0, p < 1 { sawProgress = true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        await waitIdle(store)
        check("archive succeeded", store.outcome?.success == true)
        check("progress bar moved", sawProgress)
        check("local file removed", !fm.fileExists(atPath: file.path))
        check("list refreshed with new item", store.items.contains { $0.name == "ui-test.burp" })

        print("3. Cancel mid-upload")
        let slow = work.appendingPathComponent("cancel-me.burp")
        try! Data(count: 30_000_000).write(to: slow)
        store.enqueue(Job(kind: .archive(slow, keepLocal: false)))
        await waitBusy(store)
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        check("cancel available during upload", store.cancellable)
        store.cancelCurrent()
        await waitIdle(store, timeout: 30)
        check("cancel reported as failure", store.outcome?.success == false)
        check("local file kept after cancel", fm.fileExists(atPath: slow.path))
        check("not published after cancel", !store.items.contains { $0.name == "cancel-me.burp" })

        print("4. Restore job")
        store.enqueue(Job(kind: .restore("ui-test.burp", into: restoreDir)))
        await waitIdle(store)
        let restored = restoreDir.appendingPathComponent("ui-test.burp")
        check("restore succeeded", store.outcome?.success == true)
        check("file restored with right size",
              ((try? fm.attributesOfItem(atPath: restored.path)[.size]) as? Int) == 12_000_000)
        check("Show in Finder target set", store.outcome?.reveal?.path == restored.path)

        print("5. Restore onto existing file")
        store.enqueue(Job(kind: .restore("ui-test.burp", into: restoreDir)))
        await waitIdle(store)
        check("refused with clear message",
              store.outcome?.success == false && (store.outcome?.message.contains("already exists") ?? false))

        print("6. Archive name collision")
        let dup = work.appendingPathComponent("client-a.burp")
        try! Data("dup".utf8).write(to: dup)
        store.enqueue(Job(kind: .archive(dup, keepLocal: false)))
        await waitIdle(store)
        check("refused, local kept",
              store.outcome?.success == false && fm.fileExists(atPath: dup.path))

        print("\(failures == 0 ? "All app tests passed" : "\(failures) app test(s) FAILED")")
        exit(failures == 0 ? 0 : 1)
    }
}
