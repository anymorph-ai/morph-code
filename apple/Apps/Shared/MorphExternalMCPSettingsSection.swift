import SwiftUI
import MorphCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 설정 → 하네스 → 도구: 외부 MCP 클라이언트(Claude Desktop, Cursor 등)에 붙여 넣을 `morph mcp` 설정 스니펫.
/// `externalmcp.RenderMCPConfigJSON("morph", readOnly)`와 동일한 JSON을 만든다.
/// 실제 토큰·키체인 값은 절대 넣지 않고 `${MORPH_CODE_TOKEN}` 자리표시자만 쓴다.
struct MorphExternalMCPSettingsSection: View {
    /// 최소 권한 원칙: 기본값은 읽기 전용.
    @State private var readOnlyMode = true
    @State private var didCopy = false

    static func configJSON(serverName: String = "morph", readOnly: Bool) -> String {
        let args = readOnly ? #"["mcp", "--read-only"]"# : #"["mcp"]"#
        return """
        {
          "mcpServers": {
            "\(serverName)": {
              "command": "morph",
              "args": \(args),
              "env": {
                "MORPH_CODE_URL": "http://\(MacBridgeAgent.activeListenAddress)",
                "MORPH_CODE_TOKEN": "${MORPH_CODE_TOKEN}"
              }
            }
          }
        }
        """
    }

    private var snippet: String { Self.configJSON(readOnly: readOnlyMode) }

    var body: some View {
        MorphSettingsGroup(
            L("External MCP Clients"),
            footnote: L("Export MORPH_CODE_TOKEN in your shell or MCP client environment. The snippet never includes your token.")
        ) {
            MorphSettingsRow(
                L("Read-only mode"),
                detail: L("Expose only read tools to external MCP clients.")
            ) {
                MorphServiceIcon("terminal")
            } trailing: {
                HStack(spacing: 6) {
                    Toggle("", isOn: $readOnlyMode)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(AnymorphColor.fgPrimary)
                    Button(didCopy ? L("Copied") : L("Copy JSON")) { copySnippet() }
                        .anymorphButton(size: .inline, appearance: .secondary)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                Text(snippet)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(AnymorphColor.fgSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AnymorphColor.bgInlineCode, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .onChange(of: readOnlyMode) { _, _ in didCopy = false }
    }

    private func copySnippet() {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(snippet, forType: .string)
        #else
        UIPasteboard.general.string = snippet
        #endif
        didCopy = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            didCopy = false
        }
    }
}
