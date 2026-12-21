import Foundation

/// Built-in brand marks available as Code project folder icons.
public enum CodeProjectBrandIcon: String, CaseIterable, Codable, Equatable, Hashable, Sendable, Identifiable {
    case anymorph
    case morph

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .anymorph: return "Anymorph"
        case .morph: return "Morph"
        }
    }

    /// Optical scale relative to the square icon frame so solid brand vectors match Lucide folder and SF Symbol weight.
    public var opticalScale: Double {
        switch self {
        case .anymorph: return 0.88
        case .morph: return 0.92
        }
    }
}

/// Visual glyph shown for a Morph Code project folder in the sidebar, Working list, and previews.
public enum CodeProjectIcon: Equatable, Hashable, Sendable, Identifiable {
    case folder
    case brand(CodeProjectBrandIcon)
    case symbol(String)

    public var id: String { rawValue }

    public var rawValue: String {
        switch self {
        case .folder:
            return "folder"
        case .brand(let brand):
            return "brand:\(brand.rawValue)"
        case .symbol(let name):
            return "sf:\(name)"
        }
    }

    public init?(rawValue: String) {
        if rawValue == "folder" {
            self = .folder
            return
        }
        if rawValue.hasPrefix("brand:") {
            let key = String(rawValue.dropFirst("brand:".count))
            guard let brand = CodeProjectBrandIcon(rawValue: key) else { return nil }
            self = .brand(brand)
            return
        }
        if rawValue.hasPrefix("sf:") {
            let name = String(rawValue.dropFirst("sf:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            self = .symbol(name)
            return
        }
        return nil
    }

    /// Curated icon grid offered in the folder icon customizer.
    public static let pickerChoices: [CodeProjectIcon] = [
        .folder,
        .brand(.anymorph),
        .brand(.morph),
        .symbol("brain"),
        .symbol("terminal"),
        .symbol("chevron.left.forwardslash.chevron.right"),
        .symbol("cube"),
        .symbol("square.stack.3d.up"),
        .symbol("cpu"),
        .symbol("server.rack"),
        .symbol("globe"),
        .symbol("cloud"),
        .symbol("iphone"),
        .symbol("laptopcomputer"),
        .symbol("bolt"),
        .symbol("flame"),
        .symbol("book.closed"),
        .symbol("doc.text"),
        .symbol("paintbrush"),
        .symbol("chart.bar"),
        .symbol("hammer"),
        .symbol("wrench.and.screwdriver"),
        .symbol("sparkles"),
        .symbol("magnifyingglass"),
        .symbol("shield"),
        .symbol("star"),
        .symbol("bookmark"),
        .symbol("flag"),
    ]

    public var accessibilityName: String {
        switch self {
        case .folder:
            return L("Folder")
        case .brand(let brand):
            return brand.displayName
        case .symbol(let name):
            return Self.symbolDisplayNames[name] ?? name
        }
    }

    private static let symbolDisplayNames: [String: String] = [
        "brain": "Brain",
        "terminal": "Terminal",
        "chevron.left.forwardslash.chevron.right": "Code",
        "cube": "Package",
        "square.stack.3d.up": "Stack",
        "cpu": "Engine",
        "server.rack": "Server",
        "globe": "Web",
        "cloud": "Cloud",
        "iphone": "iOS",
        "laptopcomputer": "Mac",
        "bolt": "Automation",
        "flame": "Active",
        "book.closed": "Docs",
        "doc.text": "Notes",
        "paintbrush": "Design",
        "chart.bar": "Analytics",
        "hammer": "Build",
        "wrench.and.screwdriver": "Tools",
        "sparkles": "AI",
        "magnifyingglass": "Search",
        "shield": "Security",
        "star": "Star",
        "bookmark": "Bookmark",
        "flag": "Flag",
    ]
}

extension CodeProjectIcon: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self = CodeProjectIcon(rawValue: raw) ?? .folder
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Curated Anymorph Design System color palette for Code project folder icons.
public enum CodeProjectColor: String, CaseIterable, Equatable, Hashable, Sendable, Identifiable {
    case `default`
    case black
    case blue
    case indigo
    case purple
    case pink
    case red
    case orange
    case amber
    case teal
    case green

    public var id: String { rawValue }

    /// sRGB hex for Light mode (`nil` for `.default`, which uses monochrome sidebar ink).
    public var lightHex: UInt32? {
        switch self {
        case .default: return nil
        case .black: return 0x161616
        case .blue: return 0x287AF5
        case .indigo: return 0x626DF5
        case .purple: return 0x9353D3
        case .pink: return 0xE03B8B
        case .red: return 0xF04C5A
        case .orange: return 0xEA6412
        case .amber: return 0xDA9500
        case .teal: return 0x00A896
        case .green: return 0x00B36B
        }
    }

    /// sRGB hex for Dark mode (`nil` for `.default`, which uses monochrome sidebar ink).
    public var darkHex: UInt32? {
        switch self {
        case .default: return nil
        case .black: return 0xFAFAFA
        case .blue: return 0x48A9F5
        case .indigo: return 0x9B8CFF
        case .purple: return 0xB882F5
        case .pink: return 0xFF6FB5
        case .red: return 0xFF5C72
        case .orange: return 0xFF8533
        case .amber: return 0xEAB308
        case .teal: return 0x1AD1BC
        case .green: return 0x1CD486
        }
    }

    public var displayName: String {
        switch self {
        case .default: return L("Default")
        case .black: return L("Black")
        case .blue: return L("Blue")
        case .indigo: return L("Indigo")
        case .purple: return L("Purple")
        case .pink: return L("Pink")
        case .red: return L("Red")
        case .orange: return L("Orange")
        case .amber: return L("Amber")
        case .teal: return L("Teal")
        case .green: return L("Green")
        }
    }
}

extension CodeProjectColor: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self = CodeProjectColor(rawValue: raw) ?? .default
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Resolved or customized icon and tint color for a Morph Code project folder.
public struct CodeProjectAppearance: Codable, Equatable, Hashable, Sendable {
    public var icon: CodeProjectIcon
    public var color: CodeProjectColor

    public static let `default` = CodeProjectAppearance(icon: .folder, color: .default)

    public init(icon: CodeProjectIcon, color: CodeProjectColor) {
        self.icon = icon
        self.color = color
    }

    /// Default appearance for every project: the monochrome folder icon.
    public static func defaultAppearance(for project: CodeProject?) -> CodeProjectAppearance {
        .default
    }

    /// Resolves the active appearance for a project, preferring any explicit user customization over the default folder.
    public static func resolve(
        for project: CodeProject?,
        custom: CodeProjectAppearance?
    ) -> CodeProjectAppearance {
        custom ?? defaultAppearance(for: project)
    }

    /// Whether the project currently differs from the default monochrome folder appearance.
    public static func isCustomized(
        for project: CodeProject?,
        custom: CodeProjectAppearance?
    ) -> Bool {
        guard let custom else { return false }
        return custom != defaultAppearance(for: project)
    }

    public static func encodeStore(_ store: [String: CodeProjectAppearance]) -> Data? {
        try? JSONEncoder().encode(store)
    }

    public static func decodeStore(_ data: Data) -> [String: CodeProjectAppearance] {
        (try? JSONDecoder().decode([String: CodeProjectAppearance].self, from: data)) ?? [:]
    }
}
