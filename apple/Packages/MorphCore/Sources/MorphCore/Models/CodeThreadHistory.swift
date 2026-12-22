/// In-memory navigation for the main Code window. The workspace owns the current selection:
/// refreshes and a new draft becoming a real thread must not add visits.
public struct CodeThreadHistory: Sendable {
    public enum Location: Equatable, Sendable {
        case thread(String)
        case draft(CodeNewThreadDraft, baseBranch: String?, model: String, effort: CodeReasoningEffort, access: CodeAccessMode)

        fileprivate var isDraft: Bool {
            if case .draft = self { return true }
            return false
        }
    }

    public enum Direction: Sendable { case back, forward }

    private var back: [Location] = []
    private var forward: [Location] = []

    public init() {}

    public mutating func visit(_ destination: Location, from current: Location?) {
        guard destination != current else { return }
        // New Thread has a single shared composer. Picking another project edits it in place.
        if destination.isDraft {
            if current?.isDraft == true { return }
            back.removeAll(where: \.isDraft)
        }
        if let current {
            back.append(current)
            if back.count > 100 { back.removeFirst() }
        }
        forward.removeAll()
    }

    /// The first send turns the current draft into a thread without adding an empty composer to Back.
    public mutating func finishDraft() {
        forward.removeAll()
    }

    public func target(_ direction: Direction, from current: Location?, isAvailable: (Location) -> Bool) -> Location? {
        let stack = direction == .back ? back : forward
        return stack.last { $0 != current && isAvailable($0) }
    }

    public mutating func move(
        _ direction: Direction, from current: Location?, isAvailable: (Location) -> Bool = { _ in true }
    ) -> Location? {
        guard let target = target(direction, from: current, isAvailable: isAvailable) else { return nil }
        if direction == .back, let index = back.lastIndex(of: target) {
            back.removeSubrange(index...)
            if let current { forward.append(current) }
        } else if let index = forward.lastIndex(of: target) {
            forward.removeSubrange(index...)
            if let current { back.append(current) }
        }
        return target
    }
}
