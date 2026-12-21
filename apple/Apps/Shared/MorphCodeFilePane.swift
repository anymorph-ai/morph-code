import SwiftUI
import MorphCore

// MARK: - Files beside the thread
//
// Code links, artifacts, files and attachments share the inspector's tabs, including in the phone sheet.

/// A file tab's reader.
struct MorphCodeFilePane: View {
    @Bindable var state: MorphAppState
    let tab: CodeInspectorTab
    @State private var cachedFileId: String?
    @State private var cachedContent: CodeInspectorFileContent?

    private func resolvedContent(for ref: CodeInspectorFileRef) -> CodeInspectorFileContent {
        if cachedFileId == ref.fileId, let cachedContent {
            return cachedContent
        }
        return state.codeInspectorFileContent(for: ref)
    }

    var body: some View {
        Group {
            if let ref = tab.file {
                let content = resolvedContent(for: ref)
                MorphFileReader(
                    file: content.item,
                    load: content.load,
                    initialLine: ref.line,
                    lineRevision: tab.revision,
                    presentation: .panel
                )
                    // Keep the reader mounted across line jumps in the same tab so jumping lines never re-reads or re-highlights.
                    .id(tab.id)
                    .onAppear {
                        if cachedFileId != ref.fileId {
                            cachedFileId = ref.fileId
                            cachedContent = content
                        }
                    }
                    .onChange(of: ref.fileId) { _, newId in
                        if cachedFileId != newId {
                            cachedFileId = newId
                            cachedContent = state.codeInspectorFileContent(for: ref)
                        }
                    }
            } else {
                Text(L("No open files."))
                    .anymorphText(.footnote, weight: .base, color: AnymorphColor.fgTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AnymorphColor.bgBase)
    }

    static func icon(for kind: MorphFileViewerKind) -> String {
        switch kind {
        case .pdf: return "doc.richtext"
        case .image, .svg: return "photo"
        case .markdown: return "text.alignleft"
        case .html: return "number"
        case .codeOrText: return "chevron.left.forwardslash.chevron.right"
        case .quickLook, .binary: return "doc"
        }
    }

    /// A PDF reads as red, the way Finder marks it; other kinds stay neutral.
    static func tint(for kind: MorphFileViewerKind) -> Color? {
        kind == .pdf ? AnymorphColor.statusError : nil
    }
}
