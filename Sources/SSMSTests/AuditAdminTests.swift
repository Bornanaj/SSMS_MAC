import Foundation
import TDSKit
import SQLServerKit

/// Audit checks for the Admin and Always On findings (AD*, AG100, BR*). Each check asserts
/// the correct behaviour, so on the audited code it fails exactly when the finding is real.
/// AD1, AD5, AD6, AD7 and AD9 need a live server, and so do AD3's figures (the check here
/// only pins where they come from); those were verified against the test container. So
/// were AG100's msdb history read back through AgentService and BR1-BR4's report listing a
/// sleeping head blocker, which the checks here only pin as SQL.
/// AD11 is in the app target, which this executable cannot reach.
func runAuditAdminTests(_ t: TestRunner) {
    t.suite("audit admin and always on") {

        // AD2: UNLOCK (and MUST_CHANGE) are password options written after the password
        // literal without a comma; ", UNLOCK" is Msg 102 on the server.
        let unlockOnly = SecurityService.changePasswordScriptStatic(
            login: "app", newPassword: "p@ss'word", mustChange: false, unlock: true)
        let unlockAndChange = SecurityService.changePasswordScriptStatic(
            login: "app", newPassword: "p@ss'word", mustChange: true, unlock: true)
        t.expect(!unlockOnly.contains(", UNLOCK")
                    && unlockOnly.contains("PASSWORD = N'p@ss''word' UNLOCK")
                    && !unlockAndChange.contains(", UNLOCK")
                    && unlockAndChange.contains("MUST_CHANGE UNLOCK"),
                 "AD2 UNLOCK follows the password without a comma",
                 unlockOnly + " | " + unlockAndChange)

        // AD3: the per-table figures come from sys.dm_db_partition_stats, one row per
        // partition of every index, not from sys.allocation_units restricted to the heap or
        // clustered index, which counted rows once per allocation unit and left nonclustered
        // indexes out of the space.
        let auditDiskSQL = ServerReports.sql(for: .diskUsageByTable, info: ServerInfo())
        t.expect(auditDiskSQL.contains("sys.dm_db_partition_stats")
                    && !auditDiskSQL.contains("sys.allocation_units")
                    && !auditDiskSQL.contains("WHERE i.index_id <= 1"),
                 "AD3 disk usage by table reads the partition stats of every index",
                 auditDiskSQL)

        // AD4: leaving automatic failover must switch FAILOVER_MODE to MANUAL before the
        // replica becomes asynchronous, or the engine refuses it with Msg 35211.
        func auditComesFirst(_ first: String, _ second: String, in script: String) -> Bool {
            guard let firstAt = script.range(of: first),
                  let secondAt = script.range(of: second) else { return false }
            return firstAt.lowerBound < secondAt.lowerBound
        }
        let downgrade = (try? AvailabilityGroupScripts.modifyReplica(
            group: "AG", replicaServerName: "NODE2",
            change: AvailabilityGroupScripts.ReplicaChange(availabilityMode: .asynchronousCommit,
                                                           failoverMode: .manual))) ?? ""
        t.expect(auditComesFirst("FAILOVER_MODE = MANUAL", "AVAILABILITY_MODE = ASYNCHRONOUS_COMMIT",
                                 in: downgrade),
                 "AD4 leaving automatic failover scripts FAILOVER_MODE before AVAILABILITY_MODE",
                 downgrade)
        // The other way round the replica has to be synchronous before it can fail over
        // automatically, so there the availability mode still goes first.
        let upgrade = (try? AvailabilityGroupScripts.modifyReplica(
            group: "AG", replicaServerName: "NODE2",
            change: AvailabilityGroupScripts.ReplicaChange(availabilityMode: .synchronousCommit,
                                                           failoverMode: .automatic))) ?? ""
        t.expect(auditComesFirst("AVAILABILITY_MODE = SYNCHRONOUS_COMMIT", "FAILOVER_MODE = AUTOMATIC",
                                 in: upgrade),
                 "AD4 entering automatic failover scripts AVAILABILITY_MODE before FAILOVER_MODE",
                 upgrade)

        // AD8: the statements after CREATE LOGIN / CREATE USER must not run when the CREATE
        // fails (for example because the name exists), or they change the existing
        // principal. The guard sits straight after the CREATE; SET XACT_ABORT ON is not
        // used because it would stay set on the connection the script runs on.
        func auditGuardFollowsCreate(_ script: String, createLine: Int) -> Bool {
            let lines = script.components(separatedBy: "\n")
            return lines.count > createLine + 2
                && lines[createLine].hasPrefix("CREATE ")
                && lines[createLine + 1] == "IF @@ERROR <> 0 RETURN;"
                && !script.uppercased().contains("XACT_ABORT")
        }
        for kind in SecurityService.LoginDefinition.Kind.allCases {
            let auditLogin = SecurityService.LoginDefinition(name: "app_reader", kind: kind,
                                                             password: "Str0ng!Pass#1",
                                                             isDisabled: true,
                                                             serverRoles: ["sysadmin"])
            let script = (try? SecurityService.createLoginScriptStatic(auditLogin)) ?? ""
            t.expect(auditGuardFollowsCreate(script, createLine: 0),
                     "AD8 a \(kind.rawValue) script stops after a failed CREATE LOGIN", script)
        }
        for (login, withoutLogin) in [("alice", false), ("", false), ("", true)] {
            let script = (try? SecurityService.createUserScriptStatic(
                database: "Sales", name: "bob", login: login, defaultSchema: "dbo",
                roles: ["db_owner"], withoutLogin: withoutLogin)) ?? ""
            t.expect(auditGuardFollowsCreate(script, createLine: 1),
                     "AD8 a user script (login '\(login)', without login \(withoutLogin)) "
                        + "stops after a failed CREATE USER", script)
        }

        // AD10: -5 / -4 mean "latch owner unknown", not a session; no chain may be headed
        // by a made-up session with a non-positive id.
        let auditLatchWaiters = [
            ActivitySession(sessionID: 60, status: "suspended", waitType: "PAGELATCH_SH",
                            blockingSessionID: -5),
            ActivitySession(sessionID: 61, status: "suspended", waitType: "PAGELATCH_EX",
                            blockingSessionID: -4)
        ]
        let auditRoots = BlockingChain.build(from: auditLatchWaiters)
        t.expect(!auditRoots.contains { $0.session.sessionID <= 0 },
                 "AD10 a negative blocker id is not drawn as a session",
                 auditRoots.map { "root \($0.session.sessionID) (\($0.session.status))" }
                    .joined(separator: ", "))
        t.expect(!ActivitySession(blockingSessionID: -5).isBlocked
                    && !ActivitySession(blockingSessionID: -2).isBlocked
                    && ActivitySession(blockingSessionID: 52).isBlocked,
                 "AD10 only a positive blocker id counts as blocked")

        // AG100: msdb packs run_duration into an int as HHMMSS, and the hours have no upper
        // bound: 1023456 is 102:34:56. The jobs and history queries cut it to its last six
        // digits and so did the formatter, so a 102-hour run showed as 2:34:56.
        let auditLongRuns = [("1000000", "100:00:00"), ("1023456", "102:34:56"),
                             ("12345959", "1234:59:59")]
        t.expect(auditLongRuns.allSatisfy { AgentService.formatDuration($0.0) == $0.1 },
                 "AG100 a job run of 100 hours or more keeps its hours",
                 auditLongRuns.map { "\($0.0) -> \(AgentService.formatDuration($0.0))" }
                    .joined(separator: ", "))
        // The queries hand over the integer as msdb stores it, so a short run arrives without
        // zero padding and must read exactly as it did; the padded form still does too.
        let auditShortRuns = [("5", "0:05"), ("1502", "15:02"), ("10203", "1:02:03"),
                              ("995959", "99:59:59"), ("0", "0:00"), ("000512", "5:12"), ("", "")]
        t.expect(auditShortRuns.allSatisfy { AgentService.formatDuration($0.0) == $0.1 },
                 "AG100 a run under 100 hours, as msdb stores it, keeps today's format",
                 auditShortRuns.map { "'\($0.0)' -> '\(AgentService.formatDuration($0.0))'" }
                    .joined(separator: ", "))
        let auditHistorySQL = AgentService.historyQuery(jobID: "6A0B3C1E-0000-4000-8000-000000000001")
        let auditDurationLines = (AgentService.jobsQuery + "\n" + auditHistorySQL)
            .components(separatedBy: "\n").filter { $0.contains("run_duration") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        t.expect(!AgentService.jobsQuery.contains("N'000000'") && !auditHistorySQL.contains("N'000000'")
                    && AgentService.jobsQuery.contains("h.run_duration AS last_duration")
                    && auditHistorySQL.contains("h.run_duration AS duration"),
                 "AG100 the jobs and history queries return run_duration whole",
                 auditDurationLines.joined(separator: " | "))

        // BR1: the commonest head blocker is a session sleeping with a transaction open. It
        // holds the locks but has no row in sys.dm_exec_requests, so a report read from the
        // requests listed only its waiters, each blocked by a session the report left out.
        func auditServer(_ version: String) -> ServerInfo {
            var server = ServerInfo()
            server.productVersion = version
            return server
        }
        let auditBlocking = ServerReports.sql(for: .blockingTransactions,
                                              info: auditServer("16.0.4265.3"))
        let auditBlocking2008 = ServerReports.sql(for: .blockingTransactions,
                                                  info: auditServer("10.50.6000.34"))
        func auditListsIdleHeads(_ sql: String) -> Bool {
            sql.contains("FROM sys.dm_exec_sessions AS s")
                && sql.contains("LEFT JOIN sys.dm_exec_requests AS r ON r.session_id = s.session_id")
                && sql.contains("COALESCE(r.sql_handle, c.most_recent_sql_handle)")
                && !sql.contains("FROM sys.dm_exec_requests AS r")
        }
        t.expect(auditListsIdleHeads(auditBlocking),
                 "BR1 the blocking report starts from the sessions, so a sleeping head blocker is listed",
                 auditBlocking)
        // Only a positive blocker id is a session (AD10): -2 to -5 are not looked up as heads,
        // and the requests waiting on them are still listed.
        t.expect(auditBlocking.contains("WHERE blocking_session_id > 0)")
                    && auditBlocking.contains("WHERE r.blocking_session_id <> 0"),
                 "BR2 only a positive blocker id is looked up as a head, and every waiter is still listed",
                 auditBlocking)
        t.expect(auditBlocking.contains("DB_NAME(ISNULL(r.database_id, s.database_id))")
                    && auditBlocking.contains("ISNULL(r.status, s.status) AS [Status]")
                    && auditBlocking.contains("s.open_transaction_count AS [Open transactions]"),
                 "BR3 from SQL Server 2012 a head with no request takes its database, status and "
                    + "open transactions from its session",
                 auditBlocking)
        // sys.dm_exec_sessions has database_id and open_transaction_count from 2012 only.
        func auditAliases(_ sql: String) -> [String] {
            sql.components(separatedBy: "AS [").dropFirst().map { String($0.prefix { $0 != "]" }) }
        }
        t.expect(auditListsIdleHeads(auditBlocking2008)
                    && !auditBlocking2008.contains("s.database_id")
                    && !auditBlocking2008.contains("open_transaction_count")
                    && auditAliases(auditBlocking2008) == auditAliases(auditBlocking),
                 "BR4 SQL Server 2008 R2 lists the head too, with the same columns but not 2012's",
                 auditBlocking2008)

        // Restore under a new name: the original paths are the source database's files, and
        // a restore onto them fails with Msg 1834 while that database is on the server.
        t.equal(DatabaseAdmin.restorePath(for: "/var/opt/mssql/data/ShopDemo_log.ldf",
                                          from: "ShopDemo", to: "ShopCopy"),
                "/var/opt/mssql/data/ShopCopy_log.ldf",
                "restore as a new name renames the file after the new database")
        t.equal(DatabaseAdmin.restorePath(for: "C:\\SQL\\DATA\\shopdemo.mdf",
                                          from: "ShopDemo", to: "ShopCopy"),
                "C:\\SQL\\DATA\\ShopCopy.mdf",
                "restore as a new name keeps a Windows path's folder")
        t.equal(DatabaseAdmin.restorePath(for: "/data/sales_1.ndf", from: "ShopDemo",
                                          to: "ShopCopy"),
                "/data/ShopCopy_sales_1.ndf",
                "restore as a new name puts the name in front of a file named otherwise")
        t.equal(DatabaseAdmin.restorePath(for: "/data/ShopDemo.mdf", from: "ShopDemo",
                                          to: "shopdemo"),
                "/data/ShopDemo.mdf", "restore under the same name keeps the original paths")
    }
}
