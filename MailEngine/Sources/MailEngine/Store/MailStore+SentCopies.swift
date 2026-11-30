import Foundation
import GRDB

/// A message that went out over SMTP but isn't in Sent yet. Kept until the copy is filed, so a
/// dropped connection, a refused APPEND or the app going away right after sending can't lose
/// it: the next pass files it (SPEC §9).
public struct PendingSentCopy: Sendable, Codable, Identifiable, FetchableRecord, MutablePersistableRecord {
    public static let databaseTableName = "sentCopy"

    public var id: Int64?
    public var accountID: String
    public var messageID: String
    /// The bytes that went out, so Sent shows exactly what the recipient got.
    public var raw: Data
    /// Sent's UIDNEXT before the last step whose outcome isn't known (the first send, or an
    /// APPEND): a retry looks for the Message-ID from here, so the copy is never filed twice.
    public var checkFromUID: Int64?
    /// An APPEND was started: it may have landed even though no answer came back.
    public var appendStarted: Bool
    public var attempts: Int
    public var lastError: String?
    /// After a refusal, not before this.
    public var retryAt: Date?
    public var sentAt: Date

    public init(accountID: String, messageID: String, raw: Data, checkFromUID: UInt32?) {
        self.accountID = accountID
        self.messageID = messageID
        self.raw = raw
        self.checkFromUID = checkFromUID.map(Int64.init)
        self.appendStarted = false
        self.attempts = 0
        self.sentAt = Date()
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) { id = inserted.rowID }
}

extension MailStore {
    /// Registered after the stream index (v27).
    static func registerSentCopyMigrations(_ m: inout DatabaseMigrator) {
        m.registerMigration("v28-sent-copies") { db in
            try db.create(table: "sentCopy") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("accountID", .text).notNull().indexed()
                t.column("messageID", .text).notNull()
                t.column("raw", .blob).notNull()
                t.column("checkFromUID", .integer)
                t.column("appendStarted", .boolean).notNull().defaults(to: false)
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("lastError", .text)
                t.column("retryAt", .datetime)
                t.column("sentAt", .datetime).notNull()
            }
        }
    }

    /// The outbox item went out: it leaves the outbox and its Sent copy is queued, in one step,
    /// so nothing can re-send it and nothing can lose the copy.
    @discardableResult
    func recordSent(outboxID: Int64, copy: PendingSentCopy) throws -> PendingSentCopy {
        var copy = copy
        try db.write { db in
            _ = try OutboxItem.deleteOne(db, key: outboxID)
            try copy.insert(db)
        }
        return copy
    }

    /// Sent copies still to file, oldest first. With `now`: only those not waiting out a refusal.
    public func pendingSentCopies(accountID: String, dueBy now: Date? = nil) throws -> [PendingSentCopy] {
        try db.read {
            var request = PendingSentCopy.filter(Column("accountID") == accountID)
            if let now { request = request.filter(Column("retryAt") == nil || Column("retryAt") <= now) }
            return try request.order(Column("id")).fetchAll($0)
        }
    }

    func save(_ copy: PendingSentCopy) throws {
        try db.write { try copy.update($0) }
    }

    func deleteSentCopy(id: Int64) throws {
        _ = try db.write { try PendingSentCopy.deleteOne($0, key: id) }
    }
}
