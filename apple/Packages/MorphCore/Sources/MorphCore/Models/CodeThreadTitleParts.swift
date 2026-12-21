import Foundation

/// Splits leading bracket tags (`[ENG-7603]`, `[MR-0005]`, `[QA]`) out of a Morph Code thread title so sidebar rows
/// can draw them as dedicated monochrome pills while keeping the clean task title on the first line.
public struct CodeThreadTitleParts: Equatable, Sendable {
    public let tags: [String]
    public let body: String

    public var hasTags: Bool {
        !tags.isEmpty
    }

    public init(tags: [String], body: String) {
        self.tags = tags
        self.body = body
    }

    /// Extracts up to `maxTagCount` consecutive leading `[tag]` prefixes when non-empty, single-line, unnested, and
    /// at most `maxTagLength` characters. Falls back to the untouched original title if nothing remains after tags.
    public static func parse(
        _ rawTitle: String,
        maxTagLength: Int = 24,
        maxTagCount: Int = 3
    ) -> CodeThreadTitleParts {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxTagLength > 0, maxTagCount > 0 else {
            return CodeThreadTitleParts(tags: [], body: rawTitle)
        }

        var remaining = trimmed[...]
        var extracted: [String] = []
        extracted.reserveCapacity(min(maxTagCount, 3))

        while extracted.count < maxTagCount, remaining.first == "[" {
            let afterOpen = remaining.index(after: remaining.startIndex)
            guard let closeIndex = remaining[afterOpen...].firstIndex(of: "]") else {
                break
            }
            let innerRaw = remaining[afterOpen..<closeIndex]
            if innerRaw.contains("[") || innerRaw.contains("\n") || innerRaw.contains("\r") {
                break
            }
            let inner = innerRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty, inner.count <= maxTagLength else {
                break
            }
            extracted.append(inner)
            let afterClose = remaining.index(after: closeIndex)
            remaining = remaining[afterClose...].drop(while: { $0.isWhitespace })
        }

        guard !extracted.isEmpty, !remaining.isEmpty else {
            return CodeThreadTitleParts(tags: [], body: rawTitle)
        }
        return CodeThreadTitleParts(tags: extracted, body: String(remaining))
    }
}

/// Resolved inner vertical padding and outer list-row insets for a Morph Code sidebar thread row.
///
/// Keeping `verticalPadding` symmetric preserves vertical centering inside selection and hover plates, while outer
/// `topInset` / `bottomInset` absorb the delta so a parent and its delegated children sit tightly together without
/// disturbing the surrounding sibling rhythm.
public struct CodeSidebarThreadRowSpacing: Equatable, Sendable {
    public let verticalPadding: Double
    public let topInset: Double
    public let bottomInset: Double

    public init(verticalPadding: Double, topInset: Double, bottomInset: Double) {
        self.verticalPadding = verticalPadding
        self.topInset = topInset
        self.bottomInset = bottomInset
    }

    public var topHalfGap: Double { verticalPadding + topInset }
    public var bottomHalfGap: Double { verticalPadding + bottomInset }
}

/// Visual hierarchy rules for a Morph Code sidebar thread title on touch vs desktop.
public struct CodeSidebarThreadRowHierarchy: Equatable, Sendable {
    public let emphasizesTitle: Bool
    public let isSubordinate: Bool

    public init(emphasizesTitle: Bool, isSubordinate: Bool) {
        self.emphasizesTitle = emphasizesTitle
        self.isSubordinate = isSubordinate
    }

    public static func resolve(
        isTouchPlatform: Bool,
        isNested: Bool,
        inPinnedSection: Bool,
        needsAttention: Bool
    ) -> Self {
        guard isTouchPlatform else {
            return Self(emphasizesTitle: false, isSubordinate: false)
        }
        if isNested {
            return Self(emphasizesTitle: false, isSubordinate: !needsAttention)
        }
        return Self(emphasizesTitle: needsAttention || inPinnedSection, isSubordinate: false)
    }
}

/// Display rules for rows inside the top `Pinned` section of the Morph Code sidebar.
public enum CodeSidebarPinnedRowPolicy: Sendable {
    /// Delegated children in the same project as their pinned parent omit the repeated project subtitle.
    public static func showsProjectSubtitle(
        entryDepth: Int,
        projectId: String,
        parentProjectId: String?
    ) -> Bool {
        if entryDepth == 0 {
            return true
        }
        guard let parentProjectId else {
            return true
        }
        return projectId != parentProjectId
    }

    /// Touch surfaces show the pin mark in the `Pinned` section header rather than repeating it on every row.
    public static func showsTrailingPinMark(
        isTouchPlatform: Bool,
        inPinnedSection: Bool,
        isPinned: Bool
    ) -> Bool {
        !isTouchPlatform && inPinnedSection && isPinned
    }
}

/// Vertical spacing rules for Morph Code sidebar project folders and thread rows: desktop stays compact while
/// touch expands single-line rows toward Apple HIG's 44pt rhythm, binds delegated children closely to their parent,
/// and adds clear section boundaries between Pinned and expanded project folders.
public enum CodeSidebarProjectSpacing: Sendable {
    public static let folderRowHeight: Double = 28
    public static let touchFolderRowHeight: Double = 38
    public static let threadRowVerticalPadding: Double = 6
    public static let touchSingleLineThreadRowVerticalPadding: Double = 11
    public static let touchTwoLineThreadRowVerticalPadding: Double = 8
    public static let touchNestedSingleLineThreadRowVerticalPadding: Double = 5
    public static let touchNestedTwoLineThreadRowVerticalPadding: Double = 5
    public static let defaultThreadRowInset: Double = 1
    public static let firstProjectTop: Double = 4
    public static let touchFirstProjectTop: Double = 6
    public static let afterCollapsedTop: Double = 1
    public static let touchAfterCollapsedTop: Double = 2
    public static let afterExpandedTop: Double = 4
    public static let touchAfterExpandedTop: Double = 10

    public static func folderRowHeight(isTouchPlatform: Bool) -> Double {
        isTouchPlatform ? touchFolderRowHeight : folderRowHeight
    }

    public static func threadRowVerticalPadding(isTouchPlatform: Bool, hasSubtitle: Bool) -> Double {
        guard isTouchPlatform else {
            return threadRowVerticalPadding
        }
        return hasSubtitle ? touchTwoLineThreadRowVerticalPadding : touchSingleLineThreadRowVerticalPadding
    }

    public static func threadRowSpacing(
        isTouchPlatform: Bool,
        hasSubtitle: Bool = false,
        isNested: Bool = false,
        followedByNested: Bool = false
    ) -> CodeSidebarThreadRowSpacing {
        let basePadding = threadRowVerticalPadding(isTouchPlatform: isTouchPlatform, hasSubtitle: hasSubtitle)
        let baseInset = defaultThreadRowInset
        guard isTouchPlatform, isNested || followedByNested else {
            return CodeSidebarThreadRowSpacing(
                verticalPadding: basePadding,
                topInset: baseInset,
                bottomInset: baseInset
            )
        }
        let familyPadding = hasSubtitle
            ? touchNestedTwoLineThreadRowVerticalPadding
            : touchNestedSingleLineThreadRowVerticalPadding
        let outerInset = basePadding + baseInset - familyPadding
        return CodeSidebarThreadRowSpacing(
            verticalPadding: familyPadding,
            topInset: isNested ? 0 : outerInset,
            bottomInset: followedByNested ? 0 : outerInset
        )
    }

    public static func topPadding(
        isFirstVisible: Bool,
        previousProjectExpanded: Bool,
        isTouchPlatform: Bool = false
    ) -> Double {
        if isFirstVisible {
            return isTouchPlatform ? touchFirstProjectTop : firstProjectTop
        }
        if previousProjectExpanded {
            return isTouchPlatform ? touchAfterExpandedTop : afterExpandedTop
        }
        return isTouchPlatform ? touchAfterCollapsedTop : afterCollapsedTop
    }

    /// Touch lists place a subtle hairline separator between `Pinned`/preceding sections and projects, and between
    /// an expanded project and the next project, while keeping folders free of internal row separators.
    public static func showsSectionDividerBeforeProject(
        isFirstVisible: Bool,
        hasPrecedingSection: Bool,
        previousProjectExpanded: Bool,
        isTouchPlatform: Bool
    ) -> Bool {
        guard isTouchPlatform else { return false }
        return (isFirstVisible && hasPrecedingSection) || (!isFirstVisible && previousProjectExpanded)
    }

    /// Extra leading row indent for a delegated thread (`depth > 0`).
    /// On touch, depth 1 aligns its `↳` branch glyph flush with the parent title's left rail (`0pt` extra row indent)
    /// while deeper levels step right by `14pt` each; desktop keeps `depth * 14pt`.
    public static func nestedRowLeadingIndent(depth: Int, isTouchPlatform: Bool) -> Double {
        guard depth > 0 else { return 0 }
        let steps = isTouchPlatform ? max(0, depth - 1) : depth
        return Double(steps) * 14
    }
}

/// Platform-tuned iconography, hit targets, and right-edge alignment for Morph Code sidebar creation actions.
///
/// The search-bar menu carries multi-purpose creation & management (new thread in a project, add folder, cloud
/// workspace, CLI session import) so it uses `"plus"`, while each project row's direct quick-compose button keeps
/// `"square.and.pencil"`. Both controls align their centers on the same trailing rail (`28pt` from the sidebar edge).
public struct CodeSidebarActionMetrics: Equatable, Sendable {
    public static let searchRowLeadingInset: Double = 12
    public static let listRowTrailingInset: Double = 8

    public let createMenuSymbol: String
    public let createMenuIconSize: Double
    public let createMenuButtonSize: Double
    public let searchRowTrailingInset: Double

    public let projectComposeSymbol: String
    public let projectComposeIconSize: Double
    public let projectComposeButtonSize: Double
    public let projectHeaderTrailingInset: Double

    public let groupAddIconSize: Double
    public let groupAddButtonSize: Double

    public var createMenuCenterFromTrailingEdge: Double {
        searchRowTrailingInset + createMenuButtonSize * 0.5
    }

    public var projectComposeCenterFromTrailingEdge: Double {
        Self.listRowTrailingInset + projectHeaderTrailingInset + projectComposeButtonSize * 0.5
    }

    public static func resolve(isTouchPlatform: Bool) -> Self {
        if isTouchPlatform {
            return Self(
                createMenuSymbol: "plus",
                createMenuIconSize: 16,
                createMenuButtonSize: 36,
                searchRowTrailingInset: 10,
                projectComposeSymbol: "square.and.pencil",
                projectComposeIconSize: 14,
                projectComposeButtonSize: 36,
                projectHeaderTrailingInset: 2,
                groupAddIconSize: 13,
                groupAddButtonSize: 28
            )
        }
        return Self(
            createMenuSymbol: "plus",
            createMenuIconSize: 15,
            createMenuButtonSize: 32,
            searchRowTrailingInset: 12,
            projectComposeSymbol: "square.and.pencil",
            projectComposeIconSize: 13,
            projectComposeButtonSize: 24,
            projectHeaderTrailingInset: 8,
            groupAddIconSize: 11,
            groupAddButtonSize: 20
        )
    }
}
