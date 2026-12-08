import Foundation
import TDSKit

// MARK: - Object list entry

/// One selectable row in the Generate Scripts wizard.
public struct ScriptableObject: Sendable, Hashable, Identifiable {
    public var id: String
    public var schema: String
    public var name: String
    public var kind: ObjectNodeKind
    public var isSelected: Bool

    public init(schema: String, name: String, kind: ObjectNodeKind, isSelected: Bool = false) {
        self.id = "\(schema).\(name):\(kind.rawValue)"
        self.schema = schema
        self.name = name
        self.kind = kind
        self.isSelected = isSelected
    }

    /// `schema.name` without brackets, for progress text and list rows.
    public var qualifiedName: String {
        schema.isEmpty ? name : "\(schema).\(name)"
    }

    public var kindTitle: String { ScriptableObject.title(for: kind) }

    public static func title(for kind: ObjectNodeKind) -> String {
        switch kind {
        case .schema: return "Schema"
        case .table: return "Table"
        case .externalTable: return "External table"
        case .view: return "View"
        case .storedProcedure: return "Stored procedure"
        case .scalarFunction: return "Scalar-valued function"
        case .tableValuedFunction: return "Table-valued function"
        case .aggregateFunction: return "Aggregate function"
        case .synonym: return "Synonym"
        case .sequence: return "Sequence"
        default: return "Object"
        }
    }

    public static func pluralTitle(for kind: ObjectNodeKind) -> String {
        switch kind {
        case .schema: return "Schemas"
        case .table: return "Tables"
        case .externalTable: return "External tables"
        case .view: return "Views"
        case .storedProcedure: return "Stored procedures"
        case .scalarFunction: return "Scalar-valued functions"
        case .tableValuedFunction: return "Table-valued functions"
        case .aggregateFunction: return "Aggregate functions"
        case .synonym: return "Synonyms"
        case .sequence: return "Sequences"
        default: return "Objects"
        }
    }

    /// SF Symbol used by the picker list.
    public static func iconName(for kind: ObjectNodeKind) -> String {
        switch kind {
        case .schema: return "folder"
        case .table, .externalTable: return "tablecells"
        case .view: return "rectangle.on.rectangle"
        case .storedProcedure: return "gearshape"
        case .scalarFunction, .tableValuedFunction, .aggregateFunction: return "function"
        case .sequence: return "number"
        case .synonym: return "arrow.triangle.branch"
        default: return "doc"
        }
    }
}

// MARK: - Batch generator

/// Scripts a whole set of objects in one pass, in an order that can be executed
/// top to bottom: the DROPs when they are asked for, schemas, tables (after the functions
/// they call), then the keys/indexes/triggers that hang off the tables, then views and
/// functions together in dependency order, then stored procedures.
///
/// Per-object DDL is produced by `ScriptGenerator`; this type only decides the order
/// and stitches the batches together.
public struct ScriptBatchGenerator: Sendable {

    private let session: SQLServerSession

    public init(session: SQLServerSession) {
        self.session = session
    }

    // MARK: - Discovery

    public func objects(in database: String) async throws -> [ScriptableObject] {
        var result: [ScriptableObject] = []
        result.append(contentsOf: try await loadSchemas(database: database))
        result.append(contentsOf: try await loadObjects(database: database))
        return result
    }

    // MARK: - Scripting

    /// - Parameter progress: called with a 0...1 fraction and the object being scripted.
    public func script(database: String, objects: [ScriptableObject],
                       options: ScriptOptions,
                       progress: @escaping @Sendable (Double, String) -> Void)
        async throws -> String {

        let selected: [ScriptableObject] = objects.filter(\.isSelected)
        guard !selected.isEmpty else {
            return "/* No objects were selected. */\n"
        }

        let schemas: [ScriptableObject] = byName(selected.filter { $0.kind == .schema })
        let tables: [ScriptableObject] = byName(selected.filter {
            $0.kind == .table || $0.kind == .externalTable
        })
        let views: [ScriptableObject] = selected.filter { $0.kind == .view }
        let functions: [ScriptableObject] = selected.filter {
            $0.kind == .scalarFunction || $0.kind == .tableValuedFunction
                || $0.kind == .aggregateFunction
        }
        let procedures: [ScriptableObject] = byName(selected.filter { $0.kind == .storedProcedure })

        // Views and functions are bound at CREATE time, so they have to follow whatever
        // they reference, and that includes each other: a view can call a function and a
        // function can read a view. A table needs the functions its computed columns,
        // CHECK and DEFAULT constraints call, and follows the tables its foreign keys
        // reference, so the DROPs, which run in reverse, take a referencing table away
        // before the one it references. All of it is ordered over one graph. Procedures use
        // deferred name resolution and can go last.
        let modules: [ScriptableObject] = views + functions
        let dependencies: ScriptDependencies = tables.isEmpty && modules.isEmpty
            ? ScriptDependencies()
            : try await self.dependencies(database: database)
        let order = Self.creationOrder(tables: tables, modules: modules,
                                       dependencies: dependencies.graph)

        let total: Int = selected.count
        var done: Int = 0
        progress(0, selected.first?.qualifiedName ?? "")

        let generator = ScriptGenerator(session: session)
        let owners: [String: String] = schemas.isEmpty
            ? [:]
            : try await schemaOwners(database: database)

        // Every object is scripted before anything is written, so the DROPs, which come
        // first, cover only what this script creates again. Their own DROP is left out of
        // the objects' scripts: dropped one at a time ahead of their CREATE, a table went
        // while another still referenced it.
        var objectOptions: ScriptOptions = options
        objectOptions.includeDropIfExists = false
        var texts: [String: String] = [:]
        var tails: [String: String] = [:]
        var failed: Set<String> = []
        for object in schemas + order.leading + order.trailing + procedures {
            if object.kind == .schema {
                texts[object.id] = schemaScript(object, owner: owners[object.name] ?? "dbo",
                                                options: objectOptions)
            } else {
                do {
                    let node: ObjectExplorerNode = explorerNode(for: object, database: database)
                    let text: String = try await generator.script(node: node, action: .create,
                                                                  options: objectOptions)
                    if Self.isTable(object) {
                        let parts: (core: String, tail: String) = splitTableScript(text)
                        texts[object.id] = parts.core + "\n"
                        if !parts.tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            tails[object.id] = parts.tail
                        }
                    } else {
                        texts[object.id] = text + (text.unicodeScalars.last == "\n" ? "" : "\n") + "\n"
                    }
                } catch {
                    texts[object.id] = failureComment(object, error: error)
                    failed.insert(object.id)
                }
            }
            done += 1
            progress(Double(done) / Double(total), object.qualifiedName)
        }

        var out: String = ""
        if options.includeDescriptiveHeader {
            out += generationBanner(database: database, count: total)
        }

        let info: ServerInfo = await session.serverInfo
        if !info.isAzureSQLDatabase {
            out += "USE \(SQLIdentifier.quote(database))\nGO\n\n"
        }

        // MARK: drops, in the reverse of the order everything is created in

        if options.includeDropIfExists {
            out += Self.dropStatements(schemas: schemas,
                                       created: (order.leading + order.trailing + procedures)
                                           .filter { !failed.contains($0.id) },
                                       foreignKeys: dependencies.foreignKeys, options: options)
        }

        // MARK: schemas

        if !schemas.isEmpty {
            out += Self.banner("Schemas", options: options)
            for object in schemas { out += texts[object.id] ?? "" }
            out += "\n"
        }

        // MARK: tables, split into the CREATE TABLE batch and everything after it

        if !order.leading.isEmpty {
            let callsFunctions: Bool = order.leading.contains { !Self.isTable($0) }
            out += Self.banner(callsFunctions ? "Tables, and the functions they call" : "Tables",
                               options: options)
            for object in order.leading { out += texts[object.id] ?? "" }
        }

        let tailed: [ScriptableObject] = order.leading.filter { tails[$0.id] != nil }
        if !tailed.isEmpty {
            out += Self.banner("Keys, indexes, constraints and triggers", options: options)
            for object in tailed {
                if options.includeDescriptiveHeader {
                    let target: String = SQLIdentifier.quote(schema: object.schema,
                                                             name: object.name)
                    out += "/****** \(target) ******/\n"
                }
                out += (tails[object.id] ?? "") + "\n"
            }
        }

        // MARK: views and functions together, then procedures

        if !order.trailing.isEmpty {
            let hasViews: Bool = order.trailing.contains { $0.kind == .view }
            let hasFunctions: Bool = order.trailing.contains { $0.kind != .view }
            let title: String = !hasViews ? "Functions"
                : !hasFunctions ? "Views" : "Views and functions, in dependency order"
            out += Self.banner(title, options: options)
            for object in order.trailing { out += texts[object.id] ?? "" }
        }

        if !procedures.isEmpty {
            out += Self.banner("Stored procedures", options: options)
            for object in procedures { out += texts[object.id] ?? "" }
        }

        progress(1, "")
        return out
    }

    /// The block of DROPs that "Script DROP before CREATE" puts ahead of every CREATE. The
    /// foreign keys between the tables in `created` go first, so that no key, not even one
    /// of two tables that reference each other, holds a table up; then the objects in the
    /// reverse of the order they are created in, each before what it depends on; the
    /// schemas last, once their objects are gone.
    ///
    /// - Parameter created: the objects the script creates, in the order it creates them.
    public static func dropStatements(schemas: [ScriptableObject], created: [ScriptableObject],
                                      foreignKeys: [ScriptForeignKeyLink],
                                      options: ScriptOptions) -> String {
        var out: String = Self.banner("Drops, in reverse dependency order", options: options)
        let dropped: Set<String> = Set(created.filter(Self.isTable).map {
            "\($0.schema).\($0.name)"
        })
        for key in foreignKeys
        where dropped.contains("\(key.schema).\(key.table)")
            && dropped.contains("\(key.referencedSchema).\(key.referencedTable)") {
            let table: String = SQLIdentifier.quote(schema: key.schema, name: key.table)
            out += "IF OBJECT_ID(\(SQLIdentifier.literal(table)), N'U') IS NOT NULL\n"
                + "\tALTER TABLE \(table) DROP CONSTRAINT IF EXISTS \(SQLIdentifier.quote(key.name))\nGO\n"
        }
        for object in created.reversed() {
            let twoPart: String = SQLIdentifier.quote(schema: object.schema, name: object.name)
            let target: String = options.schemaQualify ? twoPart : SQLIdentifier.quote(object.name)
            switch object.kind {
            case .table, .externalTable:
                out += "DROP TABLE IF EXISTS \(twoPart)\nGO\n"
            case .view:
                out += "DROP VIEW IF EXISTS \(target)\nGO\n"
            case .storedProcedure:
                out += "DROP PROCEDURE IF EXISTS \(target)\nGO\n"
            default:
                out += "DROP FUNCTION IF EXISTS \(target)\nGO\n"
            }
        }
        for object in schemas.reversed() {
            out += "DROP SCHEMA IF EXISTS \(SQLIdentifier.quote(object.name))\nGO\n"
        }
        return out + "\n"
    }

    private static func isTable(_ object: ScriptableObject) -> Bool {
        object.kind == .table || object.kind == .externalTable
    }

    // MARK: - Ordering

    private func byName(_ items: [ScriptableObject]) -> [ScriptableObject] {
        Self.byName(items)
    }

    private static func byName(_ items: [ScriptableObject]) -> [ScriptableObject] {
        items.sorted { lhs, rhs in
            lhs.qualifiedName.localizedCaseInsensitiveCompare(rhs.qualifiedName) == .orderedAscending
        }
    }

    /// Depth-first topological sort over `dependencies` (referencing `schema.name`,
    /// lower-cased, to the names it references). Objects outside `items` are ignored, and
    /// a cycle leaves the objects involved in plain name order rather than looping forever.
    public static func ordered(_ items: [ScriptableObject],
                               dependencies: [String: Set<String>]) -> [ScriptableObject] {
        walk(items, from: [byName(items)], dependencies: dependencies).first ?? []
    }

    /// The order Generate Scripts creates tables, views and functions in, over the same
    /// kind of graph as `ordered`. `leading` holds every table, each after the tables its
    /// foreign keys reference and the functions it calls, with anything those need in
    /// turn; `trailing` holds the views and functions no table needs, in dependency order.
    /// The DROPs run the whole list backwards.
    public static func creationOrder(tables: [ScriptableObject], modules: [ScriptableObject],
                                     dependencies: [String: Set<String>])
        -> (leading: [ScriptableObject], trailing: [ScriptableObject]) {
        let parts = walk(tables + modules, from: [byName(tables), byName(modules)],
                         dependencies: dependencies)
        return (parts[0], parts[1])
    }

    /// Visits each group of `roots` in turn, depth first, and answers one list per group:
    /// the objects first reached from that group, each after what it depends on. The graph
    /// is keyed by lower-cased names, and a case-sensitive database can hold both dbo.V and
    /// dbo.v, so a key stands for every object with that name rather than the last one.
    private static func walk(_ items: [ScriptableObject], from roots: [[ScriptableObject]],
                             dependencies: [String: Set<String>]) -> [[ScriptableObject]] {
        var index: [String: [ScriptableObject]] = [:]
        for item in byName(items) { index[item.qualifiedName.lowercased(), default: []].append(item) }

        var visited: Set<String> = []
        var current: [ScriptableObject] = []

        func visit(_ object: ScriptableObject) {
            guard visited.insert(object.id).inserted else { return }
            let key: String = object.qualifiedName.lowercased()
            let referenced: [String] = dependencies[key].map { Array($0).sorted() } ?? []
            for other in referenced {
                for dependency in index[other] ?? [] { visit(dependency) }
            }
            current.append(object)
        }

        var groups: [[ScriptableObject]] = []
        for group in roots {
            for object in group { visit(object) }
            groups.append(current)
            current = []
        }
        return groups
    }

    // MARK: - Emitters

    private func schemaScript(_ object: ScriptableObject, owner: String,
                              options: ScriptOptions) -> String {
        let target: String = SQLIdentifier.quote(object.name)
        var out: String = ""
        if options.includeDescriptiveHeader {
            out += "/****** Object:  Schema \(target)    Script Date: \(timestamp()) ******/\n"
        }
        let create: String = "CREATE SCHEMA \(target) AUTHORIZATION \(SQLIdentifier.quote(owner))"
        if options.includeIfNotExists {
            // CREATE SCHEMA has to be the first statement in its batch, so the
            // existence guard can only be expressed through dynamic SQL.
            let inner: String = create.replacingOccurrences(of: "'", with: "''")
            out += "IF NOT EXISTS (SELECT * FROM sys.schemas WHERE name = "
                + "\(SQLIdentifier.literal(object.name)))\n"
                + "\tEXEC sys.sp_executesql N'\(inner)'\nGO\n"
        } else {
            out += create + "\nGO\n"
        }
        return out
    }

    private func failureComment(_ object: ScriptableObject, error: Error) -> String {
        let target: String = SQLIdentifier.quote(schema: object.schema, name: object.name)
        let reason: String = String(describing: error)
            .replacingOccurrences(of: "*/", with: "* /")
        return "/* Could not script \(object.kindTitle.lowercased()) \(target): \(reason) */\n\n"
    }

    private static func banner(_ title: String, options: ScriptOptions) -> String {
        guard options.includeDescriptiveHeader else { return "" }
        return "/****** \(title) ******/\n"
    }

    private func generationBanner(database: String, count: Int) -> String {
        var text: String = "/*\n"
        text += "    Generated script for \(SQLIdentifier.quote(database))\n"
        text += "    Objects: \(count)\n"
        text += "    Script date: \(timestamp())\n"
        text += "*/\n"
        return text
    }

    private func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: Date())
    }

    private func explorerNode(for object: ScriptableObject, database: String) -> ObjectExplorerNode {
        ObjectExplorerNode(id: "scriptbatch/\(database)/\(object.id)",
                           kind: object.kind,
                           label: object.name,
                           iconName: ScriptableObject.iconName(for: object.kind),
                           isExpandable: false,
                           database: database,
                           schema: object.schema,
                           name: object.name)
    }

    /// `ScriptGenerator` emits `CREATE TABLE … GO` first and then every ALTER/CREATE INDEX
    /// that belongs to the table. Splitting there lets all tables be created before any
    /// foreign key points at them.
    private func splitTableScript(_ text: String) -> (core: String, tail: String) {
        let lines: [Substring] = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let createIndex = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("CREATE TABLE")
        }) else {
            return (text, "")
        }
        var terminator: Int? = nil
        var cursor: Int = createIndex
        while cursor < lines.count {
            if lines[cursor].trimmingCharacters(in: .whitespaces).uppercased() == "GO" {
                terminator = cursor
                break
            }
            cursor += 1
        }
        guard let end = terminator else { return (text, "") }

        let core: String = lines[0...end].joined(separator: "\n") + "\n"
        var tail: String = lines[(end + 1)...].joined(separator: "\n")
        while tail.hasPrefix("\n") { tail.removeFirst() }
        if !tail.isEmpty, !tail.hasSuffix("\n") { tail += "\n" }
        return (core, tail)
    }

    // MARK: - Catalog access

    private func loadSchemas(database: String) async throws -> [ScriptableObject] {
        // schema_id 1..4 are dbo/guest/INFORMATION_SCHEMA/sys; 16384+ are the
        // fixed database role schemas. Neither is ever scripted.
        let sql: String = """
        SELECT s.name AS schema_name
        FROM sys.schemas AS s
        WHERE s.schema_id > 4 AND s.schema_id < 16384
        ORDER BY s.name
        """
        let result: TDSQueryResult = try await session.metadataQuery(sql, database: database)
        let rows: [[String: TDSValue]] = result.resultSets.first?.dictionaries() ?? []
        return rows.compactMap { row in
            let name: String = row.string("schema_name")
            guard !name.isEmpty else { return nil }
            return ScriptableObject(schema: "", name: name, kind: .schema)
        }
    }

    private func loadObjects(database: String) async throws -> [ScriptableObject] {
        let sql: String = """
        SELECT s.name AS schema_name, o.name AS object_name, RTRIM(o.type) AS object_type
        FROM sys.objects AS o
        JOIN sys.schemas AS s ON s.schema_id = o.schema_id
        WHERE o.is_ms_shipped = 0
          AND o.parent_object_id = 0
          AND o.type IN ('U', 'V', 'P', 'FN', 'IF', 'TF')
          AND s.name NOT IN (N'sys', N'INFORMATION_SCHEMA')
        ORDER BY o.type, s.name, o.name
        """
        let result: TDSQueryResult = try await session.metadataQuery(sql, database: database)
        let rows: [[String: TDSValue]] = result.resultSets.first?.dictionaries() ?? []
        return rows.compactMap { row in
            let name: String = row.string("object_name")
            guard !name.isEmpty else { return nil }
            guard let kind = ScriptBatchGenerator.kind(forObjectType: row.string("object_type"))
            else { return nil }
            return ScriptableObject(schema: row.string("schema_name"), name: name, kind: kind)
        }
    }

    private func schemaOwners(database: String) async throws -> [String: String] {
        let sql: String = """
        SELECT s.name AS schema_name, ISNULL(p.name, N'dbo') AS owner_name
        FROM sys.schemas AS s
        LEFT JOIN sys.database_principals AS p ON p.principal_id = s.principal_id
        WHERE s.schema_id > 4 AND s.schema_id < 16384
        """
        let result: TDSQueryResult = try await session.metadataQuery(sql, database: database)
        let rows: [[String: TDSValue]] = result.resultSets.first?.dictionaries() ?? []
        var owners: [String: String] = [:]
        for row in rows {
            owners[row.string("schema_name")] = row.string("owner_name", default: "dbo")
        }
        return owners
    }

    /// The graph `creationOrder` sorts by, referencing `schema.name` (lower-cased) ->
    /// what it needs in this database before it can be created, and the foreign keys the
    /// DROPs have to take away first. A scalar or multi-statement function only resolves
    /// the tables it reads when it runs, so only views, inline functions and schema-bound
    /// modules need theirs.
    private func dependencies(database: String) async throws -> ScriptDependencies {
        let sql: String = """
        SELECT SCHEMA_NAME(o.schema_id) AS referencing_schema, o.name AS referencing_name,
               SCHEMA_NAME(r.schema_id) AS referenced_schema, r.name AS referenced_name
        FROM sys.sql_expression_dependencies AS sed
        JOIN sys.objects AS o ON o.object_id = sed.referencing_id
        JOIN sys.objects AS r ON r.object_id = sed.referenced_id
        LEFT JOIN sys.sql_modules AS m ON m.object_id = o.object_id
        WHERE sed.referencing_class = 1
          AND sed.referenced_id IS NOT NULL
          AND sed.referenced_id <> sed.referencing_id
          AND sed.referenced_database_name IS NULL
          AND o.type IN ('V', 'P', 'FN', 'IF', 'TF')
          AND (r.type IN ('V', 'P', 'FN', 'IF', 'TF')
               OR (r.type = 'U' AND (o.type IN ('V', 'IF') OR m.is_schema_bound = 1)))
        UNION
        SELECT SCHEMA_NAME(t.schema_id), t.name, SCHEMA_NAME(r.schema_id), r.name
        FROM sys.sql_expression_dependencies AS sed
        JOIN sys.objects AS o ON o.object_id = sed.referencing_id
        JOIN sys.objects AS t
          ON t.object_id = CASE WHEN o.type = 'U' THEN o.object_id ELSE o.parent_object_id END
        JOIN sys.objects AS r ON r.object_id = sed.referenced_id
        WHERE sed.referencing_class = 1
          AND o.type IN ('U', 'C', 'D')
          AND t.type = 'U'
          AND r.type IN ('FN', 'IF', 'TF')
        UNION
        SELECT SCHEMA_NAME(c.schema_id), c.name, SCHEMA_NAME(p.schema_id), p.name
        FROM sys.foreign_keys AS fk
        JOIN sys.objects AS c ON c.object_id = fk.parent_object_id
        JOIN sys.objects AS p ON p.object_id = fk.referenced_object_id
        WHERE fk.parent_object_id <> fk.referenced_object_id;

        SELECT SCHEMA_NAME(c.schema_id) AS table_schema, c.name AS table_name,
               fk.name AS constraint_name,
               SCHEMA_NAME(p.schema_id) AS referenced_schema, p.name AS referenced_table
        FROM sys.foreign_keys AS fk
        JOIN sys.objects AS c ON c.object_id = fk.parent_object_id
        JOIN sys.objects AS p ON p.object_id = fk.referenced_object_id
        WHERE fk.parent_object_id <> fk.referenced_object_id
        ORDER BY table_schema, table_name, constraint_name;
        """
        let result: TDSQueryResult = try await session.metadataQuery(sql, database: database)
        var dependencies = ScriptDependencies()
        for row in result.resultSets.first?.dictionaries() ?? [] {
            let from: String = "\(row.string("referencing_schema")).\(row.string("referencing_name"))"
            let to: String = "\(row.string("referenced_schema")).\(row.string("referenced_name"))"
            dependencies.graph[from.lowercased(), default: []].insert(to.lowercased())
        }
        if result.resultSets.count > 1 {
            dependencies.foreignKeys = result.resultSets[1].dictionaries().map { row in
                ScriptForeignKeyLink(schema: row.string("table_schema"),
                                     table: row.string("table_name"),
                                     name: row.string("constraint_name"),
                                     referencedSchema: row.string("referenced_schema"),
                                     referencedTable: row.string("referenced_table"))
            }
        }
        return dependencies
    }

    private static func kind(forObjectType type: String) -> ObjectNodeKind? {
        switch type.trimmingCharacters(in: .whitespaces).uppercased() {
        case "U": return .table
        case "V": return .view
        case "P": return .storedProcedure
        case "FN": return .scalarFunction
        case "IF", "TF": return .tableValuedFunction
        case "AF": return .aggregateFunction
        default: return nil
        }
    }
}

/// What `ScriptBatchGenerator.dependencies(database:)` reads from the catalog.
private struct ScriptDependencies {
    var graph: [String: Set<String>] = [:]
    var foreignKeys: [ScriptForeignKeyLink] = []
}

/// A foreign key from one table to another, by the names the catalog gives them.
public struct ScriptForeignKeyLink: Sendable, Hashable {
    public var schema: String
    public var table: String
    public var name: String
    public var referencedSchema: String
    public var referencedTable: String

    public init(schema: String, table: String, name: String, referencedSchema: String,
                referencedTable: String) {
        self.schema = schema
        self.table = table
        self.name = name
        self.referencedSchema = referencedSchema
        self.referencedTable = referencedTable
    }
}
