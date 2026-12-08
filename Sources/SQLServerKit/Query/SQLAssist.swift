import Foundation

/// Editing assists modelled on SQL Prompt: expanding a wildcard into the real column
/// list, naming aliases, and completing a JOIN from the foreign key that already
/// describes the relationship.
public enum SQLAssist {

    // MARK: - Wildcard expansion

    public struct Expansion: Sendable {
        public var text: String
        /// Where the caret should land afterwards.
        public var caret: Int
        public var expandedCount: Int
    }

    /// Replace `*` and `alias.*` in the statement containing `offset` with the columns
    /// those wildcards stand for. Returns nil when there is nothing to expand or the
    /// tables in scope are not in the catalog.
    public static func expandWildcards(script: String, offset: Int,
                                       catalog: IntelliSenseCatalog) -> Expansion? {
        let lexer = TSQLLexer()
        let tokens = lexer.tokenize(script)
        let significant = tokens.filter {
            $0.kind != .whitespace && $0.kind != .lineComment && $0.kind != .blockComment
        }
        guard !significant.isEmpty else { return nil }

        let statement = statementRange(significant, containing: offset)
        let context = IntelliSenseContext.analyse(tokens: tokens, offset: offset)

        // Only wildcards in a select list, never COUNT(*) and never a multiplication.
        var replacements: [(range: NSRange, text: String)] = []
        for index in statement {
            let token = significant[index]
            guard token.kind == .op, token.text == "*" else { continue }
            guard isSelectListWildcard(significant, at: index, in: statement) else { continue }

            var qualifier: String?
            var start = token.start
            if index >= 2, significant[index - 1].kind == .punctuation,
               significant[index - 1].text == "." {
                let candidate = significant[index - 2]
                if candidate.kind == .identifier || candidate.kind == .quotedIdentifier {
                    qualifier = IntelliSenseCatalog.unquote(candidate.text)
                    // dbo.Customers.* is replaced whole, schema and all.
                    var first = index - 2
                    while first >= 2, significant[first - 1].kind == .punctuation,
                          significant[first - 1].text == ".",
                          LocalSources.isName(significant[first - 2]) {
                        first -= 2
                    }
                    start = significant[first].start
                }
            }

            // The tables of the query the wildcard belongs to, which is not always the
            // query the caret is in: the ones its own SELECT names outside parentheses.
            // Not a subquery's, not the outer query's, not an INSERT's target and not
            // another UNION branch's.
            guard let select = (statement.lowerBound..<index).last(where: {
                significant[$0].kind == .keyword && significant[$0].text.uppercased() == "SELECT"
            }) else { continue }
            let query = select..<queryEnd(significant, after: select, in: statement)
            let inScope = IntelliSenseContext.parseSources(significant, in: query,
                                                           definitions: context.localDefinitions)
                .filter { $0.path.isEmpty }
            let sources = qualifier.map { name in
                inScope.filter {
                    $0.alias?.caseInsensitiveCompare(name) == .orderedSame
                        || $0.table.caseInsensitiveCompare(name) == .orderedSame
                }
            } ?? inScope
            guard !sources.isEmpty else { continue }
            // All or nothing: a CTE, a derived table or another database's table has no
            // columns here, and expanding the rest would silently drop its columns.
            let allKnown = sources.allSatisfy { source in
                let inThisDatabase = source.database
                    .map { $0.caseInsensitiveCompare(catalog.database) == .orderedSame } ?? true
                guard source.local == nil, inThisDatabase,
                      let object = catalog.object(named: source.table, schema: source.schema)
                else { return false }
                return !object.columns.isEmpty
            }
            guard allKnown else { continue }

            let needsQualifier = inScope.count > 1
            var columns: [String] = []
            for source in sources {
                guard let object = catalog.object(named: source.table, schema: source.schema)
                else { continue }
                let prefix = needsQualifier
                    ? (source.alias ?? source.table).map { String($0) }.joined() + "."
                    : ""
                for column in object.columns {
                    let name = SQLIdentifier.isRegular(column.name)
                        ? column.name
                        : SQLIdentifier.quote(column.name)
                    columns.append(prefix + name)
                }
            }
            guard !columns.isEmpty else { continue }

            let end = token.start + token.length
            replacements.append((NSRange(location: start, length: end - start),
                                 columns.joined(separator: ", ")))
        }

        guard !replacements.isEmpty else { return nil }

        // Apply back to front so earlier offsets stay valid.
        let text = script as NSString
        let result = NSMutableString(string: text)
        var caret = offset
        for replacement in replacements.sorted(by: { $0.range.location > $1.range.location }) {
            result.replaceCharacters(in: replacement.range, with: replacement.text)
            if replacement.range.location < caret {
                caret += (replacement.text as NSString).length - replacement.range.length
            }
        }
        return Expansion(text: result as String, caret: caret, expandedCount: replacements.count)
    }

    private static func isSelectListWildcard(_ tokens: [TSQLToken], at index: Int,
                                             in statement: Range<Int>) -> Bool {
        // A wildcard belongs to a select list when the nearest clause keyword before it
        // is SELECT, and it is not the argument of a function call.
        if index > 0, tokens[index - 1].kind == .punctuation, tokens[index - 1].text == "(" {
            return false
        }
        var cursor = index - 1
        while cursor >= statement.lowerBound {
            let token = tokens[cursor]
            let upper = token.text.uppercased()
            if token.kind == .keyword || token.kind == .identifier {
                if upper == "SELECT" { return true }
                if ["FROM", "WHERE", "GROUP", "ORDER", "HAVING", "SET", "VALUES",
                    "INSERT", "UPDATE", "DELETE", "JOIN", "ON"].contains(upper) {
                    return false
                }
            }
            // A preceding operand means this is multiplication, not a wildcard.
            if token.kind == .number { return false }
            if token.kind == .punctuation, token.text == ")" { return false }
            cursor -= 1
        }
        return false
    }

    /// Where the query whose SELECT is at `select` ends: at the next UNION, EXCEPT or
    /// INTERSECT branch of its own level, at the parenthesis that closes it, or with
    /// the statement.
    private static func queryEnd(_ tokens: [TSQLToken], after select: Int,
                                 in statement: Range<Int>) -> Int {
        var depth = 0
        for cursor in (select + 1)..<statement.upperBound {
            let token = tokens[cursor]
            if token.kind == .punctuation {
                if token.text == "(" { depth += 1 }
                if token.text == ")" {
                    if depth == 0 { return cursor }
                    depth -= 1
                }
            } else if depth == 0, token.kind == .keyword,
                      ["UNION", "EXCEPT", "INTERSECT"].contains(token.text.uppercased()) {
                return cursor
            }
        }
        return statement.upperBound
    }

    private static func statementRange(_ tokens: [TSQLToken], containing offset: Int) -> Range<Int> {
        var index = 0
        for (position, token) in tokens.enumerated() {
            if token.start + token.length <= offset { index = position }
        }
        return TSQLStatements.range(of: tokens, containing: index)
    }

    // MARK: - Aliases

    /// Initials for a CamelCase or under_scored name, falling back to the leading
    /// letters, and made unique against the aliases already in the statement.
    public static func suggestedAlias(for table: String, existing: Set<String>) -> String {
        let bare = IntelliSenseCatalog.unquote(table)
        let characters = Array(bare)
        let boundaries = CompletionMatcher.wordBoundaries(characters)
        var candidate = String(boundaries.compactMap { index -> Character? in
            let character = characters[index]
            return character.isLetter ? Character(character.lowercased()) : nil
        })
        if candidate.isEmpty {
            // No initial is a letter ([1402]), and an alias has to start with one.
            candidate = "t"
        }
        if candidate.count > 4 { candidate = String(candidate.prefix(4)) }

        var taken = Set(existing.map { $0.lowercased() })
        // Initials can spell a keyword (AppSettings, OrderNotes, IssueStatus give as, on,
        // is), which cannot stand bare as an alias: it is numbered like a clash instead.
        if !SQLIdentifier.isRegular(candidate) { taken.insert(candidate) }
        guard taken.contains(candidate) else { return candidate }
        var suffix = 2
        while taken.contains("\(candidate)\(suffix)") { suffix += 1 }
        return "\(candidate)\(suffix)"
    }

    /// The aliases already used in the statement around `offset`.
    public static func aliasesInScope(script: String, offset: Int) -> Set<String> {
        let lexer = TSQLLexer()
        let context = IntelliSenseContext.analyse(tokens: lexer.tokenize(script), offset: offset)
        var result = Set<String>()
        for source in context.sources {
            if let alias = source.alias { result.insert(alias) }
            result.insert(source.table)
        }
        return result
    }

    // MARK: - JOIN conditions

    public struct JoinSuggestion: Sendable, Hashable, Identifiable {
        public var id: String { condition }
        public var condition: String
        public var constraintName: String
        public var detail: String
    }

    /// ON conditions implied by the foreign keys between the table being joined and the
    /// tables already in scope.
    public static func joinConditions(script: String, offset: Int,
                                      joining table: String, alias: String?,
                                      catalog: IntelliSenseCatalog) -> [JoinSuggestion] {
        let lexer = TSQLLexer()
        let context = IntelliSenseContext.analyse(tokens: lexer.tokenize(script), offset: offset)
        let target = IntelliSenseCatalog.unquote(table)
        let targetPrefix = alias ?? target

        // An ON names only the tables joined before its own: in `a JOIN b ON | JOIN c`,
        // c is not in scope yet, and a condition on it would not bind.
        func isJoined(_ source: IntelliSenseContext.Source) -> Bool {
            source.table.caseInsensitiveCompare(target) == .orderedSame
                && (source.alias ?? source.table).caseInsensitiveCompare(targetPrefix) == .orderedSame
        }
        let joined = context.joinOwner.flatMap { isJoined($0) ? $0 : nil }
            ?? context.sources.last(where: isJoined)
        let partners = joined.map { joined in context.sources.filter { $0.start < joined.start } }
            ?? context.sources

        var suggestions: [JoinSuggestion] = []
        for source in partners {
            let other = source.table
            guard other.caseInsensitiveCompare(target) != .orderedSame else { continue }
            let otherPrefix = source.alias ?? other

            for relationship in catalog.relationships(between: target, and: other) {
                let targetIsParent = relationship.parentTable
                    .caseInsensitiveCompare(target) == .orderedSame
                let targetColumns = targetIsParent
                    ? relationship.parentColumns : relationship.referencedColumns
                let otherColumns = targetIsParent
                    ? relationship.referencedColumns : relationship.parentColumns
                guard targetColumns.count == otherColumns.count, !targetColumns.isEmpty else {
                    continue
                }

                let clauses = zip(targetColumns, otherColumns).map { target, other in
                    "\(targetPrefix).\(target) = \(otherPrefix).\(other)"
                }
                suggestions.append(JoinSuggestion(
                    condition: clauses.joined(separator: " AND "),
                    constraintName: relationship.name,
                    detail: "\(relationship.parentTable) -> \(relationship.referencedTable)"))
            }
        }
        return suggestions
    }
}
