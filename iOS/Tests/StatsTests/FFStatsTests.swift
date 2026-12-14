import CloudKit
import XCTest

/// Stats math, the App Group stats store and the CloudKit merge logic (no iCloud account needed: these test
/// what the sync does with records, not the network).
final class FFStatsTests: XCTestCase {
    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return c
    }()

    private func day(_ key: String, words: Int, dictations: Int = 1, fixes: Int = 0, seconds: Double = 10) -> FFStatsDay {
        FFStatsDay(
            date: key, words: words, dictations: dictations, fixes: fixes, seconds: seconds, wpmWords: words,
            wpmSeconds: seconds, wpmDictations: dictations)
    }

    private func date(_ key: String, hour: Int = 12) -> Date {
        calendar.date(byAdding: .hour, value: hour, to: FFStatsMath.date(fromDayKey: key, calendar: calendar)!)!
    }

    private func tempDir() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ffstats-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Math

    func testMergeSumsSameDayAcrossDevices() {
        let phone = ["2026-12-10": day("2026-12-10", words: 100, fixes: 2, seconds: 60)]
        let mac = [
            "2026-12-10": day("2026-12-10", words: 50, dictations: 2, fixes: 1, seconds: 30),
            "2026-12-11": day("2026-12-11", words: 7),
        ]
        let merged = FFStatsMath.merge([phone, mac])
        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged["2026-12-10"]?.words, 150)
        XCTAssertEqual(merged["2026-12-10"]?.dictations, 3)
        XCTAssertEqual(merged["2026-12-10"]?.fixes, 3)
        XCTAssertEqual(merged["2026-12-10"]?.seconds, 90)
        XCTAssertEqual(merged["2026-12-11"]?.words, 7)
    }

    func testStreakAcrossDevices() {
        // iPhone on the 8th and 10th, Mac on the 9th: neither alone has more than a 1 day run.
        let phone = ["2026-12-08": day("2026-12-08", words: 10), "2026-12-10": day("2026-12-10", words: 10)]
        let mac = ["2026-12-09": day("2026-12-09", words: 10)]
        let now = date("2026-12-10", hour: 18)
        XCTAssertEqual(FFStatsMath.summary(days: phone, now: now, calendar: calendar).streakDays, 1)
        XCTAssertEqual(FFStatsMath.summary(days: mac, now: now, calendar: calendar).streakDays, 1)  // yesterday: grace
        let merged = FFStatsMath.summary(days: FFStatsMath.merge([phone, mac]), deviceCount: 2, now: now, calendar: calendar)
        XCTAssertEqual(merged.streakDays, 3)
        XCTAssertEqual(merged.longestStreakDays, 3)
        XCTAssertEqual(merged.deviceCount, 2)
    }

    func testStreakGraceAndBreak() {
        let days = ["2026-12-08": day("2026-12-08", words: 1), "2026-12-09": day("2026-12-09", words: 1)]
        XCTAssertEqual(FFStatsMath.summary(days: days, now: date("2026-12-10"), calendar: calendar).streakDays, 2)
        XCTAssertEqual(FFStatsMath.summary(days: days, now: date("2026-12-11"), calendar: calendar).streakDays, 0)
        XCTAssertEqual(FFStatsMath.summary(days: days, now: date("2026-12-11"), calendar: calendar).longestStreakDays, 2)
    }

    func testEmptyDaysDoNotCountTowardStreak() {
        let days = ["2026-12-09": FFStatsDay(date: "2026-12-09"), "2026-12-10": day("2026-12-10", words: 5)]
        let s = FFStatsMath.summary(days: days, now: date("2026-12-10"), calendar: calendar)
        XCTAssertEqual(s.streakDays, 1)
        XCTAssertEqual(s.totalWords, 5)
    }

    func testWordsPerMinuteNeedsThreeAndUsesNewestDaysFirst() {
        XCTAssertNil(FFStatsMath.wpm(days: ["2026-12-10": day("2026-12-10", words: 100, dictations: 2, seconds: 60)]))
        // 100 dictations today at 120 wpm fill the window; the slow old day is ignored.
        let days = [
            "2026-12-10": day("2026-12-10", words: 2000, dictations: 100, seconds: 1000),
            "2026-11-01": day("2026-11-01", words: 10, dictations: 50, seconds: 600),
        ]
        XCTAssertEqual(FFStatsMath.wpm(days: days), 120)
        // Under 100 today: older days join the window.
        let fewer = [
            "2026-12-10": day("2026-12-10", words: 120, dictations: 2, seconds: 60),
            "2026-12-09": day("2026-12-09", words: 60, dictations: 1, seconds: 60),
        ]
        XCTAssertEqual(FFStatsMath.wpm(days: fewer), 90)
    }

    func testDayAddMatchesMacRules() {
        var d = FFStatsDay(date: "2026-12-10")
        d.add(words: 0, audioSeconds: 5, fixes: 3)  // empty dictation: not counted
        XCTAssertEqual(d.dictations, 0)
        d.add(words: 10, audioSeconds: 5, fixes: 1)
        d.add(words: 500, audioSeconds: 450, fixes: 0)  // >= 400 s: counted, but not in wpm
        XCTAssertEqual(d.words, 510)
        XCTAssertEqual(d.dictations, 2)
        XCTAssertEqual(d.wpmWords, 10)
        XCTAssertEqual(d.wpmDictations, 1)
        XCTAssertEqual(d.seconds, 455)
    }

    func testTimeSaved() {
        // 400 words at 40 wpm = 600 s of typing, 120 s spent talking.
        let s = FFStatsMath.summary(
            days: ["2026-12-10": day("2026-12-10", words: 400, seconds: 120)], now: date("2026-12-10"), calendar: calendar)
        XCTAssertEqual(s.timeSavedSeconds, 480, accuracy: 0.001)
        XCTAssertEqual(s.todayWords, 400)
    }

    func testFixesPortMatchesMacCorrections() {
        XCTAssertEqual(FFStatsMath.fixes(asr: "um I think we should uh go", final: "I think we should go."), 2)
        XCTAssertEqual(FFStatsMath.fixes(asr: "meet at three", final: "Meet at 3"), 1)
        XCTAssertEqual(FFStatsMath.fixes(asr: "meet at three", final: "Meet at 3", dictionaryReplacements: 1), 0)
        XCTAssertEqual(FFStatsMath.fixes(asr: "", final: "Hello"), 0)
        XCTAssertEqual(FFStatsMath.wordCount("It's a well-known fact, isn't it?"), 6)
    }

    // MARK: Store

    func testStoreBackfillsHistoryOnceThenRecordsLive() {
        let dir = tempDir()
        let stats = FFStatsStore(url: dir.appendingPathComponent("stats.json"), historyURL: dir.appendingPathComponent("history.json"))
        let history = FFHistoryStore(url: dir.appendingPathComponent("history.json"), stats: stats)
        let scratch = FFHistoryStore(url: dir.appendingPathComponent("history.json"))
        // Two dictations from before stats existed (written without the stats hook).
        scratch.append(FFDictation(date: date("2026-12-09"), rawText: "um hello there", finalText: "Hello there.", duration: 3, engine: .parakeet))
        scratch.append(FFDictation(date: date("2026-12-10"), rawText: "one two three", finalText: "One two three", duration: 2, engine: .parakeet))
        XCTAssertFalse(stats.load().backfilled)

        // The first live dictation backfills the two above and counts itself exactly once.
        history.append(FFDictation(date: date("2026-12-10", hour: 14), rawText: "four five", finalText: "Four five", duration: 2, engine: .parakeet))
        var file = stats.load()
        XCTAssertTrue(file.backfilled)
        XCTAssertEqual(file.local["2026-12-09"]?.words, 2)
        XCTAssertEqual(file.local["2026-12-09"]?.fixes, 1)
        XCTAssertEqual(file.local["2026-12-10"]?.words, 5)
        XCTAssertEqual(file.local["2026-12-10"]?.dictations, 2)

        history.append(FFDictation(date: date("2026-12-10", hour: 15), rawText: "six", finalText: "Six", duration: 1, engine: .parakeet))
        file = stats.load()
        XCTAssertEqual(file.local["2026-12-10"]?.words, 6)
        XCTAssertEqual(file.local["2026-12-10"]?.dictations, 3)

        // Stats outlive history deletion; "Clear history" resets this device to zeros (kept so iCloud gets them).
        history.clear()
        XCTAssertEqual(stats.load().local["2026-12-10"]?.words, 6)
        stats.resetLocal()
        file = stats.load()
        XCTAssertEqual(file.local["2026-12-10"]?.words, 0)
        XCTAssertNotNil(file.local["2026-12-10"])
        XCTAssertEqual(FFStatsStore.summary(of: file, now: date("2026-12-10"), calendar: calendar).totalWords, 0)
    }

    func testBackfillIfNeededIsIdempotent() {
        let dir = tempDir()
        let historyURL = dir.appendingPathComponent("history.json")
        let stats = FFStatsStore(url: dir.appendingPathComponent("stats.json"), historyURL: historyURL)
        FFHistoryStore(url: historyURL).append(
            FFDictation(date: date("2026-12-10"), rawText: "a b c", finalText: "A b c", duration: 2, engine: .parakeet))
        stats.backfillIfNeeded(calendar: calendar)
        stats.backfillIfNeeded(calendar: calendar)
        XCTAssertEqual(stats.load().local["2026-12-10"]?.words, 3)
        XCTAssertEqual(stats.load().local["2026-12-10"]?.dictations, 1)
    }

    func testSummaryMergesRemoteDevicesButNotItself() {
        let dir = tempDir()
        let stats = FFStatsStore(url: dir.appendingPathComponent("stats.json"), historyURL: dir.appendingPathComponent("h.json"))
        stats.backfillIfNeeded()
        var file = stats.load()
        let me = file.deviceID
        let mac = FFStatsDevice(deviceID: "MAC-1", name: "MacBook Pro", platform: "mac", days: ["2026-12-09": day("2026-12-09", words: 1000)])
        let ghostOfMe = FFStatsDevice(deviceID: me, name: "iPhone", platform: "ios", days: ["2026-12-09": day("2026-12-09", words: 99999)])
        stats.setRemote([mac, ghostOfMe], status: "Synced with iCloud", syncedAt: Date())
        file = stats.load()
        XCTAssertEqual(file.remote.count, 1)
        XCTAssertEqual(file.deviceID, me)
        file.local["2026-12-10"] = day("2026-12-10", words: 10)
        let s = FFStatsStore.summary(of: file, now: date("2026-12-10"), calendar: calendar)
        XCTAssertEqual(s.totalWords, 1010)
        XCTAssertEqual(s.streakDays, 2)
        XCTAssertEqual(s.deviceCount, 2)
    }

    // MARK: CloudKit mapping and merge

    private let zone = CKRecordZone.ID(zoneName: FFCloudSync.zoneName, ownerName: CKCurrentUserDefaultName)

    func testRecordRoundTrip() {
        let device = FFCloudLocalSnapshot(deviceID: UUID().uuidString, deviceName: "MacBook Pro", platform: "mac", days: [:])
        let d = FFStatsDay(date: "2026-12-10", words: 321, dictations: 4, fixes: 9, seconds: 88.5, wpmWords: 300, wpmSeconds: 80, wpmDictations: 3)
        let record = FFCloudSync.record(for: d, device: device, zoneID: zone)
        XCTAssertEqual(record.recordType, "DailyStats")
        XCTAssertEqual(record.recordID.recordName, "\(device.deviceID)_2026-12-10")
        // Only aggregate fields: nothing that could carry transcript text.
        XCTAssertEqual(
            Set(record.allKeys()),
            ["date", "deviceID", "deviceName", "platform", "words", "dictations", "fixes", "seconds", "wpmWords", "wpmSeconds", "wpmDictations", "updatedAt"])
        let decoded = FFCloudSync.decode(record)
        XCTAssertEqual(decoded?.day, d)
        XCTAssertEqual(decoded?.device.deviceID, device.deviceID)
        XCTAssertEqual(decoded?.device.platform, "mac")
    }

    func testRecordNameParsing() {
        let id = UUID().uuidString
        XCTAssertEqual(FFCloudSync.parse(recordName: "\(id)_2026-01-02")?.deviceID, id)
        XCTAssertEqual(FFCloudSync.parse(recordName: "\(id)_2026-01-02")?.date, "2026-01-02")
        XCTAssertNil(FFCloudSync.parse(recordName: "garbage"))
    }

    func testApplyMergesOtherDevicesIgnoresSelfAndHandlesDeletions() {
        let me = "PHONE-1"
        let mac = FFCloudLocalSnapshot(deviceID: "MAC-1", deviceName: "Mac", platform: "mac", days: [:])
        let ipad = FFCloudLocalSnapshot(deviceID: "PAD-1", deviceName: "iPad", platform: "ios", days: [:])
        let mine = FFCloudLocalSnapshot(deviceID: me, deviceName: "iPhone", platform: "ios", days: [:])
        var remote: [String: FFStatsDevice] = [:]
        FFCloudSync.apply(
            changed: [
                FFCloudSync.record(for: day("2026-12-09", words: 10), device: mac, zoneID: zone),
                FFCloudSync.record(for: day("2026-12-10", words: 20), device: mac, zoneID: zone),
                FFCloudSync.record(for: day("2026-12-10", words: 5), device: ipad, zoneID: zone),
                FFCloudSync.record(for: day("2026-12-10", words: 777), device: mine, zoneID: zone),
            ], deleted: [], to: &remote, ownDeviceID: me)
        XCTAssertEqual(Set(remote.keys), ["MAC-1", "PAD-1"])
        XCTAssertEqual(remote["MAC-1"]?.totalWords, 30)

        // A later fetch updates one day and deletes another.
        FFCloudSync.apply(
            changed: [FFCloudSync.record(for: day("2026-12-10", words: 25), device: mac, zoneID: zone)],
            deleted: [CKRecord.ID(recordName: "MAC-1_2026-12-09", zoneID: zone), CKRecord.ID(recordName: "PAD-1_2026-12-10", zoneID: zone)],
            to: &remote, ownDeviceID: me)
        XCTAssertEqual(remote["MAC-1"]?.days.count, 1)
        XCTAssertEqual(remote["MAC-1"]?.totalWords, 25)
        XCTAssertNil(remote["PAD-1"])

        let merged = FFStatsMath.merge([["2026-12-10": day("2026-12-10", words: 1)]] + remote.values.map(\.days))
        XCTAssertEqual(merged["2026-12-10"]?.words, 26)
    }

    func testDirtyDaysUploadsOnlyChanges() {
        let local = ["2026-12-09": day("2026-12-09", words: 10), "2026-12-10": day("2026-12-10", words: 20)]
        XCTAssertEqual(FFCloudSync.dirtyDays(local: local, uploaded: [:]).map(\.date), ["2026-12-09", "2026-12-10"])
        XCTAssertEqual(FFCloudSync.dirtyDays(local: local, uploaded: ["2026-12-09": day("2026-12-09", words: 10)]).map(\.date), ["2026-12-10"])
        XCTAssertTrue(FFCloudSync.dirtyDays(local: local, uploaded: local).isEmpty)
    }

    func testErrorStatusMapping() {
        XCTAssertEqual(FFCloudSync.status(for: CKError(.notAuthenticated)), .noAccount)
        XCTAssertEqual(FFCloudSync.status(for: CKError(.unknownItem)), .schemaMissing)
        if case .temporarilyUnavailable = FFCloudSync.status(for: CKError(.networkUnavailable)) {} else {
            XCTFail("network errors should be temporary")
        }
        XCTAssertTrue(FFCloudSync.isZoneGone(CKError(.zoneNotFound)))
    }
}
