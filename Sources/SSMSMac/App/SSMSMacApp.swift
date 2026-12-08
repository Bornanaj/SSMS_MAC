import SwiftUI
import AppKit
import SQLServerKit

@main
struct SSMSMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var app = AppState()
    @StateObject private var settings = AppSettings.shared

    var body: some Scene {
        WindowGroup("SSMS for Mac") {
            MainWindowView()
                .environmentObject(app)
                .environmentObject(settings)
                .preferredColorScheme(settings.colorScheme)
                .frame(minWidth: 1000, minHeight: 640)
                .onAppear { appDelegate.app = app }
        }
        .commands { AppCommands(app: app, settings: settings) }

        Settings {
            SettingsView()
                .environmentObject(app)
                .environmentObject(settings)
        }

        Window("Query History", id: "history") {
            QueryHistoryView()
                .environmentObject(app)
        }

        WindowGroup("Schema Compare", id: "schema-compare", for: CompareLaunch.self) { $launch in
            SchemaCompareWindow(launch: launch ?? CompareLaunch())
                .environmentObject(app)
                .environmentObject(settings)
                .preferredColorScheme(settings.colorScheme)
        }

        WindowGroup("Data Compare", id: "data-compare", for: CompareLaunch.self) { $launch in
            DataCompareWindow(launch: launch ?? CompareLaunch())
                .environmentObject(app)
                .environmentObject(settings)
                .preferredColorScheme(settings.colorScheme)
        }

        WindowGroup("SQL Backup", id: "sql-backup", for: CompareLaunch.self) { $launch in
            BackupWindow(launch: launch ?? CompareLaunch())
                .environmentObject(app)
                .environmentObject(settings)
                .preferredColorScheme(settings.colorScheme)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set once the main window is up; quitting asks it about unsaved scripts.
    weak var app: AppState?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // The diagnostics hide their window, which would otherwise quit the app immediately.
        !SelfTest.isRequested && !EditorCheck.isRequested
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let app, !SelfTest.isRequested, !EditorCheck.isRequested else { return .terminateNow }
        return app.prepareToTerminate() ? .terminateNow : .terminateCancel
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false

        // Headless verification path: exercises the same models the UI binds to.
        if EditorCheck.isRequested {
            setvbuf(stdout, nil, _IOLBF, 0)
            NSApp.setActivationPolicy(.accessory)
            exit(EditorCheck.run())
        }

        if SelfTest.isRequested {
            setvbuf(stdout, nil, _IOLBF, 0)
            NSApp.setActivationPolicy(.accessory)
            // Ordering the window out keeps it off screen without the forced layout
            // pass that resizing to zero triggers.
            for window in NSApp.windows { window.orderOut(nil) }
            Task { @MainActor in
                let status = await SelfTest.run()
                exit(status)
            }
        }
    }
}

/// Menu bar, laid out the way SSMS arranges its menus.
struct AppCommands: Commands {
    @ObservedObject var app: AppState
    @ObservedObject var settings: AppSettings
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Query") {
                Task {
                    let server = app.servers.first { $0.id == app.selectedTab?.sessionID } ?? app.servers.first
                    await app.newQueryTab(server: server, database: app.selectedTab?.database)
                }
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(app.servers.isEmpty)

            Button("Connect to Server…") { app.activeSheet = .connect }
                .keyboardShortcut("n", modifiers: [.command, .shift])

            Button("Registered Servers…") { app.activeSheet = .registeredServers }
                .keyboardShortcut("r", modifiers: [.command, .control])

            Divider()

            Button("Open Script…") { app.openScriptPanel() }
                .keyboardShortcut("o", modifiers: .command)
        }

        CommandGroup(replacing: .saveItem) {
            Button("Save Script") {
                if let tab = frontTab { app.saveScript(tab, as: false) }
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(app.selectedTab == nil)
            Button("Save Script As…") {
                if let tab = frontTab { app.saveScript(tab, as: true) }
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(app.selectedTab == nil)
        }

        CommandMenu("Query") {
            Button("Execute") { frontTab?.execute() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(app.selectedTab?.isConnected != true)

            Button("Cancel Executing Query") { frontTab?.cancel() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(app.selectedTab?.isExecuting != true)

            Divider()

            Toggle("Include Actual Execution Plan", isOn: bindingActualPlan)
                .keyboardShortcut("m", modifiers: [.command, .shift])

            Toggle("Display Estimated Execution Plan", isOn: bindingEstimatedPlan)
                .keyboardShortcut("l", modifiers: [.command, .shift])

            Toggle("Include Live Query Statistics", isOn: bindingLiveStatistics)

            Button("Compare Execution Plans…") {
                guard let tab = frontTab, let xml = tab.executionPlanXML else { return }
                app.activeSheet = .comparePlans(tab.displayTitle, xml)
            }
            .disabled(app.selectedTab?.executionPlanXML == nil)

            Divider()

            Picker("Results To", selection: $settings.resultsOutputMode) {
                Text("Results to Grid").tag("grid")
                Text("Results to Text").tag("text")
            }
            .pickerStyle(.inline)

            Button("Results to File…") {
                if let tab = frontTab { app.activeSheet = .exportResults(tab.id) }
            }
            .keyboardShortcut("f", modifiers: [.control, .shift])
            .disabled(app.selectedTab?.resultSets.isEmpty != false)

            Button("Query Options…") {
                if frontTab != nil { app.activeSheet = .queryOptions }
            }
            .disabled(app.selectedTab == nil)

            Divider()

            Button("Format Script") {
                guard let tab = frontTab else { return }
                tab.text = SQLFormatter(style: SQLFormatter.Style()).format(tab.text)
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(app.selectedTab == nil)

            Button("Expand Wildcards") {
                // Routed through the responder chain so it lands on whichever editor
                // currently has focus.
                NSApp.sendAction(#selector(SQLTextView.expandWildcards(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("e", modifiers: [.command, .option])

            Button("List Members") {
                NSApp.sendAction(#selector(NSTextView.complete(_:)), to: nil, from: nil)
            }
            .keyboardShortcut(.space, modifiers: [.control])

            Divider()

            Button("Dump Editor Diagnostics") { EditorDump.request() }
                .keyboardShortcut("d", modifiers: [.command, .option])

            Button("Refresh IntelliSense Cache") {
                frontTab?.refreshIntelliSenseCatalog(force: true)
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
        }

        CommandMenu("Tools") {
            Button("Template Explorer…") { app.activeSheet = .templates }
                .keyboardShortcut("t", modifiers: [.command, .option])

            Button("Specify Template Values…") {
                guard let tab = frontTab else { return }
                app.pendingTemplateScript = tab.text
            }
            // SSMS's Ctrl+Shift+M; Cmd+Shift+M is the actual execution plan toggle.
            .keyboardShortcut("m", modifiers: [.control, .shift])
            .disabled(app.selectedTab == nil)

            Divider()

            Button("Activity Monitor") {
                if let server = currentServer { app.activeSheet = .activityMonitor(server.id) }
            }
            .disabled(currentServer == nil)

            Button("Reports…") {
                if let server = currentServer {
                    app.activeSheet = .reports(server.id, app.selectedTab?.database)
                }
            }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(currentServer == nil)

            Button("SQL Server Agent Jobs…") {
                if let server = currentServer { app.activeSheet = .agentJobs(server.id) }
            }
            .disabled(currentServer == nil)

            Button("SQL Server Logs…") {
                if let server = currentServer { app.activeSheet = .errorLog(server.id) }
            }
            .disabled(currentServer == nil)

            Button("Always On Dashboard…") {
                if let server = currentServer { app.activeSheet = .alwaysOn(server.id, nil) }
            }
            .disabled(currentServer == nil)

            Button("Query Store…") {
                if let server = currentServer {
                    app.activeSheet = .queryStore(server.id, app.selectedTab?.database)
                }
            }
            .disabled(currentServer == nil)

            Divider()

            Button("Logins…") {
                if let server = currentServer { app.activeSheet = .logins(server.id) }
            }
            .disabled(currentServer == nil)

            Button("Database Security…") {
                if let server = currentServer, let database = app.selectedTab?.database {
                    app.activeSheet = .databaseSecurity(server.id, database)
                }
            }
            .disabled(currentServer == nil)

            Button("Index Maintenance…") {
                if let server = currentServer, let database = app.selectedTab?.database {
                    app.activeSheet = .indexMaintenance(server.id, database)
                }
            }
            .disabled(currentServer == nil)

            Divider()

            Button("Import Flat File…") {
                if let server = currentServer, let database = app.selectedTab?.database {
                    app.activeSheet = .importFlatFile(server.id, database)
                }
            }
            .disabled(currentServer == nil)

            Button("Export Data…") {
                if let server = currentServer, let database = app.selectedTab?.database {
                    app.activeSheet = .exportData(server.id, database, nil, nil)
                }
            }
            .disabled(currentServer == nil)

            Button("Generate Scripts…") {
                if let server = currentServer, let database = app.selectedTab?.database {
                    app.activeSheet = .generateScripts(server.id, database)
                }
            }
            .disabled(currentServer == nil)

            Divider()

            Button("Attach Database…") {
                if let server = currentServer { app.activeSheet = .attachDatabase(server.id) }
            }
            .disabled(currentServer == nil)

            Divider()

            Button("New Schema Comparison…") {
                openWindow(id: "schema-compare",
                           value: CompareLaunch(serverID: currentServer?.id, database: app.selectedTab?.database))
            }
            .keyboardShortcut("k", modifiers: [.command, .option])

            Button("New Data Comparison…") {
                openWindow(id: "data-compare",
                           value: CompareLaunch(serverID: currentServer?.id, database: app.selectedTab?.database))
            }
            .keyboardShortcut("k", modifiers: [.command, .option, .shift])

            Button("Open Comparison Project…") { openComparisonProject() }

            Divider()

            Button("SQL Backup…") {
                openWindow(id: "sql-backup",
                           value: CompareLaunch(serverID: currentServer?.id, database: app.selectedTab?.database))
            }
            .keyboardShortcut("b", modifiers: [.command, .option])
        }

        CommandMenu("Edit Extras") {
            Button("Go To Line…") {
                if frontTab != nil { app.showGoToLine = true }
            }
            .keyboardShortcut("l", modifiers: .command)
            .disabled(app.selectedTab == nil)

            Divider()

            Button("Toggle Bookmark") {
                NSApp.sendAction(#selector(SQLTextView.toggleBookmark(_:)), to: nil, from: nil)
            }
            .keyboardShortcut(KeyEquivalent("\u{F705}"), modifiers: .command)

            Button("Next Bookmark") {
                NSApp.sendAction(#selector(SQLTextView.nextBookmark(_:)), to: nil, from: nil)
            }
            .keyboardShortcut(KeyEquivalent("\u{F705}"), modifiers: [])

            Button("Previous Bookmark") {
                NSApp.sendAction(#selector(SQLTextView.previousBookmark(_:)), to: nil, from: nil)
            }
            .keyboardShortcut(KeyEquivalent("\u{F705}"), modifiers: .shift)

            Button("Clear All Bookmarks") {
                NSApp.sendAction(#selector(SQLTextView.clearBookmarks(_:)), to: nil, from: nil)
            }
            .keyboardShortcut(KeyEquivalent("\u{F705}"), modifiers: [.command, .shift])

            Divider()

            Button("Server Properties…") {
                if let server = currentServer { app.activeSheet = .serverProperties(server.id) }
            }
            .disabled(currentServer == nil)
        }

        CommandGroup(after: .sidebar) {
            Button("Toggle Results Pane") {
                frontTab?.showResultsPane.toggle()
            }
            .keyboardShortcut("y", modifiers: .command)
        }

        CommandGroup(replacing: .help) {
            Link("SQL Server T-SQL reference",
                 destination: URL(string: "https://learn.microsoft.com/sql/t-sql/language-reference")!)
        }
    }

    private var currentServer: ConnectedServer? {
        app.servers.first { $0.id == app.selectedTab?.sessionID } ?? app.servers.first
    }

    /// The tab a command acts on: the selected one, and only while its window is in
    /// front. `app.selectedTab` is the main window's tab whichever window is key, so
    /// with SQL Backup or Query History in front Command-R ran the hidden script,
    /// Command-S saved it and Command-Shift-F reformatted it. Read when the command
    /// runs: a `Commands` body is not re-evaluated when another window comes forward.
    private var frontTab: QueryTab? {
        AppCommands.tab(app.selectedTab, ifShownIn: NSApp.keyWindow)
    }

    /// `tab` when `keyWindow` is the window holding its editor, or a sheet or child
    /// window of it (Go To Line, say); nil otherwise.
    @MainActor
    static func tab(_ tab: QueryTab?, ifShownIn keyWindow: NSWindow?) -> QueryTab? {
        guard let tab, let window = tab.editorTextView?.window else { return nil }
        var candidate = keyWindow
        while let current = candidate {
            if current === window { return tab }
            candidate = current.sheetParent ?? current.parent
        }
        return nil
    }

    private var bindingActualPlan: Binding<Bool> {
        Binding(get: { app.selectedTab?.includeActualPlan ?? false },
                set: { frontTab?.includeActualPlan = $0 })
    }

    private var bindingEstimatedPlan: Binding<Bool> {
        Binding(get: { app.selectedTab?.includeEstimatedPlan ?? false },
                set: { frontTab?.includeEstimatedPlan = $0 })
    }

    private var bindingLiveStatistics: Binding<Bool> {
        Binding(get: { app.selectedTab?.includeLiveStatistics ?? false },
                set: { frontTab?.includeLiveStatistics = $0 })
    }

    /// Opens a saved .scmp or .dcmp project in the matching compare window.
    private func openComparisonProject() {
        guard let url = CompareFilePanels.open(directory: false, types: [CompareFilePanels.schemaProjectType,
                                                                        CompareFilePanels.dataProjectType])
        else { return }
        let kind = (try? CompareProject.read(from: url))?.kind
        let isData = kind == .data || (kind == nil && url.pathExtension.lowercased() == "dcmp")
        openWindow(id: isData ? "data-compare" : "schema-compare", value: CompareLaunch(projectPath: url.path))
    }
}
