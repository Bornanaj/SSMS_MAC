import Foundation
import TDSKit

/// One source column and where it lands in the target table.
public struct ImportColumnMapping: Sendable, Hashable, Identifiable {
    public var id: Int { sourceIndex }
    public var sourceIndex: Int
    public var sourceName: String
    public var targetName: String
    public var sqlType: String
    public var isNullable: Bool
    public var include: Bool

    public init(sourceIndex: Int, sourceName: String, targetName: String,
                sqlType: String, isNullable: Bool, include: Bool = true) {
        self.sourceIndex = sourceIndex
        self.sourceName = sourceName
        self.targetName = targetName
        self.sqlType = sqlType
        self.isNullable = isNullable
        self.include = include
    }
}

/// What the import wizard shows before anything is written to the server.
public struct ImportPreview: Sendable {
    public var detectedDelimiter: String
    public var hasHeaderRow: Bool
    public var columns: [ImportColumnMapping]
    public var sampleRows: [[String]]
    public var estimatedRowCount: Int
    /// The encoding the file was read with, detected or chosen. The import reads the file
    /// the same way, so the rows it loads are the rows the preview showed.
    public var encoding: FlatFileEncoding
    public var encodingName: String { encoding.name }

    public init(detectedDelimiter: String, hasHeaderRow: Bool, columns: [ImportColumnMapping],
                sampleRows: [[String]], estimatedRowCount: Int, encoding: FlatFileEncoding) {
        self.detectedDelimiter = detectedDelimiter
        self.hasHeaderRow = hasHeaderRow
        self.columns = columns
        self.sampleRows = sampleRows
        self.estimatedRowCount = estimatedRowCount
        self.encoding = encoding
    }
}

/// A text encoding a flat file can be read with: the one detection picks, or the one chosen
/// when that guess is wrong.
public enum FlatFileEncoding: String, CaseIterable, Sendable, Hashable, Identifiable {
    case utf8 = "UTF-8"
    case utf16LittleEndian = "UTF-16 LE"
    case utf16BigEndian = "UTF-16 BE"
    case windows1252 = "Windows-1252"
    case windows1256 = "Windows-1256"
    case windows1250 = "Windows-1250"
    case windows1251 = "Windows-1251"
    case windows1253 = "Windows-1253"
    case windows1254 = "Windows-1254"
    case isoLatin1 = "ISO-8859-1"

    public var id: String { rawValue }

    /// What the preview reports and tdscli's --encoding takes.
    public var name: String { rawValue }

    /// The name with the languages it is for, as the wizard lists it.
    public var displayName: String {
        switch self {
        case .windows1252: return "Windows-1252 (Western European)"
        case .windows1256: return "Windows-1256 (Arabic, Persian)"
        case .windows1250: return "Windows-1250 (Central European)"
        case .windows1251: return "Windows-1251 (Cyrillic)"
        case .windows1253: return "Windows-1253 (Greek)"
        case .windows1254: return "Windows-1254 (Turkish)"
        case .isoLatin1: return "ISO-8859-1 (Latin-1)"
        case .utf8, .utf16LittleEndian, .utf16BigEndian: return rawValue
        }
    }

    /// A name as it is typed on a command line: any case, with or without the dashes and
    /// spaces, and a Windows code page by its number (1256, cp1256). UTF-16 alone is
    /// little-endian, as Windows writes it.
    public init?(name: String) {
        func key(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        var typed = key(name)
        if typed.hasPrefix("cp") { typed = "windows" + typed.dropFirst(2) }
        if !typed.isEmpty, typed.allSatisfy(\.isNumber) { typed = "windows" + typed }
        switch typed {
        case "utf16", "unicode": self = .utf16LittleEndian
        case "latin1": self = .isoLatin1
        default:
            guard let match = FlatFileEncoding.allCases.first(where: { key($0.rawValue) == typed }) else {
                return nil
            }
            self = match
        }
    }

    /// The text of `data` in this encoding, or nil when the bytes are not text in it. A byte
    /// order mark of this encoding is not part of the text.
    func decode(_ data: Data) -> String? {
        switch self {
        case .utf8:
            return String(data: data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data,
                          encoding: .utf8)
        case .utf16LittleEndian:
            return String(data: data.starts(with: [0xFF, 0xFE]) ? data.dropFirst(2) : data,
                          encoding: .utf16LittleEndian)
        case .utf16BigEndian:
            return String(data: data.starts(with: [0xFE, 0xFF]) ? data.dropFirst(2) : data,
                          encoding: .utf16BigEndian)
        case .windows1256: return Windows1256.decode(data)
        case .windows1252: return String(data: data, encoding: .windowsCP1252)
        case .windows1250: return String(data: data, encoding: .windowsCP1250)
        case .windows1251: return String(data: data, encoding: .windowsCP1251)
        case .windows1253: return String(data: data, encoding: .windowsCP1253)
        case .windows1254: return String(data: data, encoding: .windowsCP1254)
        case .isoLatin1: return String(data: data, encoding: .isoLatin1)
        }
    }
}

/// Microsoft's code page 1256, written out rather than taken from Foundation. Apple's
/// Windows-1256 predates the eight letters Microsoft added for Persian and Urdu (0x8A ٹ,
/// 0x8F ڈ, 0x98 ک, 0x9A ڑ, 0x9F ں, 0xAA ھ, 0xC0 ہ, 0xFF ے), so `String(data:encoding:)`
/// refuses any text with ک in it, which is nearly every Persian file. Every byte has a
/// character here, so decoding never fails.
enum Windows1256 {
    /// The characters of 0x80…0xFF, as Microsoft's table (and iconv's CP1256) maps them;
    /// 0x00…0x7F are ASCII.
    static let upperHalf: [UInt16] = [
        0x20AC, 0x067E, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021,  // 0x80
        0x02C6, 0x2030, 0x0679, 0x2039, 0x0152, 0x0686, 0x0698, 0x0688,  // 0x88
        0x06AF, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,  // 0x90
        0x06A9, 0x2122, 0x0691, 0x203A, 0x0153, 0x200C, 0x200D, 0x06BA,  // 0x98
        0x00A0, 0x060C, 0x00A2, 0x00A3, 0x00A4, 0x00A5, 0x00A6, 0x00A7,  // 0xA0
        0x00A8, 0x00A9, 0x06BE, 0x00AB, 0x00AC, 0x00AD, 0x00AE, 0x00AF,  // 0xA8
        0x00B0, 0x00B1, 0x00B2, 0x00B3, 0x00B4, 0x00B5, 0x00B6, 0x00B7,  // 0xB0
        0x00B8, 0x00B9, 0x061B, 0x00BB, 0x00BC, 0x00BD, 0x00BE, 0x061F,  // 0xB8
        0x06C1, 0x0621, 0x0622, 0x0623, 0x0624, 0x0625, 0x0626, 0x0627,  // 0xC0
        0x0628, 0x0629, 0x062A, 0x062B, 0x062C, 0x062D, 0x062E, 0x062F,  // 0xC8
        0x0630, 0x0631, 0x0632, 0x0633, 0x0634, 0x0635, 0x0636, 0x00D7,  // 0xD0
        0x0637, 0x0638, 0x0639, 0x063A, 0x0640, 0x0641, 0x0642, 0x0643,  // 0xD8
        0x00E0, 0x0644, 0x00E2, 0x0645, 0x0646, 0x0647, 0x0648, 0x00E7,  // 0xE0
        0x00E8, 0x00E9, 0x00EA, 0x00EB, 0x0649, 0x064A, 0x00EE, 0x00EF,  // 0xE8
        0x064B, 0x064C, 0x064D, 0x064E, 0x00F4, 0x064F, 0x0650, 0x00F7,  // 0xF0
        0x0651, 0x00F9, 0x0652, 0x00FB, 0x00FC, 0x200E, 0x200F, 0x06D2   // 0xF8
    ]

    static func character(_ byte: UInt8) -> UInt16 {
        byte < 0x80 ? UInt16(byte) : upperHalf[Int(byte) - 0x80]
    }

    static func decode(_ data: Data) -> String {
        var units: [UInt16] = []
        units.reserveCapacity(data.count)
        for byte in data { units.append(character(byte)) }
        return String(decoding: units, as: UTF16.self)
    }
}

/// The "Import Flat File" wizard: sniff the file, propose a table, then load it.
public struct FlatFileImporter: Sendable {

    private let session: SQLServerSession

    public init(session: SQLServerSession) {
        self.session = session
    }

    // MARK: - Preview

    /// `encoding` reads the file with that encoding instead of the detected one.
    public func preview(url: URL, sampleRows: Int = 100,
                        encoding: FlatFileEncoding? = nil) throws -> ImportPreview {
        let (text, usedEncoding) = try FlatFileImporter.decode(Data(contentsOf: url), encoding: encoding)
        let delimiter = FlatFileImporter.sniffDelimiter(in: text)
        var rows = CSVParser.parse(text, delimiter: Character(delimiter), limit: sampleRows + 1)
        guard !rows.isEmpty else {
            throw SQLServerError.unsupportedOperation("The file is empty or could not be parsed.")
        }

        let hasHeader = FlatFileImporter.looksLikeHeader(rows[0], following: Array(rows.dropFirst()))
        let header = hasHeader ? rows.removeFirst() : []
        let columnCount = rows.map(\.count).max() ?? header.count

        var mappings: [ImportColumnMapping] = []
        for index in 0..<columnCount {
            let sourceName = index < header.count && !header[index].isEmpty
                ? header[index]
                : "Column \(index + 1)"
            let samples = rows.compactMap { index < $0.count ? $0[index] : nil }
            let inferred = FlatFileImporter.inferType(samples)
            mappings.append(ImportColumnMapping(
                sourceIndex: index,
                sourceName: sourceName,
                targetName: FlatFileImporter.sanitiseColumnName(sourceName),
                sqlType: inferred.type,
                isNullable: inferred.nullable
            ))
        }

        // A bytes-per-row estimate is good enough for a progress bar. The parser stops at
        // the sample limit, so fewer rows than that means the whole file was read and the
        // count is exact.
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let byteCount = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        let parsedRows = rows.count + (hasHeader ? 1 : 0)
        let estimated = FlatFileImporter.estimateRowCount(fileBytes: byteCount,
                                                          header: header,
                                                          sampledRows: rows,
                                                          delimiter: delimiter,
                                                          sampleIsComplete: parsedRows < sampleRows + 1)

        return ImportPreview(detectedDelimiter: delimiter,
                             hasHeaderRow: hasHeader,
                             columns: mappings,
                             sampleRows: Array(rows.prefix(sampleRows)),
                             estimatedRowCount: estimated,
                             encoding: usedEncoding)
    }

    /// The file size divided by the average size of the sampled rows. Exact when the
    /// sample already holds the whole file. Quoting and CRLF line endings are not counted,
    /// so a file of quoted fields is slightly over-estimated, which is fine for a progress bar.
    public static func estimateRowCount(fileBytes: Int, header: [String], sampledRows: [[String]],
                                        delimiter: String, sampleIsComplete: Bool) -> Int {
        if sampleIsComplete || sampledRows.isEmpty { return sampledRows.count }
        func bytes(_ row: [String]) -> Int {
            row.reduce(0) { $0 + $1.utf8.count } + max(row.count - 1, 0) * delimiter.utf8.count + 1
        }
        let headerBytes = header.isEmpty ? 0 : bytes(header)
        let sampleBytes = sampledRows.reduce(0) { $0 + bytes($1) }
        guard sampleBytes > 0, fileBytes > headerBytes else { return sampledRows.count }
        let perRow = Double(sampleBytes) / Double(sampledRows.count)
        return max(sampledRows.count, Int(Double(fileBytes - headerBytes) / perRow))
    }

    // MARK: - Scripting and loading

    public func createTableScript(database: String, schema: String, table: String,
                                  mappings: [ImportColumnMapping]) -> String {
        let included = mappings.filter(\.include)
        let columns = included.map { mapping in
            "\t\(SQLIdentifier.quote(mapping.targetName)) \(mapping.sqlType) "
                + (mapping.isNullable ? "NULL" : "NOT NULL")
        }.joined(separator: ",\n")
        return "CREATE TABLE \(SQLIdentifier.quote(schema: schema, name: table)) (\n\(columns)\n);\n"
    }

    /// The file is read with `encoding`, or else with the encoding the preview used, never
    /// detected afresh: an encoding chosen for the preview holds for the import too.
    @discardableResult
    public func importFile(url: URL, database: String, schema: String, table: String,
                           preview: ImportPreview, encoding: FlatFileEncoding? = nil,
                           createTable: Bool, truncateFirst: Bool,
                           batchSize: Int = 500,
                           progress: @escaping @Sendable (Double, Int) -> Void) async throws -> Int {
        let (text, _) = try FlatFileImporter.decode(Data(contentsOf: url),
                                                    encoding: encoding ?? preview.encoding)
        var rows = CSVParser.parse(text, delimiter: Character(preview.detectedDelimiter), limit: 0)
        if preview.hasHeaderRow, !rows.isEmpty { rows.removeFirst() }

        let included = preview.columns.filter(\.include)
        guard !included.isEmpty else {
            throw SQLServerError.unsupportedOperation("No columns were selected for import.")
        }

        let connection = try await session.openConnection(database: database)
        defer { Task { try? await connection.close() } }

        let target = SQLIdentifier.quote(schema: schema, name: table)
        if createTable {
            _ = try await connection.query(
                createTableScript(database: database, schema: schema, table: table,
                                  mappings: preview.columns))
        }
        if truncateFirst {
            _ = try await connection.query("TRUNCATE TABLE \(target);")
        }

        let columnList = included.map { SQLIdentifier.quote($0.targetName) }.joined(separator: ", ")
        let effectiveBatch = max(1, min(batchSize, 1000))
        var imported = 0
        var index = 0
        // One date pattern per column, chosen from every row of the file.
        let dateFormats = included.map { mapping -> String? in
            guard Self.isDateType(mapping.sqlType.lowercased()) else { return nil }
            return FlatFileImporter.dateFormat(for: rows.map {
                mapping.sourceIndex < $0.count ? $0[mapping.sourceIndex] : ""
            })
        }

        while index < rows.count {
            let end = min(index + effectiveBatch, rows.count)
            var tuples: [String] = []
            tuples.reserveCapacity(end - index)

            for (offset, row) in rows[index..<end].enumerated() {
                let values = try zip(included, dateFormats).map { mapping, dateFormat -> String in
                    let raw = mapping.sourceIndex < row.count ? row[mapping.sourceIndex] : ""
                    do {
                        return try FlatFileImporter.literal(raw, sqlType: mapping.sqlType,
                                                            nullable: mapping.isNullable, dateFormat: dateFormat)
                    } catch {
                        // 1-based file line, counting the header row the user can see.
                        let line = index + offset + 1 + (preview.hasHeaderRow ? 1 : 0)
                        throw SQLServerError.unsupportedOperation(
                            "Line \(line), column \(mapping.sourceName): \(error)")
                    }
                }
                tuples.append("(" + values.joined(separator: ", ") + ")")
            }

            let statement = "INSERT INTO \(target) (\(columnList)) VALUES\n"
                + tuples.joined(separator: ",\n") + ";"
            _ = try await connection.query(statement)

            imported += end - index
            index = end
            progress(Double(imported) / Double(max(rows.count, 1)), imported)
        }

        return imported
    }

    // MARK: - File reading

    /// The file's text and the name of the encoding it was read with. `encoding` reads it
    /// with that one, whatever detection would say.
    public static func readText(at url: URL,
                                encoding: FlatFileEncoding? = nil) throws -> (text: String, encodingName: String) {
        let (text, usedEncoding) = try decode(Data(contentsOf: url), encoding: encoding)
        return (text, usedEncoding.name)
    }

    /// `data` as text, and the encoding that read it.
    ///
    /// A chosen `encoding` is used as it is: bytes that are not text in it are an error, not
    /// a reason to try another, because that would import something other than what was
    /// chosen. Otherwise a byte order mark decides; then UTF-8, when the bytes are valid
    /// UTF-8; then Windows-1256 or Windows-1252, as `legacyEncoding(of:)` judges; and
    /// ISO-8859-1 for a file holding a byte Windows-1252 leaves undefined.
    public static func decode(_ data: Data,
                              encoding: FlatFileEncoding? = nil) throws -> (text: String, encoding: FlatFileEncoding) {
        if let encoding {
            guard let text = encoding.decode(data) else {
                throw SQLServerError.unsupportedOperation(
                    "The file is not \(encoding.name) text. Choose another encoding.")
            }
            return (text, encoding)
        }
        if data.starts(with: [0xFF, 0xFE]), let text = FlatFileEncoding.utf16LittleEndian.decode(data) {
            return (text, .utf16LittleEndian)
        }
        if data.starts(with: [0xFE, 0xFF]), let text = FlatFileEncoding.utf16BigEndian.decode(data) {
            return (text, .utf16BigEndian)
        }
        if let text = FlatFileEncoding.utf8.decode(data) { return (text, .utf8) }
        let legacy = legacyEncoding(of: data)
        if let text = legacy.decode(data) { return (text, legacy) }
        if let text = FlatFileEncoding.isoLatin1.decode(data) { return (text, .isoLatin1) }
        throw SQLServerError.unsupportedOperation("The file's text encoding could not be determined.")
    }

    /// Windows-1256 or Windows-1252, for bytes that are neither UTF-8 nor marked by a byte
    /// order mark: what Excel saves as "CSV (Comma delimited)" on Persian or Arabic Windows,
    /// and on Western European Windows.
    ///
    /// Both code pages give almost every byte a character, so trying one rules nothing out;
    /// what the bytes above 0x7F spell decides instead. Arabic script in 1256 is written in
    /// nothing but those bytes, so its words are runs of them standing between spaces, digits
    /// and punctuation. Western European text in 1252 uses them for an accented letter inside
    /// an ASCII word: Müller, año, garçon. Each maximal run of bytes above 0x7F counts once:
    ///
    /// - for 1256 when no ASCII letter touches it, every byte in it is Arabic script in 1256
    ///   (a letter, a vowel mark, tatweel, ZWNJ, ZWJ, a direction mark, Arabic punctuation,
    ///   or the « » that Persian quotes with) and at least two of them are letters;
    /// - for 1252 when an ASCII letter touches it and every byte in it is a letter in 1252.
    ///
    /// 1256 needs more runs than 1252; a tie, including a file with neither, stays 1252 as
    /// before. The bytes 1252 leaves undefined (0x81 پ, 0x8D چ, 0x90 گ, 0x9D ZWNJ in 1256)
    /// need no rule of their own: they sit inside Persian words. Any other code page, or a
    /// file this misjudges, is read by choosing its encoding.
    static func legacyEncoding(of data: Data) -> FlatFileEncoding {
        func isASCIILetter(_ byte: UInt8) -> Bool {
            (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
        }
        /// Š Œ Ž š œ ž Ÿ ƒ ª µ º, and À to ÿ except × and ÷.
        func isWindows1252Letter(_ byte: UInt8) -> Bool {
            switch byte {
            case 0x83, 0x8A, 0x8C, 0x8E, 0x9A, 0x9C, 0x9E, 0x9F, 0xAA, 0xB5, 0xBA: return true
            case 0xC0...0xFF: return byte != 0xD7 && byte != 0xF7
            default: return false
            }
        }

        var arabicWords = 0
        var latinWords = 0
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var index = 0
            while index < bytes.count {
                guard bytes[index] >= 0x80 else {
                    index += 1
                    continue
                }
                let start = index
                var letters = 0
                var arabicScript = true
                var latinLetters = true
                while index < bytes.count, bytes[index] >= 0x80 {
                    let character = Windows1256.character(bytes[index])
                    switch character {
                    case 0x00AB, 0x00BB, 0x060C, 0x061B, 0x061F, 0x0640, 0x064B...0x0652, 0x200C...0x200F:
                        break
                    case 0x0621...0x06FF:
                        letters += 1
                    default:
                        arabicScript = false
                    }
                    if !isWindows1252Letter(bytes[index]) { latinLetters = false }
                    index += 1
                }
                let touchesLetter = (start > 0 && isASCIILetter(bytes[start - 1]))
                    || (index < bytes.count && isASCIILetter(bytes[index]))
                if touchesLetter {
                    if latinLetters { latinWords += 1 }
                } else if arabicScript && letters >= 2 {
                    arabicWords += 1
                }
            }
        }
        return arabicWords > latinWords ? .windows1256 : .windows1252
    }

    /// Pick the delimiter that yields the most consistent field count across sample lines.
    public static func sniffDelimiter(in text: String) -> String {
        let candidates = [",", ";", "\t", "|"]
        let lines = text.unicodeScalars
            .split(separator: "\n", maxSplits: 20, omittingEmptySubsequences: true)
            .prefix(20)
            .map { String(String.UnicodeScalarView($0)) }
        guard !lines.isEmpty else { return "," }

        var best = ","
        var bestScore = -1.0
        for candidate in candidates {
            let counts = lines.map { line -> Int in
                CSVParser.parse(line, delimiter: Character(candidate), limit: 1).first?.count ?? 0
            }
            guard let first = counts.first, first > 1 else { continue }
            let consistent = counts.filter { $0 == first }.count
            // Prefer consistency, then a higher field count as the tie-break.
            let score = Double(consistent) / Double(counts.count) * 100 + Double(first)
            if score > bestScore {
                bestScore = score
                best = candidate
            }
        }
        return best
    }

    /// A first row is a header when it is all non-numeric and the rows below are not.
    public static func looksLikeHeader(_ first: [String], following rows: [[String]]) -> Bool {
        guard !first.isEmpty else { return false }
        let firstLooksTextual = first.allSatisfy { field in
            let trimmed = field.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && Double(trimmed) == nil
        }
        guard firstLooksTextual else { return false }
        guard let sample = rows.first else { return true }
        // If the following row is also entirely textual we still assume a header,
        // because that is by far the more common shape for exported files.
        return sample.count == first.count
    }

    public static func sanitiseColumnName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Column" }
        let cleaned = trimmed.map { character -> Character in
            character.isLetter || character.isNumber || character == "_" ? character : "_"
        }
        var result = String(cleaned)
        if let first = result.first, first.isNumber { result = "_" + result }
        return String(result.prefix(128))
    }

    // MARK: - Type inference

    public static func inferType(_ samples: [String]) -> (type: String, nullable: Bool) {
        let values = samples.map { $0.trimmingCharacters(in: .whitespaces) }
        let nonEmpty = values.filter { !$0.isEmpty && $0.uppercased() != "NULL" }
        let nullable = nonEmpty.count != values.count

        guard !nonEmpty.isEmpty else { return ("nvarchar(255)", true) }

        if nonEmpty.allSatisfy({ ["0", "1", "true", "false"].contains($0.lowercased()) }) {
            return ("bit", nullable)
        }
        // "02134" is a postal code or an account number, not the number 2134: a leading
        // zero in front of more digits means the column is text that must keep its zeros.
        let keepsLeadingZeros = nonEmpty.contains { isZeroPadded($0) }
        if !keepsLeadingZeros {
            if nonEmpty.allSatisfy({ Int32($0) != nil }) { return ("int", nullable) }
            if nonEmpty.allSatisfy({ Int64($0) != nil }) { return ("bigint", nullable) }
            if nonEmpty.allSatisfy({ isDecimal($0) }) {
                let (precision, scale) = decimalShape(nonEmpty)
                return ("decimal(\(precision),\(scale))", nullable)
            }
        }
        if nonEmpty.allSatisfy({ UUID(uuidString: $0) != nil }) {
            return ("uniqueidentifier", nullable)
        }
        if nonEmpty.allSatisfy({ looksLikeDate($0) }) { return ("date", nullable) }
        if nonEmpty.allSatisfy({ looksLikeDateTime($0) }) { return ("datetime2(3)", nullable) }

        let longest = nonEmpty.map(\.count).max() ?? 0
        switch longest {
        case 0...50: return ("nvarchar(50)", nullable)
        case 51...100: return ("nvarchar(100)", nullable)
        case 101...255: return ("nvarchar(255)", nullable)
        case 256...4000: return ("nvarchar(4000)", nullable)
        default: return ("nvarchar(max)", nullable)
        }
    }

    private static func isDecimal(_ value: String) -> Bool {
        guard Double(value) != nil else { return false }
        let body = value.hasPrefix("-") || value.hasPrefix("+") ? String(value.dropFirst()) : value
        return body.allSatisfy { $0.isNumber || $0 == "." } && body.filter { $0 == "." }.count <= 1
    }

    /// "0123", "-007": a zero followed by another digit. "0" and "0.5" are plain numbers.
    private static func isZeroPadded(_ value: String) -> Bool {
        let body = value.hasPrefix("-") || value.hasPrefix("+") ? String(value.dropFirst()) : value
        guard body.hasPrefix("0"), body.count > 1 else { return false }
        let second = body[body.index(after: body.startIndex)]
        return second.isNumber
    }

    private static func decimalShape(_ values: [String]) -> (precision: Int, scale: Int) {
        var maxIntegerDigits = 1
        var maxScale = 0
        for value in values {
            let body = value.hasPrefix("-") || value.hasPrefix("+") ? String(value.dropFirst()) : value
            let parts = body.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
            maxIntegerDigits = max(maxIntegerDigits, parts.first?.count ?? 1)
            if parts.count > 1 { maxScale = max(maxScale, parts[1].count) }
        }
        let precision = min(38, maxIntegerDigits + maxScale)
        return (max(precision, 1), min(maxScale, precision))
    }

    /// The patterns inference accepts, in the order it tries them. `literal` reads dates with
    /// the same ones, so a value is sent the way it was understood.
    private static let datePatterns = ["yyyy-MM-dd", "yyyy/MM/dd", "MM/dd/yyyy", "dd/MM/yyyy", "dd.MM.yyyy"]
    private static let dateTimePatterns = ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm",
                                           "MM/dd/yyyy HH:mm:ss", "yyyy-MM-dd HH:mm:ss.SSS"]

    private static func looksLikeDate(_ value: String) -> Bool {
        matches(value, patterns: datePatterns)
    }

    private static func looksLikeDateTime(_ value: String) -> Bool {
        matches(value, patterns: dateTimePatterns)
    }

    private static func isDateType(_ loweredType: String) -> Bool {
        loweredType.hasPrefix("date") || loweredType.hasPrefix("smalldatetime")
    }

    /// The pattern a whole column of dates is read with: the first, in inference's order, that
    /// fits every value. One value at a time, 03/04/2024 would be read month first even in a
    /// column whose 25/12/2024 shows the day comes first. nil when no single pattern fits.
    public static func dateFormat(for values: [String]) -> String? {
        let patterns = datePatterns + dateTimePatterns
        // A value no pattern reads (31/04/2024) is sent as written whatever is chosen, so it
        // has no say in the choice.
        let readable = values.map { $0.trimmingCharacters(in: .whitespaces) }.filter { value in
            patterns.contains { neutralDate(value, pattern: $0) != nil }
        }
        guard !readable.isEmpty else { return nil }
        return patterns.first { pattern in
            readable.allSatisfy { neutralDate($0, pattern: pattern) != nil }
        }
    }

    /// `value` read strictly with `pattern` (its own separators, a four-digit year, one or two
    /// digits in the other fields, a real calendar date) and written as a literal the server
    /// reads the same under every language and DATEFORMAT: 'yyyyMMdd', or ISO 8601 with a T
    /// when there is a time. nil when the value does not fit: the formatter inference uses is
    /// lenient enough to read "01/05/24" as the year 1, and that text is better sent as written.
    static func neutralDate(_ value: String, pattern: String) -> String? {
        let text = Array(value.unicodeScalars)
        let format = Array(pattern.unicodeScalars)
        var fields: [Unicode.Scalar: String] = [:]
        var position = 0
        var index = 0
        while index < format.count {
            let symbol = format[index]
            if symbol == "'" {
                // A quoted literal, such as the T between the date and the time.
                index += 1
                while index < format.count, format[index] != "'" {
                    guard position < text.count, text[position] == format[index] else { return nil }
                    position += 1
                    index += 1
                }
                index += 1
            } else if symbol.properties.isAlphabetic {
                while index < format.count, format[index] == symbol { index += 1 }
                var digits = ""
                while position < text.count, ("0"..."9").contains(text[position]) {
                    digits.unicodeScalars.append(text[position])
                    position += 1
                }
                let widths = symbol == "y" ? 4...4 : (symbol == "S" ? 1...7 : 1...2)
                guard widths.contains(digits.count) else { return nil }
                fields[symbol] = digits
            } else {
                guard position < text.count, text[position] == symbol else { return nil }
                position += 1
                index += 1
            }
        }
        guard position == text.count, let year = fields["y"].flatMap({ Int($0) }),
              let month = fields["M"].flatMap({ Int($0) }), let day = fields["d"].flatMap({ Int($0) }),
              year >= 1, (1...12).contains(month) else { return nil }
        let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        guard (1...days).contains(day) else { return nil }
        guard let hour = fields["H"].flatMap({ Int($0) }) else {
            return String(format: "'%04d%02d%02d'", year, month, day)
        }
        let minute = fields["m"].flatMap { Int($0) } ?? 0
        let second = fields["s"].flatMap { Int($0) } ?? 0
        guard hour < 24, minute < 60, second < 60 else { return nil }
        var stamp = String(format: "%04d-%02d-%02dT%02d:%02d:%02d", year, month, day, hour, minute, second)
        if let fraction = fields["S"] { stamp += "." + fraction }
        return "'\(stamp)'"
    }

    private static func matches(_ value: String, patterns: [String]) -> Bool {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for pattern in patterns {
            formatter.dateFormat = pattern
            if formatter.date(from: value) != nil { return true }
        }
        return false
    }

    /// Build the T-SQL literal for one field, letting the server do the final conversion.
    ///
    /// An empty cell is NULL when the column allows it and an empty string for a text
    /// column; for a NOT NULL number or date there is nothing it could honestly mean
    /// (`''` converts to 0 or 1900-01-01, or fails with Msg 8114), so it is an error.
    ///
    /// `dateFormat` is the column's pattern from `dateFormat(for:)`, tried before the others.
    public static func literal(_ raw: String, sqlType: String, nullable: Bool,
                               dateFormat: String? = nil) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespaces)
        let lowered = sqlType.lowercased()
        let isText = ["char", "varchar", "nchar", "nvarchar", "text", "ntext", "sysname"]
            .contains { lowered.hasPrefix($0) }
        if value.isEmpty || value.uppercased() == "NULL" {
            if nullable { return "NULL" }
            if isText { return "''" }
            throw SQLServerError.unsupportedOperation(
                "the cell is empty and the \(sqlType) column does not allow NULL")
        }
        if lowered == "bit" {
            let truthy = ["1", "true", "yes", "y", "t"].contains(value.lowercased())
            return truthy ? "1" : "0"
        }
        if lowered.hasPrefix("int") || lowered.hasPrefix("bigint") || lowered.hasPrefix("smallint")
            || lowered.hasPrefix("tinyint") || lowered.hasPrefix("decimal")
            || lowered.hasPrefix("numeric") || lowered.hasPrefix("float") || lowered.hasPrefix("real") {
            // A stray non-numeric value that slipped past inference is reported, not
            // silently turned into NULL.
            guard Double(value) != nil else {
                throw SQLServerError.unsupportedOperation(
                    "'\(value)' is not a \(sqlType) value")
            }
            return value
        }
        // As written, a date is read by the login's DATEFORMAT, so 25/12/2024 failed on a
        // us_english login (Msg 241) although inference had called the column a date.
        if isDateType(lowered) {
            for pattern in (dateFormat.map { [$0] } ?? []) + datePatterns + dateTimePatterns {
                if let neutral = neutralDate(value, pattern: pattern) { return neutral }
            }
        }
        return SQLIdentifier.literal(value)
    }
}

/// RFC 4180 CSV reader that keeps quoted fields containing delimiters and newlines intact.
///
/// It walks unicode scalars rather than `Character`s on purpose: Swift treats CRLF as a
/// single grapheme cluster, so a Character-based scan silently fails to split rows in
/// files written with Windows line endings.
public enum CSVParser {

    /// `limit` of 0 means "read every row".
    public static func parse(_ text: String, delimiter: Character, limit: Int) -> [[String]] {
        let separator = delimiter.unicodeScalars.first ?? ","
        let quote: Unicode.Scalar = "\""
        let carriageReturn: Unicode.Scalar = "\r"
        let newline: Unicode.Scalar = "\n"

        var rows: [[String]] = []
        var field = String.UnicodeScalarView()
        var row: [String] = []
        var inQuotes = false
        // A line with nothing on it is not a record, though a quoted empty field ("") is. The
        // blank line many files end with would otherwise import as a row of NULLs, or stop a
        // NOT NULL column halfway through the file.
        var lineHasQuote = false

        let scalars = Array(text.unicodeScalars)
        var index = 0
        let count = scalars.count

        while index < count {
            let scalar = scalars[index]

            if inQuotes {
                if scalar == quote {
                    if index + 1 < count, scalars[index + 1] == quote {
                        field.append(quote)
                        index += 2
                        continue
                    }
                    inQuotes = false
                    index += 1
                    continue
                }
                field.append(scalar)
                index += 1
                continue
            }

            switch scalar {
            case quote:
                inQuotes = true
                lineHasQuote = true
                index += 1
            case separator:
                row.append(String(field))
                field = String.UnicodeScalarView()
                index += 1
            case carriageReturn:
                index += 1
            case newline:
                if !field.isEmpty || !row.isEmpty || lineHasQuote {
                    row.append(String(field))
                    rows.append(row)
                }
                field = String.UnicodeScalarView()
                row = []
                lineHasQuote = false
                index += 1
                if limit > 0 && rows.count >= limit { return rows }
            default:
                field.append(scalar)
                index += 1
            }
        }

        if !field.isEmpty || !row.isEmpty || lineHasQuote {
            row.append(String(field))
            rows.append(row)
        }
        return rows
    }
}
