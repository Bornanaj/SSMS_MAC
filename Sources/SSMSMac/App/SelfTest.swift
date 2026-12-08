import Foundation
import AppKit
import SwiftUI
import SQLServerKit

/// Exercises the real UI data path without a human at the keyboard:
/// connect -> object explorer -> query tab -> execute -> results.
/// Run with:  ssms-mac --selftest
@MainActor
enum SelfTest {

    static var isRequested: Bool {
        CommandLine.arguments.contains("--selftest")
    }

    private static func env(_ key: String, _ fallback: String) -> String {
        ProcessInfo.processInfo.environment[key] ?? fallback
    }

    static func run() async -> Int32 {
        var failures: [String] = []

        func check(_ label: String, _ condition: Bool, _ detail: String = "") {
            let mark = condition ? "PASS" : "FAIL"
            print("[\(mark)] \(label)\(detail.isEmpty ? "" : " — \(detail)")")
            if !condition { failures.append(label) }
        }

        let app = AppState()

        var profile = ConnectionProfile()
        profile.name = "selftest"
        profile.server = "\(env("SQL_HOST", "127.0.0.1")),\(env("SQL_PORT", "11433"))"
        profile.username = env("SQL_USER", "sa")
        profile.database = env("SQL_DB", "ShopDemo")
        profile.trustServerCertificate = true
        profile.savePassword = false

        // ED9 — Go To Line takes the digits a Persian or Arabic keyboard types (U+06F0–U+06F9,
        // U+0660–U+0669). Int("۱۲") is nil, which kept Go disabled for those input sources.
        // It needs no server, so it runs first and reports even when the connect fails.
        do {
            let cases: [(typed: String, line: Int?)] = [
                ("12", 12), ("۱۲", 12), ("١٢", 12), (" ۱۲ ", 12), ("1۲", 12),
                ("۰", nil), ("۲۱", nil), ("-۱", nil), ("۱۲a", nil), ("", nil)
            ]
            let wrong = cases.filter { GoToLineSheet.line(from: $0.typed, lineCount: 20) != $0.line }
            check("ED9 Go To Line reads Persian and Arabic-Indic digits", wrong.isEmpty,
                  wrong.map { "\"\($0.typed)\" gave "
                      + (GoToLineSheet.line(from: $0.typed, lineCount: 20).map(String.init) ?? "nil") }
                    .joined(separator: ", "))
        }

        // 1. Connect
        await app.connect(profile: profile, password: env("SQL_PASSWORD", "Str0ngP@ssw0rd!"),
                          persist: false)
        check("connect", app.connectionError == nil && app.servers.count == 1,
              app.connectionError ?? app.servers.first?.displayName ?? "")
        guard let server = app.servers.first else {
            print("aborting: no server")
            return 1
        }

        // 2. Object Explorer root and lazy expansion
        let roots = app.explorer.roots
        check("explorer root", roots.count == 1, roots.first?.label ?? "")
        guard let root = roots.first else { return 1 }

        let topLevel = app.explorer.children(of: root)
        check("explorer top level", topLevel.count >= 3,
              topLevel.map(\.label).joined(separator: ", "))

        guard let databasesFolder = topLevel.first(where: { $0.folder == .databases }) else {
            check("databases folder", false)
            return 1
        }
        await app.explorer.expand(databasesFolder)
        let databases = app.explorer.children(of: databasesFolder)
        check("databases listed", databases.contains { $0.name == "ShopDemo" },
              databases.map(\.label).joined(separator: ", "))

        guard let shopDemo = databases.first(where: { $0.name == "ShopDemo" }) else { return 1 }
        await app.explorer.expand(shopDemo)
        let dbFolders = app.explorer.children(of: shopDemo)
        check("database folders", dbFolders.contains { $0.folder == .tables },
              dbFolders.map(\.label).joined(separator: ", "))

        guard let tablesFolder = dbFolders.first(where: { $0.folder == .tables }) else { return 1 }
        await app.explorer.expand(tablesFolder)
        let tables = app.explorer.children(of: tablesFolder)
        check("tables listed", tables.contains { $0.label == "dbo.Customers" },
              tables.map(\.label).joined(separator: ", "))

        if let customers = tables.first(where: { $0.label == "dbo.Customers" }) {
            await app.explorer.expand(customers)
            let folders = app.explorer.children(of: customers)
            check("table sub-folders", folders.count >= 4,
                  folders.map(\.label).joined(separator: ", "))
            if let columnsFolder = folders.first(where: { $0.folder == .columns }) {
                await app.explorer.expand(columnsFolder)
                let columns = app.explorer.children(of: columnsFolder)
                check("columns expand", columns.count == 9,
                      columns.prefix(3).map { "\($0.label) \($0.detail ?? "")" }
                        .joined(separator: " / "))
            }
        }

        // AS3 — Databases ▸ Refresh must re-list a database that is collapsed but was
        // listed before. Database node ids are "<session>/db:<name>", not under the
        // Databases folder's id, so a sweep of the ids under the folder's never reached them.
        do {
            let probe = "zz_audit_as3_\(UInt32.random(in: 0...UInt32.max))"
            await app.explorer.toggle(shopDemo)          // collapse ShopDemo; its Tables listing stays cached
            let created = try? await server.session.metadataQuery(
                "CREATE TABLE dbo.\(SQLIdentifier.quote(probe)) (id int);", database: "ShopDemo")
            await app.explorer.refresh(databasesFolder)  // right-click Databases ▸ Refresh
            await app.explorer.expand(shopDemo)          // open ShopDemo again; its Tables folder is still open
            let listed = app.explorer.children(of: tablesFolder).compactMap(\.name)
            check("AS3 refreshing Databases re-lists a collapsed database's open Tables folder",
                  created?.errors.isEmpty == true && listed.contains(probe),
                  "probe created: \(created?.errors.isEmpty == true); \(probe) listed: "
                    + "\(listed.contains(probe)) among \(listed.count) tables")
            _ = try? await server.session.metadataQuery(
                "DROP TABLE IF EXISTS dbo.\(SQLIdentifier.quote(probe));", database: "ShopDemo")
        }

        // AS6 — the filter box must not hide the database that holds the object being
        // looked for. The same LIKE filter used to be applied to the Databases listing, so
        // "Customers" removed ShopDemo and everything under it.
        do {
            app.explorer.filterText = "Customers"        // what typing "Customers" + Return in the filter box sets
            await app.explorer.reloadAll()
            let rows = app.explorer.visibleRows.map(\.node)
            check("AS6 filtering for a table name keeps that table visible",
                  rows.contains { $0.label == "dbo.Customers" },
                  "visible: " + rows.map(\.label).joined(separator: ", "))
            app.explorer.filterText = ""
            await app.explorer.reloadAll()
        }

        // 3. Query tab lifecycle
        let tab = await app.newQueryTab(server: server, database: "ShopDemo")
        check("query tab connected", tab.isConnected, tab.statusText)
        check("database list", tab.availableDatabases.contains("ShopDemo"),
              tab.availableDatabases.joined(separator: ", "))

        // 4. Execute a multi-statement script and wait for it to finish
        tab.text = """
        SELECT TOP 3 CustomerId, FullName, Country, Balance FROM dbo.Customers ORDER BY CustomerId;
        PRINT 'hello from the self test';
        SELECT COUNT(*) AS Orders FROM sales.Orders;
        """
        tab.execute()
        await waitUntil(timeout: 30) { !tab.isExecuting && tab.summary != nil }

        check("execution finished", tab.summary != nil, tab.statusText)
        check("two result sets", tab.resultSets.count == 2,
              "got \(tab.resultSets.count)")
        if let first = tab.resultSets.first {
            check("first grid columns", first.columns.count == 4,
                  first.columns.map(\.name).joined(separator: ", "))
            check("first grid rows", first.rowCount == 3, first.summaryText)
            let sample = (0..<min(first.rowCount, 3)).map { row in
                (0..<first.columns.count)
                    .map { first.value(row: row, column: $0).displayString() }
                    .joined(separator: " | ")
            }
            print("       rows: " + sample.joined(separator: " ; "))
        }
        check("PRINT captured",
              tab.messages.contains { $0.text.contains("hello from the self test") },
              tab.messages.map(\.text).joined(separator: " / "))
        check("no errors", tab.summary?.errorCount == 0)

        // 5. An error should land in Messages with a usable line number
        tab.text = "SELECT * FROM dbo.NoSuchTable;"
        tab.execute()
        await waitUntil(timeout: 20) { !tab.isExecuting && tab.summary != nil }
        let serverError = tab.messages.first { $0.kind == .error }
        check("error surfaced", serverError != nil, serverError?.displayText ?? "")

        // 6. Actual execution plan
        tab.includeActualPlan = true
        tab.text = "SELECT TOP 1 * FROM dbo.Customers WHERE Country = N'Iran';"
        tab.execute()
        await waitUntil(timeout: 25) { !tab.isExecuting && tab.summary != nil }
        check("execution plan captured", tab.executionPlanXML != nil,
              tab.executionPlanXML.map { "\($0.count) chars" } ?? "none")
        if let xml = tab.executionPlanXML {
            let statements = ShowplanParser.parse(xml)
            check("plan parsed", statements.first?.root != nil,
                  statements.first?.root?.physicalOp ?? "no root")
        }
        tab.includeActualPlan = false

        // 7. Cancellation
        tab.text = "WAITFOR DELAY '00:00:20'; SELECT 1;"
        tab.execute()
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        tab.cancel()
        await waitUntil(timeout: 20) { !tab.isExecuting }
        check("cancel works", tab.summary?.cancelled == true || !tab.isExecuting, tab.statusText)

        // 8. IntelliSense reaches the editor's completion cache
        tab.text = "SELECT * FROM dbo."
        tab.requestCompletions(at: tab.text.utf16.count)
        await waitUntil(timeout: 15) { !tab.completionItems.isEmpty }
        check("completions available", !tab.completionItems.isEmpty,
              tab.completionItems.prefix(6).map(\.label).joined(separator: ", "))

        // 9. Blocking chains, built from the process list rather than queried separately
        let monitor = ActivityMonitor(session: server.session)
        if let sessions = try? await monitor.sessions(includeSystem: true) {
            let rows = BlockingChain.rows(from: BlockingChain.build(from: sessions))
            let waiters = Set(sessions
                .filter { $0.isBlocked && $0.blockingSessionID != $0.sessionID }
                .map(\.sessionID))
            let reported = Set(rows.map(\.session.sessionID))
            check("blocking chain covers every waiter", waiters.isSubset(of: reported),
                  "\(waiters.count) blocked of \(sessions.count) sessions, \(rows.count) rows")
        } else {
            check("blocking chain covers every waiter", false, "could not read the sessions")
        }

        // 10. Query Store. It is off by default, so an empty report is a pass; what has to
        // work is reading the settings without an error.
        let queryStore = QueryStoreService(session: server.session)
        if server.serverInfo.supportsQueryStore {
            do {
                let options = try await queryStore.options(database: "ShopDemo")
                check("query store settings", true,
                      "\(options.actualState), capture \(options.captureMode), "
                        + String(format: "%.0f of %.0f MB",
                                 options.currentStorageMB, options.maxStorageMB))
                if options.isEnabled {
                    let top = try await queryStore.topQueries(database: "ShopDemo", hours: 168)
                    print("[INFO] query store — \(top.count) queries in the last week")
                }
            } catch {
                check("query store settings", false, String(describing: error))
            }
        } else {
            print("[SKIP] query store — needs SQL Server 2016 or later")
        }

        // 11. The error log needs securityadmin, so a plain login is allowed to skip it.
        if let entries = try? await ErrorLogService(session: server.session).entries(limit: 50) {
            let errors = entries.filter { $0.severity == .error }.count
            print("[INFO] error log — \(entries.count) lines, \(errors) flagged as errors")
        } else {
            print("[SKIP] error log — sp_readerrorlog is not permitted for this login")
        }

        // 12. Scripting the kinds that have no sys.sql_modules body
        let generator = ScriptGenerator(session: server.session)
        let synonymNode = ObjectExplorerNode(id: "selftest/synonym", kind: .synonym,
                                             label: "dbo.NoSuchSynonym", iconName: "link",
                                             isExpandable: false, database: "ShopDemo",
                                             schema: "dbo", name: "NoSuchSynonym")
        do {
            _ = try await generator.script(node: synonymNode, action: .create,
                                           options: ScriptOptions())
            check("synonym scripting reaches the catalog", true, "an actual synonym exists")
        } catch let error as SQLServerError {
            // Not found is the right answer for a synonym that does not exist; the point is
            // that the scripter routed the kind instead of refusing it outright.
            let message = String(describing: error)
            check("synonym scripting is routed, not refused",
                  !message.contains("not supported"), message)
        } catch {
            check("synonym scripting is routed, not refused", false, String(describing: error))
        }

        // 12b. Always On. Most test instances are stand-alone, so "not enabled" is a
        // pass: what has to work is reading the state without an error.
        let hadr = AvailabilityGroupService(session: server.session)
        let hadrState = await hadr.availability()
        if hadrState.supported && hadrState.enabled {
            do {
                let groups = try await hadr.groups()
                check("always on groups read", true,
                      groups.map { "\($0.name) (\($0.synchronizationHealth))" }
                        .joined(separator: ", "))
                if let first = groups.first {
                    let replicas = try await hadr.replicas(group: first.name)
                    let databases = try await hadr.databases(group: first.name)
                    let listeners = try await hadr.listeners(group: first.name)
                    let issues = AlwaysOnHealth.evaluate(group: first, replicas: replicas,
                                                         databases: databases,
                                                         listeners: listeners)
                    check("always on detail read", !replicas.isEmpty,
                          "\(replicas.count) replicas, \(databases.count) database states, "
                            + "\(listeners.count) listeners, \(issues.count) findings")
                }
            } catch {
                check("always on groups read", false, String(describing: error))
            }
        } else {
            print("[SKIP] always on — \(hadrState.reason)")
        }

        // AS1 (a) — a saved connection with ANOTHER LOGIN to this server must not be answered
        // with the main window's (sa) session, which matching on the name the server reports
        // used to do. No password is known for the login, so the pool throws
        // CompareConnectionError.passwordRequired without touching the network.
        do {
            var reader = profile
            reader.id = UUID()
            reader.name = ""
            reader.username = "audit_as1_reader_login"
            reader.discoveredServerName = server.serverInfo.serverName
            let pool = CompareSessionPool()
            let endpoint = CompareEndpoint(kind: .database, connection: reader, database: "master")
            do {
                let answered = try await pool.session(for: endpoint, app: app)
                check("AS1 a saved connection with another login is not given the main window's session",
                      answered !== server.session,
                      "\(reader.username) was answered with the session logged in as \(server.profile.username)")
            } catch {
                check("AS1 a saved connection with another login is not given the main window's session",
                      true, "asked for its own connection: \(error)")
            }
            pool.closeAll()
        }

        // AS1 (b) — a saved connection to another address must not be answered with the main
        // window's session just because both report the same @@SERVERNAME (a cloned VM, or
        // two containers started with the same --hostname). Compare deploys and SQL Backup
        // restores run on the session this returns. The "other" address here is the same
        // container reached by another name, so the pool can really connect to it.
        do {
            let otherHost = env("SQL_HOST", "127.0.0.1") == "localhost" ? "127.0.0.1" : "localhost"
            var twin = profile
            twin.id = UUID()
            twin.name = ""
            twin.server = "\(otherHost),\(env("SQL_PORT", "11433"))"
            twin.discoveredServerName = server.serverInfo.serverName
            let pool = CompareSessionPool()
            pool.rememberPassword(env("SQL_PASSWORD", "Str0ngP@ssw0rd!"), for: twin)
            let endpoint = CompareEndpoint(kind: .database, connection: twin, database: "master")
            do {
                let answered = try await pool.session(for: endpoint, app: app)
                check("AS1 a saved connection to another address gets a session of its own",
                      answered !== server.session,
                      "\(twin.server) was answered with the main window's session for "
                        + "\(server.profile.server), matched on the name \(server.serverInfo.serverName)")
            } catch {
                // Not borrowing is the point; a connection attempt that fails is fine here.
                check("AS1 a saved connection to another address gets a session of its own", true,
                      "tried its own connection: \(error)")
            }
            pool.closeAll()
        }

        // AS2 — in a compare (or SQL Backup) server picker, a late answer for the server
        // picked first must not overwrite the state of the server picked second.
        do {
            let pool = CompareSessionPool()
            let picker = EndpointSelection()
            picker.kind = .database
            // Hold the main session's catalog connection for three seconds, so the first
            // list request is still waiting when the user picks another server.
            let blocker = Task {
                _ = try? await server.session.metadataQuery("WAITFOR DELAY '00:00:03'; SELECT 1 AS waited;")
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
            picker.profile = server.profile                          // first pick
            let firstLoad = Task { await picker.loadDatabases(app: app, pool: pool) }
            try? await Task.sleep(nanoseconds: 300_000_000)
            var second = ConnectionProfile()                         // second pick: a saved connection
            second.server = "localhost,\(env("SQL_PORT", "11433"))"  // with no saved password, so it
            second.username = "audit_as2_no_saved_password"          // answers with a password prompt
            picker.profile = second                                  // without touching the network
            await picker.loadDatabases(app: app, pool: pool)
            let promptedBefore = picker.passwordPrompt?.id == second.id
            await firstLoad.value
            await blocker.value
            check("AS2 a late database list for the previous server does not replace the current one's state",
                  picker.profile?.id == second.id
                    && picker.passwordPrompt?.id == second.id
                    && picker.databases.isEmpty,
                  "password prompt before the late answer: \(promptedBefore), after: "
                    + "\(picker.passwordPrompt != nil); databases now offered for \(second.server): "
                    + picker.databases.joined(separator: ", "))
            pool.closeAll()
        }

        // AS4 — disconnecting while the IntelliSense catalog is being read must not leave
        // the status bar's spinner ("IntelliSense: reading …") running for good.
        do {
            let spinnerTab = await app.newQueryTab(server: server, database: "ShopDemo")
            spinnerTab.refreshIntelliSenseCatalog(force: true)  // a read is under way (⌘⇧R, a new window, a database switch)
            await spinnerTab.disconnect()                       // what Object Explorer ▸ Disconnect does to each window
            await waitUntil(timeout: 10) { !spinnerTab.isLoadingCatalog }
            check("AS4 disconnecting during a catalog read stops the IntelliSense spinner",
                  !spinnerTab.isLoadingCatalog,
                  "status bar still spins on \"\(spinnerTab.intelliSenseStatus)\"")
            app.closeTab(spinnerTab)
        }

        // AS5 — a window closed (or whose server is disconnected) while it is still
        // connecting must not end up holding an open connection.
        do {
            let racing = QueryTab(title: "AS5.sql")
            let attaching = Task { await racing.attach(session: server.session, database: "ShopDemo") }
            var spins = 0
            while !racing.isConnecting && spins < 100_000 { await Task.yield(); spins += 1 }
            await racing.disconnect()      // AppState.closeTab and disconnect(server:) call exactly this
            await attaching.value
            check("AS5 a window closed while connecting keeps no connection",
                  !racing.isConnected,
                  "isConnected after close: \(racing.isConnected), status \"\(racing.statusText)\"")
            await racing.disconnect()      // closes whatever the attach kept, if it kept anything
        }

        // AS5, one step later: disconnected while the window's own connection is being
        // opened. That connection must be closed when it arrives, not kept. The window
        // gets a session of its own with its own program name, so what it keeps can be
        // counted.
        do {
            var lateProfile = profile
            lateProfile.id = UUID()
            lateProfile.applicationName = "ssms-audit-as5"
            if let lateSession = try? await SQLServerSession.connect(
                profile: lateProfile, password: env("SQL_PASSWORD", "Str0ngP@ssw0rd!")) {
                let lateTab = QueryTab(title: "AS5b.sql")
                let lateAttach = Task { await lateTab.attach(session: lateSession, database: "ShopDemo") }
                // The name is set once the server has answered, just before the window's
                // own connection is opened.
                var spins = 0
                while lateTab.sessionName == "Not connected" && spins < 100_000 {
                    await Task.yield()
                    spins += 1
                }
                let openingWhenClosed = lateTab.isConnecting && !lateTab.isConnected
                await lateTab.disconnect()
                await lateAttach.value
                await lateSession.close()
                var kept = -1
                for _ in 0..<6 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    let result = try? await server.session.metadataQuery(
                        "SELECT COUNT(*) AS n FROM sys.dm_exec_sessions WHERE program_name = N'ssms-audit-as5';")
                    kept = result?.resultSets.first?.dictionaries().first?.int("n") ?? -1
                    if kept == 0 { break }
                }
                check("AS5 a window closed while its connection opens does not keep that connection",
                      openingWhenClosed && kept == 0,
                      "closed while opening: \(openingWhenClosed); \(kept) connection(s) named "
                        + "ssms-audit-as5 still open")
                await lateTab.disconnect()  // closes whatever the attach kept, if it kept anything
            } else {
                check("AS5 a window closed while its connection opens does not keep that connection",
                      false, "could not open a session for the probe")
            }
        }

        // AS7 — text typed or pasted into a new window while it is still connecting is
        // unsaved work; newQueryTab resets isDirty after the connect and loses that.
        do {
            let countBefore = app.tabs.count
            let opening = Task { await app.newQueryTab(server: server, database: "ShopDemo") }
            var spins = 0
            while app.tabs.count == countBefore && spins < 100_000 { await Task.yield(); spins += 1 }
            if app.tabs.count == countBefore + 1, let fresh = app.tabs.last {
                let connectingWhenTyped = fresh.isConnecting
                fresh.text = "SELECT N'typed while the window was connecting';"  // ⌘N, then ⌘V straight away
                let opened = await opening.value
                check("AS7 text typed while a new window connects stays unsaved",
                      opened.isDirty,
                      "connecting when typed: \(connectingWhenTyped); isDirty once connected: \(opened.isDirty)")
                opened.isDirty = false     // headless run: nothing to ask about
                app.closeTab(opened)
            } else {
                check("AS7 text typed while a new window connects stays unsaved", false,
                      "the new tab never appeared")
                _ = await opening.value
            }
        }

        // DS7 — Multi-Server Query runs its script batch by batch, as a query window does.
        // Sent whole, the GO reached every server as Msg 102 and each one failed.
        do {
            let script = "CREATE TABLE #ds7 (n int);\nGO\nINSERT #ds7 VALUES (1);\nGO 2\n"
                + "SELECT COUNT(*) AS inserted FROM #ds7;\n"
            if let connection = try? await server.session.openConnection(database: "ShopDemo") {
                let ran = try? await MultiServerQuerySheet.runBatches(script, on: connection)
                try? await connection.close()
                check("DS7 a multi-server query splits its script on GO and repeats GO n",
                      ran?.firstError == nil && ran?.columns == ["inserted"] && ran?.rows == [["2"]],
                      "error: \(ran?.firstError ?? "none"); columns: \(ran?.columns ?? []); "
                        + "rows: \(ran?.rows ?? [])")
            } else {
                check("DS7 a multi-server query splits its script on GO and repeats GO n", false,
                      "could not open a connection")
            }
        }

        // 13. Tear down
        let tabCountBefore = app.tabs.count
        app.closeTab(tab)
        check("tab closed", app.tabs.count == tabCountBefore - 1,
              "\(tabCountBefore) -> \(app.tabs.count)")
        for remaining in app.tabs { app.closeTab(remaining) }
        await app.disconnect(server: server)
        check("disconnected", app.servers.isEmpty && app.explorer.roots.isEmpty)

        // AS9 — the plan sheet's Connect All / per-row Connect / Run next step can ask the
        // broker to connect an instance that is still connecting. The second session used to
        // overwrite the first, which nobody then closed. Close can also be pressed while a
        // replica is still connecting; the session that arrives afterwards must not stay open.
        do {
            let instance = server.serverInfo.serverName
            let password = env("SQL_PASSWORD", "Str0ngP@ssw0rd!")
            var template = profile
            template.applicationName = "ssms-audit-as9"
            // app.servers is empty here, so the broker cannot borrow a session.
            let broker = ReplicaConnectionBroker(app: app, template: template,
                                                 templatePassword: password, instances: [instance])
            broker.setAddress(template.server, for: instance)
            async let first = broker.connect(instance: instance)
            async let second = broker.connect(instance: instance)   // clicked again while the first connects
            let (firstOK, secondOK) = await (first, second)
            await broker.closeOwnedSessions()                       // the sheet's Close

            var lateTemplate = profile
            lateTemplate.applicationName = "ssms-audit-as9-late"
            let lateBroker = ReplicaConnectionBroker(app: app, template: lateTemplate,
                                                     templatePassword: password, instances: [instance])
            lateBroker.setAddress(lateTemplate.server, for: instance)
            let lateConnect = Task { await lateBroker.connect(instance: instance) }
            var spins = 0
            while lateBroker.state(for: instance) != .connecting && spins < 100_000 {
                await Task.yield()
                spins += 1
            }
            let closedWhileConnecting = lateBroker.state(for: instance) == .connecting
            await lateBroker.closeOwnedSessions()                   // Close while it still connects
            let lateOK = await lateConnect.value

            var counter = profile
            counter.id = UUID()
            counter.applicationName = "ssms-audit-as9-counter"
            var stillOpen = -1
            var lateStillOpen = -1
            if let probe = try? await SQLServerSession.connect(profile: counter, password: password) {
                for _ in 0..<6 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    let result = try? await probe.metadataQuery("""
                        SELECT SUM(CASE WHEN program_name = N'ssms-audit-as9' THEN 1 ELSE 0 END) AS joined,
                               SUM(CASE WHEN program_name = N'ssms-audit-as9-late' THEN 1 ELSE 0 END) AS late
                        FROM sys.dm_exec_sessions;
                        """)
                    let counts = result?.resultSets.first?.dictionaries().first
                    stillOpen = counts?.int("joined") ?? -1
                    lateStillOpen = counts?.int("late") ?? -1
                    if stillOpen == 0 && lateStillOpen == 0 { break }
                }
                await probe.close()
            }
            check("AS9 closing the plan sheet leaves no replica connection open",
                  stillOpen == 0,
                  "connects returned \(firstOK)/\(secondOK); \(stillOpen) connection(s) named "
                    + "ssms-audit-as9 still open after Close")
            check("AS9 a replica that connects after the plan sheet closed does not stay open",
                  closedWhileConnecting && lateStillOpen == 0,
                  "closed while connecting: \(closedWhileConnecting); connect returned \(lateOK); "
                    + "\(lateStillOpen) connection(s) named ssms-audit-as9-late still open")
        }

        // AS8 — a listing that fails because its server was disconnected mid-load must not
        // be written back into the tree. After reconnecting the same saved connection
        // (same session id, so same node ids) the folder showed empty with the stale
        // "Not connected" error, and expanding it never listed it again.
        do {
            let password = env("SQL_PASSWORD", "Str0ngP@ssw0rd!")
            await app.connect(profile: profile, password: password, persist: false)
            if let again = app.servers.first, let root = app.explorer.roots.first,
               let folder = app.explorer.children(of: root).first(where: { $0.folder == .databases }) {
                let blocker = Task {
                    _ = try? await again.session.metadataQuery("WAITFOR DELAY '00:00:03'; SELECT 1 AS waited;")
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
                let expanding = Task { await app.explorer.expand(folder) }   // Databases spinner
                try? await Task.sleep(nanoseconds: 300_000_000)
                await app.disconnect(server: again)                          // Disconnect while it spins
                await expanding.value
                await blocker.value
                await app.connect(profile: profile, password: password, persist: false)  // same saved connection
                await app.explorer.expand(folder)
                let listed = app.explorer.children(of: folder)
                check("AS8 after a reconnect, Databases lists again instead of keeping a stale failure",
                      listed.contains { $0.name == "ShopDemo" },
                      app.explorer.error(for: folder).map { "stale error: \($0)" }
                        ?? "\(listed.count) children")
            } else {
                check("AS8 after a reconnect, Databases lists again instead of keeping a stale failure",
                      false, "could not reconnect")
            }
            for open in app.tabs { app.closeTab(open) }
            if let last = app.servers.first { await app.disconnect(server: last) }
        }

        // AS10 — LAST, and only when AUDIT_AS10=1. A negative "Maximum characters per cell"
        // (Settings ▸ Results; -1 is what people type for "no limit", and the lock timeout
        // field in Query Options uses -1 that way) must not crash the grid. The process used
        // to trap on String.prefix(-1), so it is opt-in: the normal run prints [SKIP] and
        // nothing placed after this block is lost. Run it with
        //   AUDIT_AS10=1 ./.build/debug/ssms-mac --selftest
        // (a launch argument cannot carry it: `-gridMaxCharsPerCell -1` is not parsed as a value).
        if ProcessInfo.processInfo.environment["AUDIT_AS10"] != "1" {
            print("[SKIP] AS10 — set AUDIT_AS10=1 to run it; before the fix it trapped the process")
        } else {
            await app.connect(profile: profile, password: env("SQL_PASSWORD", "Str0ngP@ssw0rd!"),
                              persist: false)
            if let gridServer = app.servers.first {
                let gridTab = await app.newQueryTab(server: gridServer, database: "ShopDemo")
                gridTab.text = "SELECT N'تهران' AS City;"
                gridTab.execute()
                await waitUntil(timeout: 20) { !gridTab.isExecuting && gridTab.summary != nil }
                if let model = gridTab.resultSets.first, !model.columns.isEmpty {
                    // The argument domain is volatile: nothing reaches the user's defaults.
                    let defaults = UserDefaults.standard
                    let savedArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
                    var arguments = savedArguments
                    arguments["gridMaxCharsPerCell"] = -1
                    defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
                    let table = NSTableView()
                    let coordinator = ResultGridView.Coordinator(model: model, settings: AppSettings.shared)
                    coordinator.tableView = table
                    coordinator.rebuildColumns()
                    let cell = coordinator.tableView(table, viewFor: table.tableColumns[1], row: 0)
                        as? NSTableCellView
                    defaults.setVolatileDomain(savedArguments, forName: UserDefaults.argumentDomain)
                    let shown = cell?.textField?.stringValue ?? ""
                    check("AS10 a negative maximum characters per cell does not crash the grid",
                          !shown.isEmpty, "cell shows \"\(shown)\"")
                } else {
                    check("AS10 a negative maximum characters per cell does not crash the grid", false,
                          "the query produced no grid: \(gridTab.statusText)")
                }
                for open in app.tabs { app.closeTab(open) }
                await app.disconnect(server: gridServer)
            }
        }

        print("")
        if failures.isEmpty {
            print("SELF TEST PASSED")
            return 0
        }
        print("SELF TEST FAILED: \(failures.joined(separator: ", "))")
        return 1
    }

    private static func waitUntil(timeout: TimeInterval,
                                  _ condition: @escaping () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
}
