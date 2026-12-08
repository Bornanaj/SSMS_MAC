import Foundation
import TDSKit
import SQLServerKit

/// Audit of SQL Backup (findings BK1–BK10, December 2026). Every check asserts the correct
/// behaviour, so each one fails on the code as audited and passes once its finding is fixed.
/// Only the findings that can be checked offline have a check here.
func runAuditBackupTests(_ t: TestRunner) {

    // MARK: - Fixtures (local copies of BackupTests' helpers)

    func date(_ text: String) -> Date {
        ServerTime.parse(text) ?? Date(timeIntervalSince1970: 0)
    }

    func backupSet(_ id: Int, _ type: String, first: String, last: String, checkpoint: String = "",
                   base: String = "", finished: String, device: Int = 2, file: String? = nil,
                   forks: (String, String) = ("", "")) -> BackupSetInfo {
        var info = BackupSetInfo(id: id, database: "Sales", typeCode: type, firstLSN: LSN(first), lastLSN: LSN(last),
                                 checkpointLSN: LSN(checkpoint), databaseBackupLSN: LSN(base),
                                 started: date(finished).addingTimeInterval(-30), finished: date(finished),
                                 files: [[file ?? "/b/\(id).bak"]], isCopyOnly: false)
        info.deviceType = device
        info.firstRecoveryForkID = forks.0
        info.lastRecoveryForkID = forks.1
        return info
    }

    func ids(_ result: Result<RestoreChain, RestoreChainError>) -> [Int] {
        (try? result.get())?.steps.map(\.id) ?? []
    }

    func describe(_ result: Result<RestoreChain, RestoreChainError>) -> String {
        switch result {
        case .success(let chain):
            return "steps \(chain.steps.map(\.id)), notes \(chain.notes)"
        case .failure(let error):
            return "failed: \(error.description)"
        }
    }

    func linuxServer() -> BackupServerCapabilities {
        var capabilities = BackupServerCapabilities()
        capabilities.serverName = "SQL1"
        capabilities.machineName = "SQL1"
        capabilities.majorVersion = 16
        capabilities.engineEdition = 3
        capabilities.edition = "Developer Edition (64-bit)"
        capabilities.platform = .linux
        capabilities.defaultBackupFolder = "/var/opt/mssql/backup"
        capabilities.defaultDataFolder = "/var/opt/mssql/data"
        capabilities.defaultLogFolder = "/var/opt/mssql/log"
        return capabilities
    }

    /// The step text from `marker` up to the next `;`, for the failure detail.
    func statement(in script: String, from marker: String) -> String {
        guard let start = script.range(of: marker) else { return "(\(marker) not found)" }
        let rest = script[start.lowerBound...]
        let end = rest.firstIndex(of: ";") ?? rest.endIndex
        return String(rest[..<end]).replacingOccurrences(of: "\n", with: " ")
    }

    // The chain of BackupTests' "restore chains" suite: full 1, log 2, differential 3, logs 4 and 5.
    let full = backupSet(1, "D", first: "100", last: "200", checkpoint: "150", finished: "2026-10-20 00:00:00")
    let log1 = backupSet(2, "L", first: "90", last: "300", base: "150", finished: "2026-10-20 06:00:00")
    let log2 = backupSet(4, "L", first: "300", last: "500", base: "150", finished: "2026-10-20 18:00:00")
    let log3 = backupSet(5, "L", first: "500", last: "600", base: "150", finished: "2026-10-21 00:00:00")

    t.suite("audit backup") {

        // MARK: BK1 — a differential made through a virtual device (device_type 7) is chosen

        // Another tool (Redgate SQL Backup, a VSS/VDI agent) took the differential; msdb records
        // its "file" as a device GUID. The full and every log are native files, so the
        // restore must go full → logs and leave the differential out.
        let vdiDifferential = backupSet(3, "I", first: "350", last: "400", checkpoint: "380", base: "150",
                                        finished: "2026-10-20 12:00:00", device: 7,
                                        file: "{6F9619FF-8B86-D011-B42D-00C04FC964FF}")
        let withVDI: [BackupSetInfo] = [full, log1, vdiDifferential, log2, log3]
        let latestVDI = RestoreChainBuilder.chain(pointInTime: nil, in: withVDI)
        t.equal(ids(latestVDI), [1, 2, 4, 5],
                "BK1: the latest restore leaves out a differential taken through a virtual device")
        let endingVDI = RestoreChainBuilder.chain(ending: log3, in: withVDI)
        t.equal(ids(endingVDI), [1, 2, 4, 5],
                "BK1: a chain ending at a log leaves out the virtual-device differential too")

        // MARK: BK3 — the restore-verification job restores from the NUL device

        // The Compression Analyzer backs up TO DISK = N'NUL' WITH COPY_ONLY; msdb records it as
        // the newest type 'D' set, and the job's "latest full backup" query picks it.
        var verify = RestoreJobOptions()
        verify.sourceDatabase = "Sales"
        verify.source = .latestSet
        verify.checksum = true
        let verifyStep = BackupJobScripts.restoreStep(verify, capabilities: linuxServer())
        t.expect(verifyStep.uppercased().contains("'NUL"),
                 "BK3: the verification job's choice of the latest full backup skips sets written to NUL",
                 statement(in: verifyStep, from: "SELECT TOP (1) @full"))

        // MARK: BK5 — the restore-verification job asks for CHECKSUM on backups that have none

        // RESTORE … WITH CHECKSUM fails (Msg 3187) when the backup set has no checksums, so the
        // option has to follow msdb's has_backup_checksums, as RestorePlanner does with
        // `set.hasChecksums`.
        t.expect(verifyStep.contains("has_backup_checksums"),
                 "BK5: the verification job adds CHECKSUM only for backup sets that have checksums",
                 statement(in: verifyStep, from: "IF @base = @full"))

        // MARK: BK6 — databases whose names differ only in case resolve to one of them

        // On a case-sensitive server Sales and sales are two databases.
        let now = date("2026-10-23 12:00:00")
        let twins: [DatabaseBackupStatus] = [
            DatabaseBackupStatus(name: "Sales", databaseID: 5, lastFull: now),
            DatabaseBackupStatus(name: "sales", databaseID: 6, lastFull: now)
        ]
        t.equal(BackupRunner.resolve(DatabaseSelection(scope: .user), type: .full, statuses: twins).map(\.name),
                ["Sales", "sales"], "BK6: all user databases backs up Sales and sales, once each")
        t.equal(BackupRunner.resolve(.databases(["sales"]), type: .full, statuses: twins).map(\.name),
                ["sales"], "BK6: picking sales backs up sales, not Sales")

        // MARK: BK8 — after a restore WITH RECOVERY the chain follows the abandoned recovery fork

        // 06:00 log 12 is backed up; 12:00 log 13 (fork A). 13:00 the database is restored from
        // 11 + 12 WITH RECOVERY: recovery fork B starts at LSN 300. Logs 14 and 15 are fork B's.
        // Logs 13 and 14 both continue from LSN 300; only 14 is on the database's current path.
        let forkA = "5A6F0C1E-0000-4000-8000-00000000000A"
        let forkB = "5A6F0C1E-0000-4000-8000-00000000000B"
        let forkFull = backupSet(11, "D", first: "100", last: "200", checkpoint: "150",
                                 finished: "2026-11-01 00:00:00", forks: (forkA, forkA))
        let forkLog1 = backupSet(12, "L", first: "90", last: "300", base: "150",
                                 finished: "2026-11-01 06:00:00", forks: (forkA, forkA))
        let abandoned = backupSet(13, "L", first: "300", last: "400", base: "150",
                                  finished: "2026-11-01 12:00:00", forks: (forkA, forkA))
        let afterRestore = backupSet(14, "L", first: "300", last: "450", base: "150",
                                     finished: "2026-11-01 18:00:00", forks: (forkA, forkB))
        let current = backupSet(15, "L", first: "450", last: "550", base: "150",
                                finished: "2026-11-02 00:00:00", forks: (forkB, forkB))
        let forked: [BackupSetInfo] = [forkFull, forkLog1, abandoned, afterRestore, current]
        let latestForked = RestoreChainBuilder.chain(pointInTime: nil, in: forked)
        t.equal(ids(latestForked), [11, 12, 14, 15],
                "BK8: the latest restore follows the current recovery fork, not the abandoned one")
        let endingForked = RestoreChainBuilder.chain(ending: current, in: forked)
        t.equal(ids(endingForked), [11, 12, 14, 15],
                "BK8: a log on the new recovery fork can be restored to")

        // MARK: BK9 — "restore to the latest point" stops silently at a missing log

        // Log 4 is missing, so log 5 cannot be applied: the latest restore reaches only log 2.
        // It must say so (a note, as the point-in-time path does) or refuse, not report the
        // end of log 2 as the latest point.
        let gap = RestoreChainBuilder.chain(pointInTime: nil, in: [full, log1, log3])
        let gapChain = try? gap.get()
        t.expect(gapChain == nil || !(gapChain?.notes.isEmpty ?? true),
                 "BK9: a latest restore that cannot reach later log backups says so", describe(gap))
    }

    // MARK: - Checks added with the fixes

    t.suite("audit backup fixes") {

        // BK1: a virtual-device differential is not picked for a point in time either.
        let pointVDI = RestoreChainBuilder.chain(pointInTime: date("2026-10-20 20:00:00"), in: [
            full, log1,
            backupSet(3, "I", first: "350", last: "400", checkpoint: "380", base: "150",
                      finished: "2026-10-20 12:00:00", device: 7, file: "{6F9619FF-8B86-D011-B42D-00C04FC964FF}"),
            log2, log3
        ])
        t.equal(ids(pointVDI), [1, 2, 4, 5], "BK1: a point in time goes full → logs past a virtual-device differential")

        // BK2: after the tail is backed up the wizard extends the chain the user chose with the
        // logs taken since, so a full backup that slipped in meanwhile does not replace it.
        let chosen: [BackupSetInfo] = [full, log1, log2, log3]
        let slipped = backupSet(6, "D", first: "590", last: "610", checkpoint: "600",
                                finished: "2026-10-21 00:30:00")
        let tailLog = backupSet(7, "L", first: "600", last: "700", base: "150", finished: "2026-10-21 01:00:00")
        let refreshed = chosen + [slipped, tailLog]
        let kept = Set(chosen.map(\.id))
        let end = log3.finished ?? .distantPast
        let extended = refreshed.filter { kept.contains($0.id) || ($0.isLog && ($0.finished ?? .distantPast) >= end) }
        t.equal(ids(RestoreChainBuilder.chain(pointInTime: nil, in: extended)), [1, 2, 4, 5, 7],
                "BK2: the chosen chain gains the tail and keeps its own full backup")

        // BK3: the differential and the logs the job restores skip NUL and virtual-device sets too.
        var latestSet = RestoreJobOptions()
        latestSet.sourceDatabase = "Sales"
        latestSet.source = .latestSet
        let latestStep = BackupJobScripts.restoreStep(latestSet, capabilities: linuxServer())
        t.equal(latestStep.components(separatedBy: "mf.device_type = 7").count - 1, 3,
                "BK3: the job's full, differential and log choices all skip NUL and virtual-device sets")
        var latestFull = latestSet
        latestFull.source = .latestFull
        let fullStep = BackupJobScripts.restoreStep(latestFull, capabilities: linuxServer())
        t.expect(fullStep.contains("N'NUL'") && fullStep.contains("mf.device_type = 7"),
                 "BK3: a latest-full job skips them as well", statement(in: fullStep, from: "SELECT TOP (1) @full"))

        // BK4: a malformed --stop-at is refused before the tool connects, so before any tail.
        let directory = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath().deletingLastPathComponent()
        let tool = directory.appendingPathComponent("ssms-backup")
        if FileManager.default.isExecutableFile(atPath: tool.path) {
            let process = Process()
            process.executableURL = tool
            process.arguments = ["restore", "--database", "audit_fix_bk_cli", "--tail-log", "/tmp/never.trn",
                                 "--stop-at", "2026-12-08 10:00"]
            var environment = ProcessInfo.processInfo.environment
            for key in ["SQL_PASSWORD", "SQL_USER", "SSMS_PASSWORD", "SSMS_USER"] { environment[key] = nil }
            process.environment = environment
            let errors = Pipe()
            process.standardError = errors
            process.standardOutput = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            if (try? process.run()) != nil {
                let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                t.expect(process.terminationStatus == 64 && text.contains("--stop-at is"),
                         "BK4: restore checks --stop-at before it connects or backs up the tail",
                         "exit \(process.terminationStatus): \(text)")
            } else {
                t.expect(false, "BK4: ssms-backup could not be started")
            }
        }

        // BK5: with checksums off the job never asks for CHECKSUM; with them on, only per set.
        var noChecksum = latestSet
        noChecksum.checksum = false
        t.expect(!BackupJobScripts.restoreStep(noChecksum, capabilities: linuxServer()).contains("CHECKSUM"),
                 "BK5: a job with checksums off restores without CHECKSUM")
        t.expect(!latestStep.contains("NORECOVERY, CHECKSUM"),
                 "BK5: no RESTORE in the job asks for CHECKSUM unconditionally",
                 statement(in: latestStep, from: "IF @base = @full"))

        // BK6: excluding sales on a case-sensitive server leaves Sales in.
        let now = date("2026-10-23 12:00:00")
        let twins: [DatabaseBackupStatus] = [
            DatabaseBackupStatus(name: "Sales", databaseID: 5, lastFull: now),
            DatabaseBackupStatus(name: "sales", databaseID: 6, lastFull: now)
        ]
        t.equal(BackupRunner.resolve(DatabaseSelection(scope: .user, excluded: ["sales"]), type: .full,
                                     statuses: twins).map(\.name), ["Sales"], "BK6: an exclusion matches its own database")
        t.equal(BackupRunner.resolve(.databases(["SALES"]), type: .full, statuses: [twins[0]]).map(\.name), ["Sales"],
                "BK6: a name in another case still finds the only database it can mean")

        // BK8: the forked history of the audit suite, restored to points in time.
        let forkA = "5A6F0C1E-0000-4000-8000-00000000000A"
        let forkB = "5A6F0C1E-0000-4000-8000-00000000000B"
        let forkFull = backupSet(11, "D", first: "100", last: "200", checkpoint: "150",
                                 finished: "2026-11-01 00:00:00", forks: (forkA, forkA))
        let forkLog1 = backupSet(12, "L", first: "90", last: "300", base: "150",
                                 finished: "2026-11-01 06:00:00", forks: (forkA, forkA))
        let abandoned = backupSet(13, "L", first: "300", last: "400", base: "150",
                                  finished: "2026-11-01 12:00:00", forks: (forkA, forkA))
        let afterRestore = backupSet(14, "L", first: "300", last: "450", base: "150",
                                     finished: "2026-11-01 18:00:00", forks: (forkA, forkB))
        let current = backupSet(15, "L", first: "450", last: "550", base: "150",
                                finished: "2026-11-02 00:00:00", forks: (forkB, forkB))
        let forked: [BackupSetInfo] = [forkFull, forkLog1, abandoned, afterRestore, current]
        let beforeRestore = RestoreChainBuilder.chain(pointInTime: date("2026-11-01 10:00:00"), in: forked)
        t.equal(ids(beforeRestore), [11, 12, 13], "BK8: a time before the restore is on the fork that was live then")
        let afterIt = RestoreChainBuilder.chain(pointInTime: date("2026-11-01 20:00:00"), in: forked)
        t.equal(ids(afterIt), [11, 12, 14, 15], "BK8: a time after the restore follows the new fork")
        t.equal(ids(RestoreChainBuilder.chain(ending: abandoned, in: forked)), [11, 12, 13],
                "BK8: a log on the abandoned fork can still be chosen")

        // A full backup taken on the abandoned fork after its fork point is newer than the full
        // the current fork grows from, but no log of the current fork can follow it.
        let lateFull = backupSet(16, "D", first: "405", last: "420", checkpoint: "410",
                                 finished: "2026-11-01 12:30:00", forks: (forkA, forkA))
        let newFork1 = backupSet(17, "L", first: "300", last: "410", base: "150",
                                 finished: "2026-11-01 18:00:00", forks: (forkA, forkB))
        let newFork2 = backupSet(18, "L", first: "410", last: "550", base: "150",
                                 finished: "2026-11-02 00:00:00", forks: (forkB, forkB))
        let lateFullHistory: [BackupSetInfo] = [forkFull, forkLog1, abandoned, lateFull, newFork1, newFork2]
        let latestLate = RestoreChainBuilder.chain(pointInTime: nil, in: lateFullHistory)
        t.equal(ids(latestLate), [11, 12, 17, 18],
                "BK8: a newer full on the abandoned fork does not stop the latest restore short")

        t.expect(latestStep.contains("first_recovery_fork_guid") && latestStep.contains("ORDER BY bs.backup_finish_date DESC"),
                 "BK8: the job follows the recovery fork the last restored backup ends on",
                 statement(in: latestStep, from: "SELECT TOP (1) @log"))

        // Log backups of an idle database can start and end at the same LSN. The newest of them is
        // the one the wizard selects first. (A latest restore past two of them looped for ever in
        // the old walk; that case is not checked here, since it would hang a run of the old code.)
        let idle1 = backupSet(21, "L", first: "300", last: "300", base: "150", finished: "2026-10-20 07:00:00")
        let idle2 = backupSet(22, "L", first: "300", last: "300", base: "150", finished: "2026-10-20 08:00:00")
        t.equal(ids(RestoreChainBuilder.chain(ending: idle2, in: [full, log1, idle1, idle2])), [1, 2, 22],
                "BK8: a chain can end at an empty log backup")

        // msdb keeps whole seconds; a tail backed up in the same second as the log before it,
        // as happened on the test server, must still end the latest chain.
        let sameSecondFull = backupSet(31, "D", first: "100", last: "200", checkpoint: "150", finished: "2026-12-08 16:16:03")
        let sameSecondLog = backupSet(32, "L", first: "100", last: "300", base: "100", finished: "2026-12-08 16:16:03")
        let sameSecondTail = backupSet(33, "L", first: "300", last: "400", base: "100", finished: "2026-12-08 16:16:03")
        t.equal(ids(RestoreChainBuilder.chain(pointInTime: nil, in: [sameSecondFull, sameSecondLog, sameSecondTail])),
                [31, 32, 33], "BK8: a tail taken in the same second as the log before it is still restored")

        // BK10: the tail is backed up after SET SINGLE_USER and carries it into the restore (seen
        // on the test server: ONLINE / SINGLE_USER afterwards), so the plan lets everyone back in.
        var overwrite = RestoreOptions()
        overwrite.destinationDatabase = "Sales"
        let afterTail = RestorePlanner(chain: RestoreChain(full: full, differential: nil, logs: [log1]), files: [],
                                       options: overwrite, capabilities: linuxServer(), destinationExists: true,
                                       destinationIsRestoring: true).steps()
        let lastRestore = afterTail.last { $0.kind == .restore }?.sql ?? ""
        t.equal(lastRestore, "ALTER DATABASE [Sales] SET MULTI_USER;",
                "BK10: a restore over a database whose connections were closed ends multi-user")
        var keepRestricted = overwrite
        keepRestricted.restrictedUser = true
        var leftRestoring = overwrite
        leftRestoring.recoveryState = .nonOperational
        var leftOpen = overwrite
        leftOpen.killConnections = false
        for options in [keepRestricted, leftRestoring, leftOpen] {
            let steps = RestorePlanner(chain: RestoreChain(full: full, differential: nil, logs: [log1]), files: [],
                                       options: options, capabilities: linuxServer(), destinationExists: true,
                                       destinationIsRestoring: true).steps()
            t.expect(!steps.contains { $0.sql.contains("SET MULTI_USER") },
                     "BK10: no MULTI_USER for restricted user, NORECOVERY, or connections left open",
                     steps.map(\.sql).joined(separator: "\n"))
        }

        // BK9: a chain with nothing missing has no note.
        let whole = try? RestoreChainBuilder.chain(pointInTime: nil, in: [full, log1, log2, log3]).get()
        t.equal(whole?.notes ?? ["(failed)"], [], "BK9: a complete chain to the latest point has no note")

        // Two empty log backups in a row (first LSN = last LSN, what a log backup of an idle
        // database is) sent the old chain walk round in a circle for ever. The walk runs on
        // another thread with a deadline, so a regression fails here instead of hanging the run.
        final class Walk: @unchecked Sendable { var steps: [Int]? }
        let walk = Walk()
        let idleLogs = [full, log1,
                        backupSet(6, "L", first: "300", last: "300", base: "150", finished: "2026-10-20 08:00:00"),
                        backupSet(7, "L", first: "300", last: "300", base: "150", finished: "2026-10-20 10:00:00"),
                        log2, log3]
        let walked = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            walk.steps = (try? RestoreChainBuilder.chain(pointInTime: nil, in: idleLogs).get())?.steps.map(\.id)
            walked.signal()
        }
        let finished = walked.wait(timeout: .now() + 10) == .success
        t.expect(finished, "BK-LOOP: empty log backups in a row do not hang the chain walk")
        if finished {
            t.equal(walk.steps ?? [], [1, 2, 4, 5], "BK-LOOP: the chain past empty log backups reaches the newest log")
        }
    }
}
