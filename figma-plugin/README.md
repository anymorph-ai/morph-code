# Morph Figma Bridge (Figma Desktop Plugin)

`Morph Figma Bridge` connects an open Figma Desktop file directly to `morphcode` over localhost WebSocket so every Morph Code harness (`agy`, `claude`, `codex`, `pi`) can inspect, edit, and export designs through the built-in `morph-figma` MCP server using local macOS fonts.

## Setup (one-time)

1. Open Figma Desktop and open your target design file.
2. In Figma Desktop, run **Plugins → Development → Import plugin from manifest…** and select `figma-plugin/manifest.json`.
3. Copy your local bridge token to the clipboard without printing it to terminal logs:

```bash
tr -d '\n' < ~/.morphcode/figma-bridge-token | pbcopy
```

4. Run **Plugins → Development → Morph Figma Bridge**, paste the token, and click **Connect**. The token is stored in `figma.clientStorage` and auto-connects on future launches.

## MCP Tools (`morph-figma`)

- `figma_status`: connected sessions, pages, current page, selection count.
- `figma_get_tree`: structured node hierarchy (bounds, Auto Layout, text, styles, bound variables, component properties).
- `figma_get_styles`: local text styles, paint styles, effect styles, and variable collections/tokens.
- `figma_list_fonts`: installed local fonts in Figma Desktop.
- `figma_export_nodes`: high-res PNG/JPG/SVG exports saved into the workspace.
- `figma_focus_node`: switch page and scroll/zoom viewport to a node.
- `figma_exec`: async Figma Plugin API execution with `helpers` (`findPage`, `loadFont`, `setText`, `applyTextStyle`, `applyVariableFill`, `applyVariableStroke`, `serializeNode`) and automatic single-step Undo commit. Disabled in Plan mode.
