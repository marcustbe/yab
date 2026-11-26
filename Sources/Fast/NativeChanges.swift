import Foundation
import CryptoKit

/// JSON with a strict distinction between booleans and numbers. Only ordinary
/// settings and operation metadata belong here, never credentials or page text.
indirect enum NativeValue: Codable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), array([NativeValue]), object([String: NativeValue]), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self), v.isFinite { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([NativeValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: NativeValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }

    var any: Any {
        switch self {
        case .string(let v): return v
        case .number(let v): return v
        case .bool(let v): return v
        case .array(let v): return v.map(\.any)
        case .object(let v): return v.mapValues(\.any)
        case .null: return NSNull()
        }
    }

    static func read(_ any: Any, requestLimit: Bool = true) throws -> NativeValue {
        let data = try JSONSerialization.data(withJSONObject: any, options: [.fragmentsAllowed, .sortedKeys])
        guard !requestLimit || data.count <= 65_536 else { throw NativeFailure("invalid_arguments", "The request is too large") }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    var fingerprint: String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(self)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct NativeFailure: Error {
    let code: String
    let message: String
    init(_ code: String, _ message: String) { self.code = code; self.message = message }
    var reply: [String: Any] { ["status": code == "conflict" ? "conflict" : "failed", "error": message, "code": code] }
}

/// Receipts are written before effects. A request id belongs to one task and
/// one payload; a crash at the effect boundary is an unknown outcome, not a retry.
@MainActor
final class NativeChanges {
    struct Receipt: Codable, Sendable {
        let id: String
        let session: String
        let request: String
        let fingerprint: String
        let action: String
        let target: String
        let resource: String
        let window: String?
        let before: NativeValue
        var after: NativeValue?
        var version: String?
        var status: String
        var result: NativeValue?
        var undone = false
        let at: Date
    }

    let file: URL
    /// Read from disk on first use, not when the first window registers.
    private var loaded: [Receipt]?
    private(set) var receipts: [Receipt] {
        get { loaded ?? load() }
        set { loaded = newValue }
    }
    private var generations: [String: Int] = [:]
    private let epoch = UUID().uuidString
    private var isReadable = true
    private var readable: Bool { _ = receipts; return isReadable }
    /// The newest write asked for; an older one still queued is skipped.
    private let latest = Latest()

    /// Finished receipts are kept a week for retries (a task's request ids
    /// are bound to it), outcomes still unknown a month; none from an earlier
    /// launch can be undone (versions carry this launch's epoch). Past
    /// `kept` the oldest finished ones go, never one still in flight.
    static let kept = 1000
    static let finishedFor: TimeInterval = 7 * 86_400
    static let unknownFor: TimeInterval = 30 * 86_400
    private static let inFlight: Set<String> = ["prepared", "running", "needs_user"]
    private static let writer = DispatchQueue(label: "yab.native-changes", qos: .utility)

    init(file: URL) {
        self.file = file
    }

    private func load() -> [Receipt] {
        // Waits for this process's queued writes, so a reader sees the last one.
        let file = file
        let stored = Self.writer.sync { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([Receipt].self, from: $0) } }
        isReadable = stored != nil || !FileManager.default.fileExists(atPath: file.path)
        var receipts = stored ?? []
        for index in receipts.indices where Self.inFlight.contains(receipts[index].status) {
            receipts[index].status = "unknown_outcome"
            receipts[index].result = .object(["status": .string("unknown_outcome"), "operationId": .string(receipts[index].id),
                                             "message": .string("Yab restarted during this operation. Read the current state before trying again.")])
        }
        receipts = Self.pruned(receipts, now: Date())
        loaded = receipts
        return receipts
    }

    static func pruned(_ receipts: [Receipt], now: Date, room: Int = 0) -> [Receipt] {
        var kept = receipts.filter { receipt in
            if inFlight.contains(receipt.status) { return true }
            let age = now.timeIntervalSince(receipt.at)
            return age < (receipt.status == "unknown_outcome" ? unknownFor : finishedFor)
        }
        var excess = kept.count + room - Self.kept
        if excess > 0 {
            kept.removeAll { receipt in
                guard excess > 0, !inFlight.contains(receipt.status) else { return false }
                excess -= 1
                return true
            }
        }
        return kept
    }

    func changed(_ resource: String) { generations[resource, default: 0] += 1 }
    func version(_ resource: String, _ value: NativeValue) -> String {
        NativeValue.string("\(epoch):\(generations[resource, default: 0]):\(value.fingerprint)").fingerprint
    }

    func existing(session: String, request: String, fingerprint: String) throws -> Receipt? {
        guard let receipt = receipts.last(where: { $0.session == session && $0.request == request }) else { return nil }
        guard receipt.fingerprint == fingerprint else { throw NativeFailure("request_reused", "This request id was already used for different parameters") }
        return receipt
    }

    @discardableResult
    func prepare(session: String, request: String, fingerprint: String, action: String, target: String,
                 resource: String, before: NativeValue, window: String? = nil) throws -> Receipt {
        guard readable else { throw NativeFailure("journal_unavailable", "The operation journal is unreadable. It has been preserved; changes are paused") }
        if receipts.count >= Self.kept { receipts = Self.pruned(receipts, now: Date(), room: 1) }
        guard receipts.count < Self.kept else { throw NativeFailure("journal_full", "The operation journal is full. Changes are paused to preserve retry history") }
        let receipt = Receipt(id: UUID().uuidString, session: session, request: request, fingerprint: fingerprint,
                              action: action, target: target, resource: resource, window: window, before: before, status: "prepared", at: Date())
        receipts.append(receipt)
        do { try save() } catch { receipts.removeAll { $0.id == receipt.id }; throw error }
        return receipt
    }

    func update(_ id: String, status: String, result: [String: Any], after: NativeValue? = nil, version: String? = nil, undone: Bool = false) throws {
        guard let index = receipts.firstIndex(where: { $0.id == id }) else { throw NativeFailure("not_found", "No such operation") }
        // This is Yab's result, including whole-space before/after snapshots,
        // not the agent's request. Even a one-tab move can exceed 64 KiB here.
        let value = try NativeValue.read(result, requestLimit: false)
        receipts[index].status = status
        receipts[index].result = value
        if let after { receipts[index].after = after }
        if let version { receipts[index].version = version }
        receipts[index].undone = undone
        // Written before effects is `prepare`'s job; a result lost to a crash
        // here reads back as an unknown outcome, so this one goes off main.
        saveLater()
    }

    func receipt(_ id: String, session: String) -> Receipt? { receipts.last { $0.id == id && $0.session == session } }

    func canUndo(_ receipt: Receipt, current: NativeValue) -> Bool {
        !receipt.undone && receipt.status == "verified" && receipt.after == current
            && receipt.version == version(receipt.resource, current)
    }

    /// Write-ahead: returns once the journal is on disk.
    private func save() throws {
        let snapshot = receipts, file = file
        latest.value += 1
        let mine = latest.value
        let saved = Self.writer.sync { () -> Bool in
            guard latest.value == mine else { return true }
            return Self.write(snapshot, to: file)
        }
        guard saved else { throw NativeFailure("journal_unavailable", "Yab could not save this operation safely") }
    }

    private func saveLater() {
        let snapshot = receipts, file = file, latest = latest
        latest.value += 1
        let mine = latest.value
        Self.writer.async {
            guard latest.value == mine else { return }
            _ = Self.write(snapshot, to: file)
        }
    }

    private nonisolated static func write(_ receipts: [Receipt], to file: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(receipts).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch { return false }
    }

    /// Lock-guarded counter shared with the writer queue.
    private final class Latest: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = 0
        var value: Int {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }
}
