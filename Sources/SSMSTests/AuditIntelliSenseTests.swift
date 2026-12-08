import Foundation
import TDSKit
import SQLServerKit

/// Audit of the IntelliSense area: statement scope, the tables a script defines, the
/// sources a FROM names, wildcard expansion, alias suggestion, the formatter and the
/// batch splitter. Every check asserts the correct behaviour, so each one fails on the
/// code it was written against (e90dc2c) and passes once its finding is fixed.
func runAuditIntelliSenseTests(_ t: TestRunner) {

    func column(_ name: String, _ ordinal: Int, type: String = "int",
                primaryKey: Bool = false) -> IntelliSenseColumn {
        IntelliSenseColumn(name: name, typeName: type, isNullable: false,
                           isPrimaryKey: primaryKey, ordinal: ordinal)
    }

    let customers = IntelliSenseObject(
        schema: "dbo", name: "Customers", kind: "table",
        columns: [column("CustomerId", 1, primaryKey: true),
                  column("FullName", 2, type: "nvarchar(120)"),
                  column("City", 3, type: "nvarchar(60)")])
    let orders = IntelliSenseObject(
        schema: "sales", name: "Orders", kind: "table",
        columns: [column("OrderId", 1, primaryKey: true),
                  column("CustomerId", 2),
                  column("Placed", 3, type: "datetime2(7)")])
    // Columns whose names the lexer reads as a type (Date), a function (Year) or a
    // word on the keyword list (Owner).
    let sales = IntelliSenseObject(
        schema: "dbo", name: "Sales", kind: "table",
        columns: [column("SaleId", 1, primaryKey: true),
                  column("Date", 2, type: "date"),
                  column("Year", 3),
                  column("Owner", 4, type: "nvarchar(50)")])
    let settings = IntelliSenseObject(
        schema: "dbo", name: "AppSettings", kind: "table",
        columns: [column("SettingId", 1, primaryKey: true)])

    let catalog = IntelliSenseCatalog(
        database: "Demo", fetchedAt: Date(), schemas: ["dbo", "sales"],
        tables: [customers, orders, sales, settings], routines: [])
    let engine = CompletionEngine(catalog: catalog)

    /// The script with the `|` caret removed, and the caret's offset in UTF-16 units,
    /// which is what the editor passes.
    func caret(_ marked: String) -> (script: String, offset: Int)? {
        guard let range = marked.range(of: "|") else { return nil }
        let offset = NSRange(range, in: marked).location
        return (marked.replacingCharacters(in: range, with: ""), offset)
    }

    func result(_ marked: String, _ engine: CompletionEngine) -> CompletionResult? {
        guard let (script, offset) = caret(marked) else { return nil }
        return engine.result(script: script, offset: offset)
    }

    func labels(_ marked: String, _ engine: CompletionEngine) -> [String] {
        result(marked, engine)?.items.map(\.label) ?? ["<no caret>"]
    }

    t.suite("audit intellisense") {

        // IS1: ELSE and END are statement starts at depth zero, so a CASE expression
        // ends the statement and the FROM after it is out of scope.
        let inCase = labels("SELECT CASE WHEN o.| > 100 THEN N'big' ELSE N'small' END AS Size\n"
                            + "FROM sales.Orders o", engine)
        t.equal(inCase.sorted(), ["CustomerId", "OrderId", "Placed"],
                "IS1 a CASE ... ELSE ... END does not cut the FROM out of its own statement")

        // IS2: only the first SELECT after an INSERT feeds it; the next query is its own.
        let afterInsert = labels("INSERT INTO sales.Orders (CustomerId)\n"
                                 + "SELECT x.CustomerId FROM dbo.Customers x\n\n"
                                 + "SELECT * FROM sales.Orders x WHERE x.|", engine)
        t.equal(afterInsert.sorted(), ["CustomerId", "OrderId", "Placed"],
                "IS2 a SELECT after INSERT ... SELECT is a new statement with its own aliases")

        // IS3: a column called Date, Year or Owner is still a column of a CTE.
        let cteColumns = labels("WITH s AS (SELECT x.SaleId, x.Date, x.Owner, Year FROM dbo.Sales x)\n"
                                + "SELECT * FROM s WHERE s.|", engine)
        t.equal(cteColumns, ["SaleId", "Date", "Owner", "Year"],
                "IS3 select-list columns named like a type, function or keyword are kept")

        // IS4: the second table of a comma-separated FROM list is in scope.
        let commaJoin = labels("SELECT * FROM dbo.Customers c, sales.Orders o WHERE o.|", engine)
        t.equal(commaJoin.sorted(), ["CustomerId", "OrderId", "Placed"],
                "IS4 every table of a comma-separated FROM list is in scope")

        // IS5: a * inside a derived table expands from that subquery's own FROM, never
        // from the outer query's tables, and the outer * does not drop the derived table.
        let derivedScript = "SELECT * FROM dbo.Customers c "
            + "JOIN (SELECT * FROM sales.Orders) o ON o.CustomerId = c.CustomerId"
        let expanded = SQLAssist.expandWildcards(script: derivedScript, offset: 8, catalog: catalog)
        let expandedText = expanded?.text ?? derivedScript
        let innerUntouchedByOuter = !expandedText.contains("(SELECT c.")
        let outerKeepsDerived = expandedText.hasPrefix("SELECT * FROM")
            || expandedText.contains("o.OrderId") || expandedText.contains("o.*")
        t.expect(innerUntouchedByOuter && outerKeepsDerived,
                 "IS5 wildcard expansion respects subquery scope and keeps every source's columns",
                 expandedText)

        // IS6: the formatter never changes the inside of a string literal.
        let formatter = SQLFormatter(style: SQLFormatter.Style())
        let literal = "N'line one   \nline two'"
        let formattedLiteral = formatter.format("SELECT \(literal) AS Note")
        t.expect(formattedLiteral.contains(literal),
                 "IS6 trailing spaces inside a multi-line string literal survive formatting",
                 formattedLiteral.debugDescription)

        // IS7: the alias inserted with a table must be usable as an alias.
        let fromItems = result("SELECT * FROM |", engine)?.items ?? []
        let settingsInsert = fromItems.first { $0.label == "AppSettings" }?.insertText ?? ""
        let settingsAlias = settingsInsert.components(separatedBy: " AS ").last ?? ""
        t.expect(settingsInsert.contains("AppSettings AS ") && SQLIdentifier.isRegular(settingsAlias),
                 "IS7 the generated alias is never a reserved word (AppSettings AS as)",
                 settingsInsert)

        // IS8: an unqualified name means the default schema (dbo), not whichever schema
        // sorts first. The provider reads objects ORDER BY schema name, so archive.Orders
        // comes before dbo.Orders.
        let archived = IntelliSenseObject(schema: "archive", name: "Orders", kind: "table",
                                          columns: [column("ArchivedAt", 1, type: "datetime2(7)")])
        let dboOrders = IntelliSenseObject(schema: "dbo", name: "Orders", kind: "table",
                                           columns: [column("OrderId", 1, primaryKey: true)])
        let twoSchemas = CompletionEngine(catalog: IntelliSenseCatalog(
            database: "Demo", fetchedAt: Date(), schemas: ["archive", "dbo"],
            tables: [archived, dboOrders], routines: []))
        t.equal(labels("SELECT * FROM Orders o WHERE o.|", twoSchemas), ["OrderId"],
                "IS8 an unqualified table name resolves to dbo, not the first schema alphabetically")

        // IS9: a bare column named Owner or Login is a name, not a keyword: re-casing it
        // renames the result column and the FOR JSON key, and breaks a CS collation.
        let jsonQuery = formatter.format("SELECT Owner, Login FROM dbo.Accounts FOR JSON PATH")
        t.expect(jsonQuery.contains("Owner") && jsonQuery.contains("Login"),
                 "IS9 the formatter keeps the case of non-reserved words used as names",
                 jsonQuery.debugDescription)
        let names = formatter.format("select Id, Password = '***', Rows, First, Partition from Users for json path")
        t.expect(["Password", "Rows", "First", "Partition"].allSatisfy { names.contains($0) },
                 "IS9 columns called Password, Rows, First or Partition keep their case",
                 names.debugDescription)
        // Where such a word is certainly a keyword it is still re-cased, so lowercase
        // input does not come out as "CROSS apply" or "BEGIN try".
        for (input, expected) in [
            ("select * from a cross apply b", "CROSS APPLY"),
            ("select * from a outer apply b", "OUTER APPLY"),
            ("begin try select 1 end try begin catch select 2 end catch", "BEGIN TRY"),
            ("begin try select 1 end try begin catch select 2 end catch", "END CATCH"),
            ("select * from t order by x offset 10 rows fetch next 5 rows only", "OFFSET 10 ROWS"),
            ("select * from t order by x offset 10 rows fetch next 5 rows only", "FETCH NEXT 5 ROWS ONLY"),
            ("select sum(x) over (order by y rows between unbounded preceding and current row) from t",
             "ROWS BETWEEN UNBOUNDED PRECEDING"),
            ("select * from t with (nolock)", "WITH (NOLOCK)"),
            ("select sum(x) over (partition by a order by b) from t", "OVER (PARTITION BY a"),
            ("create index ix on t (a) include (b, c)", "INCLUDE (b, c)"),
            ("update t set a = 1 output inserted.* where b = 2", "OUTPUT inserted.*"),
            ("select * from t option (recompile, maxdop 1)", "OPTION (RECOMPILE, MAXDOP 1)"),
            ("create function f() returns int as begin return 1 end", "RETURNS int"),
            ("create trigger tr on t after insert as select 1", "ON t AFTER"),
            ("create procedure p @x int output as select @x = 1", "OUTPUT AS"),
            // VALUE is not on the keyword list at all (a column is often called Value).
            ("select next value for s", "SELECT NEXT value"),
            ("alter role r add member u", "ALTER ROLE r ADD MEMBER u"),
            ("create login l with password = 'x', check_policy = off", "CREATE LOGIN l"),
            ("create login l with password = 'x', check_policy = off", "WITH PASSWORD = 'x', CHECK_POLICY"),
            ("select t.* from dbo.t t", "SELECT t.*")
        ] {
            let formatted = formatter.format(input)
            t.expect(formatted.contains(expected),
                     "IS9 \(expected) is re-cased where it is certainly a keyword",
                     formatted.debugDescription)
        }

        // IS10: splitting is linear in the script. Every batch used to count lines from
        // the top of the script, so the splitter was quadratic in the number of GOs.
        // Split already lexes the whole text, so a linear split costs ~1.3-2.4x a bare
        // lex in debug and release alike; the quadratic one costs 11-20x (release) and
        // 180-350x (debug) at this size.
        let manyBatches = String(repeating: "SELECT 1\nGO\n", count: 4000)
        var lexTime = Double.greatestFiniteMagnitude
        var lexed = 0
        for _ in 0..<3 {
            let lexStarted = Date()
            lexed = TSQLLexer().tokenize(manyBatches).count
            lexTime = min(lexTime, Date().timeIntervalSince(lexStarted))
        }
        // Best of three for the split too, so one stall on a busy machine cannot fail it.
        var splitTime = Double.greatestFiniteMagnitude
        var batchCount = 0
        for _ in 0..<3 {
            let splitStarted = Date()
            batchCount = BatchSplitter.split(manyBatches).count
            splitTime = min(splitTime, Date().timeIntervalSince(splitStarted))
        }
        t.expect(batchCount == 4000 && splitTime < lexTime * 6 + 0.01,
                 "IS10 splitting 4000 GO batches costs about as much as lexing them",
                 "split \(String(format: "%.4f", splitTime))s, lex \(String(format: "%.4f", lexTime))s "
                 + "(\(lexed) tokens), \(batchCount) batches")

        // The same fixes, on the other forms the findings name.
        let caseInto = labels("SELECT x.SaleId, CASE WHEN x.Year > 2000 THEN 1 ELSE 0 END AS Recent\n"
                              + "INTO #r FROM dbo.Sales x\nSELECT * FROM #r WHERE #r.|", engine)
        t.equal(caseInto, ["SaleId", "Recent"], "IS1 a CASE in a SELECT ... INTO still defines the table")

        let unreserved = labels("WITH s AS (SELECT Owner, First = x.SaleId, x.Date Year, x.Owner o "
                                + "FROM dbo.Sales x)\nSELECT * FROM s WHERE s.|", engine)
        t.equal(unreserved, ["Owner", "First", "Year", "o"],
                "IS3 a bare unreserved keyword, and an alias after one, name columns too")

        let mergeSource = labels("MERGE INTO sales.Orders AS t USING dbo.Customers AS s "
                                 + "ON t.CustomerId = s.|", engine)
        t.equal(mergeSource.sorted(), ["City", "CustomerId", "FullName"], "IS4 MERGE's USING source is in scope")
        let mergeTarget = labels("MERGE sales.Orders AS t USING dbo.Customers AS s ON t.|", engine)
        t.equal(mergeTarget.sorted(), ["CustomerId", "OrderId", "Placed"],
                "IS4 MERGE without INTO names its target")
        let noSchema = labels("SELECT * FROM Demo..Customers c WHERE c.|", engine)
        t.equal(noSchema.sorted(), ["City", "CustomerId", "FullName"],
                "IS4 db..table leaves the schema out and keeps the alias")
        let nestedList = labels("SELECT * FROM (SELECT * FROM dbo.Sales x, dbo.AppSettings y) d, "
                                + "sales.Orders o WHERE o.|", engine)
        t.equal(nestedList.sorted(), ["CustomerId", "OrderId", "Placed"],
                "IS4 a subquery's own FROM list does not end the outer one")

        let wholeQualifier = SQLAssist.expandWildcards(script: "SELECT dbo.Customers.* FROM dbo.Customers",
                                                       offset: 8, catalog: catalog)?.text
        t.equal(wholeQualifier, "SELECT CustomerId, FullName, City FROM dbo.Customers",
                "IS5 a schema-qualified wildcard is replaced whole")
        let overCte = "WITH s AS (SELECT x.SaleId FROM dbo.Sales x) "
            + "SELECT * FROM s JOIN dbo.Customers c ON c.CustomerId = s.SaleId"
        let cteExpansion = SQLAssist.expandWildcards(script: overCte, offset: overCte.utf16.count,
                                                     catalog: catalog)
        t.expect(cteExpansion == nil,
                 "IS5 a wildcard over a CTE and a table is left alone rather than losing the CTE's columns",
                 cteExpansion?.text ?? "nil")
        let insertSelect = "INSERT INTO sales.Orders SELECT * FROM dbo.Customers"
        let intoTable = SQLAssist.expandWildcards(script: insertSelect, offset: insertSelect.utf16.count,
                                                  catalog: catalog)?.text
        t.equal(intoTable, "INSERT INTO sales.Orders SELECT CustomerId, FullName, City FROM dbo.Customers",
                "IS5 an INSERT's target is not one of its SELECT's tables")
        let union = "SELECT * FROM dbo.Customers UNION ALL SELECT * FROM sales.Orders"
        let branches = SQLAssist.expandWildcards(script: union, offset: union.utf16.count,
                                                 catalog: catalog)?.text
        t.equal(branches, "SELECT CustomerId, FullName, City FROM dbo.Customers "
                + "UNION ALL SELECT OrderId, CustomerId, Placed FROM sales.Orders",
                "IS5 each UNION branch's wildcard stands for its own table")

        let trailing = formatter.format("select a,   \n  b -- note   \nfrom t   \nwhere a = 1   ")
        t.expect(!trailing.contains(" \n"), "IS6 the formatter still leaves no trailing spaces of its own",
                 trailing.debugDescription)

        let keywordAliases = ["OrderNotes", "IssueStatus", "[1402]", "[۱۴۰۲]"].map {
            SQLAssist.suggestedAlias(for: $0, existing: [])
        }
        t.expect(keywordAliases.allSatisfy(SQLIdentifier.isRegular),
                 "IS7 initials that spell a keyword, or a name with no letters, still give a usable alias",
                 keywordAliases.joined(separator: ", "))

        let bothOrders = (result("SELECT * FROM |", twoSchemas)?.items ?? []).filter { $0.label == "Orders" }
        t.equal(bothOrders.map(\.insertText).sorted(), ["Orders AS o", "archive.Orders AS o"],
                "IS8 same-named tables in two schemas are both offered, each named so it binds to itself")
        t.equal(Set(bothOrders.map(\.id)).count, 2, "IS8 and the popup can tell them apart")

        // GO after a Windows line break. The lexer keeps "\r\n" in its whitespace tokens,
        // and Swift reads "\r\n" as one Character, so `contains("\n")` is false for it.
        let crlfBatches = BatchSplitter.split("SELECT 1\r\nGO\r\nSELECT 2\r\n").filter { !$0.isEmpty }
        t.equal(crlfBatches.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) },
                ["SELECT 1", "SELECT 2"], "GO-CRLF: GO after a CRLF line ends the batch")
        let lfBatches = BatchSplitter.split("SELECT 1\nGO\nSELECT 2\n").filter { !$0.isEmpty }
        t.equal(crlfBatches.map(\.startLine), lfBatches.map(\.startLine),
                "GO-CRLF: and its batches start on the same lines as with LF")
        let crlfRepeat = BatchSplitter.split("INSERT INTO t VALUES (1)\r\nGO 3\r\nSELECT 2\r\n")
            .filter { !$0.isEmpty }
        t.equal(crlfRepeat.map(\.repeatCount), [3, 1], "GO-CRLF: GO 3 on a CRLF line keeps its count")
        let crlfLast = BatchSplitter.split("SELECT 1\r\nGO\r\n").filter { !$0.isEmpty }
        t.equal(crlfLast.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }, ["SELECT 1"],
                "GO-CRLF: a GO followed by CRLF at the end of the file is not sent as T-SQL")

        // The formatter on CRLF text: it must not glue lines together.
        t.equal(formatter.format("SELECT 1\r\n\r\nSELECT 2"), formatter.format("SELECT 1\n\nSELECT 2"),
                "CRLF: a blank line between statements survives formatting")
        let crlfGo = "SELECT 1\r\nGO\r\n5"
        t.equal(BatchSplitter.split(formatter.format(crlfGo)).map(\.repeatCount),
                BatchSplitter.split(crlfGo).map(\.repeatCount),
                "CRLF: a number on the line after GO is not pulled onto the GO line as its count")

        // ED4 (engine half): typing a bracketed name after "c." at the very end of a
        // script. The lexer gives an unclosed quoted identifier that ends at the caret,
        // which is the word being typed, so the member list still answers.
        let bracketed = result("SELECT * FROM dbo.Customers c WHERE c.[Fu|", engine)
        t.expect(bracketed?.isMemberContext == true
                    && (bracketed?.items.map(\.label) ?? []).contains("FullName"),
                 "ED4 'c.[Fu' at the end of a script is still a member of c",
                 (bracketed?.items.map(\.label) ?? []).prefix(6).joined(separator: ","))
        t.expect(CompletionEngine(catalog: nil).result(script: "SELECT c.[Fu", offset: 12).isMemberContext,
                 "ED4 and with no catalog it is still a member context, not keywords")
        t.expect(CompletionMatcher.match(candidate: "FullName", query: "[Fu")?.positions == [0, 1],
                 "ED4 a bracket typed before a name does not stop it matching")

        // IS11: an ON clause is completed for the join it belongs to, not the statement's
        // last join, and only from the tables joined before it.
        let regionalOrders = IntelliSenseObject(
            schema: "sales", name: "Orders", kind: "table",
            columns: [column("OrderId", 1, primaryKey: true), column("CustomerId", 2), column("RegionId", 3)])
        let regions = IntelliSenseObject(
            schema: "dbo", name: "Regions", kind: "table",
            columns: [column("Id", 1, primaryKey: true), column("City", 2, type: "nvarchar(60)")])
        let joins = CompletionEngine(catalog: IntelliSenseCatalog(
            database: "Demo", fetchedAt: Date(), schemas: ["dbo", "sales"],
            tables: [customers, regionalOrders, regions], routines: [],
            relationships: [
                IntelliSenseRelationship(name: "FK_Orders_Customers", parentSchema: "sales", parentTable: "Orders",
                                         parentColumns: ["CustomerId"], referencedSchema: "dbo",
                                         referencedTable: "Customers", referencedColumns: ["CustomerId"]),
                IntelliSenseRelationship(name: "FK_Customers_Regions", parentSchema: "dbo", parentTable: "Customers",
                                         parentColumns: ["City"], referencedSchema: "dbo",
                                         referencedTable: "Regions", referencedColumns: ["City"]),
                IntelliSenseRelationship(name: "FK_Orders_Regions", parentSchema: "sales", parentTable: "Orders",
                                         parentColumns: ["RegionId"], referencedSchema: "dbo",
                                         referencedTable: "Regions", referencedColumns: ["Id"])
            ]))
        func joinConditions(_ marked: String) -> [String] {
            (result(marked, joins)?.items ?? []).filter { $0.kind == .snippet }.map(\.label)
        }
        let firstOn = "SELECT * FROM dbo.Customers c JOIN sales.Orders o ON | JOIN dbo.Regions r ON r.Id = c.RegionId"
        t.equal(result(firstOn, joins)?.items.first?.label ?? "<none>", "o.CustomerId = c.CustomerId",
                "IS11 the first ON of two is completed for its own join (Orders), not the last one (Regions)")
        t.equal(joinConditions(firstOn), ["o.CustomerId = c.CustomerId"],
                "IS11 a table joined after this ON (Regions) is not offered in it")
        t.equal(joinConditions("SELECT * FROM dbo.Customers c JOIN sales.Orders o ON o.CustomerId = c.CustomerId "
                               + "AND | JOIN dbo.Regions r ON r.Id = o.RegionId"),
                ["o.CustomerId = c.CustomerId"], "IS11 an AND in the first ON still belongs to the first join")
        t.equal(joinConditions("SELECT * FROM dbo.Customers c JOIN sales.Orders o ON o.CustomerId = c.CustomerId "
                               + "JOIN dbo.Regions r ON |"),
                ["r.City = c.City", "r.Id = o.RegionId"],
                "IS11 the last ON is still completed from every table before it")

        // IS12: a table the script creates (CREATE TABLE, SELECT ... INTO) is known by its
        // unbracketed name and by its schema-qualified one, and what the script defines wins
        // over a catalog table of the same name: that definition is what exists when the
        // script runs.
        t.equal(labels("CREATE TABLE dbo.Staging (Id int, Label nvarchar(50))\n"
                       + "SELECT s.| FROM dbo.Staging s", engine), ["Id", "Label"],
                "IS12 CREATE TABLE dbo.Staging is found by FROM dbo.Staging")
        t.equal(labels("CREATE TABLE [Staging] (Id int, [Full Name] nvarchar(50))\n"
                       + "SELECT s.| FROM [Staging] s", engine), ["Id", "Full Name"],
                "IS12 CREATE TABLE [Staging] is found by FROM [Staging]")
        t.equal(labels("CREATE TABLE [dbo].[Staging] (Id int, Label nvarchar(50))\n"
                       + "SELECT s.| FROM Staging s", engine), ["Id", "Label"],
                "IS12 CREATE TABLE [dbo].[Staging] is found by a bare FROM Staging")
        t.equal(labels("SELECT CustomerId, FullName INTO [Snapshot] FROM dbo.Customers\n"
                       + "SELECT x.| FROM [Snapshot] x", engine), ["CustomerId", "FullName"],
                "IS12 SELECT ... INTO [Snapshot] is found by FROM [Snapshot]")
        t.equal(labels("SELECT CustomerId INTO dbo.Snapshot FROM dbo.Customers\n"
                       + "SELECT x.| FROM dbo.Snapshot x", engine), ["CustomerId"],
                "IS12 SELECT ... INTO dbo.Snapshot is found by FROM dbo.Snapshot")

        let staleStaging = IntelliSenseObject(schema: "dbo", name: "Staging", kind: "table",
                                              columns: [column("LegacyId", 1), column("LegacyName", 2)])
        let stagingCatalog = IntelliSenseCatalog(
            database: "Demo", fetchedAt: Date(), schemas: ["dbo", "sales"],
            tables: [customers, orders, staleStaging], routines: [])
        let withStaging = CompletionEngine(catalog: stagingCatalog)
        t.equal(labels("CREATE TABLE dbo.Staging (Id int, Label nvarchar(50))\n"
                       + "SELECT s.| FROM dbo.Staging s", withStaging), ["Id", "Label"],
                "IS12 the script's CREATE TABLE wins over the catalog's table of the same name")
        t.equal(labels("CREATE TABLE etl.Staging (Id int)\nSELECT s.| FROM dbo.Staging s", withStaging),
                ["LegacyId", "LegacyName"], "IS12 a table created in another schema does not stand in for it")
        t.equal(labels("CREATE TABLE dbo.Staging (Id int)\nSELECT c.| FROM dbo.Customers c", withStaging),
                ["CustomerId", "FullName", "City"], "IS12 a name only the catalog has still answers from the catalog")
        let ownStar = "CREATE TABLE dbo.Staging (Id int, Label nvarchar(50))\nSELECT * FROM dbo.Staging"
        let ownStarExpansion = SQLAssist.expandWildcards(script: ownStar, offset: ownStar.utf16.count,
                                                         catalog: stagingCatalog)
        t.expect(ownStarExpansion == nil,
                 "IS12 a * over the script's own table is not expanded to the catalog's older columns",
                 ownStarExpansion?.text ?? "nil")

        func fromItem(_ script: String, _ label: String) -> CompletionItem? {
            result(script + "\nSELECT * FROM |", engine)?.items.first { $0.label == label }
        }
        t.equal(fromItem("CREATE TABLE [Staging] (Id int)", "Staging")?.insertText ?? "<not offered>", "Staging",
                "IS12 FROM offers CREATE TABLE [Staging] as Staging, not [Staging]")
        t.equal(fromItem("CREATE TABLE [Staging Area] (Id int)", "Staging Area")?.insertText ?? "<not offered>",
                "[Staging Area]", "IS12 a name that needs brackets is inserted with them")
        t.equal(fromItem("CREATE TABLE etl.Staging (Id int)", "Staging")?.insertText ?? "<not offered>", "etl.Staging",
                "IS12 a table created outside dbo is inserted with its schema")
        t.equal(fromItem("CREATE TABLE #ids (Id int)", "#ids")?.insertText ?? "<not offered>", "#ids",
                "IS12 a temp table is still inserted as it is written")
        t.equal(fromItem("DECLARE @ids TABLE (Id int)", "@ids")?.insertText ?? "<not offered>", "@ids",
                "IS12 a table variable is still inserted as it is written")
    }
}
