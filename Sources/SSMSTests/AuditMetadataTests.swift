import Foundation
import TDSKit
import SQLServerKit

/// Audit checks for Metadata/Scripting (findings MS1–MS9 and two narrower ones from the
/// December 2026 audit, and the CR LF line endings of stored module text). Each check asserts the
/// correct behaviour, so it fails on the code as audited if the bug is real. What needs a
/// server (the catalog reads, DDL triggers, the order of the DROPs) is checked live.
func runAuditMetadataTests(_ t: TestRunner) {
    t.suite("audit metadata and scripting") {

        func position(of needle: String, in text: String, backwards: Bool = false) -> String.Index? {
            text.range(of: needle, options: backwards ? [.backwards] : [])?.lowerBound
        }

        // MS1: SQL Server rejects ALTER COLUMN to another data type while a DEFAULT is
        // bound to the column (Msg 5074 / 4922), so the default has to be dropped before
        // the ALTER COLUMN and put back afterwards. Refusing the edit is also acceptable.
        do {
            let id = DesignColumn(name: "Id", typeName: "int", isNullable: false,
                                  isPrimaryKey: true, isNew: false, originalName: "Id")
            let qty = DesignColumn(name: "Qty", typeName: "int", isNullable: false,
                                   defaultDefinition: "((0))", isNew: false, originalName: "Qty")
            let original = TableDesign(schema: "dbo", name: "T", columns: [id, qty])
            var edited = original
            edited.columns[1].typeName = "bigint"
            do {
                let script = try TableDesignService.alterScript(database: "Demo",
                                                                original: original,
                                                                edited: edited)
                var ordered = false
                if let alter = position(of: "ALTER COLUMN [Qty]", in: script),
                   let drop = position(of: "DROP CONSTRAINT", in: script),
                   let readd = position(of: "FOR [Qty]", in: script, backwards: true) {
                    ordered = drop < alter && alter < readd
                }
                t.expect(ordered,
                         "MS1 changing the type of a column with a default drops the default "
                         + "before ALTER COLUMN and re-adds it after",
                         script)
            } catch {
                t.expect(true, "MS1 changing the type of a column with a default is refused "
                         + "rather than scripted as a failing ALTER COLUMN (\(error))")
            }

            // Nullability may change with the default in place, so it is left alone.
            var nullable = original
            nullable.columns[1].isNullable = true
            let nullScript = try TableDesignService.alterScript(database: "Demo",
                                                                original: original,
                                                                edited: nullable)
            t.expect(nullScript.contains("ALTER COLUMN [Qty] int NULL")
                        && !nullScript.contains("DROP CONSTRAINT"),
                     "MS1 a change of nullability alone keeps the default", nullScript)

            // A rename with a type change drops the default under the old name, which is
            // the one the column still has at that point.
            var renamed = original
            renamed.columns[1].name = "Quantity"
            renamed.columns[1].typeName = "bigint"
            let renameScript = try TableDesignService.alterScript(database: "Demo",
                                                                  original: original,
                                                                  edited: renamed)
            var renameOrdered = false
            if let drop = position(of: "c.name = N'Qty'", in: renameScript),
               let rename = position(of: "sp_rename", in: renameScript),
               let alter = position(of: "ALTER COLUMN [Quantity] bigint", in: renameScript),
               let readd = position(of: "DEFAULT ((0)) FOR [Quantity]", in: renameScript) {
                renameOrdered = drop < rename && rename < alter && alter < readd
            }
            t.expect(renameOrdered, "MS1 a renamed column's default is found by its old name",
                     renameScript)
        } catch {
            t.expect(false, "MS1 designer scripts", "threw \(error)")
        }

        // MS2: a name freed by DROP COLUMN or sp_rename may only be reused by an ADD that
        // runs after it, or the batch fails with Msg 2705.
        do {
            let id = DesignColumn(name: "Id", typeName: "int", isNullable: false,
                                  isPrimaryKey: true, isNew: false, originalName: "Id")
            let code = DesignColumn(name: "Code", typeName: "int", isNullable: true,
                                    isNew: false, originalName: "Code")
            let original = TableDesign(schema: "dbo", name: "T", columns: [id, code])

            // (a) Remove Code, then add a new column called Code.
            var replaced = original
            replaced.columns.remove(at: 1)
            replaced.columns.append(DesignColumn(name: "Code", typeName: "nvarchar(20)",
                                                 isNullable: true))

            // (b) Rename Code to LegacyCode, then add a new column called Code.
            var renamed = original
            renamed.columns[1].name = "LegacyCode"
            renamed.columns.append(DesignColumn(name: "Code", typeName: "nvarchar(20)",
                                                isNullable: true))

            let replacedScript = try TableDesignService.alterScript(database: "Demo",
                                                                    original: original,
                                                                    edited: replaced)
            let renamedScript = try TableDesignService.alterScript(database: "Demo",
                                                                   original: original,
                                                                   edited: renamed)

            var replaceOK = false
            if let add = position(of: "ADD [Code]", in: replacedScript) {
                if let drop = position(of: "DROP COLUMN [Code]", in: replacedScript) {
                    replaceOK = drop < add
                }
            } else {
                // Folding the drop and add into one ALTER COLUMN would also be valid.
                replaceOK = replacedScript.contains("ALTER COLUMN [Code]")
            }

            var renameOK = false
            if let add = position(of: "ADD [Code]", in: renamedScript),
               let rename = position(of: "sp_rename", in: renamedScript) {
                renameOK = rename < add
            }

            t.expect(replaceOK && renameOK,
                     "MS2 a column name freed by a drop or rename is reused only after the drop/rename",
                     "replace:\n\(replacedScript)\nrename:\n\(renamedScript)")

            // A table cannot drop its last column (Msg 4923), so a column with a new name
            // is still added before the drops.
            let only = TableDesign(schema: "dbo", name: "T", columns: [code])
            var swapped = only
            swapped.columns = [DesignColumn(name: "Code2", typeName: "int", isNullable: true)]
            let swapScript = try TableDesignService.alterScript(database: "Demo", original: only,
                                                                edited: swapped)
            var swapOK = false
            if let add = position(of: "ADD [Code2]", in: swapScript),
               let drop = position(of: "DROP COLUMN [Code]", in: swapScript) {
                swapOK = add < drop
            }
            t.expect(swapOK, "MS2 a table's only column is replaced by adding before dropping",
                     swapScript)
        } catch {
            t.expect(false,
                     "MS2 a column name freed by a drop or rename is reused only after the drop/rename",
                     "threw \(error)")
        }

        // Below the bar: a default that differs only in the case of a string literal is a
        // different default; one that differs in the case of a function name is not.
        do {
            let currency = DesignColumn(name: "Currency", typeName: "nchar(3)", isNullable: false,
                                        defaultDefinition: "(N'usd')", isNew: false,
                                        originalName: "Currency")
            let placed = DesignColumn(name: "PlacedAt", typeName: "datetime", isNullable: false,
                                      defaultDefinition: "(getdate())", isNew: false,
                                      originalName: "PlacedAt")
            let original = TableDesign(schema: "dbo", name: "T", columns: [currency, placed])
            var upper = original
            upper.columns[0].defaultDefinition = "N'USD'"
            let script = try TableDesignService.alterScript(database: "Demo", original: original,
                                                            edited: upper)
            t.expect(script.contains("DEFAULT (N'USD') FOR [Currency]"),
                     "below the bar: a default whose literal changes only in case is applied", script)
            var function = original
            function.columns[1].defaultDefinition = "GETDATE()"
            t.equal(try TableDesignService.alterScript(database: "Demo", original: original,
                                                       edited: function),
                    "", "below the bar: a function name typed in another case is not a change")
        } catch {
            t.expect(false, "case-only default change", "threw \(error)")
        }

        // Below the bar: a case-sensitive database can hold dbo.V and dbo.v.
        let caseVariants = [ScriptableObject(schema: "dbo", name: "V", kind: .view, isSelected: true),
                            ScriptableObject(schema: "dbo", name: "v", kind: .view, isSelected: true)]
        t.equal(ScriptBatchGenerator.ordered(caseVariants, dependencies: [:]).count, 2,
                "below the bar: objects whose names differ only in case are both scripted")

        // MS4: tables follow the tables they reference and the functions they call, so the
        // DROPs, run backwards, take a referencing table away before the one it references.
        let orders = ScriptableObject(schema: "dbo", name: "AOrders", kind: .table, isSelected: true)
        let customers = ScriptableObject(schema: "dbo", name: "ZCustomers", kind: .table,
                                         isSelected: true)
        let udfTable = ScriptableObject(schema: "dbo", name: "MsUdfDemo", kind: .table,
                                        isSelected: true)
        let double = ScriptableObject(schema: "dbo", name: "fn_MsDouble", kind: .scalarFunction,
                                      isSelected: true)
        let report = ScriptableObject(schema: "dbo", name: "vReport", kind: .view, isSelected: true)
        let order = ScriptBatchGenerator.creationOrder(
            tables: [orders, customers, udfTable], modules: [report, double],
            dependencies: ["dbo.aorders": ["dbo.zcustomers"], "dbo.msudfdemo": ["dbo.fn_msdouble"],
                           "dbo.vreport": ["dbo.aorders"]])
        t.equal(order.leading.map(\.name), ["ZCustomers", "AOrders", "fn_MsDouble", "MsUdfDemo"],
                "MS4 a referenced table and a called function come before the table that needs them")
        t.equal(order.trailing.map(\.name), ["vReport"], "MS4 views no table needs come after the tables")

        // MS4: ShopDemo's case. The DROPs come in one block, the foreign key first, the
        // referencing table before the one it references, and the schema once it is empty.
        var dropOptions = ScriptOptions()
        dropOptions.includeDescriptiveHeader = false
        let shopCustomers = ScriptableObject(schema: "dbo", name: "Customers", kind: .table,
                                             isSelected: true)
        let shopOrders = ScriptableObject(schema: "sales", name: "Orders", kind: .table,
                                          isSelected: true)
        let shopOrder = ScriptBatchGenerator.creationOrder(
            tables: [shopOrders, shopCustomers], modules: [],
            dependencies: ["sales.orders": ["dbo.customers"]])
        let drops = ScriptBatchGenerator.dropStatements(
            schemas: [ScriptableObject(schema: "", name: "sales", kind: .schema, isSelected: true)],
            created: shopOrder.leading,
            foreignKeys: [ScriptForeignKeyLink(schema: "sales", table: "Orders",
                                               name: "FK_Orders_Customers", referencedSchema: "dbo",
                                               referencedTable: "Customers")],
            options: dropOptions)
        t.equal(drops,
                "IF OBJECT_ID(N'[sales].[Orders]', N'U') IS NOT NULL\n"
                + "\tALTER TABLE [sales].[Orders] DROP CONSTRAINT IF EXISTS [FK_Orders_Customers]\nGO\n"
                + "DROP TABLE IF EXISTS [sales].[Orders]\nGO\n"
                + "DROP TABLE IF EXISTS [dbo].[Customers]\nGO\n"
                + "DROP SCHEMA IF EXISTS [sales]\nGO\n\n",
                "MS4 DROPs run in reverse dependency order, schemas last")

        // MS3: the index behind a PRIMARY KEY or UNIQUE constraint goes through ALTER TABLE.
        var noHeader = ScriptOptions()
        noHeader.includeDescriptiveHeader = false
        let primaryKey = ScriptKeyConstraint(name: "PK_Customers", isPrimaryKey: true,
                                             isClustered: true,
                                             columns: [ScriptIndexColumn(name: "CustomerId")])
        t.equal(ScriptGenerator.keyConstraintStatement(primaryKey, schema: "dbo", table: "Customers",
                                                       action: .drop, options: noHeader),
                "ALTER TABLE [dbo].[Customers] DROP CONSTRAINT [PK_Customers]\nGO\n",
                "MS3 a key's index is dropped as a constraint")
        let addKey = ScriptGenerator.keyConstraintStatement(primaryKey, schema: "dbo",
                                                            table: "Customers", action: .create,
                                                            options: noHeader)
        t.expect(addKey.hasPrefix("ALTER TABLE [dbo].[Customers] ADD CONSTRAINT [PK_Customers] "
                                  + "PRIMARY KEY CLUSTERED")
                    && addKey.hasSuffix(") ON [PRIMARY]\nGO\n") && !addKey.contains("CREATE"),
                 "MS3 a key's index is created as the constraint", addKey)

        // MS5: an index or trigger that is disabled is disabled again after its CREATE.
        let disabledIndex = ScriptGenerator.createIndexStatement(
            ScriptIndex(name: "IX_Code", type: 2, keyColumns: [ScriptIndexColumn(name: "Code")],
                        isDisabled: true),
            schema: "dbo", table: "T", options: noHeader)
        t.expect(disabledIndex.hasPrefix("CREATE NONCLUSTERED INDEX [IX_Code]")
                    && disabledIndex.hasSuffix("GO\nALTER INDEX [IX_Code] ON [dbo].[T] DISABLE\nGO\n"),
                 "MS5 a disabled index is scripted disabled", disabledIndex)
        let disabledClustered = ScriptGenerator.createIndexStatement(
            ScriptIndex(name: "CIX", type: 1, keyColumns: [ScriptIndexColumn(name: "Code")],
                        isDisabled: true),
            schema: "dbo", table: "T", options: noHeader)
        t.expect(!disabledClustered.contains("DISABLE"),
                 "MS5 a disabled clustered index is not disabled again: the table would go offline",
                 disabledClustered)
        let trigger = "CREATE TRIGGER dbo.trg ON dbo.T AFTER INSERT AS SET NOCOUNT ON;"
        do {
            let created = try ScriptGenerator.moduleStatement(
                definition: trigger, schema: "dbo", name: "trg", kind: .trigger, action: .create,
                options: noHeader, triggerTable: "T", isDisabled: true)
            t.expect(created.hasSuffix("SET NOCOUNT ON;\nGO\nDISABLE TRIGGER [dbo].[trg] ON [dbo].[T]\nGO\n"),
                     "MS5 a disabled trigger is scripted disabled", created)
            let altered = try ScriptGenerator.moduleStatement(
                definition: trigger, schema: "dbo", name: "trg", kind: .trigger, action: .alter,
                options: noHeader, triggerTable: "T", isDisabled: true)
            t.expect(!altered.contains("DISABLE"),
                     "MS5 ALTER TRIGGER keeps its state, so Modify adds no DISABLE", altered)
        } catch {
            t.expect(false, "MS5 trigger scripts", "threw \(error)")
        }

        // MS6: a key or index on a partition scheme keeps it, and a key its compression.
        let partitionedKey = ScriptGenerator.keyConstraintDefinition(
            ScriptKeyConstraint(name: "PK_MsPartDemo", isPrimaryKey: true, isClustered: true,
                                columns: [ScriptIndexColumn(name: "Id"),
                                          ScriptIndexColumn(name: "Bucket")],
                                filegroup: "ps_MsDemo", dataCompression: "PAGE",
                                partitionColumn: "Bucket"))
        t.expect(partitionedKey.hasSuffix("ALLOW_PAGE_LOCKS = ON, DATA_COMPRESSION = PAGE) "
                                          + "ON [ps_MsDemo]([Bucket])"),
                 "MS6 a key keeps its partition scheme and compression", partitionedKey)
        let partitionedIndex = ScriptGenerator.createIndexStatement(
            ScriptIndex(name: "IX_MsPartDemo_Bucket", type: 2,
                        keyColumns: [ScriptIndexColumn(name: "Bucket")], filegroup: "ps_MsDemo",
                        partitionColumn: "Bucket"),
            schema: "dbo", table: "MsPartDemo", options: noHeader)
        t.expect(partitionedIndex.hasSuffix(") ON [ps_MsDemo]([Bucket])\nGO\n"),
                 "MS6 an index keeps its partition scheme", partitionedIndex)

        // MS8: after a module compiled with an option OFF, both are put back to ON.
        t.equal(ScriptGenerator.setOptionsFooter(ansiNulls: true, quotedIdentifier: false),
                "SET ANSI_NULLS ON\nGO\nSET QUOTED_IDENTIFIER ON\nGO\n",
                "MS8 an OFF setting is put back to ON")
        t.equal(ScriptGenerator.setOptionsFooter(ansiNulls: true, quotedIdentifier: true), "",
                "MS8 nothing follows a module compiled with both ON")
        do {
            var bare = noHeader
            bare.includeSetOptionsHeader = false
            let offTrigger = try ScriptGenerator.moduleStatement(
                definition: trigger, schema: "dbo", name: "trg", kind: .trigger, action: .create,
                options: bare, quotedIdentifier: false, triggerTable: "T")
            t.expect(offTrigger.hasPrefix("SET ANSI_NULLS ON\nGO\nSET QUOTED_IDENTIFIER OFF\nGO\n")
                        && offTrigger.hasSuffix("GO\nSET ANSI_NULLS ON\nGO\nSET QUOTED_IDENTIFIER ON\nGO\n"),
                     "MS8 the next batch of a script is not compiled under QUOTED_IDENTIFIER OFF",
                     offTrigger)
        } catch {
            t.expect(false, "MS8 module script", "threw \(error)")
        }

        // MS9: sp_rename and ALTER SCHEMA TRANSFER leave the stored text naming the old
        // object, so the name is put right; a name that still matches is left as written.
        t.equal(ScriptGenerator.renamedModuleDefinition("CREATE PROCEDURE dbo.ms_usp_old AS SELECT 1 AS v",
                                                        schema: "dbo", name: "ms_usp_new"),
                "CREATE PROCEDURE [dbo].[ms_usp_new] AS SELECT 1 AS v",
                "MS9 a renamed procedure is scripted under its new name")
        t.equal(ScriptGenerator.renamedModuleDefinition("CREATE OR ALTER VIEW [old].[v] AS SELECT 1 AS x",
                                                        schema: "sales", name: "v"),
                "CREATE OR ALTER VIEW [sales].[v] AS SELECT 1 AS x",
                "MS9 a moved view is scripted in its new schema")
        t.equal(ScriptGenerator.renamedModuleDefinition("-- note\nCREATE FUNCTION dbo.f(@x int) RETURNS int AS BEGIN RETURN @x END",
                                                        schema: "dbo", name: "f"),
                "-- note\nCREATE FUNCTION dbo.f(@x int) RETURNS int AS BEGIN RETURN @x END",
                "MS9 a name that still matches keeps its spelling")
        t.equal(ScriptGenerator.renamedModuleDefinition("CREATE TRIGGER dbo.trg_old ON dbo.OldTable AFTER INSERT AS SET NOCOUNT ON;",
                                                        schema: "dbo", name: "trg_new", table: "T"),
                "CREATE TRIGGER [dbo].[trg_new] ON [dbo].[T] AFTER INSERT AS SET NOCOUNT ON;",
                "MS9 a trigger names its current name and table")
        do {
            let modify = try ScriptGenerator.moduleStatement(
                definition: "CREATE PROCEDURE dbo.ms_usp_old AS SELECT 1 AS v", schema: "dbo",
                name: "ms_usp_new", kind: .storedProcedure, action: .alter, options: noHeader)
            t.expect(modify.contains("ALTER PROCEDURE [dbo].[ms_usp_new] AS SELECT 1 AS v\nGO\n"),
                     "MS9 Modify alters the procedure that was asked for", modify)
        } catch {
            t.expect(false, "MS9 Modify", "threw \(error)")
        }

        // CR LF: module text saved on Windows ends its lines in CR LF, which Swift reads as
        // one Character that is not "\n". The script must be the LF one with CR LF lines.
        do {
            let lf = "CREATE TRIGGER dbo.trg_old\nON dbo.OldTable\nAFTER INSERT AS\nSET NOCOUNT ON;\n"
            let crlf = lf.replacingOccurrences(of: "\n", with: "\r\n")
            func script(_ text: String) throws -> String {
                try ScriptGenerator.moduleStatement(definition: text, schema: "dbo", name: "trg",
                                                    kind: .trigger, action: .create,
                                                    options: noHeader, quotedIdentifier: false,
                                                    triggerTable: "T", isDisabled: true)
            }
            let fromLF = try script(lf)
            let fromCRLF = try script(crlf)
            t.expect(fromCRLF.replacingOccurrences(of: "\r\n", with: "\n") == fromLF,
                     "MS-CRLF a CR LF module scripts like its LF twin", fromCRLF.debugDescription)
            t.expect(fromLF.contains("CREATE TRIGGER [dbo].[trg]\nON [dbo].[T]\nAFTER INSERT AS\nSET NOCOUNT ON;\nGO\n"),
                     "MS-CRLF the LF script ends its text with one newline before GO", fromLF)
        } catch {
            t.expect(false, "MS-CRLF module script", "threw \(error)")
        }
    }
}
