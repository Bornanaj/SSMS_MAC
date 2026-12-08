import Foundation

/// Token-driven T-SQL pretty printer.
///
/// It reflows clauses and indentation but never rewrites the inside of a string
/// literal, comment or bracketed identifier, so formatting is always safe to run.
public struct SQLFormatter: Sendable {

    public struct Style: Sendable {
        public enum Case: String, Sendable, CaseIterable { case upper, lower, preserve }

        public var keywordCase: Case
        public var indentWidth: Int
        public var alignColumns: Bool
        public var maxLineLength: Int

        public init() {
            keywordCase = .upper
            indentWidth = 4
            alignColumns = true
            maxLineLength = 110
        }
    }

    private let style: Style
    private let lexer = TSQLLexer()

    public init(style: Style = Style()) {
        self.style = style
    }

    /// Clauses that start a new line at the current statement's indentation.
    private static let majorClauses: Set<String> = [
        "SELECT", "FROM", "WHERE", "GROUP", "HAVING", "ORDER", "UNION", "EXCEPT", "INTERSECT",
        "INSERT", "UPDATE", "DELETE", "MERGE", "VALUES", "SET", "INTO", "OUTPUT", "OPTION",
        "DECLARE", "BEGIN", "END", "IF", "ELSE", "WHILE", "RETURN", "EXEC", "EXECUTE",
        "CREATE", "ALTER", "DROP", "TRUNCATE", "WITH", "GO", "PRINT", "RAISERROR", "THROW",
        "COMMIT", "ROLLBACK", "SAVE", "USE", "GRANT", "REVOKE", "DENY"
    ]

    /// Join keywords that also begin a line, handled before `majorClauses` so that
    /// `LEFT OUTER JOIN` stays on one line.
    private static let joinStarters: Set<String> = [
        "JOIN", "INNER", "LEFT", "RIGHT", "FULL", "CROSS", "OUTER", "APPLY"
    ]

    /// Continuation keywords that get one extra level of indent.
    private static let continuations: Set<String> = ["ON", "AND", "OR", "WHEN", "THEN", "ELSE"]

    public func format(_ sql: String) -> String {
        let tokens = lexer.tokenize(sql)
        var output = ""
        var indent = 0
        var parenDepth = 0
        var atLineStart = true
        var previous: TSQLToken?
        var pendingBlankLines = 0
        var inSelectList = false

        // Ends the line, dropping the spaces left at its end. Only the line breaks the
        // formatter writes pass here; one inside a string literal, a comment or a
        // bracketed name is part of that token and keeps every space before it.
        func endLine() {
            while output.hasSuffix(" ") { output.removeLast() }
            output += "\n"
        }

        // Emits the line break only; callers write the indentation themselves so it
        // never ends up applied twice.
        func newline() {
            guard !atLineStart else { return }
            endLine()
            atLineStart = true
        }

        func indentLine(extra: Int = 0) {
            output += String(repeating: " ", count: max(0, (indent + extra) * style.indentWidth))
        }

        func emit(_ text: String, spaceBefore: Bool = true) {
            if atLineStart {
                output += text
                atLineStart = false
                return
            }
            if spaceBefore, let last = output.last, last != " ", last != "(", last != "\n" {
                output += " "
            }
            output += text
        }

        var index = 0
        while index < tokens.count {
            let token = tokens[index]

            switch token.kind {
            case .whitespace:
                // Preserve at most one blank line between statements. Counted in
                // scalars: a Windows "\r\n" is one Character, never equal to "\n".
                let newlines = token.text.unicodeScalars.filter { $0 == "\n" }.count
                if newlines >= 2 { pendingBlankLines = 1 }
                index += 1
                continue

            case .lineComment, .blockComment:
                if pendingBlankLines > 0 { endLine(); pendingBlankLines = 0 }
                newline()
                indentLine()
                output += token.text
                endLine()
                atLineStart = true
                index += 1
                previous = token
                continue

            default:
                break
            }

            let upper = token.text.uppercased()
            let isWord = token.kind == .keyword || token.kind == .identifier
                || token.kind == .dataType || token.kind == .builtInFunction

            if pendingBlankLines > 0 {
                newline()
                endLine()
                indentLine()
                atLineStart = true
                pendingBlankLines = 0
            }

            if isWord, upper == "GO" {
                newline()
                var separator = "GO"
                // `GO 5` repeats the batch; the count has to stay on the GO line, or the
                // batch splitter hands "5" to the next batch as T-SQL. A number on the
                // next line is not a count, so the look stops at any line break, CRLF too.
                var look = index + 1
                while look < tokens.count, tokens[look].kind == .whitespace,
                      !tokens[look].text.unicodeScalars.contains("\n") {
                    look += 1
                }
                if look < tokens.count, tokens[look].kind == .number {
                    separator += " " + tokens[look].text
                    index = look
                }
                output += separator
                endLine()
                atLineStart = true
                indent = 0
                parenDepth = 0
                inSelectList = false
                index += 1
                previous = token
                continue
            }

            if isWord, parenDepth == 0, SQLFormatter.joinStarters.contains(upper),
               !(previous.map { SQLFormatter.joinStarters.contains($0.text.uppercased()) } ?? false) {
                inSelectList = false
                newline()
                indentLine()
                emit(cased(token, after: previous, next: index + 1 < tokens.count ? tokens[index + 1] : nil,
                             following: SQLFormatter.significant(after: index, in: tokens)), spaceBefore: false)
                index += 1
                previous = token
                continue
            }

            if isWord, parenDepth == 0, SQLFormatter.majorClauses.contains(upper) {
                if upper == "END" { indent = max(0, indent - 1) }
                newline()
                indentLine()
                emit(cased(token, after: previous, next: index + 1 < tokens.count ? tokens[index + 1] : nil,
                             following: SQLFormatter.significant(after: index, in: tokens)), spaceBefore: false)
                if upper == "BEGIN" { indent += 1 }
                inSelectList = (upper == "SELECT")
                index += 1
                previous = token
                continue
            }

            if isWord, SQLFormatter.continuations.contains(upper), parenDepth == 0 {
                newline()
                indentLine(extra: 1)
                emit(cased(token, after: previous, next: index + 1 < tokens.count ? tokens[index + 1] : nil,
                             following: SQLFormatter.significant(after: index, in: tokens)), spaceBefore: false)
                index += 1
                previous = token
                continue
            }

            if token.kind == .punctuation {
                switch token.text {
                case "(":
                    parenDepth += 1
                    emit("(", spaceBefore: shouldSpaceBeforeParen(previous))
                case ")":
                    parenDepth = max(0, parenDepth - 1)
                    emit(")", spaceBefore: false)
                case ",":
                    output += ","
                    atLineStart = false
                    if parenDepth == 0 && inSelectList && style.alignColumns {
                        newline()
                        indentLine(extra: 1)
                    }
                case ";":
                    emit(";", spaceBefore: false)
                    newline()
                    inSelectList = false
                default:
                    emit(token.text, spaceBefore: false)
                }
                index += 1
                previous = token
                continue
            }

            if token.kind == .op {
                // `t.*` stays together: the star after a qualifier is part of the name.
                emit(token.text, spaceBefore: token.text != "." && previous?.text != ".")
                index += 1
                previous = token
                continue
            }

            // A dot binds tightly on both sides: schema.table.column
            let tightLeft = previous?.kind == .punctuation && previous?.text == "."
                || previous?.kind == .op && previous?.text == "."
            emit(cased(token, after: previous, next: index + 1 < tokens.count ? tokens[index + 1] : nil,
                             following: SQLFormatter.significant(after: index, in: tokens)), spaceBefore: !tightLeft)
            index += 1
            previous = token
        }

        return output.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }

    /// The first token after `index` that is not whitespace or a comment.
    static func significant(after index: Int, in tokens: [TSQLToken]) -> TSQLToken? {
        var look = index + 1
        while look < tokens.count {
            switch tokens[look].kind {
            case .whitespace, .lineComment, .blockComment: look += 1
            default: return tokens[look]
            }
        }
        return nil
    }

    /// Where an unreserved word that could be a name (`TSQLKeywords.contextual`) is
    /// certainly a keyword, judged from its neighbours: `PARTITION BY`, `INCLUDE (…)`,
    /// `OUTPUT inserted.*`, `@p int OUTPUT`, `RETURNS int`, `AFTER INSERT`,
    /// `OFFSET 10 ROWS FETCH NEXT 5 ROWS ONLY`, `NEXT VALUE FOR`, `CREATE LOGIN`,
    /// `ADD MEMBER`, `WITH PASSWORD`. Anywhere else it may be a column called Rows,
    /// Partition or Password, and keeps its case.
    static func isKeywordPosition(_ word: String, previous: TSQLToken?,
                                  following: TSQLToken?) -> Bool {
        let before = previous?.text.uppercased() ?? ""
        let after = following?.text.uppercased() ?? ""
        let countBefore = previous?.kind == .number || previous?.kind == .variable
        let countAfter = following?.kind == .number || following?.kind == .variable
        let defines = before == "CREATE" || before == "ALTER" || before == "DROP"
        switch word {
        case "PARTITION": return after == "BY" || defines
        case "INCLUDE", "CONCAT": return after == "("
        case "OUTPUT", "OUT":
            // OUTPUT inserted.*, or a parameter's direction: @p int OUTPUT, @x OUT.
            return after == "INSERTED" || after == "DELETED" || previous?.kind == .variable
                || previous?.kind == .dataType || before == ")"
        case "RETURNS": return following?.kind == .dataType || following?.kind == .variable || after == "TABLE"
        case "AFTER": return after == "INSERT" || after == "UPDATE" || after == "DELETE"
        case "OFFSET": return countAfter
        case "FAST": return countAfter
        case "NEXT": return before == "FETCH" || after == "VALUE"
        case "FIRST", "LAST": return before == "FETCH"
        case "ROWS": return countBefore || after == "BETWEEN" || after == "ONLY" || after == "UNBOUNDED"
            || after == "CURRENT"
        case "RANGE": return after == "BETWEEN" || after == "UNBOUNDED" || after == "CURRENT"
            || after == "LEFT" || after == "RIGHT"
        case "ONLY": return before == "ROWS" || before == "ROW"
        case "NULLS": return before == "IGNORE" || before == "RESPECT"
        case "SEQUENCE", "LOGIN", "ROLE": return defines
        case "CACHE": return countAfter || before == "NO"
        case "MEMBER": return before == "ADD" || before == "DROP"
        case "PASSWORD": return before == "WITH"
        case "MASKED", "ENCRYPTED": return after == "WITH"
        case "PERIOD": return after == "FOR"
        case "GENERATED": return after == "ALWAYS"
        case "ALWAYS": return before == "GENERATED"
        case "HIDDEN": return before == "START" || before == "END"
        case "ENCRYPTION": return before == "WITH" || after == "BY"
        case "CONNECT", "CONTROL", "TAKE": return before == "GRANT" || before == "DENY" || before == "REVOKE"
        case "OWNERSHIP": return before == "TAKE"
        case "DEFINITION": return before == "VIEW"
        default: return false
        }
    }

    private func shouldSpaceBeforeParen(_ previous: TSQLToken?) -> Bool {
        guard let previous else { return false }
        switch previous.kind {
        case .builtInFunction, .identifier, .quotedIdentifier: return false
        case .punctuation: return previous.text == ","
        default: return true
        }
    }

    /// Only words that are certainly keywords change case. The lexer classifies by word
    /// list, so a column called `Date`, `Year`, `Key` or `Count` lexes as a type or a
    /// function; re-casing it breaks the query under a case-sensitive collation.
    private func cased(_ token: TSQLToken, after previous: TSQLToken?, next: TSQLToken?,
                       following: TSQLToken?) -> String {
        // After a dot the word is always a schema, table or column name.
        if let previous, previous.text == ".",
           previous.kind == .punctuation || previous.kind == .op {
            return token.text
        }
        switch token.kind {
        case .keyword:
            // Owner, Login, First, Rows… are keywords only in some places and column
            // names in others. A name's case is what the result column and a FOR JSON
            // key are called, and what a case-sensitive collation matches, so the words
            // T-SQL does not reserve are re-cased only where they are certainly keywords.
            let upper = token.text.uppercased()
            guard !TSQLKeywords.contextual.contains(upper)
                    || SQLFormatter.isKeywordPosition(upper, previous: previous, following: following)
            else { return token.text }
        case .builtInFunction:
            // A function is only a function when it is called.
            guard next?.text == "(" else { return token.text }
        case .dataType:
            // A type name follows AS, an opening parenthesis or a variable, or opens its
            // own length: `CAST(x AS int)`, `CONVERT(date, x)`, `DECLARE @d datetime`,
            // `varchar(50)`. Anywhere else it is more likely a column called Date.
            let previousWord = previous?.text.uppercased()
            let introduces = previousWord == "AS" || previousWord == "("
                || previous?.kind == .variable || next?.text == "("
            guard introduces else { return token.text }
        default:
            return token.text
        }
        switch style.keywordCase {
        case .upper: return token.text.uppercased()
        case .lower: return token.text.lowercased()
        case .preserve: return token.text
        }
    }
}
