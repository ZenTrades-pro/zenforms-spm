//
//  FPLogGate.swift
//  ZenForms
//

import Foundation

/// Thread-safe "memory pressure" window. While active, large successful (non-error) network responses
/// and large database statements are not logged, so building them doesn't add to memory pressure.
/// Small logs and all error logs are unaffected.
enum FPLogGate {
    /// Successful responses bigger than this are skipped during the window.
    static let largeResponseBytes = 200_000
    /// Successful statements longer than this (characters) are skipped during the window.
    static let largeStatementChars = 20_000

    private static let lock = NSLock()
    private static var suppressedUntil: Date = .distantPast

    static func suppress(for seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        suppressedUntil = Date().addingTimeInterval(seconds)
    }

    static var isSuppressing: Bool {
        lock.lock(); defer { lock.unlock() }
        return Date() < suppressedUntil
    }
}

/// Extra log detail that the host app can turn on for a limited time (see `ZenForms.setLogDetail`). Off by default.
enum FPLogDetail {
    private static let lock = NSLock()
    private static var readLogsUntil: Date = .distantPast
    private static var downloadBodiesUntil: Date = .distantPast

    static func set(readLogsUntil: Date?, downloadBodiesUntil: Date?) {
        lock.lock(); defer { lock.unlock() }
        self.readLogsUntil = readLogsUntil ?? .distantPast
        self.downloadBodiesUntil = downloadBodiesUntil ?? .distantPast
    }

    /// Log successful database reads.
    static var isReadLoggingOn: Bool {
        lock.lock(); defer { lock.unlock() }
        return Date() < readLogsUntil
    }

    /// Log the full body of large successful downloads instead of a summary.
    static var isDownloadBodyLoggingOn: Bool {
        lock.lock(); defer { lock.unlock() }
        return Date() < downloadBodiesUntil
    }
}

/// Collects the SQL statements executed by the common/fp/form/bulk save (which runs on a queue tagged
/// with `key`) and sends one summary log per save instead of one log per statement.
enum FPBulkSaveLogScope {
    static let key = DispatchSpecificKey<Bool>()

    private static let summary = FPStatementLogSummary(title: "Bulk save summary", loggerName: FPLoggerNames.customForms)

    static func record(_ sql: String) { summary.record(sql) }

    /// Sends the accumulated summary (if any) and resets the counts.
    static func flush() { summary.flush() }
}

/// Successful saves of downloaded blank form templates, sent as one summary log once they pause for `idleSeconds`
/// instead of one log per field and section. Templates can be downloaded again and hold no technician data.
/// Errors and every form a technician fills in are still logged in full, including forms without a ticket, which are
/// stored in the same template tables.
enum FPTemplateSaveLogScope {
    static let idleSeconds: TimeInterval = 3

    private static let summary = FPStatementLogSummary(title: "Form template save summary", loggerName: FPLoggerModal().loggerName)

    /// True for blank template writes. Reads ("Query: ...") have their own switch, see `FPLogDetail.isReadLoggingOn`.
    static func covers(_ dbManager: FPDataBaseQueries, _ sql: String) -> Bool {
        let isBlankTemplate = (dbManager as? FPFieldDetailsTemplateDatabaseManager)?.isBlankTemplate
            ?? (dbManager as? FPSectionDetailsTemplateDatabaseManager)?.isBlankTemplate ?? false
        return isBlankTemplate && !sql.hasPrefix("Query:")
    }

    static func record(_ sql: String) { summary.record(sql, flushAfterIdle: idleSeconds) }
}

/// Counts SQL statements by type and table, and sends the counts as one log.
final class FPStatementLogSummary {
    private let title: String
    private let loggerName: String
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var lastRecord = Date.distantPast
    private var isFlushScheduled = false

    init(title: String, loggerName: String) {
        self.title = title
        self.loggerName = loggerName
    }

    /// With `flushAfterIdle`, the summary is sent by itself once no statement was recorded for that many seconds.
    func record(_ sql: String, flushAfterIdle idle: TimeInterval? = nil) {
        let label = Self.label(for: sql)
        lock.lock(); defer { lock.unlock() }
        counts[label, default: 0] += 1
        lastRecord = Date()
        guard let idle, !isFlushScheduled else { return }
        isFlushScheduled = true
        scheduleIdleFlush(after: idle, idle: idle)
    }

    private func scheduleIdleFlush(after delay: TimeInterval, idle: TimeInterval) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [self] in
            lock.lock()
            let remaining = idle - Date().timeIntervalSince(lastRecord)
            // A clock change must not postpone the summary for longer than one idle period.
            if remaining > 0.05, remaining <= idle {
                lock.unlock()
                scheduleIdleFlush(after: remaining, idle: idle)
                return
            }
            isFlushScheduled = false
            lock.unlock()
            flush()
        }
    }

    /// Sends the accumulated summary (if any) and resets the counts.
    func flush() {
        guard let message = takeMessage() else { return }
        let modal = FPLoggerModal().setLoger(loggerName)
        modal.serviceName = FPLogServiceName.database.rawValue
        modal.message = message
        FPDatadogWrapper.shared.sendDebugLog(modal)
    }

    func takeMessage() -> String? {
        lock.lock()
        let snapshot = counts
        counts.removeAll()
        lock.unlock()
        guard !snapshot.isEmpty else { return nil }
        let total = snapshot.values.reduce(0, +)
        let detail = snapshot.sorted { $0.key < $1.key }.map { "\($0.key) x\($0.value)" }.joined(separator: ", ")
        return "\(title) (\(total) statements): \(detail)"
    }

    /// e.g. "INSERT INTO FieldDetails (id,..." -> "INSERT FieldDetails"
    private static func label(for sql: String) -> String {
        let tokens = sql.split(whereSeparator: { $0.isWhitespace }).prefix(8).map(String.init)
        let upper = tokens.map { $0.uppercased() }
        func token(after keyword: String) -> String? {
            guard let i = upper.firstIndex(of: keyword), i + 1 < tokens.count else { return nil }
            return tokens[i + 1]
        }
        func clean(_ name: String?) -> String {
            guard let name else { return "?" }
            return String(name.prefix { $0 != "(" })
        }
        switch upper.first {
        case "INSERT": return "INSERT \(clean(token(after: "INTO")))"
        case "UPDATE": return "UPDATE \(clean(tokens.count > 1 ? tokens[1] : nil))"
        case "DELETE": return "DELETE \(clean(token(after: "FROM")))"
        case "QUERY:": return "SELECT \(clean(token(after: "FROM")))"
        default: return "OTHER \(clean(tokens.first))"
        }
    }
}
