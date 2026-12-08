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

        // MARK: DC10 — a CSV saved in Windows-1256 is read as Windows-1256

        // Excel on Persian or Arabic Windows saves "CSV (Comma delimited)" in code page 1256,
        // with no byte order mark. The bytes are built here from Microsoft's table for 1256
        // (iconv's CP1256 agrees). ی (U+06CC) has no byte in 1256: Windows writes ي (U+064A)
        // for it, so the samples spell yeh that way.
        let cp1256: [Unicode.Scalar: UInt8] = [
            "\u{067E}": 0x81, "\u{0686}": 0x8D, "\u{0698}": 0x8E, "\u{06AF}": 0x90, "\u{06A9}": 0x98,
            "\u{200C}": 0x9D, "\u{0627}": 0xC7, "\u{0628}": 0xC8, "\u{0629}": 0xC9, "\u{062A}": 0xCA,
            "\u{062C}": 0xCC, "\u{062D}": 0xCD, "\u{062E}": 0xCE, "\u{062F}": 0xCF, "\u{0631}": 0xD1,
            "\u{0632}": 0xD2, "\u{0633}": 0xD3, "\u{0634}": 0xD4, "\u{0635}": 0xD5, "\u{0637}": 0xD8,
            "\u{0639}": 0xDA, "\u{0641}": 0xDD, "\u{0642}": 0xDE, "\u{0644}": 0xE1, "\u{0645}": 0xE3,
            "\u{0646}": 0xE4, "\u{0647}": 0xE5, "\u{0648}": 0xE6, "\u{0649}": 0xEC, "\u{064A}": 0xED,
            // French letters 1256 keeps where 1252 has them.
            "\u{00E2}": 0xE2, "\u{00E9}": 0xE9, "\u{00F4}": 0xF4
        ]
        func windows1256(_ text: String) -> [UInt8] {
            text.unicodeScalars.map { $0.isASCII ? UInt8($0.value) : cp1256[$0] ?? 0x3F }
        }
        func windows1252(_ text: String) -> [UInt8] {
            Array(text.data(using: .windowsCP1252) ?? Data())
        }
        // Header and three rows, with پ چ ژ گ ک and a zero-width non-joiner (کتاب‌ها, مي‌خواهم).
        let persian = "شناسه,نام,شهر,\u{064A}ادداشت\r\n"
            + "1,پژمان,تهران,\u{06A9}تاب\u{200C}ها\r\n"
            + "2,گلناز,\u{06A9}رج,چاپ شد\r\n"
            + "3,ژاله,اصفهان,م\u{064A}\u{200C}خواهم\r\n"
        let persianBytes = windows1256(persian)
        // Arabic has none of the five bytes Windows-1252 leaves undefined, so 1252 reads it
        // without complaint; so does Persian with only ژ and ک among its own letters.
        let arabic = "الاسم,المد\u{064A}نة\r\nمحمد,القاهرة\r\nفاطمة,دمشق\r\nعل\u{064A},ب\u{064A}روت\r\n"
        let persianWithoutUndefined = "نام,شهر\r\nژاله,\u{06A9}رج\r\n"
        let german = "Name,Straße,Größe\r\nJürgen Müller,Königsallee 5,Übergröße\r\nÄnne Weiß,Hauptstraße 12,mittelgroß\r\n"
        let spanish = "Nombre,Ciudad,Comentario\r\nJosé Peña,Logroño,¿Qué tal?\r\nÁngel Muñoz,Cádiz,Año nuevo\r\n"
        let french = "Nom,Ville,Remarque\r\nÉlodie François,Besançon,très élevé\r\nNoël Lefèvre,Orléans,à côté\r\n"

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ssms-tests-dc10-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var sampleNumber = 0
        /// The file the importer is given: exactly `bytes`, in a folder outside the repository.
        func sampleFile(_ bytes: [UInt8]) throws -> URL {
            sampleNumber += 1
            let url = folder.appendingPathComponent("sample\(sampleNumber).csv")
            try Data(bytes).write(to: url)
            return url
        }
        func read(_ bytes: [UInt8]) -> (text: String, encodingName: String) {
            do {
                return try FlatFileImporter.readText(at: sampleFile(bytes))
            } catch {
                return ("<threw \(error)>", "<threw>")
            }
        }
        func scalars(_ text: String) -> String {
            text.unicodeScalars.prefix(24).map { String(format: "%04X", $0.value) }.joined(separator: " ")
        }

        do {
            t.expect(!persianBytes.contains(0x3F) && [0x81, 0x8D, 0x8E, 0x90, 0x98, 0x9D].allSatisfy(persianBytes.contains),
                     "DC10 fixture: the Persian sample is all Windows-1256, with پ چ ژ گ ک and ZWNJ in it")
            let undefinedIn1252: Set<UInt8> = [0x81, 0x8D, 0x8F, 0x90, 0x9D]
            t.expect(!windows1256(arabic + persianWithoutUndefined).contains { $0 == 0x3F || undefinedIn1252.contains($0) },
                     "DC10 fixture: the Arabic sample has no byte Windows-1252 leaves undefined")

            let read1256 = read(persianBytes)
            t.expect(read1256.text == persian && read1256.encodingName == "Windows-1256",
                     "DC10: a Persian CSV saved in Windows-1256 reads as Persian and says Windows-1256",
                     "\(read1256.encodingName): \(scalars(read1256.text))")
            let readArabic = read(windows1256(arabic))
            t.expect(readArabic.text == arabic && readArabic.encodingName == "Windows-1256",
                     "DC10: an Arabic CSV that Windows-1252 would also accept is still read as Windows-1256",
                     "\(readArabic.encodingName): \(scalars(readArabic.text))")
            let readFewLetters = read(windows1256(persianWithoutUndefined))
            t.expect(readFewLetters.text == persianWithoutUndefined && readFewLetters.encodingName == "Windows-1256",
                     "DC10: Persian with ک (0x98, which Apple's own 1256 table leaves out) reads as Persian",
                     "\(readFewLetters.encodingName): \(scalars(readFewLetters.text))")

            // What has to stay as it was: Western European text in 1252, and Unicode files.
            for (language, text) in [("German", german), ("Spanish", spanish), ("French", french)] {
                let bytes = windows1252(text)
                let result = read(bytes)
                t.expect(!bytes.isEmpty && result.text == text && result.encodingName == "Windows-1252",
                         "DC10: a \(language) CSV in Windows-1252 still reads as Windows-1252",
                         "\(result.encodingName): \(result.text.prefix(60).debugDescription)")
            }
            let utf8 = read(Array(persian.utf8))
            t.expect(utf8.text == persian && utf8.encodingName == "UTF-8", "DC10: UTF-8 without a BOM is unchanged",
                     utf8.encodingName)
            let utf8BOM = read([0xEF, 0xBB, 0xBF] + Array(persian.utf8))
            t.expect(utf8BOM.text == persian && utf8BOM.encodingName == "UTF-8", "DC10: UTF-8 with a BOM is unchanged",
                     utf8BOM.encodingName)
            let utf16LE = read([0xFF, 0xFE] + Array(persian.data(using: .utf16LittleEndian) ?? Data()))
            t.expect(utf16LE.text == persian && utf16LE.encodingName == "UTF-16 LE",
                     "DC10: UTF-16 LE with a BOM is unchanged", utf16LE.encodingName)
            let utf16BE = read([0xFE, 0xFF] + Array(persian.data(using: .utf16BigEndian) ?? Data()))
            t.expect(utf16BE.text == persian && utf16BE.encodingName == "UTF-16 BE",
                     "DC10: UTF-16 BE with a BOM is unchanged", utf16BE.encodingName)
        }

        // A guess can be wrong, so the encoding can be chosen, and the choice is what reads the file.
        do {
            func choose(_ bytes: [UInt8], _ encoding: FlatFileEncoding) -> (text: String, encodingName: String) {
                do {
                    return try FlatFileImporter.readText(at: sampleFile(bytes), encoding: encoding)
                } catch {
                    return ("<threw> \(error)", "<threw>")
                }
            }
            let arabicBytes = windows1256(arabic)
            let arabicAs1252 = choose(arabicBytes, .windows1252)
            t.expect(arabicAs1252.encodingName == "Windows-1252"
                        && arabicAs1252.text == String(data: Data(arabicBytes), encoding: .windowsCP1252),
                     "DC10: a chosen encoding wins over the detected one", arabicAs1252.encodingName)
            let utf8As1252 = choose(Array(german.utf8), .windows1252)
            t.expect(utf8As1252.encodingName == "Windows-1252" && utf8As1252.text.contains("StraÃŸe"),
                     "DC10: even over a file that is valid UTF-8", utf8As1252.encodingName)

            // French and Arabic in one 1256 file, with as many accented French words as Arabic
            // ones: the rule keeps 1252 on a tie, and choosing 1256 reads it right.
            let mixed = "Nom,اسم\r\nHôtel Négresco,فندق\r\nCafé,مقه\u{0649}\r\nThéâtre,مسرح\r\n"
            let mixedBytes = windows1256(mixed)
            let mixedChosen = choose(mixedBytes, .windows1256)
            t.expect(!mixedBytes.contains(0x3F) && mixedChosen.text == mixed && mixedChosen.encodingName == "Windows-1256",
                     "DC10: a file the detection misjudges is read right once Windows-1256 is chosen",
                     "detected \(read(mixedBytes).encodingName); chosen \(mixedChosen.encodingName): \(scalars(mixedChosen.text))")

            // A choice is never swapped for another encoding behind the user's back.
            let persianAsUTF8 = choose(persianBytes, .utf8)
            t.expect(persianAsUTF8.encodingName == "<threw>" && persianAsUTF8.text.contains("not UTF-8 text"),
                     "DC10: choosing an encoding the bytes are not valid in is an error, not a quiet fallback",
                     persianAsUTF8.text.prefix(80).description)
            let persianAs1252 = choose(persianBytes, .windows1252)
            t.expect(persianAs1252.encodingName == "<threw>" && persianAs1252.text.contains("not Windows-1252 text"),
                     "DC10: and Windows-1252 refuses پ (0x81), which it leaves undefined",
                     persianAs1252.text.prefix(80).description)

            // All of 1256: Foundation's table wherever it has the byte, and Microsoft's eight
            // Persian and Urdu letters where Apple's older table has none.
            let microsoftAdditions: [UInt8: UInt32] = [0x8A: 0x0679, 0x8F: 0x0688, 0x98: 0x06A9, 0x9A: 0x0691,
                                                       0x9F: 0x06BA, 0xAA: 0x06BE, 0xC0: 0x06C1, 0xFF: 0x06D2]
            let foundation1256 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.windowsArabic.rawValue)))
            let upperHalf = (0x80...0xFF).map { UInt8($0) }
            let decoded = choose(upperHalf, .windows1256).text.unicodeScalars.map(\.value)
            let wrong = zip(upperHalf, decoded).filter { byte, value in
                let expected = String(data: Data([byte]), encoding: foundation1256)?.unicodeScalars.first?.value
                    ?? microsoftAdditions[byte]
                return expected != value
            }
            t.expect(decoded.count == 128 && wrong.isEmpty,
                     "DC10: every byte 0x80-0xFF decodes as Microsoft's code page 1256 maps it",
                     "\(decoded.count) characters; wrong: " + wrong.map { String(format: "%02X->%04X", $0.0, $0.1) }
                        .joined(separator: " "))

            let typed = ["windows-1256", "CP1256", "1256", "utf-8", "UTF8", "utf-16", "utf-16be", "Windows-1252",
                         "latin1", "iso-8859-1"].map { FlatFileEncoding(name: $0)?.name ?? "nil" }
            t.equal(typed, ["Windows-1256", "Windows-1256", "Windows-1256", "UTF-8", "UTF-8", "UTF-16 LE", "UTF-16 BE",
                            "Windows-1252", "ISO-8859-1", "ISO-8859-1"],
                    "DC10: tdscli's --encoding takes an encoding's name the ways it gets typed")
            t.expect(FlatFileEncoding(name: "klingon") == nil && FlatFileEncoding(name: "") == nil,
                     "DC10: and refuses a name it does not know")
        }
    }
}
