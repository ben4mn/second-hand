import CoreGraphics
import SecondHandCore

/// The element list as the model reads it (`TurnInput.elements`): a header, then one line
/// per element with its id, role, label in quotes and center in picture coordinates.
///
/// ```
/// Elements in Calculator (click by id, e.g. click e1):
/// e1 button "All Clear" 477,472
/// e2 button "4" 477,551
/// e9 button "Delete" 640,472 disabled
/// More elements exist; use coordinates for them.
/// ```
///
/// Elements whose center falls outside the picture are left out (their ids are skipped, so
/// every listed id still means the snapshot's element). A disabled element ends with
/// `disabled`. The last line appears only when the snapshot is truncated.
public enum ElementListText {
    /// The last line of a truncated list.
    public static let moreLine = "More elements exist; use coordinates for them."

    /// The list for `snapshot`. `toPicture` maps a screen point (points, top-left origin) to
    /// the picture's coordinates, or nil when it falls outside the picture. Nil when no
    /// element is left to list.
    public static func render(_ snapshot: ElementSnapshot, toPicture: (CGPoint) -> ActionPoint?) -> String? {
        var lines: [String] = []
        var first: ElementID?
        for e in snapshot.elements {
            guard let p = toPicture(e.center) else { continue }
            if first == nil { first = e.id }
            lines.append("\(e.id) \(e.role.rawValue) \"\(quotable(e.label))\" \(p)" + (e.enabled ? "" : " disabled"))
        }
        guard let first else { return nil }
        let header = "Elements in \(quotable(snapshot.appName)) (click by id, e.g. click \(first)):"
        if snapshot.truncated { lines.append(moreLine) }
        return ([header] + lines).joined(separator: "\n")
    }

    /// The list for `snapshot` in the coordinates of `mapper`'s picture: an element is left
    /// out when its center is off the picture's display or maps outside the picture.
    public static func render(_ snapshot: ElementSnapshot, mapper: CoordinateMapper) -> String? {
        render(snapshot) { pictureCoordinates($0, mapper) }
    }

    /// `screen` in `mapper`'s picture coordinates, nil when it is not on the picture.
    public static func pictureCoordinates(_ screen: CGPoint, _ mapper: CoordinateMapper) -> ActionPoint? {
        guard mapper.geometry.frame.contains(screen) else { return nil }
        let p = mapper.actionPoint(fromScreen: screen)
        let ext = mapper.coordinateExtent
        guard p.x >= 0, p.y >= 0, CGFloat(p.x) < ext.width, CGFloat(p.y) < ext.height else { return nil }
        return p
    }

    /// One line, no double quotes (they would end the quoted label early).
    static func quotable(_ s: String) -> String {
        String(s.map { c -> Character in
            if c == "\"" { return "'" }
            return c.isNewline || c.unicodeScalars.allSatisfy({ $0.properties.generalCategory == .control }) ? " " : c
        })
    }
}
