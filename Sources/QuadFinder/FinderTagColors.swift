import AppKit
import Darwin

enum FinderTagColor: Int, CaseIterable, Codable, Sendable {
    case red = 6, orange = 7, yellow = 5, green = 2, blue = 4, purple = 3, gray = 1

    static let all = Set(allCases)

    var color: NSColor {
        switch self {
        case .red: .systemRed
        case .orange: .systemOrange
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .blue: .systemBlue
        case .purple: .systemPurple
        case .gray: .systemGray
        }
    }

    var title: String {
        switch self {
        case .red: L10n.tr("赤")
        case .orange: L10n.tr("オレンジ")
        case .yellow: L10n.tr("黄")
        case .green: L10n.tr("緑")
        case .blue: L10n.tr("青")
        case .purple: L10n.tr("紫")
        case .gray: L10n.tr("グレー")
        }
    }

    static func set(_ color: Self, on url: URL, enabled: Bool) throws {
        let attribute = "com.apple.metadata:_kMDItemUserTags"
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileWriteInvalidFileName) }
            let size = getxattr(path, attribute, nil, 0, 0, XATTR_NOFOLLOW)
            var tags: [String] = []
            if size > 0 {
                var data = Data(count: size)
                let length = data.withUnsafeMutableBytes {
                    getxattr(path, attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
                }
                guard length > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                data.count = length
                guard let existing = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String] else {
                    throw CocoaError(.propertyListReadCorrupt)
                }
                tags = existing
            } else if size < 0 && errno != ENOATTR {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let suffix = "\n\(color.rawValue)"
            if enabled {
                if !tags.contains(where: { $0.hasSuffix(suffix) }) { tags.append(color.title + suffix) }
            } else {
                tags.removeAll { $0.hasSuffix(suffix) }
            }
            let data = try PropertyListSerialization.data(fromPropertyList: tags, format: .binary, options: 0)
            let result = data.withUnsafeBytes {
                setxattr(path, attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            }
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    static func read(from url: URL) -> [Self] {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return [] }
            let attribute = "com.apple.metadata:_kMDItemUserTags"
            let size = getxattr(path, attribute, nil, 0, 0, XATTR_NOFOLLOW)
            guard size > 0 else { return [] }
            var data = Data(count: size)
            let length = data.withUnsafeMutableBytes {
                getxattr(path, attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            }
            guard length > 0 else { return [] }
            data.count = length
            guard let tags = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String] else {
                return []
            }

            // Finder stores each tag as its name followed by a newline and color number.
            var seen = Set<Self>()
            return tags.compactMap { tag in
                guard let separator = tag.lastIndex(of: "\n"),
                      let number = Int(tag[tag.index(after: separator)...]),
                      let color = Self(rawValue: number),
                      seen.insert(color).inserted else { return nil }
                return color
            }
        }
    }
}

@MainActor
final class FinderTagDotsView: NSView {
    static let diameter: CGFloat = 8
    static let step = diameter / 4
    static let width = diameter + CGFloat(FinderTagColor.allCases.count - 1) * step
    static let gutterWidth = width + 4

    private(set) var colors: [FinderTagColor] = []

    func configure(_ colors: [FinderTagColor], visibleColors: Set<FinderTagColor>) {
        self.colors = colors.filter(visibleColors.contains)
        setAccessibilityElement(!self.colors.isEmpty)
        setAccessibilityLabel(self.colors.map(\.title).joined(separator: ", "))
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        for (index, color) in colors.enumerated().reversed() {
            let rect = NSRect(x: CGFloat(index) * Self.step, y: (bounds.height - Self.diameter) / 2,
                              width: Self.diameter, height: Self.diameter)
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            color.color.setFill()
            circle.fill()
            NSColor.windowBackgroundColor.setStroke()
            circle.stroke()
        }
    }

    func install(in view: NSView, centeredOn anchor: NSLayoutYAxisAnchor) {
        translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(self)
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 2),
            centerYAnchor.constraint(equalTo: anchor),
            widthAnchor.constraint(equalToConstant: Self.width),
            heightAnchor.constraint(equalToConstant: Self.diameter)
        ])
    }
}
