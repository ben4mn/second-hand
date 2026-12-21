import CoreGraphics

/// The marker stamped into `kCGEventSourceUserData` of every event Second Hand posts.
///
/// The value is the ASCII bytes of `"2NDHAND"` packed big-endian into an `Int64`:
/// `0x0032_4E44_4841_4E44`. The listen-only event tap uses it to tell our own
/// synthetic events apart from real user input: tagged events are ours, everything
/// else is the user (see `InputArbiter`).
public enum EventTag {
    /// The ASCII text that `value` packs.
    public static let ascii = "2NDHAND"

    /// `0x0032_4E44_4841_4E44` (= `pack("2NDHAND")`).
    public static let value: Int64 = 0x0032_4E44_4841_4E44

    /// Packs up to 8 ASCII bytes big-endian into an `Int64`.
    public static func pack(_ text: String) -> Int64 {
        text.utf8.prefix(8).reduce(Int64(0)) { ($0 << 8) | Int64($1) }
    }

    /// Writes the tag into `event`.
    public static func stamp(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: value)
    }

    /// The high 40 bits of a tap-sync marker: `pack("2NDMK") << 24`. The low 24 bits number it.
    public static let markerPrefix: Int64 = pack("2NDMK") << 24

    /// The user data of tap-sync marker `n` (an event Hands posts only to learn when the
    /// tap has caught up; it is never input and never interrupts).
    public static func marker(_ n: UInt64) -> Int64 { markerPrefix | Int64(n & 0xFF_FFFF) }

    /// True if `userData` is a tap-sync marker's.
    public static func isMarker(_ userData: Int64) -> Bool { userData >> 24 == markerPrefix >> 24 }

    /// True if `event` carries our tag.
    public static func isTagged(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == value
    }
}
