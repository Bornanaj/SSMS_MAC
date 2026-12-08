import Foundation
import TDSKit

/// The backups to restore, in order: a full backup, optionally the differential based on it,
/// then contiguous log backups.
public struct RestoreChain: Sendable, Hashable {
    public var full: BackupSetInfo
    public var differential: BackupSetInfo?
    public var logs: [BackupSetInfo]
    /// Stop the last log at this time (point-in-time restore).
    public var stopAt: Date?
    public var notes: [String] = []

    public init(full: BackupSetInfo, differential: BackupSetInfo?, logs: [BackupSetInfo], stopAt: Date? = nil) {
        self.full = full
        self.differential = differential
        self.logs = logs
        self.stopAt = stopAt
    }

    public var steps: [BackupSetInfo] {
        var steps: [BackupSetInfo] = [full]
        if let differential { steps.append(differential) }
        steps.append(contentsOf: logs)
        return steps
    }

    /// The earliest time a point-in-time restore can stop at: the end of the base backup.
    public var earliestTime: Date? { (differential ?? full).finished }

    /// The latest time the chain reaches.
    public var latestTime: Date? {
        guard let last = logs.last else { return (differential ?? full).finished }
        return last.lastValidRestoreTime ?? last.finished
    }

    /// The time the restored database will reflect.
    public var restoredTime: Date? { stopAt ?? latestTime }
}

public enum RestoreChainError: Error, CustomStringConvertible, Equatable {
    case noFullBackup
    case noBaseForDifferential
    case brokenLogChain(after: Date?)
    case pointInTimeTooEarly(Date?)
    case pointInTimeNotCovered(latest: Date?)
    case unsupported(String)

    public var description: String {
        switch self {
        case .noFullBackup:
            return "There is no full backup to start the restore from."
        case .noBaseForDifferential:
            return "The full backup this differential is based on was not found."
        case .brokenLogChain(let after):
            let when = after.map { " after \(ServerTime.display($0))" } ?? ""
            return "The log backup chain is broken\(when): a log backup is missing."
        case .pointInTimeTooEarly(let earliest):
            let when = earliest.map { ServerTime.display($0) } ?? "the first backup"
            return "That point in time is earlier than \(when), the earliest the backups can restore to."
        case .pointInTimeNotCovered(let latest):
            let when = latest.map { ServerTime.display($0) } ?? "the last backup"
            return "The log backups only reach \(when)."
        case .unsupported(let message):
            return message
        }
    }
}

/// Picks the backups for a restore, by the LSN rules SQL Server applies when it restores them.
public enum RestoreChainBuilder {

    /// The chain that ends with `target`: the backup the user picked in the list.
    public static func chain(ending target: BackupSetInfo,
                             in sets: [BackupSetInfo]) -> Result<RestoreChain, RestoreChainError> {
        if target.isNullDevice {
            return .failure(.unsupported("This backup was written to the NUL device; there is no file to restore from."))
        }
        if target.isFull { return .success(RestoreChain(full: target, differential: nil, logs: [])) }
        if target.isDifferential {
            guard let full = base(of: target, in: sets) else { return .failure(.noBaseForDifferential) }
            return .success(RestoreChain(full: full, differential: target, logs: []))
        }
        guard target.isLog else { return .failure(.unsupported("File and partial backups are restored from Transact-SQL.")) }
        var lastError: RestoreChainError = .noFullBackup
        for candidate in baseCandidates(before: target.lastLSN, notAfter: target.finished, in: sets) {
            switch logs(from: candidate.base, through: target, in: sets) {
            case .success(let logs):
                return .success(RestoreChain(full: candidate.full, differential: candidate.differential, logs: logs))
            case .failure(let error):
                lastError = error
            }
        }
        return .failure(lastError)
    }

    /// The chain that restores to `time`, or to the latest point the backups reach when nil.
    public static func chain(pointInTime time: Date?,
                             in sets: [BackupSetInfo]) -> Result<RestoreChain, RestoreChainError> {
        let fulls: [BackupSetInfo] = sets.filter { $0.isFull && $0.deviceType != 7 && !$0.isNullDevice }
            .sorted { ($0.finished ?? .distantPast) > ($1.finished ?? .distantPast) }
        guard !fulls.isEmpty else { return .failure(.noFullBackup) }
        let usable: [BackupSetInfo] = time.map { cutoff in
            fulls.filter { ($0.finished ?? .distantFuture) <= cutoff }
        } ?? fulls
        guard !usable.isEmpty else {
            return .failure(.pointInTimeTooEarly(fulls.last?.finished))
        }
        var lastError: RestoreChainError = .noFullBackup
        // The latest chain that gets furthest while stopping short of later log backups, kept in
        // case no other base reaches them.
        var partial: RestoreChain?
        for full in usable {
            var bases: [(BackupSetInfo, BackupSetInfo?)] = []
            if let differential = newestDifferential(for: full, notAfter: time, in: sets) {
                bases.append((differential, differential))
            }
            bases.append((full, nil))
            for (base, differential) in bases {
                switch logsCovering(time, from: base, in: sets) {
                case .success(let found):
                    var chain = RestoreChain(full: full, differential: differential, logs: found.logs)
                    if let time, let latest = chain.latestTime, time < latest, !found.logs.isEmpty {
                        chain.stopAt = time
                    }
                    if let time, found.logs.isEmpty, let finished = base.finished, time > finished.addingTimeInterval(1) {
                        chain.notes.append("No log backups follow; the database is restored to "
                                           + "\(ServerTime.display(finished)).")
                    }
                    guard found.missesLaterLogs else { return .success(chain) }
                    // An older full backup, on the fork the database is on now, may still reach them.
                    let end = chain.steps.last?.finished ?? .distantPast
                    if partial == nil || end > (partial?.steps.last?.finished ?? .distantPast) {
                        let restoredTo = chain.latestTime ?? end
                        chain.notes.append("A log backup after \(ServerTime.display(end)) is missing, so the later "
                                           + "log backups cannot be applied; the database is restored to "
                                           + "\(ServerTime.display(restoredTo)).")
                        partial = chain
                    }
                case .failure(let error):
                    lastError = error
                }
            }
        }
        if let partial { return .success(partial) }
        return .failure(lastError)
    }

    // MARK: - Pieces

    /// The full backup a differential is based on.
    static func base(of differential: BackupSetInfo, in sets: [BackupSetInfo]) -> BackupSetInfo? {
        let fulls = sets.filter { $0.isFull && !$0.isNullDevice && $0.checkpointLSN == differential.databaseBackupLSN }
        return fulls.first { !$0.isCopyOnly } ?? fulls.first
    }

    static func newestDifferential(for full: BackupSetInfo, notAfter time: Date?,
                                   in sets: [BackupSetInfo]) -> BackupSetInfo? {
        guard !full.isCopyOnly else { return nil }
        // Another tool's virtual-device differential is never chosen: the logs from the full cover it.
        return sets.filter { set in
            set.isDifferential && !set.isNullDevice && set.deviceType != 7 && set.databaseBackupLSN == full.checkpointLSN
                && (time.map { (set.finished ?? .distantFuture) <= $0 } ?? true)
        }.max { ($0.finished ?? .distantPast) < ($1.finished ?? .distantPast) }
    }

    struct BaseCandidate {
        var full: BackupSetInfo
        var differential: BackupSetInfo?
        var base: BackupSetInfo { differential ?? full }
    }

    /// Bases a log chain could start from, newest first, each differential before its full.
    static func baseCandidates(before lsn: LSN, notAfter time: Date?, in sets: [BackupSetInfo]) -> [BaseCandidate] {
        let fulls: [BackupSetInfo] = sets.filter {
            $0.isFull && $0.deviceType != 7 && !$0.isNullDevice && $0.lastLSN <= lsn
        }.sorted { $0.lastLSN > $1.lastLSN }
        var candidates: [BaseCandidate] = []
        for full in fulls {
            let differentials: [BackupSetInfo] = full.isCopyOnly ? [] : sets.filter {
                $0.isDifferential && !$0.isNullDevice && $0.deviceType != 7 && $0.databaseBackupLSN == full.checkpointLSN
                    && $0.lastLSN <= lsn
            }.sorted { $0.lastLSN > $1.lastLSN }
            for differential in differentials {
                candidates.append(BaseCandidate(full: full, differential: differential))
            }
            candidates.append(BaseCandidate(full: full, differential: nil))
        }
        return candidates
    }

    /// Logs that can take part in a chain: not copy-only, not from another tool's virtual
    /// device, and not written to NUL.
    static func regularLogs(_ sets: [BackupSetInfo]) -> [BackupSetInfo] {
        sets.filter { $0.isLog && !$0.isCopyOnly && $0.deviceType != 7 && !$0.isNullDevice }
    }

    /// Whether the full or differential backup `set` can be followed by `log`, which covers its
    /// last LSN: the log starts or ends on the recovery fork the backup was taken on. A full
    /// backup taken on a fork that a restore WITH RECOVERY later abandoned can have the same
    /// LSNs as the new fork's logs without being followed by them. Backups without fork IDs are
    /// not checked.
    static func isOnFork(_ log: BackupSetInfo, of set: BackupSetInfo) -> Bool {
        guard !set.lastRecoveryForkID.isEmpty, !log.firstRecoveryForkID.isEmpty else { return true }
        return log.firstRecoveryForkID == set.lastRecoveryForkID || log.lastRecoveryForkID == set.lastRecoveryForkID
    }

    /// Every log a restore from `base` can go on to, in the order they are reached, with the log
    /// before each on its path. The first logs cover the base's last LSN; each later one starts
    /// where the one before it ends. After a restore WITH RECOVERY two logs continue from the
    /// same LSN, the last one taken before it on the abandoned fork and the first one taken after
    /// it, and both are followed; callers pick by where each leads. Every log is reached once,
    /// so empty log backups (first LSN = last LSN) cannot loop.
    static func reachableLogs(from base: BackupSetInfo,
                              in pool: [BackupSetInfo]) -> (logs: [BackupSetInfo], previous: [Int: BackupSetInfo]) {
        let byFirstLSN = Dictionary(grouping: pool, by: \.firstLSN)
        var reached: [BackupSetInfo] = pool.filter {
            $0.firstLSN <= base.lastLSN && $0.lastLSN > base.lastLSN && isOnFork($0, of: base)
        }
        var seen = Set(reached.map(\.id))
        var previous: [Int: BackupSetInfo] = [:]
        var index = 0
        while index < reached.count {
            let current = reached[index]
            index += 1
            for next in byFirstLSN[current.lastLSN] ?? [] where !seen.contains(next.id) {
                seen.insert(next.id)
                previous[next.id] = current
                reached.append(next)
            }
        }
        return (reached, previous)
    }

    /// The logs from the first one after the base up to and including `log`.
    static func path(to log: BackupSetInfo, previous: [Int: BackupSetInfo]) -> [BackupSetInfo] {
        var path: [BackupSetInfo] = [log]
        while let before = previous[path[path.count - 1].id] { path.append(before) }
        return path.reversed()
    }

    /// Contiguous logs from `base` up to and including `target`, on the forks that lead to it.
    static func logs(from base: BackupSetInfo, through target: BackupSetInfo,
                     in sets: [BackupSetInfo]) -> Result<[BackupSetInfo], RestoreChainError> {
        var pool = regularLogs(sets)
        if target.isCopyOnly { pool.append(target) }
        let reach = reachableLogs(from: base, in: pool)
        if reach.logs.contains(where: { $0.id == target.id }) {
            return .success(path(to: target, previous: reach.previous))
        }
        let last = reach.logs.filter { $0.lastLSN < target.lastLSN }.max { $0.lastLSN < $1.lastLSN }
        return .failure(.brokenLogChain(after: (last ?? base).finished))
    }

    /// Contiguous logs from `base` until one reaches `time`, or to the newest log they reach when
    /// `time` is nil. A latest chain also says whether newer log backups exist that it cannot reach.
    static func logsCovering(_ time: Date?, from base: BackupSetInfo, in sets: [BackupSetInfo])
        -> Result<(logs: [BackupSetInfo], missesLaterLogs: Bool), RestoreChainError> {
        if let time, let finished = base.finished, time <= finished { return .success(([], false)) }
        let pool = regularLogs(sets)
        let reach = reachableLogs(from: base, in: pool)
        func end(_ log: BackupSetInfo) -> Date { log.lastValidRestoreTime ?? log.finished ?? .distantPast }
        func finished(_ set: BackupSetInfo) -> Date { set.finished ?? .distantPast }
        guard let time else {
            // The newest log the base leads to; on the fork the database is on now when it was
            // restored WITH RECOVERY, since the abandoned fork's logs are all older. msdb keeps
            // whole seconds, and a tail is often taken in the same second as the log before it,
            // so the later LSN breaks a tie.
            guard let last = reach.logs.max(by: { (finished($0), $0.lastLSN) < (finished($1), $1.lastLSN) }) else {
                return .success(([], pool.contains { finished($0) > finished(base) }))
            }
            return .success((path(to: last, previous: reach.previous), pool.contains { finished($0) > finished(last) }))
        }
        // The abandoned fork's logs end before the restore that left it and the new fork's after
        // it, so the log that reaches `time` first is on the fork that was live at that time.
        if let covering = reach.logs.filter({ end($0) >= time })
            .min(by: { (end($0), $0.lastLSN) < (end($1), $1.lastLSN) }) {
            return .success((path(to: covering, previous: reach.previous), false))
        }
        guard let furthest = reach.logs.max(by: { (end($0), $0.lastLSN) < (end($1), $1.lastLSN) }) else {
            let later = pool.contains { finished($0) > finished(base) }
            return later ? .failure(.brokenLogChain(after: base.finished)) : .success(([], false))
        }
        let later = pool.contains { finished($0) > finished(furthest) }
        return later ? .failure(.brokenLogChain(after: furthest.finished))
            : .failure(.pointInTimeNotCovered(latest: end(furthest)))
    }
}

// MARK: - Reading backup files

/// Reads the headers of backup files on the server, for restoring from files rather than from
/// history: groups stripes and mirrors into media sets with RESTORE LABELONLY, then lists their
/// backup sets with RESTORE HEADERONLY.
public struct BackupMediaReader: Sendable {
    let session: SQLServerSession

    public init(session: SQLServerSession) {
        self.session = session
    }

    public struct Label: Sendable, Hashable {
        public var path: String
        public var mediaSetID: String
        public var familyCount: Int
        public var familySequence: Int
        public var mirrorCount: Int
    }

    public struct ReadResult: Sendable {
        public var sets: [BackupSetInfo]
        public var problems: [String]
    }

    static func device(_ path: String) -> String {
        let lower = path.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("s3://") ? "URL" : "DISK"
    }

    static func fromClause(_ paths: [String]) -> String {
        paths.map { "\(device($0)) = \(SQLIdentifier.literal($0))" }.joined(separator: ", ")
    }

    public func label(path: String) async throws -> Label {
        let result = try await query("RESTORE LABELONLY FROM \(Self.fromClause([path]));")
        guard let row = result.resultSets.first?.dictionaries().first else {
            throw SQLServerError.unsupportedOperation("\(path) is not a SQL Server backup file.")
        }
        return Label(path: path, mediaSetID: row.string("MediaSetId").uppercased(),
                     familyCount: row.int("FamilyCount", default: 1),
                     familySequence: row.int("FamilySequenceNumber", default: 1),
                     mirrorCount: row.int("MirrorCount", default: 1))
    }

    /// Every backup set in the given files. Stripes of one media set are read together; a set
    /// with missing stripes is reported instead.
    public func read(paths: [String]) async -> ReadResult {
        var problems: [String] = []
        var labels: [Label] = []
        for path in paths {
            if path.lowercased().hasSuffix(".sqb") {
                problems.append("\(path) is a Redgate SQL Backup file. Convert it to a native backup with "
                                + "SQBConverter first.")
                continue
            }
            do {
                labels.append(try await label(path: path))
            } catch {
                problems.append("\(path): \(ScriptRunner.describe(error))")
            }
        }
        var sets: [BackupSetInfo] = []
        let groups = Dictionary(grouping: labels, by: \.mediaSetID)
        for (mediaIndex, (_, members)) in groups.sorted(by: { $0.key < $1.key }).enumerated() {
            let count = members.first?.familyCount ?? 1
            // One file per stripe is enough; a mirror's copy of the same stripe is interchangeable.
            var stripes: [Int: String] = [:]
            for member in members where stripes[member.familySequence] == nil {
                stripes[member.familySequence] = member.path
            }
            guard stripes.count == count else {
                let missing = (1...max(1, count)).filter { stripes[$0] == nil }.map(String.init).joined(separator: ", ")
                problems.append("Backup stripe(s) \(missing) of \(count) are missing for "
                                + "\(members.map(\.path).joined(separator: ", ")).")
                continue
            }
            let ordered: [String] = (1...count).compactMap { stripes[$0] }
            do {
                sets.append(contentsOf: try await headers(files: ordered, mediaIndex: mediaIndex))
            } catch {
                problems.append("\(ordered.joined(separator: ", ")): \(ScriptRunner.describe(error))")
            }
        }
        return ReadResult(sets: sets, problems: problems)
    }

    func headers(files: [String], mediaIndex: Int) async throws -> [BackupSetInfo] {
        let result = try await query("RESTORE HEADERONLY FROM \(Self.fromClause(files));")
        let rows = result.resultSets.first?.dictionaries() ?? []
        return rows.map { row in
            let position = row.int("Position", default: 1)
            var info = BackupSetInfo(id: Self.syntheticID(mediaIndex: mediaIndex, position: position),
                                     database: row.string("DatabaseName"),
                                     typeCode: Self.typeCode(row.int("BackupType")), position: position,
                                     firstLSN: LSN(row.string("FirstLSN")), lastLSN: LSN(row.string("LastLSN")),
                                     checkpointLSN: LSN(row.string("CheckpointLSN")),
                                     databaseBackupLSN: LSN(row.string("DatabaseBackupLSN")),
                                     differentialBaseLSN: LSN(row.string("DifferentialBaseLSN")),
                                     started: row.serverDate("BackupStartDate"),
                                     finished: row.serverDate("BackupFinishDate"),
                                     files: [files], isCopyOnly: row.int("IsCopyOnly") == 1)
            info.serverName = row.string("ServerName")
            info.lastValidRestoreTime = row.serverDate("LastValidRestoreTime")
            info.firstRecoveryForkID = row.string("FirstRecoveryForkID").uppercased()
            info.lastRecoveryForkID = row.string("RecoveryForkID").uppercased()
            info.backupSize = row.int64("BackupSize")
            info.compressedSize = row.int64("CompressedBackupSize", default: info.backupSize)
            info.keyAlgorithm = row.string("KeyAlgorithm")
            if case .binary(let bytes)? = row["EncryptorThumbprint"] { info.encryptorThumbprint = SQLLiteral.hex(bytes) }
            info.hasChecksums = row.int("HasBackupChecksums") == 1
            info.isDamaged = row.int("IsDamaged") == 1
            info.recoveryModel = row.string("RecoveryModel")
            info.deviceType = Self.device(files.first ?? "") == "URL" ? 9 : 2
            info.name = row.string("BackupName")
            info.setDescription = row.string("BackupDescription")
            return info
        }
    }

    /// Files have no backup_set_id; a number from the media set's place among those read and the
    /// set's position stands in. The list, the selection and the chain find sets by it, so every
    /// set read together needs its own: each media set gets 2^32 numbers, and a position in a
    /// backup file is a smallint, so no two sets can share one, however many a file holds.
    static func syntheticID(mediaIndex: Int, position: Int) -> Int {
        -((mediaIndex + 1) * 4_294_967_296 + position)
    }

    /// HEADERONLY's numeric BackupType as msdb's letter.
    static func typeCode(_ type: Int) -> String {
        switch type {
        case 1: return "D"
        case 2: return "L"
        case 4: return "F"
        case 5: return "I"
        case 6: return "G"
        case 7: return "P"
        case 8: return "Q"
        default: return "?"
        }
    }

    private func query(_ sql: String) async throws -> TDSQueryResult {
        let connection = try await session.openConnection(database: "master")
        do {
            let result = try await connection.query(sql)
            try? await connection.close()
            return result
        } catch {
            try? await connection.close()
            throw error
        }
    }
}
