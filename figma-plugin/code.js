// Morph Figma Bridge — Figma Desktop Plugin Sandbox (dynamic-page)
// Executes structured inspection, designer-grade Plugin API edits (with local fonts),
// and high-resolution exports requested over WebSocket by morphcode (`morph-figma` MCP).

const PLUGIN_VERSION = "0.1.0";
const CONFIG_STORAGE_KEY = "morph_figma_bridge_config_v1";

figma.showUI(__html__, { width: 340, height: 460, themeColors: true });

// Pure-JS base64 encoder (Figma plugin QuickJS sandbox does not always expose btoa).
const B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
function bytesToBase64(bytes) {
  let out = "";
  const len = bytes.length;
  for (let i = 0; i < len; i += 3) {
    const b0 = bytes[i];
    const has1 = i + 1 < len;
    const has2 = i + 2 < len;
    const b1 = has1 ? bytes[i + 1] : 0;
    const b2 = has2 ? bytes[i + 2] : 0;
    const triplet = (b0 << 16) | (b1 << 8) | b2;
    out += B64_CHARS[(triplet >> 18) & 63];
    out += B64_CHARS[(triplet >> 12) & 63];
    out += has1 ? B64_CHARS[(triplet >> 6) & 63] : "=";
    out += has2 ? B64_CHARS[triplet & 63] : "=";
  }
  return out;
}

function rgbToHex(c) {
  if (!c || typeof c.r !== "number") return null;
  const toHex = (v) =>
    Math.max(0, Math.min(255, Math.round(v * 255)))
      .toString(16)
      .padStart(2, "0");
  return "#" + toHex(c.r) + toHex(c.g) + toHex(c.b);
}

function hexToRgb(hex) {
  const clean = String(hex || "").trim().replace(/^#/, "");
  if (clean.length === 3) {
    return {
      r: parseInt(clean[0] + clean[0], 16) / 255,
      g: parseInt(clean[1] + clean[1], 16) / 255,
      b: parseInt(clean[2] + clean[2], 16) / 255,
    };
  }
  if (clean.length !== 6) {
    throw new Error("Invalid hex color: " + hex);
  }
  return {
    r: parseInt(clean.slice(0, 2), 16) / 255,
    g: parseInt(clean.slice(2, 4), 16) / 255,
    b: parseInt(clean.slice(4, 6), 16) / 255,
  };
}

function summarizePaint(p) {
  if (!p) return null;
  const out = { type: p.type, visible: p.visible !== false };
  if (typeof p.opacity === "number" && p.opacity !== 1) out.opacity = round2(p.opacity);
  if (p.type === "SOLID" && p.color) {
    out.hex = rgbToHex(p.color);
  }
  if (p.boundVariables && p.boundVariables.color) {
    out.colorVariableId = p.boundVariables.color.id;
  }
  return out;
}

function round2(n) {
  return typeof n === "number" ? Math.round(n * 100) / 100 : n;
}

function summarizeBoundVars(bv) {
  if (!bv || typeof bv !== "object") return undefined;
  const out = {};
  let any = false;
  for (const key of Object.keys(bv)) {
    const val = bv[key];
    if (Array.isArray(val)) {
      out[key] = val.map((v) => (v && v.id ? v.id : v));
      any = true;
    } else if (val && val.id) {
      out[key] = val.id;
      any = true;
    }
  }
  return any ? out : undefined;
}

function serializeNode(node, depth, maxNodes, includeStyles, counter) {
  if (!node) return null;
  if (counter.count >= maxNodes) {
    counter.truncated = true;
    return null;
  }
  counter.count++;

  const obj = {
    id: node.id,
    name: node.name,
    type: node.type,
  };
  if ("visible" in node && node.visible === false) obj.visible = false;
  if ("locked" in node && node.locked === true) obj.locked = true;
  if ("x" in node && typeof node.x === "number") obj.x = round2(node.x);
  if ("y" in node && typeof node.y === "number") obj.y = round2(node.y);
  if ("width" in node && typeof node.width === "number") obj.width = round2(node.width);
  if ("height" in node && typeof node.height === "number") obj.height = round2(node.height);

  if ("layoutMode" in node && node.layoutMode && node.layoutMode !== "NONE") {
    obj.layoutMode = node.layoutMode;
    obj.itemSpacing = round2(node.itemSpacing);
    obj.padding = [
      round2(node.paddingTop || 0),
      round2(node.paddingRight || 0),
      round2(node.paddingBottom || 0),
      round2(node.paddingLeft || 0),
    ];
    obj.primaryAxisAlign = node.primaryAxisAlignItems;
    obj.counterAxisAlign = node.counterAxisAlignItems;
    obj.primarySizing = node.primaryAxisSizingMode;
    obj.counterSizing = node.counterAxisSizingMode;
  }
  if ("layoutPositioning" in node && node.layoutPositioning === "ABSOLUTE") {
    obj.layoutPositioning = "ABSOLUTE";
  }
  if ("cornerRadius" in node && typeof node.cornerRadius === "number" && node.cornerRadius > 0) {
    obj.cornerRadius = round2(node.cornerRadius);
  }
  if (node.type === "TEXT") {
    obj.characters = node.characters;
    if (node.fontName && node.fontName !== figma.mixed) {
      obj.fontName = node.fontName;
    } else if (node.fontName === figma.mixed) {
      obj.fontName = "MIXED";
    }
    if (typeof node.fontSize === "number") obj.fontSize = round2(node.fontSize);
    if (node.textStyleId && node.textStyleId !== figma.mixed) obj.textStyleId = node.textStyleId;
    if (node.textAutoResize) obj.textAutoResize = node.textAutoResize;
  }
  if (includeStyles) {
    if ("fills" in node && Array.isArray(node.fills) && node.fills.length > 0) {
      obj.fills = node.fills.map(summarizePaint).filter(Boolean);
    }
    if ("strokes" in node && Array.isArray(node.strokes) && node.strokes.length > 0) {
      obj.strokes = node.strokes.map(summarizePaint).filter(Boolean);
      if (typeof node.strokeWeight === "number") obj.strokeWeight = round2(node.strokeWeight);
    }
    if ("effects" in node && Array.isArray(node.effects) && node.effects.length > 0) {
      obj.effects = node.effects
        .filter((e) => e && e.visible !== false)
        .map((e) => ({ type: e.type, radius: round2(e.radius) }));
    }
    if ("boundVariables" in node) {
      const bv = summarizeBoundVars(node.boundVariables);
      if (bv) obj.boundVariables = bv;
    }
  }
  if (node.type === "INSTANCE" && node.componentProperties) {
    const props = {};
    for (const k of Object.keys(node.componentProperties)) {
      props[k] = node.componentProperties[k].value;
    }
    if (Object.keys(props).length > 0) obj.componentProperties = props;
  }

  if (depth > 0 && "children" in node && Array.isArray(node.children)) {
    const kids = [];
    for (const child of node.children) {
      if (counter.count >= maxNodes) {
        counter.truncated = true;
        break;
      }
      const s = serializeNode(child, depth - 1, maxNodes, includeStyles, counter);
      if (s) kids.push(s);
    }
    obj.children = kids;
    obj.childCount = node.children.length;
  } else if ("children" in node && Array.isArray(node.children)) {
    obj.childCount = node.children.length;
  }
  return obj;
}

function currentStateSnapshot() {
  const pages = figma.root.children.map((p) => ({ id: p.id, name: p.name }));
  const cur = figma.currentPage;
  return {
    fileKey: figma.fileKey || "",
    fileName: figma.root.name || "Untitled",
    editorType: figma.editorType || "figma",
    pluginVersion: PLUGIN_VERSION,
    currentPage: cur ? { id: cur.id, name: cur.name } : { id: "", name: "" },
    pages,
    selectionCount: cur ? cur.selection.length : 0,
  };
}

function pushStateToUI() {
  figma.ui.postMessage({ type: "state", state: currentStateSnapshot() });
}

figma.on("currentpagechange", pushStateToUI);
figma.on("selectionchange", pushStateToUI);

// Designer-grade helpers exposed to `figma_exec` scripts.
const helpers = {
  hexToRgb,
  rgbToHex,
  solidPaint(hex, opacity) {
    const p = { type: "SOLID", color: hexToRgb(hex) };
    if (typeof opacity === "number") p.opacity = opacity;
    return p;
  },
  async findPage(name) {
    const target = String(name || "").trim();
    const pg = figma.root.children.find((p) => p.name.trim() === target);
    if (!pg) {
      throw new Error("Page not found: " + target);
    }
    await figma.setCurrentPageAsync(pg);
    await pg.loadAsync();
    return pg;
  },
  async loadFont(fontNameOrList) {
    const list = Array.isArray(fontNameOrList) ? fontNameOrList : [fontNameOrList];
    const seen = new Set();
    for (const fn of list) {
      if (!fn || !fn.family || !fn.style) continue;
      const key = fn.family + "::" + fn.style;
      if (seen.has(key)) continue;
      seen.add(key);
      await figma.loadFontAsync({ family: fn.family, style: fn.style });
    }
  },
  async loadNodeFonts(textNode) {
    if (!textNode || textNode.type !== "TEXT") {
      throw new Error("loadNodeFonts requires a TEXT node");
    }
    if (textNode.characters.length === 0) {
      if (textNode.fontName && textNode.fontName !== figma.mixed) {
        await figma.loadFontAsync(textNode.fontName);
      }
      return;
    }
    const fonts = textNode.getRangeAllFontNames(0, textNode.characters.length);
    await helpers.loadFont(fonts);
  },
  async setText(textNode, newText) {
    await helpers.loadNodeFonts(textNode);
    textNode.characters = String(newText);
    return textNode;
  },
  async applyTextStyle(textNode, styleNameOrId) {
    const styles = await figma.getLocalTextStylesAsync();
    const target = String(styleNameOrId || "").trim();
    const st = styles.find((s) => s.id === target || s.name.trim() === target);
    if (!st) {
      throw new Error("Local text style not found: " + target);
    }
    await figma.loadFontAsync(st.fontName);
    if (textNode.characters.length > 0) {
      await helpers.loadNodeFonts(textNode);
    }
    await textNode.setTextStyleIdAsync(st.id);
    return st;
  },
  async findVariable(variableNameOrId) {
    const vars = await figma.variables.getLocalVariablesAsync();
    const target = String(variableNameOrId || "").trim();
    const v = vars.find((item) => item.id === target || item.name.trim() === target);
    if (!v) {
      throw new Error("Local variable not found: " + target);
    }
    return v;
  },
  async applyVariableFill(node, variableName, opacity) {
    const variable = await helpers.findVariable(variableName);
    const base = { type: "SOLID", color: { r: 0, g: 0, b: 0 } };
    if (typeof opacity === "number") base.opacity = opacity;
    const bound = figma.variables.setBoundVariableForPaint(base, "color", variable);
    node.fills = [bound];
    return variable;
  },
  async applyVariableStroke(node, variableName, weight) {
    const variable = await helpers.findVariable(variableName);
    const base = { type: "SOLID", color: { r: 0, g: 0, b: 0 } };
    const bound = figma.variables.setBoundVariableForPaint(base, "color", variable);
    node.strokes = [bound];
    if (typeof weight === "number") node.strokeWeight = weight;
    return variable;
  },
  serializeNode(node, depth) {
    return serializeNode(node, typeof depth === "number" ? depth : 2, 200, true, { count: 0, truncated: false });
  },
};

function findOwningPage(node) {
  let cur = node;
  while (cur && cur.type !== "PAGE") {
    cur = cur.parent;
  }
  return cur && cur.type === "PAGE" ? cur : null;
}

async function handleRPC(method, params) {
  params = params || {};

  switch (method) {
    case "get_status":
      return currentStateSnapshot();

    case "get_tree": {
      const depth = typeof params.depth === "number" ? params.depth : 4;
      const maxNodes = typeof params.maxNodes === "number" ? params.maxNodes : 400;
      const includeStyles = params.includeStyles !== false;
      let rootNode = null;

      if (params.nodeId) {
        rootNode = await figma.getNodeByIdAsync(String(params.nodeId));
        if (!rootNode) throw new Error("Node not found: " + params.nodeId);
        const ownerPage = findOwningPage(rootNode);
        if (ownerPage) await ownerPage.loadAsync();
      } else if (params.pageName) {
        const target = String(params.pageName).trim();
        const pg = figma.root.children.find((p) => p.name.trim() === target);
        if (!pg) throw new Error("Page not found: " + target);
        await pg.loadAsync();
        rootNode = pg;
      } else {
        await figma.currentPage.loadAsync();
        rootNode = figma.currentPage;
      }

      const counter = { count: 0, truncated: false };
      const tree = serializeNode(rootNode, depth, maxNodes, includeStyles, counter);
      return {
        nodeCount: counter.count,
        truncated: counter.truncated,
        tree,
      };
    }

    case "get_styles": {
      const [textStyles, paintStyles, effectStyles] = await Promise.all([
        figma.getLocalTextStylesAsync(),
        figma.getLocalPaintStylesAsync(),
        figma.getLocalEffectStylesAsync(),
      ]);

      const result = {
        textStyles: textStyles.map((s) => ({
          id: s.id,
          name: s.name,
          fontName: s.fontName,
          fontSize: round2(s.fontSize),
          lineHeight: s.lineHeight,
          letterSpacing: s.letterSpacing,
          textCase: s.textCase,
        })),
        paintStyles: paintStyles.map((s) => ({
          id: s.id,
          name: s.name,
          paints: (s.paints || []).map(summarizePaint).filter(Boolean),
        })),
        effectStyles: effectStyles.map((s) => ({
          id: s.id,
          name: s.name,
          effects: (s.effects || []).map((e) => ({ type: e.type, radius: round2(e.radius) })),
        })),
      };

      if (params.includeVariables !== false && figma.variables) {
        const [collections, variables] = await Promise.all([
          figma.variables.getLocalVariableCollectionsAsync(),
          figma.variables.getLocalVariablesAsync(),
        ]);
        const colById = {};
        for (const c of collections) colById[c.id] = c;
        result.variableCollections = collections.map((c) => ({
          id: c.id,
          name: c.name,
          defaultModeId: c.defaultModeId,
          modes: c.modes,
        }));
        result.variables = variables.map((v) => {
          const col = colById[v.variableCollectionId];
          const defaultVal = col ? v.valuesByMode[col.defaultModeId] : undefined;
          let valuePreview = defaultVal;
          if (v.resolvedType === "COLOR" && defaultVal && typeof defaultVal.r === "number") {
            valuePreview = rgbToHex(defaultVal);
          }
          return {
            id: v.id,
            name: v.name,
            resolvedType: v.resolvedType,
            collection: col ? col.name : v.variableCollectionId,
            value: valuePreview,
          };
        });
      }
      return result;
    }

    case "list_fonts": {
      const fonts = await figma.listAvailableFontsAsync();
      const q = String(params.query || "").trim().toLowerCase();
      const limit = typeof params.limit === "number" && params.limit > 0 ? params.limit : 50;
      const byFamily = new Map();
      for (const f of fonts) {
        const fam = f.fontName.family;
        if (q && !fam.toLowerCase().includes(q)) continue;
        if (!byFamily.has(fam)) byFamily.set(fam, []);
        byFamily.get(fam).push(f.fontName.style);
      }
      const list = [];
      for (const [family, styles] of byFamily.entries()) {
        list.push({ family, styles });
        if (list.length >= limit) break;
      }
      return { totalMatchedFamilies: byFamily.size, fonts: list };
    }

    case "focus_node": {
      let targetNode = null;
      if (params.pageName) {
        await helpers.findPage(params.pageName);
      }
      if (params.nodeId) {
        targetNode = await figma.getNodeByIdAsync(String(params.nodeId));
        if (!targetNode) throw new Error("Node not found: " + params.nodeId);
        const pg = findOwningPage(targetNode);
        if (pg && pg.id !== figma.currentPage.id) {
          await figma.setCurrentPageAsync(pg);
          await pg.loadAsync();
        }
        figma.currentPage.selection = [targetNode];
        figma.viewport.scrollAndZoomIntoView([targetNode]);
      }
      pushStateToUI();
      return {
        currentPage: { id: figma.currentPage.id, name: figma.currentPage.name },
        focusedNode: targetNode ? { id: targetNode.id, name: targetNode.name, type: targetNode.type } : null,
      };
    }

    case "export_nodes": {
      const nodeIds = Array.isArray(params.nodeIds) ? params.nodeIds : [];
      const format = String(params.format || "PNG").toUpperCase();
      const scale = typeof params.scale === "number" ? params.scale : 1.5;
      const exportsList = [];

      for (const id of nodeIds) {
        try {
          const node = await figma.getNodeByIdAsync(String(id));
          if (!node || typeof node.exportAsync !== "function") {
            exportsList.push({ nodeId: String(id), error: "node not found or not exportable" });
            continue;
          }
          const pg = findOwningPage(node);
          if (pg) await pg.loadAsync();
          const settings =
            format === "SVG"
              ? { format: "SVG" }
              : { format, constraint: { type: "SCALE", value: scale } };
          const bytes = await node.exportAsync(settings);
          exportsList.push({
            nodeId: node.id,
            name: node.name,
            width: "width" in node ? round2(node.width) : 0,
            height: "height" in node ? round2(node.height) : 0,
            format,
            base64: bytesToBase64(bytes),
          });
        } catch (err) {
          exportsList.push({ nodeId: String(id), error: String(err && err.message ? err.message : err) });
        }
      }
      return { exports: exportsList };
    }

    case "exec": {
      const code = String(params.code || "");
      if (!code.trim()) throw new Error("code is required");
      const logs = [];
      const captureConsole = {
        log: (...a) => logs.push(a.map(safeLogArg).join(" ")),
        warn: (...a) => logs.push("[warn] " + a.map(safeLogArg).join(" ")),
        error: (...a) => logs.push("[error] " + a.map(safeLogArg).join(" ")),
      };
      const wrapped = '"use strict"; return (async function() {\n' + code + '\n})();';
      let fn;
      try {
        fn = new Function("figma", "args", "helpers", "console", wrapped);
      } catch (e1) {
        try {
          fn = (0, eval)("(async function(figma, args, helpers, console) {\n" + code + "\n})");
        } catch (e2) {
          throw new Error("Sandbox blocked dynamic exec (Function: " + e1.message + "; eval: " + e2.message + ")");
        }
      }
      const rawResult = await fn(figma, params.args || {}, helpers, captureConsole);
      if (params.commitUndo !== false) {
        figma.commitUndo();
      }
      pushStateToUI();
      return {
        ok: true,
        result: rawResult === undefined ? null : JSON.parse(JSON.stringify(rawResult)),
        logs,
        currentPage: { id: figma.currentPage.id, name: figma.currentPage.name },
        selectionCount: figma.currentPage.selection.length,
      };
    }

    default:
      throw new Error("Unknown RPC method: " + method);
  }
}

function safeLogArg(v) {
  if (typeof v === "string") return v;
  try {
    return JSON.stringify(v);
  } catch (_) {
    return String(v);
  }
}

figma.ui.onmessage = async (msg) => {
  if (!msg || typeof msg !== "object") return;

  if (msg.type === "ui_ready") {
    const saved = (await figma.clientStorage.getAsync(CONFIG_STORAGE_KEY)) || {};
    figma.ui.postMessage({
      type: "init",
      config: saved,
      state: currentStateSnapshot(),
    });
    return;
  }

  if (msg.type === "save_config") {
    await figma.clientStorage.setAsync(CONFIG_STORAGE_KEY, msg.config || {});
    return;
  }

  if (msg.type === "rpc") {
    const id = msg.id;
    try {
      const result = await handleRPC(msg.method, msg.params);
      figma.ui.postMessage({ type: "rpc_result", id, ok: true, result });
    } catch (err) {
      const message = err && err.stack ? `${err.message}\n${err.stack}` : String(err);
      figma.ui.postMessage({ type: "rpc_result", id, ok: false, error: message });
    }
  }
};
