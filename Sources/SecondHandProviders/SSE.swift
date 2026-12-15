import Foundation

/// One server-sent event.
public struct SSEEvent: Hashable, Sendable {
    /// The `event:` field, or `message` when the event had none.
    public var event: String
    /// All `data:` lines of the event joined with `\n`.
    public var data: String
    /// The last `id:` seen on the stream, if any.
    public var id: String?
    /// The `retry:` field of this event, in ms, if any.
    public var retry: Int?

    public init(event: String = "message", data: String, id: String? = nil, retry: Int? = nil) {
        self.event = event
        self.data = data
        self.id = id
        self.retry = retry
    }
}

/// A byte-level server-sent-events parser (WHATWG event-stream rules).
///
/// - Accepts any chunking of the bytes, including splits inside a multi-byte
///   character or between the `\r` and `\n` of a CRLF.
/// - Lines end at CRLF, LF or CR. A leading UTF-8 BOM is dropped.
/// - `data:` lines are joined with `\n`; `event:`, `id:` and `retry:` are honored;
///   lines starting with `:` are comments (keep-alives) and only counted.
/// - Lines with unknown fields are ignored. An empty line dispatches the event;
///   an event without data lines is not dispatched.
/// - `finish()` dispatches a final event that was not followed by a blank line
///   (lenient: some servers close the stream right after the last `data:` line).
///
/// The parser does not know about `[DONE]`; that is a provider convention.
public struct SSEParser: Sendable {
    private var line: [UInt8] = []
    private var lastWasCR = false
    private var atStreamStart = true
    private var dataLines: [String] = []
    private var eventType: String?
    private var retry: Int?
    private var lastEventID: String?
    /// Comment lines seen (keep-alives such as `: ping`).
    public private(set) var commentCount = 0
    /// Bytes fed so far.
    public private(set) var byteCount = 0

    public init() {}

    /// Feeds one byte. Returns the event it completed, if any.
    public mutating func push(_ byte: UInt8) -> SSEEvent? {
        byteCount += 1
        if lastWasCR {
            lastWasCR = false
            if byte == 0x0A { return nil } // second half of CRLF
        }
        switch byte {
        case 0x0D:
            lastWasCR = true
            return endLine()
        case 0x0A:
            return endLine()
        default:
            line.append(byte)
            return nil
        }
    }

    /// Feeds a chunk of bytes. Returns the events it completed, in order.
    public mutating func feed<S: Sequence>(_ bytes: S) -> [SSEEvent] where S.Element == UInt8 {
        var out: [SSEEvent] = []
        for b in bytes {
            if let e = push(b) { out.append(e) }
        }
        return out
    }

    /// Feeds a string's UTF-8 bytes.
    public mutating func feed(_ text: String) -> [SSEEvent] { feed(Array(text.utf8)) }

    /// Ends the stream: processes a pending line and dispatches a pending event.
    public mutating func finish() -> [SSEEvent] {
        var out: [SSEEvent] = []
        if !line.isEmpty, let e = endLine() { out.append(e) }
        if let e = dispatch() { out.append(e) }
        return out
    }

    private mutating func endLine() -> SSEEvent? {
        var bytes = line
        line.removeAll(keepingCapacity: true)
        if atStreamStart {
            atStreamStart = false
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        }
        if bytes.isEmpty { return dispatch() }
        if bytes[0] == UInt8(ascii: ":") {
            commentCount += 1
            return nil
        }
        let field: String
        var value: String
        if let colon = bytes.firstIndex(of: UInt8(ascii: ":")) {
            field = String(decoding: bytes[..<colon], as: UTF8.self)
            var start = bytes.index(after: colon)
            if start < bytes.endIndex, bytes[start] == UInt8(ascii: " ") { start = bytes.index(after: start) }
            value = String(decoding: bytes[start...], as: UTF8.self)
        } else {
            field = String(decoding: bytes, as: UTF8.self)
            value = ""
        }
        switch field {
        case "data": dataLines.append(value)
        case "event": eventType = value
        case "id": if !value.contains("\u{0}") { lastEventID = value }
        case "retry":
            if !value.isEmpty, value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) { retry = Int(value) }
        default:
            value = ""
        }
        return nil
    }

    private mutating func dispatch() -> SSEEvent? {
        defer {
            dataLines.removeAll()
            eventType = nil
            retry = nil
        }
        guard !dataLines.isEmpty else { return nil }
        let type = (eventType?.isEmpty == false) ? eventType! : "message"
        return SSEEvent(event: type, data: dataLines.joined(separator: "\n"), id: lastEventID, retry: retry)
    }
}
