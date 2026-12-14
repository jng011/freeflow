#if DEBUG
import Foundation
import os

/// DEBUG-only cleanup self-test. Launch arguments:
/// - `-FF_CLEANUP_SELFTEST 1`: runs `FFCleanupCases` (deterministic) and, when S1-mini is on disk, the model
///   cases and the bench rows through `FFCleanup.clean` with S1-mini; writes Documents/cleanup-selftest.json
///   and logs a summary (category "S1SelfTest").
/// - `-FF_S1_SEED <path>`: copies a GGUF from that path (the simulator can read the Mac's disk) into the
///   model location instead of downloading it. Size must match.
/// - `-FF_CLEANUP_BENCH <path>`: JSON rows `[{id, raw, out}]` (bench raw input and bench S1-mini output).
@MainActor
enum FFLlamaSelfTest {
    private static let log = Logger(subsystem: "com.jaydenghiyam.FreeFlow", category: "S1SelfTest")

    static func runIfRequested() {
        let defaults = UserDefaults.standard
        if let seed = defaults.string(forKey: "FF_S1_SEED"), !seed.isEmpty, !FFS1Mini.shared.isDownloaded {
            seedModel(from: seed)
        }
        guard defaults.bool(forKey: "FF_CLEANUP_SELFTEST") else { return }
        let bench = defaults.string(forKey: "FF_CLEANUP_BENCH")
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            await run(benchPath: bench)
        }
    }

    private static func seedModel(from path: String) {
        let source = URL(fileURLWithPath: path).resolvingSymlinksInPath()  // the bench model is a symlink to an Ollama blob
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("seed-\(UUID().uuidString).gguf")
        do {
            try FileManager.default.copyItem(at: source, to: temp)
            try FFS1Mini.shared.install(temp)
            FFS1Mini.shared.markInstalled()
            log.info("seeded S1-mini from \(path, privacy: .public)")
        } catch {
            log.error("seed failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private struct BenchRow: Codable {
        let id: String
        let raw: String
        let out: String
    }

    static func run(benchPath: String?) async {
        var report: [String: Any] = [:]
        let failures = FFCleanupCases.run()
        report["deterministicPassed"] = FFCleanupCases.count - failures.count
        report["deterministicTotal"] = FFCleanupCases.count
        report["deterministicFailures"] = failures
        log.info("deterministic: \(FFCleanupCases.count - failures.count, privacy: .public)/\(FFCleanupCases.count, privacy: .public) pass")
        for f in failures { log.error("FAIL \(f, privacy: .public)") }

        let s1 = FFS1Mini.shared
        report["s1Downloaded"] = s1.isDownloaded
        report["backend"] = FFCleanup.activeBackend.rawValue
        guard s1.isDownloaded else {
            write(report)
            log.info("S1-mini not downloaded: model cases skipped")
            return
        }
        FFCleanupSettings.preferredBackend = .s1Mini
        let footprintBefore = footprintMB()
        let loadStart = Date()
        _ = await s1.clean("Warm up.", timeout: 30)
        report["firstCallMs"] = Int(Date().timeIntervalSince(loadStart) * 1000)
        report["footprintBeforeMB"] = footprintBefore
        report["footprintLoadedMB"] = footprintMB()

        var modelRows: [[String: Any]] = []
        var modelPass = 0
        for c in FFCleanupCases.model {
            let prepared = FFCleanupPipeline.prepare(c.raw)
            let start = Date()
            let cleaned = await FFCleanup.clean(prepared, vocabulary: [], timeout: 10)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            let final = cleaned ?? FFCleanupNumbers.normalize(prepared)
            var ok = true
            if let end = c.mustEndWith, !final.hasSuffix(end) { ok = false }
            for w in c.mustContain where !final.contains(w) { ok = false }
            for w in c.mustNotContain where final.contains(w) { ok = false }
            if ok { modelPass += 1 }
            modelRows.append(["raw": c.raw, "final": final, "ai": cleaned != nil, "ms": ms, "ok": ok, "stats": s1.lastStats])
            log.info("model \(ok ? "ok" : "FAIL", privacy: .public) \(ms, privacy: .public)ms: \(c.raw, privacy: .public) -> \(final, privacy: .public)")
        }
        report["modelPassed"] = modelPass
        report["modelTotal"] = FFCleanupCases.model.count
        report["modelRows"] = modelRows

        if let benchPath, let data = try? Data(contentsOf: URL(fileURLWithPath: benchPath)),
            let rows = try? JSONDecoder().decode([BenchRow].self, from: data)
        {
            var same = 0
            var latencies: [Int] = []
            var peak = footprintMB()
            var benchRows: [[String: Any]] = []
            for r in rows {
                let prepared = FFCleanupPipeline.prepare(r.raw)
                let start = Date()
                let cleaned = await FFCleanup.clean(prepared, vocabulary: [], timeout: 15)
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                latencies.append(ms)
                peak = max(peak, footprintMB())
                let final = cleaned ?? FFCleanupNumbers.normalize(prepared)
                let normalizedBench = FFCleanupNumbers.normalize(r.out)
                let identical = final.split(whereSeparator: \.isWhitespace) == normalizedBench.split(whereSeparator: \.isWhitespace)
                if identical { same += 1 }
                benchRows.append(["id": r.id, "final": final, "bench": r.out, "identical": identical, "ms": ms, "stats": s1.lastStats])
            }
            latencies.sort()
            report["benchIdentical"] = same
            report["benchTotal"] = rows.count
            report["benchP50Ms"] = latencies[latencies.count / 2]
            report["benchP90Ms"] = latencies[min(latencies.count - 1, Int(Double(latencies.count) * 0.9))]
            report["benchMaxMs"] = latencies.last ?? 0
            report["footprintPeakMB"] = peak
            report["benchRows"] = benchRows
            log.info(
                "bench: \(same, privacy: .public)/\(rows.count, privacy: .public) identical, p50 \(latencies[latencies.count / 2], privacy: .public) ms, peak \(Int(peak), privacy: .public) MB"
            )
        }
        // Memory warning path: frees the model, the next clean reloads it.
        s1.release()
        try? await Task.sleep(for: .milliseconds(500))  // the runner frees the model on its own queue
        report["footprintAfterReleaseMB"] = footprintMB()
        let reloadStart = Date()
        let again = await FFCleanup.clean("Okay so, uh, this works again.", vocabulary: [], timeout: 15)
        report["reloadCallMs"] = Int(Date().timeIntervalSince(reloadStart) * 1000)
        report["reloadOutput"] = again ?? "<nil>"
        write(report)
        log.info("self-test done: model \(modelPass, privacy: .public)/\(FFCleanupCases.model.count, privacy: .public)")
    }

    private static func write(_ report: [String: Any]) {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cleanup-selftest.json")
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url)
            log.info("report: \(url.path, privacy: .public)")
        }
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? (Double(info.phys_footprint) / 1e6).rounded() : -1
    }
}
#endif
