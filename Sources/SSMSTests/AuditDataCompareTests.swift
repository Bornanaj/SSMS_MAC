import Foundation
import TDSKit
import SQLServerKit

/// Audit checks for Data Compare, CompareCommon, IO and the batch splitter. Every check
/// asserts the correct behaviour, so a failure means the finding with the same ID (DC1–DC9,
/// December 2026 audit) is back.
func runAuditDataCompareTests(_ t: TestRunner) {
    t.suite("audit data compare and io") {

        // MARK: Fixtures

        /// One table compared on `Id`, with a single nvarchar(max) column `Note`, holding
        /// one different row whose source value is `note`.
        func notesComparison(sourceNote: String, targetNote: String) -> DataComparison {
            let id = DataColumnInfo(name: "Id", dataType: "int", isNullable: false)
            let note = DataColumnInfo(name: "Note", dataType: "nvarchar(max)", isNullable: true,
                                      isLargeObject: true, collation: "Persian_100_CI_AI")
            let table = DataTableInfo(schema: "dbo", name: "Notes", isView: false, columns: [id, note],
                                      keys: [DataKeyInfo(kind: .primaryKey, name: "PK_Notes", columns: ["Id"])])
            let mapping = DataCompareMapper.map(source: [table], target: [table]).mappings[0]
            var result = DataTableResult(mapping: mapping)
            result.rows = [DataRowDifference(id: 0, status: .different, key: [.int(1)],
                                             source: [.string(sourceNote)], target: [.string(targetNote)],
                                             differingColumns: [0])]
            result.different = 1
            return DataComparison(sourceDescription: "A", targetDescription: "B", sourceDatabase: "A",
                                  targetDatabase: "B", options: DataCompareOptions(), tables: [result])
        }

        // MARK: DC1 — CRLF inside a value must be quoted

        let windowsText = "line1\r\nline2"

        do {
            var options = ExportOptions()
            options.includeHeaders = true
            options.lineEnding = "\r\n"
            options.writeByteOrderMark = false
            let columns = [TDSColumn(index: 0, name: "note",
                                     typeInfo: TDSTypeInfo(dataType: .nVarChar, length: 100))]
            let text = try ResultExporter().string(columns: columns, rows: [[.string(windowsText)]],
                                                   format: .csv, options: options)
            let reparsed = CSVParser.parse(text, delimiter: ",", limit: 0)
            t.expect(reparsed.count == 2 && reparsed.last == [windowsText],
                     "DC1 (CSV export): a value with CRLF is quoted and reads back as one field",
                     "exported \(text.debugDescription), reparsed \(reparsed)")
        }

        do {
            let report = DataCompareReport(comparison: notesComparison(sourceNote: windowsText, targetNote: "line1"))
            let csv = report.csv()
            let reparsed = CSVParser.parse(csv, delimiter: ",", limit: 0)
            t.expect(reparsed.count == 2 && reparsed.last?.dropFirst(4).first == windowsText,
                     "DC1 (data compare CSV report): a source value with CRLF stays in one row",
                     "csv \(csv.debugDescription), reparsed \(reparsed)")
        }

        do {
            let report = DataCompareReport(comparison: notesComparison(sourceNote: windowsText, targetNote: "line1"))
            let sheet = String(decoding: try report.render(.excel), as: UTF8.self)
            // The workbook is stored, not deflated, so the sheet XML is in the bytes verbatim.
            let pattern = "<t xml:space=\"preserve\">line1[^<]*line2</t>"
            let regex = try NSRegularExpression(pattern: pattern)
            let found = regex.firstMatch(in: sheet, range: NSRange(sheet.startIndex..., in: sheet)) != nil
            t.expect(found, "DC1 (data compare Excel report): a value with CRLF is one cell, not split across rows",
                     "no single <t> holds line1…line2")
        }

        // MARK: DC2 — identity columns are never assigned by UPDATE

        do {
            let id = DataColumnInfo(name: "Id", dataType: "int", isNullable: false, isIdentity: true)
            let code = DataColumnInfo(name: "Code", dataType: "nvarchar(20)", isNullable: false,
                                      collation: "Persian_100_CI_AI")
            let name = DataColumnInfo(name: "Name", dataType: "nvarchar(50)", isNullable: true,
                                      collation: "Persian_100_CI_AI")
            // The primary key is the natural key; Id is an ordinary IDENTITY column.
            let product = DataTableInfo(schema: "dbo", name: "Product", isView: false, columns: [id, code, name],
                                        keys: [DataKeyInfo(kind: .primaryKey, name: "PK_Product", columns: ["Code"])])
            let mapping = DataCompareMapper.map(source: [product], target: [product]).mappings[0]
            var result = DataTableResult(mapping: mapping)
            // Compared columns are [Id, Name]; both differ.
            result.rows = [DataRowDifference(id: 0, status: .different, key: [.string("P-1")],
                                             source: [.int(5), .string("کتاب")], target: [.int(9), .string("دفتر")],
                                             differingColumns: [0, 1])]
            result.different = 1
            let comparison = DataComparison(sourceDescription: "A", targetDescription: "B", sourceDatabase: "A",
                                            targetDatabase: "B", options: DataCompareOptions(), tables: [result])
            let script = DataSyncScripter(comparison: comparison).plan().script
            t.expect(!script.contains("[Id] = 5"),
                     "DC2: an identity column is never assigned by UPDATE (Msg 8102 would roll back the sync)",
                     script.components(separatedBy: "\n").filter { $0.hasPrefix("UPDATE") }.joined(separator: " | "))
        }

        // MARK: DC5 — a blank line is not a CSV record

        do {
            let rows = CSVParser.parse("Id,Amount\r\n1,10\r\n2,20\r\n\r\n", delimiter: ",", limit: 0)
            t.expect(rows.count == 3 && !rows.contains([""]),
                     "DC5: a blank line is not a CSV record (it would import as a NULL row or fail mid-file)",
                     "\(rows)")
        }

        // MARK: DC6 — a custom key is never silently narrowed to some of its columns

        do {
            let columns = [DataColumnInfo(name: "OrderId", dataType: "int", isNullable: false),
                           DataColumnInfo(name: "Line", dataType: "int", isNullable: false),
                           DataColumnInfo(name: "Qty", dataType: "int", isNullable: false)]
            let heap = DataTableInfo(schema: "dbo", name: "OrderLine", isView: false, columns: columns, keys: [])
            var mapping = DataCompareMapper.map(source: [heap], target: [heap]).mappings[0]
            // What `--key "dbo.OrderLine=OrderId, Line"` hands over (DataCommand splits on "," without
            // trimming), and what a saved project passes once a key column has been renamed.
            DataCompareMapper.setCustomKey(&mapping, columns: ["OrderId", " Line"])
            let key = mapping.keyColumns.map(\.sourceColumn)
            t.expect(key.count == 2 || !mapping.hasKey,
                     "DC6: a custom key is never silently narrowed to a subset of the requested columns",
                     "key \(key): the sync would UPDATE … WHERE [OrderId] = … and rewrite every line of the order")
        }

        // MARK: DC7 — binary collations compare code points, not canonical equivalence

        do {
            var binaryOptions = DataCompareOptions()
            binaryOptions.forceBinaryCollation = true
            let binary = DataValueComparer(options: binaryOptions)
            let bin2 = DataValueComparer.TextRule(collation: "Persian_100_BIN2")
            // U+0622 (آ) vs U+0627 U+0653: SQL Server's Persian_100_BIN2 says they differ.
            t.expect(!binary.equal(.string("\u{0622}"), .string("\u{0627}\u{0653}"), rule: bin2),
                     "DC7: binary collation compares code points (precomposed vs decomposed alef madda differ)")
            // Used as Dictionary<String, …> keys in TargetRowStore: they must not collide.
            let precomposed = binary.keyComponent(.string("\u{E9}"), rule: bin2)
            let decomposed = binary.keyComponent(.string("e\u{301}"), rule: bin2)
            t.expect(precomposed != decomposed,
                     "DC7: binary collation keeps canonically-equivalent keys apart",
                     "\(Array(precomposed.unicodeScalars)) vs \(Array(decomposed.unicodeScalars))")
        }

        // MARK: DC8 — an inferred date must reach the server in a form it reads

        do {
            let inferred = FlatFileImporter.inferType(["25/12/2024", "31/01/2024"]).type
            let literal = (try? FlatFileImporter.literal("25/12/2024", sqlType: inferred, nullable: true)) ?? "<threw>"
            let neutral = ["'20241225'", "N'20241225'", "'2024-12-25'", "N'2024-12-25'"]
            t.expect(inferred != "date" || neutral.contains(literal),
                     "DC8: a date the inference accepts is sent in a form the server reads (not N'25/12/2024')",
                     "inferred \(inferred), literal \(literal)")
        }

        // MARK: DC9 — GO after a CRLF line break ends the batch

        do {
            let batches = BatchSplitter.split("SELECT 1\r\nGO\r\nSELECT 2\r\n").filter { !$0.isEmpty }
            t.equal(batches.count, 2, "DC9: GO after a CRLF line ends the batch")
        }

        // MARK: Fixes — the cases next to each finding

        let noteColumn = [TDSColumn(index: 0, name: "note", typeInfo: TDSTypeInfo(dataType: .nVarChar, length: 100))]
        var plainOptions = ExportOptions()
        plainOptions.lineEnding = "\r\n"
        plainOptions.writeByteOrderMark = false

        do {
            // A quote or a comma followed by a combining mark sits inside a larger Character.
            let values = ["a\"\u{301}b", "x,\u{301}y"]
            let text = try ResultExporter().string(columns: noteColumn, rows: values.map { [.string($0)] },
                                                   format: .csv, options: plainOptions)
            let reparsed = CSVParser.parse(text, delimiter: ",", limit: 0)
            t.expect(reparsed == [["note"]] + values.map { [$0] },
                     "DC1: a quote or delimiter followed by a combining mark is still quoted and doubled",
                     "exported \(text.debugDescription), reparsed \(reparsed)")
        }

        do {
            let id = DataColumnInfo(name: "Id", dataType: "int", isNullable: false, isIdentity: true)
            let code = DataColumnInfo(name: "Code", dataType: "nvarchar(20)", isNullable: false)
            let name = DataColumnInfo(name: "Name", dataType: "nvarchar(50)", isNullable: true)
            let product = DataTableInfo(schema: "dbo", name: "Product", isView: false, columns: [id, code, name],
                                        keys: [DataKeyInfo(kind: .primaryKey, name: "PK_Product", columns: ["Code"])])
            var result = DataTableResult(mapping: DataCompareMapper.map(source: [product], target: [product]).mappings[0])
            result.rows = [DataRowDifference(id: 0, status: .different, key: [.string("P-1")],
                                             source: [.int(5), .string("کتاب")], target: [.int(9), .string("دفتر")],
                                             differingColumns: [0, 1]),
                           DataRowDifference(id: 1, status: .different, key: [.string("P-2")],
                                             source: [.int(6), .string("قلم")], target: [.int(7), .string("قلم")],
                                             differingColumns: [0])]
            result.different = 2
            let comparison = DataComparison(sourceDescription: "A", targetDescription: "B", sourceDatabase: "A",
                                            targetDatabase: "B", options: DataCompareOptions(), tables: [result])
            let plan = DataSyncScripter(comparison: comparison).plan()
            t.expect(plan.script.contains("UPDATE [dbo].[Product] SET [Name] = N'کتاب' WHERE [Code] = N'P-1'")
                     && plan.totalUpdates == 1,
                     "DC2: the other differing columns are still updated; a row differing only in identity is not",
                     plan.script.components(separatedBy: "\n").filter { $0.hasPrefix("UPDATE") }.joined(separator: " | "))
            t.expect(plan.warnings.contains { $0.object == "dbo.Product" && $0.message.hasPrefix("2 row(s)")
                         && $0.message.contains("identity column [Id]") },
                     "DC2: skipping a differing identity value is reported once per table",
                     plan.warnings.map(\.message).joined(separator: " | "))
        }

        do {
            t.equal(CSVParser.parse("a\r\n\r\nb\r\n", delimiter: ",", limit: 0), [["a"], ["b"]],
                    "DC5: a blank line between records is skipped")
            t.equal(CSVParser.parse("a\n\"\"\nb", delimiter: ",", limit: 0), [["a"], [""], ["b"]],
                    "DC5: a quoted empty field is still a one-field record")
            t.equal(CSVParser.parse("a\r\n\"\"", delimiter: ",", limit: 0), [["a"], [""]],
                    "DC5: a quoted empty field on the last line, with no line break after it, is kept")
        }

        do {
            let columns = [DataColumnInfo(name: "OrderId", dataType: "int", isNullable: false),
                           DataColumnInfo(name: "Line", dataType: "int", isNullable: false),
                           DataColumnInfo(name: "Qty", dataType: "int", isNullable: false)]
            let heap = DataTableInfo(schema: "dbo", name: "OrderLine", isView: false, columns: columns, keys: [])
            var repeated = DataCompareMapper.map(source: [heap], target: [heap]).mappings[0]
            DataCompareMapper.setCustomKey(&repeated, columns: ["OrderId", "orderid", "Line"])
            t.equal(repeated.keyColumns.map(\.sourceColumn), ["OrderId", "Line"],
                    "DC6: a column named twice in a key still makes the key")
            // A saved project whose key column has been renamed since: the table stays ticked, so
            // the comparison reports it ("No comparison key") instead of quietly skipping it.
            var mappings = DataCompareMapper.map(source: [heap], target: [heap]).mappings
            var saved = DataTableSettings(mapping: mappings[0])
            saved.isIncluded = true
            saved.keyColumns = ["OrderId", "LineNo"]
            DataCompareMapper.apply([saved], to: &mappings)
            t.expect(!mappings[0].hasKey && mappings[0].isIncluded && mappings[0].keyDescription == "No comparison key",
                     "DC6: a saved key with a missing column leaves the table with no comparison key",
                     "key \(mappings[0].keyColumns.map(\.sourceColumn)), \(mappings[0].keyDescription)")
        }

        do {
            let comparer = DataValueComparer(options: DataCompareOptions())
            let csAS = DataValueComparer.TextRule(collation: "Latin1_General_CS_AS")
            let bin2 = DataValueComparer.TextRule(collation: "Latin1_General_BIN2")
            t.expect(comparer.equal(.string("\u{E9}"), .string("e\u{301}"), rule: csAS)
                     && comparer.keyComponent(.string("\u{E9}"), rule: csAS)
                        == comparer.keyComponent(.string("e\u{301}"), rule: csAS),
                     "DC7: a case- and accent-sensitive (not binary) collation still equates é and e + U+0301")
            t.equal(comparer.keyComponent(.string("ab  "), rule: bin2), comparer.keyComponent(.string("ab"), rule: bin2),
                    "DC7: binary keys still ignore trailing spaces, as the server's = does")
            t.expect(!comparer.equal(.string("a"), .string("A"), rule: bin2) && comparer.equal(.string("a "), .string("a"), rule: bin2),
                     "DC7: binary text is case sensitive and ignores trailing spaces")
        }

        do {
            t.equal(try FlatFileImporter.literal("01/05/24", sqlType: "date", nullable: true), "N'01/05/24'",
                    "DC8: a value no pattern fits strictly is sent as written, never as the year 1")
            t.equal(try FlatFileImporter.literal("2024-02-30", sqlType: "date", nullable: true), "N'2024-02-30'",
                    "DC8: an impossible date is left for the server to reject")
            let format = FlatFileImporter.dateFormat(for: ["03/04/2024", "", "25/12/2024"])
            t.equal(format ?? "nil", "dd/MM/yyyy", "DC8: a column whose dates include 25/12/2024 is read day first")
            t.equal(try FlatFileImporter.literal("03/04/2024", sqlType: "date", nullable: true, dateFormat: format),
                    "'20240403'", "DC8: so 03/04/2024 in that column is 3 April")
            t.equal(FlatFileImporter.dateFormat(for: ["03/04/2024", "12/25/2024"]) ?? "nil", "MM/dd/yyyy",
                    "DC8: a column whose dates include 12/25/2024 is read month first")
            t.equal(FlatFileImporter.dateFormat(for: ["03/04/2024", "25/12/2024", "31/04/2024"]) ?? "nil", "dd/MM/yyyy",
                    "DC8: a value no pattern reads does not undo the column's pattern")
            t.equal(try FlatFileImporter.literal("2024-01-05 10:20:30.5", sqlType: "datetime2(3)", nullable: true),
                    "'2024-01-05T10:20:30.5'", "DC8: a date and time is sent as ISO 8601 with a T")
            t.equal(try FlatFileImporter.literal("31.01.2024", sqlType: "date", nullable: true), "'20240131'",
                    "DC8: a dotted day-first date is read by its own pattern")
        }

        do {
            let first: (columns: [TDSColumn], rows: [[TDSValue]]) = (noteColumn, [[.string("سلام")]])
            let second: (columns: [TDSColumn], rows: [[TDSValue]]) =
                ([TDSColumn(index: 0, name: "n", typeInfo: TDSTypeInfo(dataType: .int, length: 4))], [[.int(2)]])
            var options = ExportOptions()
            options.lineEnding = "\r\n"
            for format in [ExportFormat.json, .xml, .html, .xlsx] {
                var message = ""
                do {
                    _ = try ResultExporter().data(resultSets: [first, second], format: format, options: options)
                } catch {
                    message = String(describing: error)
                }
                t.expect(message.contains("holds one result set"),
                         "DS6: \(format.displayName) refuses several result sets in one file", message)
            }
            let data = try ResultExporter().data(resultSets: [first, second], format: .csv, options: options)
            let body = String(decoding: data.dropFirst(3), as: UTF8.self)
            t.expect(Array(data.prefix(3)) == [0xEF, 0xBB, 0xBF] && !body.contains("\u{FEFF}")
                     && body.contains("note\r\nسلام\r\n") && body.contains("n\r\n2\r\n"),
                     "DS6: several CSV result sets get one UTF-8 byte order mark, as one set does",
                     "\(Array(data.prefix(3))) \(body.debugDescription)")
        }

        // MARK: DC-CRLF — Windows line breaks in the other line-based code

        do {
            t.equal(FlatFileImporter.sniffDelimiter(in: "a;b;c\r\n1;2;3\r\n4;5;6\r\n"), ";",
                    "DC-CRLF: the delimiter is sniffed from a CRLF file")
            t.equal(ScriptRunner.summary("UPDATE [dbo].[T] SET [A] = 1\r\nWHERE [Id] = 2"), "UPDATE [dbo].[T] SET [A] = 1",
                    "DC-CRLF: a batch's progress summary is its first line")
            t.equal(TextDiff.splitLines("CREATE TABLE t\r\n(a int)\r\n"), ["CREATE TABLE t", "(a int)"],
                    "DC-CRLF: the diff splits CRLF text into lines")
            let markdown = try ResultExporter().string(columns: noteColumn, rows: [[.string(windowsText)]],
                                                       format: .markdown, options: plainOptions)
            t.expect(markdown.contains("| line1<br>line2 |\r\n"), "DC-CRLF: a CRLF value is one Markdown row",
                     markdown.debugDescription)
        }
    }
}
