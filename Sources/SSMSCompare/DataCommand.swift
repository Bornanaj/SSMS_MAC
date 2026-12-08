import Foundation
import TDSKit
import SQLServerKit

/// `ssms-compare data`: compare the rows of two databases, then optionally write a
/// synchronization script, deploy it or write a report.
struct DataCommand {
    let args: Arguments

    func run() async throws -> ExitCode {
        let quiet = args.flag("quiet")
        var options = DataCompareOptions()
        var settings = DataProjectSettings()
        var project: CompareProject?
        if let path = args.string("project") {
            let loaded = try readProject(path)
            guard let data = loaded.data else { throw CLIError.usage("\(path) is not a data compare project.") }
            settings = data
            options = data.options
            project = loaded
        }
        if let list = args.string("options") {
            let unknown = options.apply(list: list)
            if !unknown.isEmpty { throw CLIError.usage("Unknown option(s): \(unknown.joined(separator: ", "))") }
        }
        for pair in args.all("map-schema") {
            let parts = pair.split(separator: "=").map(String.init)
            guard parts.count == 2 else { throw CLIError.usage("--map-schema expects source=target") }
            settings.schemaMappings.append(SchemaNameMapping(source: parts[0], target: parts[1]))
        }
        for pair in args.all("map-table") {
            let parts = pair.split(separator: "=").map(String.init)
            guard parts.count == 2 else { throw CLIError.usage("--map-table expects schema.source=schema.target") }
            settings.tablePairs[parts[0]] = parts[1]
        }
        let report: (path: String, format: CompareReportFormat)? = try args.string("report").map { path in
            (path, try reportFormat(path: path, explicit: args.string("report-type")))
        }

        // A saved project names both databases; the command line overrides either side.
        let sourceEndpoint = EndpointArguments(prefix: "source", args: args, defaults: project?.source)
        let targetEndpoint = EndpointArguments(prefix: "target", args: args, defaults: project?.target)
        guard let sourceDatabase = sourceEndpoint.database, let targetDatabase = targetEndpoint.database else {
            throw CLIError.usage("Data compare needs --source-server/--source-database and --target-server/--target-database.")
        }
        let sourceSession = try await sourceEndpoint.connect()
        let targetSession = try await targetEndpoint.connect()
        defer {
            Task {
                await sourceSession.close()
                await targetSession.close()
            }
        }

        log("Reading tables…", quiet: quiet)
        let sourceCatalog = try await DataCompareCatalog(session: sourceSession).read(database: sourceDatabase,
                                                                                      includeViews: options.includeViews)
        let targetCatalog = try await DataCompareCatalog(session: targetSession).read(database: targetDatabase,
                                                                                      includeViews: options.includeViews)
        var mapped = DataCompareMapper.map(source: sourceCatalog.tables, target: targetCatalog.tables,
                                           schemaMappings: settings.schemaMappings, tablePairs: settings.tablePairs,
                                           options: options)
        DataCompareMapper.apply(settings.tables, to: &mapped.mappings)
        try applyTableArguments(&mapped.mappings, unpaired: mapped.unmatchedSource + mapped.unmatchedTarget)

        for table in mapped.unmatchedSource where !quiet && args.flag("verbose") {
            log("only in source: \(table.qualifiedName)", quiet: quiet)
        }
        for mapping in mapped.mappings where mapping.isIncluded == false && !mapping.hasKey && !quiet {
            log("skipped \(mapping.displayName): no comparison key (use --key \(mapping.source.qualifiedName)=col,…)",
                quiet: quiet)
        }

        let comparer = DataComparer(sourceSession: sourceSession, sourceDatabase: sourceDatabase,
                                    targetSession: targetSession, targetDatabase: targetDatabase, options: options)
        let comparison = try await comparer.compare(mapped.mappings, targetForeignKeys: targetCatalog.foreignKeys) {
            index, total, name in
            if !quiet, index < total {
                FileHandle.standardError.write(Data("  [\(index + 1)/\(total)] \(name)\n".utf8))
            }
        }
        // With the script on stdout the summary moves to stderr, so the output stays a script.
        let scriptToStdout = args.has("script") && scriptGoesToStandardOutput(args.string("script"))
        printSummary(comparison, quiet: quiet, toStandardError: scriptToStdout)

        if let report {
            try DataCompareReport(comparison: comparison).render(report.format).write(to: URL(fileURLWithPath: report.path))
            log("Report written to \(report.path).", quiet: quiet)
        }

        // A table that could not be compared (a bad --where, a missing permission, a key the
        // target lacks) is a failure, not "identical": nothing is scripted or deployed.
        let failed = comparison.tables.filter { $0.error != nil }
        if !failed.isEmpty {
            for table in failed { log("error: \(table.mapping.displayName): \(table.error ?? "")", quiet: false) }
            log("\(failed.count) table(s) could not be compared; nothing was scripted or deployed.", quiet: false)
            return .generalError
        }

        guard args.has("script") || args.flag("deploy") else {
            return comparison.hasDifferences ? .differencesFound : .identical
        }
        let plan = DataSyncScripter(comparison: comparison).plan()
        for warning in plan.warnings {
            log("[\(warning.severity.title)] \(warning.object): \(warning.message)", quiet: quiet)
        }
        log("Synchronization: \(plan.totalInserts) inserts, \(plan.totalUpdates) updates, \(plan.totalDeletes) deletes.",
            quiet: quiet)
        if let path = args.string("script") {
            if scriptToStdout {
                print(plan.script)
            } else {
                try plan.script.write(toFile: path, atomically: true, encoding: .utf8)
                log("Synchronization script written to \(path).", quiet: quiet)
            }
        }
        if args.flag("deploy") {
            guard !plan.isEmpty else {
                log("Nothing to deploy.", quiet: quiet)
                return .success
            }
            let outcome = try await ScriptRunner(session: targetSession, database: targetDatabase).run(plan.script)
            guard outcome.succeeded else {
                log("Deployment failed: \(outcome.error ?? "unknown error")", quiet: false)
                if let batch = outcome.failedBatch { log("Failing batch:\n\(String(batch.prefix(2000)))", quiet: false) }
                return .deploymentFailed
            }
            log("Deployment succeeded in \(String(format: "%.1f", outcome.duration)) s.", quiet: quiet)
            return .success
        }
        return comparison.hasDifferences ? .differencesFound : .identical
    }

    /// --include-table / --exclude-table / --key / --where / --target-where.
    ///
    /// `--key` goes first so the include and exclude lists have the last word: it changes how
    /// a table is compared, not whether it is.
    private func applyTableArguments(_ mappings: inout [DataTableMapping], unpaired: [DataTableInfo]) throws {
        // Items are trimmed, so "dbo.A, dbo.B" and "OrderId, Line" mean what they say.
        func list(_ text: String) -> [String] {
            text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        for spec in args.all("key") {
            let parts = spec.split(separator: "=", maxSplits: 1).map(String.init)
            let columns = parts.count == 2 ? list(parts[1]) : []
            guard !columns.isEmpty else { throw CLIError.usage("--key expects schema.table=col1,col2") }
            let table = parts[0].trimmingCharacters(in: .whitespaces)
            guard let index = mappings.firstIndex(where: {
                $0.source.qualifiedName.caseInsensitiveCompare(table) == .orderedSame
            }) else { throw CLIError.usage("--key: no mapped table \(table)") }
            let hadKey = mappings[index].hasKey
            DataCompareMapper.setCustomKey(&mappings[index], columns: columns)
            guard mappings[index].hasKey else {
                let missing = columns.filter { name in
                    !mappings[index].columns.contains { $0.sourceColumn.caseInsensitiveCompare(name) == .orderedSame }
                }
                throw CLIError.usage("--key: \(table) has no column \(missing.joined(separator: ", ")) "
                                     + "on both sides; the key needs every column it names.")
            }
            // A table left out for want of a key can be compared now; one the project leaves
            // out stays out.
            if !hadKey { mappings[index].isIncluded = true }
        }
        // A mistyped name used to match nothing: an include list then compared nothing and
        // reported the databases identical, and an exclude let the table through.
        let includeNames = args.all("include-table").flatMap(list)
        let excludeNames = args.all("exclude-table").flatMap(list)
        let mapped = Set(mappings.map { $0.source.qualifiedName.lowercased() })
        if let unknown = includeNames.first(where: { !mapped.contains($0.lowercased()) }) {
            throw CLIError.usage("--include-table: no mapped table \(unknown)")
        }
        let known = mapped.union(unpaired.map { $0.qualifiedName.lowercased() })
        if let unknown = excludeNames.first(where: { !known.contains($0.lowercased()) }) {
            throw CLIError.usage("--exclude-table: no table \(unknown) in the source or the target")
        }
        let includes = includeNames.map { $0.lowercased() }
        let excludes = excludeNames.map { $0.lowercased() }
        for index in mappings.indices {
            let name = mappings[index].source.qualifiedName.lowercased()
            if !includes.isEmpty { mappings[index].isIncluded = includes.contains(name) && mappings[index].hasKey }
            if excludes.contains(name) { mappings[index].isIncluded = false }
        }
        for (option, isSource) in [("where", true), ("target-where", false)] {
            for spec in args.all(option) {
                let parts = spec.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { throw CLIError.usage("--\(option) expects schema.table=condition") }
                guard let index = mappings.firstIndex(where: {
                    $0.source.qualifiedName.caseInsensitiveCompare(parts[0]) == .orderedSame
                }) else { throw CLIError.usage("--\(option): no mapped table \(parts[0])") }
                if isSource {
                    mappings[index].sourceWhere = parts[1]
                    if !args.has("target-where") { mappings[index].targetWhere = parts[1] }
                } else {
                    mappings[index].targetWhere = parts[1]
                }
            }
        }
    }

    private func printSummary(_ comparison: DataComparison, quiet: Bool, toStandardError: Bool) {
        func emit(_ line: String) {
            if toStandardError { log(line, quiet: quiet) } else { print(line) }
        }
        let verbose = args.flag("verbose")
        for table in comparison.tables {
            if let error = table.error {
                // Failures are reported on stderr, where they are also listed before the exit.
                log("! \(table.mapping.displayName): \(error)", quiet: false)
                continue
            }
            guard table.hasDifferences || verbose else { continue }
            emit("\(table.hasDifferences ? "≠" : "=") \(table.mapping.displayName): \(table.different) different, "
                 + "\(table.onlyInSource) only in source, \(table.onlyInTarget) only in target, "
                 + "\(table.identical) identical\(table.comparedByChecksum ? " (checksum)" : "")")
            for note in table.notes { emit("      note: \(note)") }
            if args.flag("show") {
                let keys = table.mapping.keyColumns.map(\.sourceColumn)
                let columns = table.mapping.comparedColumns.map(\.sourceColumn)
                for row in table.rows where row.status != .identical {
                    let key = zip(keys, row.key).map { "\($0)=\($1.displayString())" }.joined(separator: ", ")
                    var line = "      \(row.status.title) [\(key)]"
                    if row.status == .different, let source = row.source, let target = row.target {
                        let changes = row.differingColumns.map {
                            "\(columns[$0]): \(target[$0].displayString()) → \(source[$0].displayString())"
                        }
                        line += " " + changes.joined(separator: "; ")
                    }
                    emit(line)
                }
            }
        }
        let totals = DataRowStatus.allCases.map { "\($0.title): \(comparison.total($0))" }
        log(totals.joined(separator: ", "), quiet: quiet)
    }
}
