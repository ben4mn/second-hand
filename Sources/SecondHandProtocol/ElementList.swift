import CoreGraphics
import Foundation
import SecondHandCore

/// The element list as the model reads it (`TurnInput.elements`): a header, then one line
/// per element with its role, label in quotes and center in picture coordinates. The model
/// clicks a line by its label (`click "All Clear"`); a line starts with its id only where the
/// label cannot name the element (`ElementListText.idsShown`).
///
/// ```
/// Elements in Calculator (click by label, e.g. click "All Clear"):
/// button "All Clear" 477,472
/// button "4" 477,551
/// e9 button "" 640,472
/// e31 link "Edit" 400,300
/// e35 link "Edit" 400,340
/// button "Delete" 640,551 disabled
/// More elements exist; use coordinates for them.
/// ```
///
/// Elements whose center falls outside the picture are left out (their ids are skipped, so
/// every listed id still means the snapshot's element), and they share no label with the
/// listed ones. A disabled element ends with `disabled`. The last line appears only when
/// the snapshot is truncated.
public enum ElementListText {
    /// The last line of a truncated list.
    public static let moreLine = "More elements exist; use coordinates for them."

    /// The list for `snapshot`. `toPicture` maps a screen point (points, top-left origin) to
    /// the picture's coordinates, or nil when it falls outside the picture. Nil when no
    /// element is left to list.
    public static func render(_ snapshot: ElementSnapshot, toPicture: (CGPoint) -> ActionPoint?) -> String? {
        let listed = snapshot.elements.compactMap { e in toPicture(e.center).map { (e, $0) } }
        guard let first = listed.first?.0 else { return nil }
        let shown = idsShown(listed.map(\.0))
        var example: String?
        var lines: [String] = []
        for (e, p) in listed {
            let label = quotable(e.label)
            let id = shown.contains(e.id) ? "\(e.id) " : ""
            if id.isEmpty, example == nil { example = "click by label, e.g. click \"\(label)\"" }
            lines.append("\(id)\(e.role.rawValue) \"\(label)\" \(p)" + (e.enabled ? "" : " disabled"))
        }
        let header = "Elements in \(quotable(snapshot.appName)) (\(example ?? "click by id, e.g. click \(first.id)")):"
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

    /// The ids a list of `listed` (the elements that have a line) shows: of the elements
    /// whose label cannot name them, because it is empty, longer than
    /// `ScreenElement.maxLabelLength`, or shared with another listed element (`ElementLabel.key`).
    public static func idsShown(_ listed: [ScreenElement]) -> Set<ElementID> {
        var count: [String: Int] = [:]
        for e in listed { count[ElementLabel.key(e.label), default: 0] += 1 }
        return Set(listed.filter { e in
            let key = ElementLabel.key(e.label)
            return key.isEmpty || e.label.count > ScreenElement.maxLabelLength || count[key, default: 0] > 1
        }.map(\.id))
    }

    /// Which of `listed` (the elements the model was shown) `target` names:
    /// - a label: the one listed element with that label (`ElementLabel.key`);
    /// - an id and a label: that element when its label matches, else the one element
    ///   with that label;
    /// - a bare id: that element, only if its line showed its id (`idsShown`).
    /// A pick by label is `labelChecked`; one by a bare id is not.
    public static func pick(_ target: ElementTarget, in listed: [ScreenElement]) -> ElementPick {
        func byLabel(_ label: String, instead: ElementID?) -> ElementPick {
            let key = ElementLabel.key(label)
            let matches = listed.filter { ElementLabel.key($0.label) == key }.map(\.id)
            switch matches.count {
            case 0: return .noSuchLabel(label)
            case 1: return .element(matches[0], labelChecked: true, instead: instead)
            default: return .sharedLabel(label, matches)
            }
        }
        switch target {
        case .label(let label):
            return byLabel(label, instead: nil)
        case .idAndLabel(let id, let label):
            if let e = listed.first(where: { $0.id == id }), ElementLabel.key(e.label) == ElementLabel.key(label) {
                return .element(id, labelChecked: true, instead: nil)
            }
            return byLabel(label, instead: id)
        case .id(let id):
            guard listed.contains(where: { $0.id == id }) else { return .notListed(id) }
            return idsShown(listed).contains(id) ? .element(id, labelChecked: false, instead: nil) : .idNotShown(id)
        }
    }

    /// `label` in double quotes for a receipt: on one line, at most 60 characters.
    public static func quoted(_ label: String) -> String {
        let one = quotable(label)
        return "\"" + (one.count <= 60 ? one : String(one.prefix(59)) + "…") + "\""
    }

    /// One line, no double quotes (they would end the quoted label early).
    static func quotable(_ s: String) -> String {
        String(s.map { c -> Character in
            if c == "\"" { return "'" }
            return c.isNewline || c.unicodeScalars.allSatisfy({ $0.properties.generalCategory == .control }) ? " " : c
        })
    }
}

/// How labels compare: the list's "shared label" and the click by label use this one rule.
public enum ElementLabel {
    /// The form two labels are compared in: on one line as the list shows it (a double quote
    /// reads as `'`), trimmed, runs of whitespace as one space, lowercased, and `…` as `...`.
    /// Nothing looser: no prefixes, no fuzzy matching. Empty for a blank label.
    public static func key(_ label: String) -> String {
        ElementListText.quotable(label)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
            .replacingOccurrences(of: "…", with: "...")
    }
}

/// Which listed element a click names (`ElementListText.pick`).
public enum ElementPick: Hashable, Sendable {
    /// Click this element. `labelChecked`: its label matched the label the model wrote.
    /// `instead`: the id the model wrote, when that id's label did not match and the label
    /// named this element.
    case element(ElementID, labelChecked: Bool, instead: ElementID?)
    /// A bare id that is not in the list.
    case notListed(ElementID)
    /// A bare id whose line showed no id: its label is the way to click it.
    case idNotShown(ElementID)
    /// No listed element has this label.
    case noSuchLabel(String)
    /// Several listed elements have this label.
    case sharedLabel(String, [ElementID])
}
