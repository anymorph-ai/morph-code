import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

const codePath = path.resolve(path.dirname(new URL(import.meta.url).pathname), "code.js");
const source = fs.readFileSync(codePath, "utf8");

// Minimal realistic Figma Plugin API mock covering dynamic-page + styles + variables + exportAsync.
const posted = [];
const storage = new Map();
const loadedFonts = [];
let undoCommits = 0;

const textNode = {
  id: "10:2",
  name: "Headline",
  type: "TEXT",
  visible: true,
  x: 60,
  y: 92,
  width: 800,
  height: 58,
  characters: "Old title",
  fontName: { family: "NanumSquare", style: "Bold" },
  fontSize: 48,
  textStyleId: "",
  textAutoResize: "HEIGHT",
  fills: [{ type: "SOLID", color: { r: 0.067, g: 0.067, b: 0.075 } }],
  getRangeAllFontNames: () => [{ family: "NanumSquare", style: "Bold" }],
  setTextStyleIdAsync: async (id) => {
    textNode.textStyleId = id;
  },
};

const cardNode = {
  id: "10:3",
  name: "Metric Card",
  type: "FRAME",
  visible: true,
  x: 60,
  y: 220,
  width: 560,
  height: 300,
  cornerRadius: 20,
  layoutMode: "VERTICAL",
  itemSpacing: 12,
  paddingTop: 24,
  paddingRight: 24,
  paddingBottom: 24,
  paddingLeft: 24,
  primaryAxisAlignItems: "MIN",
  counterAxisAlignItems: "MIN",
  primaryAxisSizingMode: "FIXED",
  counterAxisSizingMode: "FIXED",
  fills: [],
  strokes: [],
  children: [],
};

const slideFrame = {
  id: "10:1",
  name: "01 - QA Slide",
  type: "FRAME",
  visible: true,
  x: 0,
  y: 0,
  width: 1920,
  height: 1080,
  children: [textNode, cardNode],
  exportAsync: async (settings) => {
    assert.equal(settings.format, "PNG");
    assert.equal(settings.constraint.value, 1.5);
    return new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  },
};
textNode.parent = slideFrame;
cardNode.parent = slideFrame;

const page = {
  id: "1:1",
  name: "  [KR] Service Deck  ",
  type: "PAGE",
  children: [slideFrame],
  selection: [],
  loadAsync: async () => {},
};
slideFrame.parent = page;

const nodesById = new Map([
  [page.id, page],
  [slideFrame.id, slideFrame],
  [textNode.id, textNode],
  [cardNode.id, cardNode],
]);

const mockFigma = {
  fileKey: "4nD18eSmNENpw9YCMis3B4",
  editorType: "figma",
  mixed: Symbol("mixed"),
  root: { name: "Demo-Deck", children: [page] },
  currentPage: page,
  showUI: () => {},
  on: () => {},
  commitUndo: () => {
    undoCommits++;
  },
  viewport: { scrollAndZoomIntoView: () => {} },
  setCurrentPageAsync: async (pg) => {
    mockFigma.currentPage = pg;
  },
  getNodeByIdAsync: async (id) => nodesById.get(id) || null,
  loadFontAsync: async (fn) => {
    loadedFonts.push(`${fn.family}::${fn.style}`);
  },
  listAvailableFontsAsync: async () => [
    { fontName: { family: "Pretendard", style: "Regular" } },
    { fontName: { family: "Pretendard", style: "Medium" } },
    { fontName: { family: "NanumSquare", style: "Bold" } },
  ],
  getLocalTextStylesAsync: async () => [
    { id: "S:title", name: "PageTitle48", fontName: { family: "NanumSquare", style: "Bold" }, fontSize: 48 },
  ],
  getLocalPaintStylesAsync: async () => [],
  getLocalEffectStylesAsync: async () => [],
  variables: {
    getLocalVariableCollectionsAsync: async () => [
      { id: "C:1", name: "Tokens", defaultModeId: "M:1", modes: [{ modeId: "M:1", name: "Light" }] },
    ],
    getLocalVariablesAsync: async () => [
      {
        id: "V:bg",
        name: "Background/Base",
        resolvedType: "COLOR",
        variableCollectionId: "C:1",
        valuesByMode: { "M:1": { r: 1, g: 1, b: 1 } },
      },
    ],
    setBoundVariableForPaint: (paint, field, variable) => ({
      ...paint,
      boundVariables: { [field]: { type: "VARIABLE_ALIAS", id: variable.id } },
    }),
  },
  clientStorage: {
    getAsync: async (k) => storage.get(k),
    setAsync: async (k, v) => {
      storage.set(k, v);
    },
  },
  ui: {
    postMessage: (m) => posted.push(m),
    onmessage: null,
  },
};

vm.runInNewContext(source, { figma: mockFigma, __html__: "", Set, Map, Uint8Array, Promise, JSON, Math, Object, Array, String, Number });

async function rpc(method, params) {
  posted.length = 0;
  await mockFigma.ui.onmessage({ type: "rpc", id: "req-1", method, params });
  const reply = posted.find((m) => m.type === "rpc_result" && m.id === "req-1");
  assert.ok(reply, `missing rpc_result for ${method}`);
  assert.equal(reply.ok, true, `rpc ${method} failed: ${reply.error}`);
  return reply.result;
}

const tree = await rpc("get_tree", { pageName: "[KR] Service Deck", depth: 3 });
assert.equal(tree.nodeCount, 4);
assert.equal(tree.tree.children[0].children[1].layoutMode, "VERTICAL");

const fonts = await rpc("list_fonts", { query: "pretendard" });
assert.equal(fonts.fonts.length, 1);
assert.deepEqual([...fonts.fonts[0].styles], ["Regular", "Medium"]);

const styles = await rpc("get_styles", { includeVariables: true });
assert.equal(styles.textStyles[0].name, "PageTitle48");
assert.equal(styles.variables[0].value, "#ffffff");

const execRes = await rpc("exec", {
  code: `
    const txt = await figma.getNodeByIdAsync("10:2");
    const card = await figma.getNodeByIdAsync("10:3");
    await helpers.applyTextStyle(txt, "PageTitle48");
    await helpers.setText(txt, "AI 검색에서 브랜드가 먼저 추천되게");
    await helpers.applyVariableFill(card, "Background/Base");
    console.log("updated slide");
    return { text: txt.characters, styleId: txt.textStyleId, fillVar: card.fills[0].boundVariables.color.id };
  `,
});
assert.equal(execRes.result.text, "AI 검색에서 브랜드가 먼저 추천되게");
assert.equal(execRes.result.styleId, "S:title");
assert.equal(execRes.result.fillVar, "V:bg");
assert.equal(undoCommits, 1);
assert.ok(loadedFonts.includes("NanumSquare::Bold"));

const execById = await rpc("exec", {
  code: `
    const txt = await figma.getNodeByIdAsync("10:2");
    const card = await figma.getNodeByIdAsync("10:3");
    await helpers.applyTextStyle(txt, "S:title");
    await helpers.applyVariableFill(card, "V:bg");
    return { styleId: txt.textStyleId, fillVar: card.fills[0].boundVariables.color.id };
  `,
});
assert.equal(execById.result.styleId, "S:title");
assert.equal(execById.result.fillVar, "V:bg");
assert.equal(undoCommits, 2);

const exp = await rpc("export_nodes", { nodeIds: ["10:1"], format: "PNG", scale: 1.5 });
assert.equal(exp.exports.length, 1);
assert.equal(
  Buffer.from(exp.exports[0].base64, "base64").toString("hex"),
  "89504e470d0a1a0a",
);

console.log("figma-plugin/code.test.mjs: all assertions passed");
