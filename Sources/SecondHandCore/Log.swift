import os

/// Shared `os.Logger` instances, one per subsystem area.
public enum Log {
    public static let subsystem = "com.ben4mn.secondhand"

    public static func logger(_ category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }

    public static let app = logger("app")
    public static let capture = logger("capture")
    public static let input = logger("input")
    public static let providers = logger("providers")
    public static let safety = logger("safety")
}
