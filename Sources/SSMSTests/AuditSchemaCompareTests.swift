import Foundation
import TDSKit
import SQLServerKit

/// Audit checks for Schema Compare. Each check asserts the correct behaviour, so it fails on
/// the current code exactly when the finding with the same ID (SC1…SC10) is real.
func runAuditSchemaCompareTests(_ t: TestRunner) {
    let collation = "SQL_Latin1_General_CP1_CI_AS"

    func parse(_ script: String, origin: String) -> SchemaSnapshot {
        var parser = SchemaScriptParser(defaultCollation: collation)
        parser.parse(script: script, file: "\(origin).sql")
        return parser.snapshot(origin: origin, databaseName: origin)
    }

    func row(_ source: SchemaSnapshot, _ target: SchemaSnapshot, _ name: String) -> SchemaDifference? {
        SchemaComparer().compare(source: source, target: target).differences
            .first { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }
    }

    func describe(_ difference: SchemaDifference?) -> String {
        guard let difference else { return "no result row for the object" }
        return "\(difference.status.rawValue): " + difference.details.joined(separator: " | ")
    }

    func deploymentScript(_ source: SchemaSnapshot, _ target: SchemaSnapshot) -> String {
        let comparison = SchemaComparer().compare(source: source, target: target)
        return SchemaDeploymentPlanner(comparison: comparison, targetDatabaseName: "Target").plan().script
    }

    func offset(of text: String, in script: String) -> Int {
        guard let range = script.range(of: text) else { return -1 }
        return script.distance(from: script.startIndex, to: range.lowerBound)
    }

    func lines(containing text: String, in script: String) -> String {
        script.split(separator: "\n").filter { $0.contains(text) }.joined(separator: " / ")
    }

    t.suite("audit schema compare") {
        // SC1: SQL Server stores the comments that precede CREATE in the same batch as part of
        // the module (sys.sql_modules.definition); a scripts folder written from that database
        // must read back identical.
        do {
            let header = "-- =============================================\r\n-- Author: Borna\r\n"
                + "-- =============================================\r\n"
            let live = SchemaObject(type: .storedProcedure, schema: "dbo", name: "GetCustomer",
                                    body: header + "CREATE PROCEDURE [dbo].[GetCustomer] @Id int\r\nAS\r\n"
                                        + "SELECT @Id AS Id\r\n",
                                    subtype: "P")
            let database = SchemaSnapshot(origin: "Live", defaultCollation: collation, objects: [live])
            // Exactly what --make-scripts writes to Stored Procedures/dbo.GetCustomer.sql.
            let folder = parse(ScriptsFolder.script(for: live), origin: "ScriptsFolder")
            let difference = row(folder, database, "dbo.GetCustomer")
            t.expect(difference?.status == .identical,
                     "SC1 a module scripted from the database with a header comment reads back identical",
                     describe(difference))
        }

        // SC2: PRIMARY KEY makes its columns NOT NULL; the catalog reports is_nullable = 0.
        do {
            let declared = parse("CREATE TABLE [dbo].[Country] ([Code] char(3) PRIMARY KEY, "
                                 + "[Name] nvarchar(50) NULL)\nGO\n", origin: "Declared")
            let catalog = parse("CREATE TABLE [dbo].[Country] ([Code] char(3) NOT NULL PRIMARY KEY, "
                                + "[Name] nvarchar(50) NULL)\nGO\n", origin: "Catalog")
            let difference = row(declared, catalog, "dbo.Country")
            t.expect(difference?.status == .identical,
                     "SC2 PRIMARY KEY columns without NOT NULL compare equal to the catalog's NOT NULL columns",
                     describe(difference))
        }

        // SC3: the SSMS script of a PAGE-compressed table names the compression on the clustered
        // key only; LiveSchemaReader takes the table's compression from sys.partitions for
        // index_id 0/1, which is that same clustered key.
        do {
            let scripted = parse("""
                CREATE TABLE [dbo].[Ledger](
                    [Id] [bigint] NOT NULL,
                    [Amount] [decimal](18, 2) NOT NULL,
                 CONSTRAINT [PK_Ledger] PRIMARY KEY CLUSTERED
                (
                    [Id] ASC
                )WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF, IGNORE_DUP_KEY = OFF, ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON, DATA_COMPRESSION = PAGE) ON [PRIMARY]
                ) ON [PRIMARY]
                GO

                """, origin: "SSMS")
            var objects = scripted.objects
            for index in objects.indices where objects[index].type == .table {
                objects[index].table?.dataCompression = "PAGE"
            }
            let database = SchemaSnapshot(origin: "Live", defaultCollation: collation, objects: objects)
            let difference = row(scripted, database, "dbo.Ledger")
            t.expect(difference?.status == .identical,
                     "SC3 compression set on the clustered primary key is the table's compression",
                     describe(difference) + " — " + lines(containing: "COMPRESSION = NONE",
                                                          in: deploymentScript(scripted, database)))
        }

        // SC4: an inline INDEX with INCLUDE and WHERE is the same index as the CREATE INDEX form.
        do {
            let columns = "[Id] int NOT NULL CONSTRAINT [PK_Orders] PRIMARY KEY, [CustomerId] int NOT NULL, "
                + "[Total] decimal(10,2) NULL, [Status] tinyint NULL"
            let inline = parse("CREATE TABLE [dbo].[Orders] (\(columns),\n    INDEX [IX_Orders_Customer] "
                               + "NONCLUSTERED ([CustomerId]) INCLUDE ([Total]) WHERE [Status] = 1)\nGO\n",
                               origin: "Inline")
            let separate = parse("CREATE TABLE [dbo].[Orders] (\(columns))\nGO\n"
                                 + "CREATE NONCLUSTERED INDEX [IX_Orders_Customer] ON [dbo].[Orders] ([CustomerId]) "
                                 + "INCLUDE ([Total]) WHERE [Status] = 1\nGO\n", origin: "Separate")
            let difference = row(inline, separate, "dbo.Orders")
            t.expect(difference?.status == .identical, "SC4 an inline INDEX keeps INCLUDE and WHERE",
                     describe(difference))
        }

        // SC5: `AS expression` without parentheses is valid; NOT NULL can only follow PERSISTED.
        do {
            let bare = parse("CREATE TABLE [dbo].[Person] ([Id] int NOT NULL, [DeletedAt] datetime NULL, "
                             + "[IsActive] AS CASE WHEN [DeletedAt] IS NULL THEN 1 ELSE 0 END)\nGO\n",
                             origin: "Bare")
            // The form sys.computed_columns.definition stores.
            let stored = parse("CREATE TABLE [dbo].[Person] ([Id] int NOT NULL, [DeletedAt] datetime NULL, "
                               + "[IsActive] AS (case when [DeletedAt] IS NULL then (1) else (0) end))\nGO\n",
                               origin: "Stored")
            let difference = row(bare, stored, "dbo.Person")
            t.expect(difference?.status == .identical,
                     "SC5 an unparenthesised computed column keeps its whole expression", describe(difference))
        }

        // SC6: REFERENCES without a column list references the primary key, which is what the
        // catalog then reports (and `REFERENCES [dbo].[Customer] ()` is not valid T-SQL).
        do {
            let customer = "CREATE TABLE [dbo].[Customer] ([Id] int NOT NULL CONSTRAINT [PK_Customer] PRIMARY KEY)\nGO\n"
            let orders = "CREATE TABLE [dbo].[Orders] ([Id] int NOT NULL CONSTRAINT [PK_Orders] PRIMARY KEY, "
                + "[CustomerId] int NOT NULL CONSTRAINT [FK_Orders_Customer] REFERENCES [dbo].[Customer]"
            let withoutList = parse(customer + orders + ")\nGO\n", origin: "WithoutList")
            let withList = parse(customer + orders + " ([Id]))\nGO\n", origin: "WithList")
            let noKey = parse(customer + "CREATE TABLE [dbo].[Orders] ([Id] int NOT NULL CONSTRAINT [PK_Orders] "
                              + "PRIMARY KEY, [CustomerId] int NOT NULL)\nGO\n", origin: "NoKey")
            let difference = row(withoutList, withList, "dbo.Orders")
            t.expect(difference?.status == .identical,
                     "SC6 REFERENCES without a column list means the referenced primary key",
                     describe(difference) + " — " + lines(containing: "REFERENCES",
                                                          in: deploymentScript(withoutList, noKey)))
        }

        // SC7: in `ON (catalog, FILEGROUP fg)` the catalog is the first item, not FILEGROUP.
        do {
            let table = "CREATE FULLTEXT CATALOG [FT_Catalog] WITH ACCENT_SENSITIVITY = ON AS DEFAULT\nGO\n"
                + "CREATE TABLE [dbo].[Documents] ([Id] int NOT NULL, [Body] nvarchar(max) NULL, "
                + "CONSTRAINT [PK_Documents] PRIMARY KEY CLUSTERED ([Id] ASC))\nGO\n"
            let withFilegroup = parse(table + "CREATE FULLTEXT INDEX ON [dbo].[Documents]([Body] LANGUAGE 1033)\n"
                                      + "KEY INDEX [PK_Documents]ON ([FT_Catalog], FILEGROUP [PRIMARY])\n"
                                      + "WITH (CHANGE_TRACKING = AUTO, STOPLIST = SYSTEM)\nGO\n", origin: "Filegroup")
            let plain = parse(table + "CREATE FULLTEXT INDEX ON [dbo].[Documents] ([Body] LANGUAGE 1033) "
                              + "KEY INDEX [PK_Documents] ON [FT_Catalog] "
                              + "WITH (CHANGE_TRACKING = AUTO, STOPLIST = SYSTEM)\nGO\n", origin: "Plain")
            let difference = row(withFilegroup, plain, "dbo.Documents")
            t.expect(difference?.status == .identical,
                     "SC7 ON (catalog, FILEGROUP fg) names the catalog, not FILEGROUP",
                     describe(difference) + " — " + lines(containing: "FULLTEXT INDEX",
                                                          in: deploymentScript(withFilegroup, plain)))
        }

        // SC8: with the default options (IgnoreStatistics on) a user-created statistic on a column
        // whose type changes still has to go first: ALTER COLUMN fails with Msg 5074 otherwise.
        do {
            let wanted = parse("CREATE TABLE [dbo].[Sales] ([Id] int NOT NULL CONSTRAINT [PK_Sales] PRIMARY KEY, "
                               + "[Amount] bigint NULL)\nGO\n", origin: "Wanted")
            let existing = parse("CREATE TABLE [dbo].[Sales] ([Id] int NOT NULL CONSTRAINT [PK_Sales] PRIMARY KEY, "
                                 + "[Amount] int NULL)\nGO\n"
                                 + "CREATE STATISTICS [st_Sales_Amount] ON [dbo].[Sales] ([Amount])\nGO\n",
                                 origin: "Existing")
            let script = deploymentScript(wanted, existing)
            let drop = offset(of: "DROP STATISTICS", in: script)
            let alter = offset(of: "ALTER COLUMN [Amount] bigint", in: script)
            t.expect(alter >= 0 && drop >= 0 && drop < alter && script.contains("[st_Sales_Amount]"),
                     "SC8 statistics on an altered column are dropped before ALTER COLUMN even when statistics are ignored",
                     "DROP STATISTICS at \(drop), ALTER COLUMN at \(alter)")
        }

        // SC9: an upgrade script between two scripts folders must not drop a constraint by an
        // empty name (`DROP CONSTRAINT []` is Msg 1038).
        do {
            func account(_ value: Int) -> SchemaSnapshot {
                parse("CREATE TABLE [dbo].[Account] ([Id] int NOT NULL CONSTRAINT [PK_Account] PRIMARY KEY, "
                      + "[Balance] decimal(18,2) NOT NULL DEFAULT \(value))\nGO\n", origin: "V\(value)")
            }
            let script = deploymentScript(account(1), account(0))
            t.expect(!script.contains("DROP CONSTRAINT []"),
                     "SC9 an unnamed constraint is never dropped as an empty identifier",
                     lines(containing: "CONSTRAINT", in: script))
        }

        // SC10: CREATE/ALTER/DROP of a memory-optimized table is not allowed inside a user
        // transaction (error 12331), so it cannot sit between BEGIN and COMMIT TRANSACTION.
        do {
            let memory = parse("CREATE TABLE [dbo].[SessionCache] ([Id] int NOT NULL, [Payload] nvarchar(400) NULL, "
                               + "CONSTRAINT [PK_SessionCache] PRIMARY KEY NONCLUSTERED ([Id]))\n"
                               + "WITH (MEMORY_OPTIMIZED = ON, DURABILITY = SCHEMA_ONLY)\nGO\n", origin: "Memory")
            let empty = SchemaSnapshot(origin: "Empty", defaultCollation: collation, objects: [])
            let script = deploymentScript(memory, empty)
            let create = offset(of: "CREATE TABLE [dbo].[SessionCache]", in: script)
            let begin = offset(of: "BEGIN TRANSACTION", in: script)
            let commit = offset(of: "COMMIT TRANSACTION", in: script)
            let outside = begin < 0 || create < begin || (commit >= 0 && create > commit)
            t.expect(create >= 0 && outside,
                     "SC10 memory-optimized table DDL is not inside the deployment transaction",
                     "BEGIN TRANSACTION at \(begin), CREATE TABLE at \(create), COMMIT TRANSACTION at \(commit)")
        }

        // The same fixes, on the other forms the findings name.
        do {
            // SC1: with existence checks on, a module whose definition starts with a comment is
            // still guarded.
            let commented = parse("-- Returns one customer.\nCREATE PROCEDURE [dbo].[GetCustomer] @Id int AS "
                                  + "SELECT @Id AS Id\nGO\n", origin: "Commented")
            let empty = SchemaSnapshot(origin: "Empty", defaultCollation: collation, objects: [])
            var options = SchemaCompareOptions()
            options.addObjectExistenceChecks = true
            let comparison = SchemaComparer(options: options).compare(source: commented, target: empty)
            let script = SchemaDeploymentPlanner(comparison: comparison, targetDatabaseName: "Target").plan().script
            t.expect(script.contains("IF OBJECT_ID(N'[dbo].[GetCustomer]') IS NULL"),
                     "SC1 a module with a header comment is still guarded by an existence check",
                     lines(containing: "GetCustomer", in: script))

            // SC2: a table type's PRIMARY KEY columns are NOT NULL as well.
            let declaredType = parse("CREATE TYPE [dbo].[IdList] AS TABLE ([Id] int PRIMARY KEY)\nGO\n", origin: "Declared")
            let catalogType = parse("CREATE TYPE [dbo].[IdList] AS TABLE ([Id] int NOT NULL PRIMARY KEY)\nGO\n",
                                    origin: "Catalog")
            let typeDifference = row(declaredType, catalogType, "dbo.IdList")
            t.expect(typeDifference?.status == .identical,
                     "SC2 a table type's PRIMARY KEY columns are NOT NULL", describe(typeDifference))

            // SC3: a CREATE CLUSTERED INDEX with compression names the table's compression too.
            let heap = parse("CREATE TABLE [dbo].[Events] ([Id] bigint NOT NULL, [At] datetime2 NOT NULL)\nGO\n"
                             + "CREATE CLUSTERED INDEX [CIX_Events] ON [dbo].[Events] ([At]) "
                             + "WITH (DATA_COMPRESSION = ROW)\nGO\n", origin: "Scripts")
            var liveObjects = heap.objects
            for index in liveObjects.indices where liveObjects[index].type == .table {
                liveObjects[index].table?.dataCompression = "ROW"
            }
            let live = SchemaSnapshot(origin: "Live", defaultCollation: collation, objects: liveObjects)
            let heapDifference = row(heap, live, "dbo.Events")
            t.expect(heapDifference?.status == .identical,
                     "SC3 compression set on a clustered index is the table's compression", describe(heapDifference))
            // …and the other way round: a clustered key that names no compression takes the table's.
            let onTable = parse("CREATE TABLE [dbo].[Ledger] ([Id] bigint NOT NULL CONSTRAINT [PK_Ledger] PRIMARY KEY "
                                + "CLUSTERED) WITH (DATA_COMPRESSION = PAGE)\nGO\n", origin: "OnTable")
            let onKey = parse("CREATE TABLE [dbo].[Ledger] ([Id] bigint NOT NULL CONSTRAINT [PK_Ledger] PRIMARY KEY "
                              + "CLUSTERED WITH (DATA_COMPRESSION = PAGE))\nGO\n", origin: "OnKey")
            let ledgerDifference = row(onTable, onKey, "dbo.Ledger")
            t.expect(ledgerDifference?.status == .identical,
                     "SC3 a clustered key without compression takes the table's", describe(ledgerDifference))

            // SC4: an inline HASH index keeps its columns.
            let hash = parse("CREATE TABLE [dbo].[Cache] ([Id] int NOT NULL, [K] int NOT NULL, "
                             + "CONSTRAINT [PK_Cache] PRIMARY KEY NONCLUSTERED ([Id]), "
                             + "INDEX [IX_Cache_K] NONCLUSTERED HASH ([K]) WITH (BUCKET_COUNT = 1024))\n"
                             + "WITH (MEMORY_OPTIMIZED = ON)\nGO\n", origin: "Hash")
            let hashIndex = hash.objects.first { $0.name == "Cache" }?.indexes.first
            t.equal(hashIndex?.columns.map(\.name) ?? [], ["K"], "SC4 an inline HASH index keeps its columns")

            // SC6: with the referenced table missing from the scripts the list stays empty, and the
            // script leaves it out instead of writing `()`.
            let orphan = parse("CREATE TABLE [dbo].[Orders] ([Id] int NOT NULL CONSTRAINT [PK_Orders] PRIMARY KEY, "
                               + "[CustomerId] int NOT NULL CONSTRAINT [FK_Orders_Customer] REFERENCES "
                               + "[dbo].[Customer])\nGO\n", origin: "Orphan")
            let orphanScript = deploymentScript(orphan, empty)
            t.expect(orphanScript.contains("REFERENCES [dbo].[Customer]") && !orphanScript.contains("()"),
                     "SC6 a foreign key without referenced columns is scripted without ()",
                     lines(containing: "REFERENCES", in: orphanScript))

            // SC7: LANGUAGE as a name or a hexadecimal value is the same LCID as the number.
            let table = "CREATE TABLE [dbo].[Notes] ([Id] int NOT NULL CONSTRAINT [PK_Notes] PRIMARY KEY, "
                + "[A] nvarchar(max) NULL, [B] nvarchar(max) NULL)\nGO\n"
            let named = parse(table + "CREATE FULLTEXT INDEX ON [dbo].[Notes]([A] LANGUAGE 'English', [B] LANGUAGE 0x409) "
                              + "KEY INDEX [PK_Notes] ON [FT]\nGO\n", origin: "Named")
            let numbered = parse(table + "CREATE FULLTEXT INDEX ON [dbo].[Notes] ([A] LANGUAGE 1033, [B] LANGUAGE 1033) "
                                 + "KEY INDEX [PK_Notes] ON [FT]\nGO\n", origin: "Numbered")
            let languageDifference = row(named, numbered, "dbo.Notes")
            t.expect(languageDifference?.status == .identical,
                     "SC7 LANGUAGE 'English' and LANGUAGE 0x409 are LCID 1033", describe(languageDifference))

            // SC8: a column that is dropped loses its statistics first, and they do not come back;
            // one that is altered gets them back afterwards.
            let wanted = parse("CREATE TABLE [dbo].[Sales] ([Id] int NOT NULL CONSTRAINT [PK_Sales] PRIMARY KEY, "
                               + "[Amount] bigint NULL)\nGO\n", origin: "Wanted")
            let existing = parse("CREATE TABLE [dbo].[Sales] ([Id] int NOT NULL CONSTRAINT [PK_Sales] PRIMARY KEY, "
                                 + "[Amount] int NULL, [Old] int NULL)\nGO\n"
                                 + "CREATE STATISTICS [st_Sales_Old] ON [dbo].[Sales] ([Old])\nGO\n"
                                 + "CREATE STATISTICS [st_Sales_Amount] ON [dbo].[Sales] ([Amount])\nGO\n",
                                 origin: "Existing")
            let statisticsScript = deploymentScript(wanted, existing)
            let dropOld = offset(of: "DROP STATISTICS [dbo].[Sales].[st_Sales_Old]", in: statisticsScript)
            let dropColumn = offset(of: "DROP COLUMN [Old]", in: statisticsScript)
            let alter = offset(of: "ALTER COLUMN [Amount] bigint", in: statisticsScript)
            let recreate = offset(of: "CREATE STATISTICS [st_Sales_Amount] ON [dbo].[Sales] ([Amount])",
                                  in: statisticsScript)
            t.expect(dropOld >= 0 && dropOld < dropColumn
                     && !statisticsScript.contains("CREATE STATISTICS [st_Sales_Old]")
                     && alter >= 0 && recreate > alter,
                     "SC8 statistics on a dropped column are dropped first; on an altered one they come back after",
                     "DROP STATISTICS at \(dropOld), DROP COLUMN at \(dropColumn), ALTER COLUMN at \(alter), "
                     + "CREATE STATISTICS at \(recreate)")

            // SC9: unnamed primary keys, unique and check constraints, defaults and foreign keys
            // are all dropped through a lookup.
            let v1 = parse("CREATE TABLE [dbo].[Customer] ([Id] int NOT NULL PRIMARY KEY, "
                           + "[Code] nvarchar(10) NOT NULL UNIQUE, [Age] int NULL CHECK ([Age] >= 0), "
                           + "[Balance] decimal(18,2) NOT NULL DEFAULT 0)\nGO\n"
                           + "CREATE TABLE [dbo].[Orders] ([Id] int NOT NULL PRIMARY KEY, "
                           + "[CustomerId] int NOT NULL REFERENCES [dbo].[Customer] ([Id]))\nGO\n", origin: "V1")
            let v2 = parse("CREATE TABLE [dbo].[Customer] ([Id] int NOT NULL PRIMARY KEY NONCLUSTERED, "
                           + "[Code] nvarchar(10) NOT NULL UNIQUE CLUSTERED, [Age] int NULL CHECK ([Age] >= 1), "
                           + "[Balance] decimal(18,2) NOT NULL DEFAULT 1)\nGO\n"
                           + "CREATE TABLE [dbo].[Orders] ([Id] int NOT NULL PRIMARY KEY, "
                           + "[CustomerId] int NOT NULL REFERENCES [dbo].[Customer] ([Id]))\nGO\n", origin: "V2")
            let upgrade = deploymentScript(v2, v1)
            let lookups = ["FROM sys.key_constraints AS c WHERE c.parent_object_id = OBJECT_ID(N'[dbo].[Customer]') "
                           + "AND c.type = 'PK'",
                           "AND c.type = 'UQ' AND (SELECT COUNT(*) FROM sys.index_columns AS ic",
                           "AND ic.key_ordinal = 1 AND COL_NAME(ic.object_id, ic.column_id) = N'Code')",
                           "FROM sys.check_constraints AS c", "FROM sys.default_constraints AS c",
                           "FROM sys.foreign_keys AS c WHERE c.parent_object_id = OBJECT_ID(N'[dbo].[Orders]')"]
            let missing = lookups.filter { !upgrade.contains($0) }
            t.expect(!upgrade.contains("DROP CONSTRAINT []") && missing.isEmpty,
                     "SC9 unnamed keys, checks, defaults and foreign keys are dropped through a lookup",
                     "missing: \(missing) — " + lines(containing: "DROP CONSTRAINT", in: upgrade))
            // A rebuilt table's unnamed constraints have no name to give up and go with the table.
            func account(identity: String) -> SchemaSnapshot {
                parse("CREATE TABLE [dbo].[Account] ([Id] int \(identity)NOT NULL PRIMARY KEY, "
                      + "[Balance] decimal(18,2) NOT NULL DEFAULT 0 CHECK ([Balance] >= 0))\nGO\n", origin: "Account")
            }
            let rebuild = deploymentScript(account(identity: "IDENTITY(1,1) "), account(identity: ""))
            t.expect(rebuild.contains("SSMS_Rebuild_Account") && !rebuild.contains("DROP CONSTRAINT []")
                     && !rebuild.contains("DECLARE @name"),
                     "SC9 a rebuilt table leaves its unnamed constraints to DROP TABLE",
                     lines(containing: "CONSTRAINT", in: rebuild))

            // SC10: altering and dropping a memory-optimized table run outside a transaction too,
            // with a warning; other deployments keep theirs.
            func memoryTable(_ extra: String) -> SchemaSnapshot {
                parse("CREATE TABLE [dbo].[SessionCache] ([Id] int NOT NULL\(extra), "
                      + "CONSTRAINT [PK_SessionCache] PRIMARY KEY NONCLUSTERED ([Id]))\n"
                      + "WITH (MEMORY_OPTIMIZED = ON, DURABILITY = SCHEMA_ONLY)\nGO\n", origin: "Memory")
            }
            let altered = SchemaDeploymentPlanner(
                comparison: SchemaComparer().compare(source: memoryTable(", [Payload] nvarchar(400) NULL"),
                                                     target: memoryTable("")),
                targetDatabaseName: "Target").plan()
            let dropped = deploymentScript(empty, memoryTable(""))
            let plain = deploymentScript(parse("CREATE TABLE [dbo].[Disk] ([Id] int NOT NULL)\nGO\n", origin: "Disk"),
                                         empty)
            t.expect(altered.script.contains("ALTER TABLE [dbo].[SessionCache] ADD")
                     && !altered.script.contains("BEGIN TRANSACTION")
                     && altered.warnings.contains { $0.message.contains("Memory-optimized") }
                     && dropped.contains("DROP TABLE [dbo].[SessionCache]") && !dropped.contains("BEGIN TRANSACTION")
                     && plain.contains("BEGIN TRANSACTION"),
                     "SC10 altering or dropping a memory-optimized table is not in a transaction either",
                     lines(containing: "TRANSACTION", in: altered.script + dropped + plain))
        }

        // SC-CRLF: in Swift "\r\n" is one Character, so code looking for "\n" does not see the line
        // breaks of a script saved on Windows. Each script below is one batch, so the checks do not
        // depend on how GO lines are found.
        do {
            // SchemaScriptParser+Tables.swift firstWord: `ON` followed by a CRLF line break before
            // `(HISTORY_TABLE …)` is still ON.
            func temporal(_ newline: String) -> SchemaSnapshot {
                let script = "CREATE TABLE [dbo].[Employee] (\n    [Id] int NOT NULL CONSTRAINT [PK_Employee] PRIMARY KEY,"
                    + "\n    [ValidFrom] datetime2 GENERATED ALWAYS AS ROW START NOT NULL,"
                    + "\n    [ValidTo] datetime2 GENERATED ALWAYS AS ROW END NOT NULL,"
                    + "\n    PERIOD FOR SYSTEM_TIME ([ValidFrom], [ValidTo])\n)"
                    + "\nWITH (SYSTEM_VERSIONING = ON\n    (HISTORY_TABLE = [dbo].[EmployeeHistory]))\n"
                return parse(script.replacingOccurrences(of: "\n", with: newline), origin: "Temporal")
            }
            let windows = temporal("\r\n")
            let history = windows.objects.first { $0.name == "Employee" }?.table?.temporal?.historyTable
            let temporalDifference = row(windows, temporal("\n"), "dbo.Employee")
            t.expect(history == "EmployeeHistory" && temporalDifference?.status == .identical,
                     "SC-CRLF SYSTEM_VERSIONING = ON before a CRLF line break keeps the history table",
                     "history table \(history ?? "nil"); " + describe(temporalDifference))

            // SchemaScriptParser.swift preview: a skipped statement is named by its first line.
            var parser = SchemaScriptParser(defaultCollation: collation)
            parser.parse(script: "SELECT 1 AS One\r\nFROM sys.objects\r\n", file: "Windows.sql")
            let warning = parser.warnings.first ?? ""
            t.expect(warning.hasSuffix(": SELECT 1 AS One") && !warning.contains("\r"),
                     "SC-CRLF a skipped statement's warning quotes only its first line", warning)

            // SchemaNormalizer.swift (START WITH under IgnoreSequenceStartValue) and
            // SchemaDeploymentPlanner.swift (SequenceInfo) read sequence bodies line by line; the
            // parser builds those bodies itself, with "\n", whatever the script's line endings.
            let windowsSequence = parse("CREATE SEQUENCE [dbo].[OrderNumbers]\r\n    AS int\r\n    START WITH 1000\r\n"
                                        + "    INCREMENT BY 5\r\n", origin: "Windows")
            func unix(_ increment: Int) -> SchemaSnapshot {
                parse("CREATE SEQUENCE [dbo].[OrderNumbers]\n    AS int\n    START WITH 1\n    INCREMENT BY \(increment)\n",
                      origin: "Unix")
            }
            let body = windowsSequence.objects.first?.body ?? ""
            let sequenceDifference = row(windowsSequence, unix(5), "dbo.OrderNumbers")
            let alterSequence = deploymentScript(windowsSequence, unix(1))
            t.expect(!body.contains("\r") && sequenceDifference?.status == .identical
                     && alterSequence.contains("ALTER SEQUENCE [dbo].[OrderNumbers]\n    INCREMENT BY 5"),
                     "SC-CRLF a sequence scripted with CRLF compares and alters like the LF one",
                     describe(sequenceDifference) + " — " + lines(containing: "SEQUENCE", in: alterSequence))

            // A module saved with CRLF, header comment included, is the same as the LF one.
            func procedure(_ newline: String) -> SchemaSnapshot {
                parse("-- Author: Borna\(newline)CREATE PROCEDURE [dbo].[Ping]\(newline)AS\(newline)SELECT 1\(newline)",
                      origin: "Module")
            }
            let moduleDifference = row(procedure("\r\n"), procedure("\n"), "dbo.Ping")
            t.expect(moduleDifference?.status == .identical,
                     "SC-CRLF a module saved with CRLF compares equal to the LF one", describe(moduleDifference))
        }

        // Found deploying the scenarios to a live server: the comparison gives a clustered
        // key the table's compression, and CREATE TABLE then named it twice (Msg 7711).
        do {
            let compressed = parse("""
                CREATE TABLE [dbo].[Ledger] ([Id] bigint NOT NULL,
                    CONSTRAINT [PK_Ledger] PRIMARY KEY CLUSTERED ([Id]) WITH (DATA_COMPRESSION = PAGE))
                GO
                """, origin: "source")
            let script = deploymentScript(compressed, parse("", origin: "target"))
            let named = script.components(separatedBy: "DATA_COMPRESSION = PAGE").count - 1
            t.equal(named, 1, "SC3 CREATE TABLE names a clustered key's compression once, not twice (Msg 7711)")
        }

        // A temporal table's history table is SYSTEM_VERSIONING's: a source that names it in
        // HISTORY_TABLE without defining it must not have the target's copy dropped.
        do {
            let temporal = """
                CREATE TABLE [dbo].[Employee] ([Id] int NOT NULL CONSTRAINT [PK_Employee] PRIMARY KEY,
                    [ValidFrom] datetime2 GENERATED ALWAYS AS ROW START NOT NULL,
                    [ValidTo] datetime2 GENERATED ALWAYS AS ROW END NOT NULL,
                    PERIOD FOR SYSTEM_TIME ([ValidFrom], [ValidTo]))
                WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = [dbo].[EmployeeHistory]))
                GO
                """
            let withHistory = temporal + """

                CREATE TABLE [dbo].[EmployeeHistory] ([Id] int NOT NULL,
                    [ValidFrom] datetime2 NOT NULL, [ValidTo] datetime2 NOT NULL)
                GO
                """
            let source = parse(temporal, origin: "source")
            let target = parse(withHistory, origin: "target")
            let history = row(source, target, "dbo.EmployeeHistory")
            t.expect(history == nil || history?.status != .onlyInTarget,
                     "SC temporal: the history table named by HISTORY_TABLE is not dropped from the target",
                     describe(history))
            t.expect(!deploymentScript(source, target).contains("DROP TABLE [dbo].[EmployeeHistory]"),
                     "SC temporal: the deployment does not drop the history table")
        }

        // SC11: HIDDEN can only be set on a GENERATED ALWAYS column (Msg 13735). A rebuild creates
        // the new table with plain period columns and turns them into period columns with ADD
        // PERIOD, so HIDDEN has to be added after that; and a difference in HIDDEN alone has to
        // be deployed with ALTER COLUMN … ADD / DROP HIDDEN.
        do {
            func employee(identity: String = "", hidden: Bool) -> SchemaSnapshot {
                let flag = hidden ? " HIDDEN" : ""
                return parse("""
                    CREATE TABLE [dbo].[Employee] ([Id] int \(identity)NOT NULL CONSTRAINT [PK_Employee] PRIMARY KEY,
                        [Name] nvarchar(50) NULL,
                        [ValidFrom] datetime2 GENERATED ALWAYS AS ROW START\(flag) NOT NULL,
                        [ValidTo] datetime2 GENERATED ALWAYS AS ROW END\(flag) NOT NULL,
                        PERIOD FOR SYSTEM_TIME ([ValidFrom], [ValidTo]))
                    WITH (SYSTEM_VERSIONING = ON (HISTORY_TABLE = [dbo].[EmployeeHistory]))
                    GO
                    """, origin: "Employee")
            }
            func hidden(_ verb: String, _ column: String) -> String {
                "ALTER TABLE [dbo].[Employee] ALTER COLUMN [\(column)] \(verb) HIDDEN"
            }

            let rebuild = deploymentScript(employee(identity: "IDENTITY(1,1) ", hidden: true), employee(hidden: true))
            let period = offset(of: "ADD PERIOD FOR SYSTEM_TIME", in: rebuild)
            let hiddenFrom = offset(of: hidden("ADD", "ValidFrom"), in: rebuild)
            let hiddenTo = offset(of: hidden("ADD", "ValidTo"), in: rebuild)
            let versioning = offset(of: "SET (SYSTEM_VERSIONING = ON", in: rebuild)
            t.expect(rebuild.contains("SSMS_Rebuild_Employee") && period >= 0 && hiddenFrom > period && hiddenTo > period
                     && versioning > max(hiddenFrom, hiddenTo),
                     "SC11 rebuilding a temporal table adds HIDDEN back after ADD PERIOD, before SYSTEM_VERSIONING = ON",
                     "ADD PERIOD at \(period), ADD HIDDEN at \(hiddenFrom) and \(hiddenTo), SYSTEM_VERSIONING = ON at "
                     + "\(versioning) — " + lines(containing: "HIDDEN", in: rebuild))

            let hiddenOnly = row(employee(hidden: true), employee(hidden: false), "dbo.Employee")
            let addHidden = deploymentScript(employee(hidden: true), employee(hidden: false))
            t.expect(addHidden.contains(hidden("ADD", "ValidFrom")) && addHidden.contains(hidden("ADD", "ValidTo"))
                     && hiddenOnly?.details.contains("Column [ValidFrom]: HIDDEN off → on") == true,
                     "SC11 a HIDDEN-only difference is described and deployed with ADD HIDDEN",
                     describe(hiddenOnly) + " — " + lines(containing: "ALTER", in: addHidden))
            let dropHidden = deploymentScript(employee(hidden: false), employee(hidden: true))
            t.expect(dropHidden.contains(hidden("DROP", "ValidFrom")) && dropHidden.contains(hidden("DROP", "ValidTo"))
                     && !dropHidden.contains("ADD HIDDEN"),
                     "SC11 a column that stops being HIDDEN is deployed with DROP HIDDEN",
                     lines(containing: "ALTER", in: dropHidden))

            // Existing columns made into period columns by ADD PERIOD start out visible.
            let plain = parse("""
                CREATE TABLE [dbo].[Employee] ([Id] int NOT NULL CONSTRAINT [PK_Employee] PRIMARY KEY,
                    [Name] nvarchar(50) NULL, [ValidFrom] datetime2 NOT NULL, [ValidTo] datetime2 NOT NULL)
                GO
                """, origin: "Plain")
            let convert = deploymentScript(employee(hidden: true), plain)
            let convertPeriod = offset(of: "ADD PERIOD FOR SYSTEM_TIME", in: convert)
            t.expect(convertPeriod >= 0 && offset(of: hidden("ADD", "ValidFrom"), in: convert) > convertPeriod
                     && offset(of: hidden("ADD", "ValidTo"), in: convert) > convertPeriod,
                     "SC11 columns turned into hidden period columns get HIDDEN after ADD PERIOD",
                     lines(containing: "ALTER", in: convert))
        }

        // SC12: CREATE USER grants the user CONNECT, and SSMS and SSDT script that grant as
        // GRANT CONNECT TO [user]. A plain grant is the state every user starts in, so it is the
        // same whether a source writes it out or not, while DENY CONNECT (a disabled user) and
        // WITH GRANT OPTION are differences, and taking them away must leave the user able to
        // connect: REVOKE CONNECT would remove the implicit grant as well.
        do {
            let user = "CREATE USER [app_user] WITHOUT LOGIN WITH DEFAULT_SCHEMA = [dbo]\nGO\n"
            let scripted = parse(user + "GRANT CONNECT TO [app_user]\nGO\n", origin: "Scripts")
            // The same user as the database reports it when nothing more than CREATE USER was run.
            let database = parse(user, origin: "Database")
            let difference = row(scripted, database, "app_user")
            t.expect(difference?.status == .identical,
                     "SC12 a user scripted with GRANT CONNECT compares equal to the database it came from",
                     describe(difference))
            let reverse = row(database, scripted, "app_user")
            t.expect(reverse?.status == .identical,
                     "SC12 a user without the GRANT CONNECT line compares equal to one with it", describe(reverse))
            let file = try? SchemaSnapshotFile.decode(SchemaSnapshotFile.encode(scripted))
            let fromFile = file.flatMap { row($0, database, "app_user") }
            t.expect(fromFile?.status == .identical,
                     "SC12 a snapshot file holding GRANT CONNECT compares equal to the database", describe(fromFile))

            let denied = parse(user + "DENY CONNECT TO [app_user]\nGO\n", origin: "Denied")
            let undeny = deploymentScript(database, denied)
            t.expect(undeny.contains("GRANT CONNECT TO [app_user]") && !undeny.contains("REVOKE CONNECT"),
                     "SC12 taking away DENY CONNECT grants CONNECT again instead of revoking it",
                     lines(containing: "CONNECT", in: undeny))
            let grantable = parse(user + "GRANT CONNECT TO [app_user] WITH GRANT OPTION\nGO\n", origin: "Grantable")
            let ungrant = deploymentScript(database, grantable)
            let statements = ungrant.split(separator: "\n").filter { $0.contains("CONNECT") }
            t.expect(statements.last == "GRANT CONNECT TO [app_user]",
                     "SC12 taking away WITH GRANT OPTION leaves the plain CONNECT grant",
                     statements.joined(separator: " / "))
        }

        // SC13: a snapshot file written by 1.7.1 or earlier (format 1) holds no CONNECT in any
        // state, because the reader of the time left it out. Its users' CONNECT is unknown, so a
        // comparison with one leaves CONNECT out on both sides as 1.7.1 did: deploying an old
        // file must not grant CONNECT back to a user disabled with DENY CONNECT. Format 2 records
        // CONNECT and keeps SC12's rules.
        do {
            // The snapshot as a file of `format` decodes; only formatVersion tells the formats apart.
            func file(_ snapshot: SchemaSnapshot, format: Int) -> SchemaSnapshot? {
                guard let data = try? SchemaSnapshotFile.encode(snapshot) else { return nil }
                let json = String(decoding: data, as: UTF8.self)
                    .replacingOccurrences(of: #""formatVersion" : [0-9]+"#, with: "\"formatVersion\" : \(format)",
                                          options: .regularExpression)
                return try? SchemaSnapshotFile.decode(Data(json.utf8))
            }
            let user = "CREATE USER [app_user] WITHOUT LOGIN WITH DEFAULT_SCHEMA = [dbo]\nGO\n"
            let denied = parse(user + "DENY CONNECT TO [app_user]\nGO\n", origin: "Database")
            let saved = parse(user, origin: "Saved")
            let member = parse(user + "ALTER ROLE [db_datareader] ADD MEMBER [app_user]\nGO\n", origin: "Member")
            let old = file(saved, format: 1)
            let current = file(saved, format: 2)

            let fromOld = old.flatMap { row($0, denied, "app_user") }
            let fromOldScript = old.map { deploymentScript($0, denied) } ?? "(no snapshot)"
            let toOld = old.flatMap { row(denied, $0, "app_user") }
            let toOldScript = old.map { deploymentScript(denied, $0) } ?? "(no snapshot)"
            t.expect(fromOld?.status == .identical && !fromOldScript.contains("CONNECT")
                     && toOld?.status == .identical && !toOldScript.contains("CONNECT"),
                     "SC13 a format-1 snapshot and a user with DENY CONNECT compare equal both ways, with no CONNECT statement",
                     describe(fromOld) + " / " + describe(toOld) + " — "
                     + lines(containing: "CONNECT", in: fromOldScript + "\n" + toOldScript))
            // A user that is altered for another reason gets no CONNECT statement either.
            let oldMember = file(member, format: 1)
            let alterScript = oldMember.map { deploymentScript($0, denied) } ?? "(no snapshot)"
            t.expect(alterScript.contains("ALTER ROLE [db_datareader] ADD MEMBER [app_user]")
                     && !alterScript.contains("CONNECT"),
                     "SC13 a user altered from a format-1 snapshot gets no CONNECT statement",
                     lines(containing: "app_user", in: alterScript))

            let fromCurrent = current.flatMap { row($0, denied, "app_user") }
            let fromCurrentScript = current.map { deploymentScript($0, denied) } ?? "(no snapshot)"
            let toCurrent = current.flatMap { row(denied, $0, "app_user") }
            let toCurrentScript = current.map { deploymentScript(denied, $0) } ?? "(no snapshot)"
            t.expect(fromCurrent?.status == .different && fromCurrentScript.contains("GRANT CONNECT TO [app_user]")
                     && toCurrent?.status == .different && toCurrentScript.contains("DENY CONNECT TO [app_user]"),
                     "SC13 a format-2 snapshot still differs from a user with DENY CONNECT and deploys GRANT or DENY",
                     describe(fromCurrent) + " / " + describe(toCurrent) + " — "
                     + lines(containing: "CONNECT", in: fromCurrentScript + "\n" + toCurrentScript))

            let written = (try? SchemaSnapshotFile.encode(saved)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            t.expect(written.contains("\"formatVersion\" : 2"), "SC13 a new snapshot file is written as format 2",
                     lines(containing: "formatVersion", in: written))
        }

        // SC14: the same for scripts folders. A folder this tool writes holds DatabaseInfo.json;
        // 1.7.1 and earlier wrote it without a format and wrote no CONNECT line for any user, a
        // disabled one included, so such a folder's CONNECT is unknown (format 1). A folder
        // without DatabaseInfo.json (SSMS, SSDT, by hand) follows the current rules.
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ssms-sc14-\(ProcessInfo.processInfo.processIdentifier)")
            try? FileManager.default.removeItem(at: root)
            defer { try? FileManager.default.removeItem(at: root) }
            func folder(_ name: String, info: String?, user: String) -> URL {
                let url = root.appendingPathComponent(name)
                let users = url.appendingPathComponent("Security/Users")
                try? FileManager.default.createDirectory(at: users, withIntermediateDirectories: true)
                try? user.write(to: users.appendingPathComponent("app_user.sql"), atomically: true, encoding: .utf8)
                if let info {
                    try? info.write(to: url.appendingPathComponent(ScriptsFolder.infoFileName), atomically: true,
                                    encoding: .utf8)
                }
                return url
            }
            func readFolder(_ url: URL) -> SchemaSnapshot? { try? ScriptsFolder.read(from: url) }
            func text(_ url: URL, _ file: String) -> String {
                (try? String(contentsOf: url.appendingPathComponent(file), encoding: .utf8)) ?? ""
            }
            let user = "CREATE USER [app_user] WITHOUT LOGIN WITH DEFAULT_SCHEMA = [dbo]\nGO\n"
            let denied = parse(user + "DENY CONNECT TO [app_user]\nGO\n", origin: "Database")
            let member = parse(user + "ALTER ROLE [db_datareader] ADD MEMBER [app_user]\nGO\n", origin: "Member")
            // DatabaseInfo.json as 1.7.1 writes it, and the same marked with format 2.
            let oldInfo = """
                {
                  "compatibilityLevel" : 160,
                  "databaseName" : "Shop",
                  "defaultCollation" : "\(collation)",
                  "generatedBy" : "SSMS for Mac"
                }
                """
            let newInfo = oldInfo.replacingOccurrences(of: "  \"generatedBy\"",
                                                       with: "  \"formatVersion\" : 2,\n  \"generatedBy\"")

            let old = readFolder(folder("old", info: oldInfo, user: user))
            let fromOld = old.flatMap { row($0, denied, "app_user") }
            let toOld = old.flatMap { row(denied, $0, "app_user") }
            let fromOldScript = old.map { deploymentScript($0, denied) } ?? "(no folder)"
            t.expect(fromOld?.status == .identical && toOld?.status == .identical && !fromOldScript.contains("CONNECT"),
                     "SC14 a folder written by 1.7.1 and a user with DENY CONNECT compare equal, with no CONNECT statement",
                     describe(fromOld) + " / " + describe(toOld) + " — " + lines(containing: "CONNECT", in: fromOldScript))

            let bare = readFolder(folder("bare", info: nil, user: user))
            let marked = readFolder(folder("marked", info: newInfo, user: user))
            let bareScript = bare.map { deploymentScript($0, denied) } ?? "(no folder)"
            let markedScript = marked.map { deploymentScript($0, denied) } ?? "(no folder)"
            let bareRow = bare.flatMap { row($0, denied, "app_user") }
            let markedRow = marked.flatMap { row($0, denied, "app_user") }
            t.expect(bareRow?.status == .different && bareScript.contains("GRANT CONNECT TO [app_user]")
                     && markedRow?.status == .different && markedScript.contains("GRANT CONNECT TO [app_user]"),
                     "SC14 a folder without DatabaseInfo.json or marked format 2 still differs from DENY CONNECT",
                     describe(bareRow) + " / " + describe(markedRow))

            var saved = parse(user, origin: "Saved")
            let written2 = root.appendingPathComponent("written2")
            _ = try? ScriptsFolder.write(saved, to: written2)
            saved.formatVersion = 1
            let written1 = root.appendingPathComponent("written1")
            _ = try? ScriptsFolder.write(saved, to: written1)
            t.expect(text(written1, ScriptsFolder.infoFileName).contains("\"formatVersion\" : 1")
                     && readFolder(written1)?.formatVersion == 1,
                     "SC14 a folder written from a format-1 snapshot is marked format 1",
                     text(written1, ScriptsFolder.infoFileName))
            t.expect(text(written2, ScriptsFolder.infoFileName).contains("\"formatVersion\" : 2"),
                     "SC14 a folder written from a current snapshot is marked format 2",
                     text(written2, ScriptsFolder.infoFileName))

            // Deploying into a 1.7.1 folder rewrites the user but leaves the folder's marker alone.
            let oldFolder = folder("old-apply", info: oldInfo, user: user)
            if let target = readFolder(oldFolder) {
                _ = try? ScriptsFolder.apply(SchemaComparer().compare(source: member, target: target), to: oldFolder)
            }
            t.expect(text(oldFolder, "Security/Users/app_user.sql").contains("db_datareader")
                     && text(oldFolder, ScriptsFolder.infoFileName) == oldInfo
                     && readFolder(oldFolder)?.formatVersion == 1,
                     "SC14 deploying into a 1.7.1 folder leaves its DatabaseInfo.json alone, so it stays format 1",
                     text(oldFolder, ScriptsFolder.infoFileName))
            // Deploying a format-1 snapshot into a current folder writes the user without knowing
            // its CONNECT (the folder's DENY line goes), so the folder is marked format 1 from then on.
            var oldMember = member
            oldMember.formatVersion = 1
            let currentFolder = folder("current-apply", info: newInfo, user: user + "DENY CONNECT TO [app_user]\nGO\n")
            if let target = readFolder(currentFolder) {
                _ = try? ScriptsFolder.apply(SchemaComparer().compare(source: oldMember, target: target), to: currentFolder)
            }
            let downgraded = readFolder(currentFolder)
            let downgradedScript = downgraded.map { deploymentScript($0, denied) } ?? "(no folder)"
            t.expect(downgraded?.formatVersion == 1 && !downgradedScript.contains("CONNECT"),
                     "SC14 a current folder a format-1 snapshot is deployed into is marked format 1",
                     text(currentFolder, ScriptsFolder.infoFileName) + " — "
                     + lines(containing: "CONNECT", in: downgradedScript))
        }
    }
}
