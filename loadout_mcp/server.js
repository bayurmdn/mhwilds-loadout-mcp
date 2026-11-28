#!/usr/bin/env node
// MCP server: build Monster Hunter Wilds equipment loadouts.
//
// Works together with reframework/autorun/loadout_bridge.lua:
//   game  -> loadout_bridge_inventory.json  (your equipment box + 140 loadouts)
//   MCP   -> loadout_bridge_pending.json    (queued changes)
//   game  -> loadout_bridge_result.json     (after you click "Apply pending" in-game)
//
// Loadout slots are addressed like the in-game menu: "page-row", e.g. "1-10" or "3-4".

import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const DATA_DIR = process.env.MHW_DATA_DIR || path.resolve(HERE, "..", "reframework", "data");
const INVENTORY = path.join(DATA_DIR, "loadout_bridge_inventory.json");
const PENDING = path.join(DATA_DIR, "loadout_bridge_pending.json");
const RESULT = path.join(DATA_DIR, "loadout_bridge_result.json");
const CATALOG = path.join(DATA_DIR, "loadout_bridge_catalog.json");
const BRIDGE_CONFIG = path.join(DATA_DIR, "loadout_bridge_config.json");
const PLANS = process.env.MHW_PLANS_FILE || path.join(HERE, "plans.json");
const PENDING_MARK = "[P] ";

const SLOT_COUNT = 140;
const PARTS = ["weapon", "reserve_weapon", "helm", "body", "arm", "waist", "leg", "talisman"];
const ARMOR_PARTS = ["helm", "body", "arm", "waist", "leg"];
const PART_LABEL = {
  weapon: "Primary", reserve_weapon: "Secondary", helm: "Head", body: "Chest", arm: "Arms",
  waist: "Waist", leg: "Legs", talisman: "Talisman", mantle: "Mantle",
};

// ---------------------------------------------------------------- data access
function readJson(file) {
  if (!fs.existsSync(file)) return null;
  // the Lua side writes plain UTF-8; strip a BOM just in case
  return JSON.parse(fs.readFileSync(file, "utf8").replace(/^﻿/, ""));
}

function arr(x) {
  // Lua's json encodes empty tables as null and sparse tables as objects
  if (x == null) return [];
  if (Array.isArray(x)) return x;
  return Object.keys(x).sort((a, b) => a - b).map((k) => x[k]);
}

function loadInventory() {
  const inv = readJson(INVENTORY);
  if (!inv) {
    throw new Error(
      `No inventory export found at ${INVENTORY}. Start the game, load your hunter, and make sure ` +
      `reframework/autorun/loadout_bridge.lua is installed (REFramework menu -> Script Generated UI -> ` +
      `Loadout Bridge (MCP) -> Export now).`);
  }
  const equipment = arr(inv.equipment).filter((e) => e && !e.error);
  for (const e of equipment) {
    e.skills = arr(e.skills);
    e.decorations = arr(e.decorations);
    e.slots = arr(e.slots);
  }
  const byBox = new Map(equipment.map((e) => [e.box, e]));
  const loadouts = arr(inv.loadouts).map((l) => {
    const parts = l.parts && !Array.isArray(l.parts) ? l.parts : {};
    for (const p of Object.values(parts)) p.decorations = arr(p.decorations);
    return { ...l, parts };
  });
  const decorations = arr(inv.decorations).map((d) => ({ ...d, skills: arr(d.skills) }));
  return { raw: inv, equipment, byBox, loadouts, decorations };
}

// ---------------------------------------------------------------- slots
function parseSlot(s) {
  if (typeof s === "number") {
    if (!Number.isInteger(s) || s < 1 || s > SLOT_COUNT) throw new Error(`Slot number must be 1-${SLOT_COUNT}, got ${s}`);
    return s - 1;
  }
  const m = /^\s*(\d+)\s*[-/:]\s*(\d+)\s*$/.exec(String(s));
  if (!m) throw new Error(`Slot must look like "page-row" (e.g. "2-5"), got "${s}"`);
  const page = +m[1], row = +m[2];
  if (page < 1 || page > 14 || row < 1 || row > 10) throw new Error(`Page must be 1-14 and row 1-10, got "${s}"`);
  return (page - 1) * 10 + (row - 1);
}
const slotLabel = (i) => `${Math.floor(i / 10) + 1}-${(i % 10) + 1}`;
const slotSchema = z.union([z.string(), z.number()]).describe('Loadout slot as "page-row" like the in-game menu, e.g. "1-10" (page 1, row 10). A number 1-140 also works.');

// ---------------------------------------------------------------- equipment helpers
function partOf(item) {
  if (item.category === "weapon") return "weapon";
  if (item.category === "talisman") return "talisman";
  if (item.category === "armor") return item.part;
  return item.category;
}

function fitsPart(item, part) {
  if (part === "weapon" || part === "reserve_weapon") return item.category === "weapon";
  if (part === "talisman") return item.category === "talisman";
  return item.category === "armor" && item.part === part;
}

function resolveItem(inv, part, ref) {
  if (typeof ref === "number") {
    const item = inv.byBox.get(ref);
    if (!item) throw new Error(`${part}: no equipment at box index ${ref}`);
    if (!fitsPart(item, part)) throw new Error(`${part}: box ${ref} is "${item.name}" (${partOf(item)}), which can't go in ${part}`);
    return item;
  }
  const q = String(ref).trim().toLowerCase();
  const candidates = inv.equipment.filter((e) => fitsPart(e, part));
  let hits = candidates.filter((e) => (e.name || "").toLowerCase() === q);
  if (hits.length === 0) hits = candidates.filter((e) => (e.name || "").toLowerCase().includes(q));
  if (hits.length === 1) return hits[0];
  if (hits.length === 0) throw new Error(`${part}: you don't own anything matching "${ref}" that fits this slot`);
  throw new Error(`${part}: "${ref}" is ambiguous: ${hits.slice(0, 8).map((h) => `${h.name} [box ${h.box}]`).join(", ")}. Use the box index.`);
}

function resolveDecoration(inv, ref) {
  if (ref === null || ref === -1) return null;
  const all = new Map();
  for (const d of inv.decorations) all.set(d.id, d);
  for (const e of inv.equipment) for (const d of e.decorations) if (!all.has(d.id)) all.set(d.id, d);
  for (const l of inv.loadouts) for (const p of Object.values(l.parts)) for (const d of p.decorations) if (!all.has(d.id)) all.set(d.id, d);
  if (typeof ref === "number") {
    const d = all.get(ref);
    if (!d) throw new Error(`Unknown decoration id ${ref}`);
    return d;
  }
  const q = String(ref).trim().toLowerCase();
  const list = [...all.values()];
  let hits = list.filter((d) => d.name.toLowerCase() === q);
  if (hits.length === 0) hits = list.filter((d) => d.name.toLowerCase().includes(q));
  if (hits.length === 1) return hits[0];
  if (hits.length === 0) throw new Error(`No known decoration matches "${ref}"`);
  throw new Error(`Decoration "${ref}" is ambiguous: ${hits.slice(0, 8).map((d) => d.name).join(", ")}`);
}

function sumSkills(entries) {
  const total = new Map();
  for (const s of entries) {
    if (!s || !s.name) continue;
    total.set(s.name, (total.get(s.name) || 0) + (s.level || 1));
  }
  return [...total.entries()].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]));
}

function fmtSkills(list) {
  return list.length ? list.map((s) => `${s.name} ${s.level ?? ""}`.trim()).join(", ") : "-";
}

function fmtItem(e) {
  const bits = [`[box ${e.box}]`, e.name];
  if (e.category === "weapon") bits.push(`(${e.weapon_type})`);
  if (e.category === "armor") bits.push(`(${e.part})`);
  if (e.rarity) bits.push(`R${e.rarity}`);
  if (e.slots.length) bits.push(`slots ${e.slots.map((l) => `Lv${l}`).join("/")}`);
  if (e.skills.length) bits.push(`| ${fmtSkills(e.skills)}`);
  return bits.join(" ");
}

// Build the full picture of a loadout (for display + skill totals)
function describeParts(inv, parts) {
  const lines = [];
  const skills = [];
  for (const part of [...PARTS, "mantle"]) {
    const p = parts[part];
    if (!p) continue;
    const item = p.box != null ? inv.byBox.get(p.box) : null;
    const name = p.name || item?.name || "(unknown)";
    const decos = arr(p.decorations);
    let line = `  ${PART_LABEL[part].padEnd(9)} ${name}`;
    if (p.box != null && part !== "mantle") line += ` [box ${p.box}]`;
    if (decos.length) line += `  decos: ${decos.map((d) => d.name).join(", ")}`;
    lines.push(line);
    if (item && part !== "mantle") skills.push(...item.skills);
    for (const d of decos) skills.push(...arr(d.skills));
  }
  const total = sumSkills(skills);
  return { lines, total };
}

// ---------------------------------------------------------------- batches
function autoApplyOn() {
  return !!readJson(BRIDGE_CONFIG)?.auto_apply;
}

function applyHint() {
  return autoApplyOn()
    ? `Auto-apply is ON: the game applies this within a second (if the game is running with your hunter loaded). Reopen the loadout menu to see changes; "Undo last apply" in the bridge menu reverts it.`
    : `Now in-game: REFramework menu (Insert) -> Script Generated UI -> Loadout Bridge (MCP) -> "Apply pending". Reopen the loadout menu to see changes; "Undo last apply" reverts it.`;
}

function writeBatch(inv, ops, summary, append) {
  let all = ops;
  const old = readJson(PENDING);
  const oldApplied = old && ((readJson(RESULT)?.id === old.id) || inv.raw.last_applied_id === old.id);
  if (append && old && !oldApplied) all = [...arr(old.operations), ...ops];
  const id = `batch-${new Date().toISOString().replace(/[-:.TZ]/g, "").slice(0, 14)}-${Math.random().toString(36).slice(2, 6)}`;
  const payload = { id, created: new Date().toISOString(), summary: summary || `${all.length} change(s)`, operations: all };
  fs.writeFileSync(PENDING, JSON.stringify(payload, null, 2), "utf8");
  return { id, count: all.length };
}

// ---------------------------------------------------------------- catalog + plans
function loadCatalog() {
  const cat = readJson(CATALOG);
  if (!cat) throw new Error(`No catalog export found at ${CATALOG}. Load the game with loadout_bridge.lua v3+ (it exports the catalog when your save loads, or via "Export now").`);
  const entries = arr(cat.entries).map((e) => ({ ...e, skills: arr(e.skills), slots: arr(e.slots), materials: arr(e.materials) }));
  return { raw: cat, entries, byKey: new Map(entries.map((e) => [e.key, e])) };
}

function loadPlans() {
  return readJson(PLANS) || { plans: [] };
}
function savePlans(p) {
  fs.writeFileSync(PLANS, JSON.stringify(p, null, 2), "utf8");
}

// owned box items per catalog key (armor: prefer the hunter's gender variant)
function ownedByKey(inv) {
  const m = new Map();
  for (const e of inv.equipment) {
    if (!e.key) continue;
    if (!m.has(e.key)) m.set(e.key, []);
    m.get(e.key).push(e);
  }
  return m;
}

function resolveCatalog(cat, part, ref) {
  if (typeof ref === "string" && /^[wat]:\d+:\d+$/.test(ref)) {
    const e = cat.byKey.get(ref);
    if (!e) throw new Error(`${part}: unknown catalog key ${ref}`);
    if (!fitsPart(e, part)) throw new Error(`${part}: ${e.name} (${partOf(e)}) can't go in ${part}`);
    return e;
  }
  const q = String(ref).trim().toLowerCase();
  const fits = cat.entries.filter((e) => fitsPart(e, part));
  let hits = fits.filter((e) => e.name.toLowerCase() === q);
  if (hits.length === 0) hits = fits.filter((e) => e.name.toLowerCase().includes(q));
  if (hits.length > 1) {
    const craftable = hits.filter((e) => e.craftable !== false);
    if (craftable.length >= 1) hits = craftable;
  }
  if (hits.length === 1) return hits[0];
  if (hits.length === 0) throw new Error(`${part}: nothing in the game data matches "${ref}"`);
  throw new Error(`${part}: "${ref}" is ambiguous: ${hits.slice(0, 8).map((h) => `${h.name} [${h.key}]`).join(", ")}. Use the catalog key.`);
}

function fmtCatalog(e, owned) {
  const bits = [`[${e.key}]`, e.name];
  if (e.category === "weapon") bits.push(`(${e.weapon_type}) atk ${e.attack ?? "?"}${e.affinity ? ` aff ${e.affinity}%` : ""}${e.element_value ? ` ele ${e.element_value}` : ""}`);
  if (e.category === "armor") bits.push(`(${e.part}) def ${e.defense ?? "?"}`);
  if (e.rarity) bits.push(`R${e.rarity}`);
  if (e.slots.length) bits.push(`slots ${e.slots.map((l) => `Lv${l}`).join("/")}`);
  bits.push(owned ? "OWNED" : e.craftable === false ? "not craftable" : "craftable");
  if (e.skills.length) bits.push(`| ${fmtSkills(e.skills)}`);
  return bits.join(" ");
}

// ---------------------------------------------------------------- server
const server = new McpServer({ name: "mhwilds-loadouts", version: "2.0.0" });

const text = (t) => ({ content: [{ type: "text", text: t }] });
const fail = (e) => ({ isError: true, content: [{ type: "text", text: String(e?.message || e) }] });

server.registerTool("loadout_status", {
  title: "Bridge status",
  description: "Check the in-game bridge: when the inventory was last exported, and whether a queued batch is pending or was applied (with its result). Call this first.",
  inputSchema: {},
}, async () => {
  try {
    const out = [];
    const inv = readJson(INVENTORY);
    out.push(inv
      ? `Inventory exported ${inv.exported_at} (${inv.reason}); ${arr(inv.equipment).length} equipment entries, ${arr(inv.loadouts).filter((l) => !l.empty).length}/140 loadouts used, ${arr(inv.decorations).length} decoration types owned.`
      : `No inventory export yet (${INVENTORY}). Load the game with loadout_bridge.lua installed.`);
    const cat = readJson(CATALOG);
    out.push(cat ? `Catalog exported ${cat.exported_at}: ${arr(cat.entries).length} weapons/armor/talismans.` : "No catalog export yet (needs bridge v3).");
    out.push(`Auto-apply: ${autoApplyOn() ? "ON" : "off"}.`);
    const plans = loadPlans().plans;
    if (plans.length) out.push(`Planned builds: ${plans.filter((p) => p.status !== "complete").length} open, ${plans.filter((p) => p.status === "complete").length} complete (see list_plans).`);
    const pending = readJson(PENDING);
    const result = readJson(RESULT);
    if (pending) {
      const applied = (result && result.id === pending.id) || (inv && inv.last_applied_id === pending.id);
      out.push(`Pending batch ${pending.id}: ${arr(pending.operations).length} operation(s) - ${applied ? "APPLIED" : autoApplyOn() ? "waiting for the game (auto-apply is on; the game must be running with your hunter loaded)" : "waiting: click 'Apply pending' in-game (REFramework menu -> Script Generated UI -> Loadout Bridge (MCP))"}.`);
      if (pending.summary) out.push(`  Summary: ${pending.summary}`);
    } else out.push("No pending batch.");
    if (result) {
      out.push(`Last apply: batch ${result.id} at ${result.applied_at}, ${result.failures} failure(s).`);
      arr(result.results).forEach((r, i) => {
        if (r && r.ok === false && r.error) out.push(`  op ${i + 1} failed: ${r.error}`);
        for (const it of arr(r && r.items)) out.push(`  wishlist: ${it.name || it.key} -> ${it.ok ? (it.already ? "already on wishlist" : "added") : "FAILED: " + it.error}`);
      });
    }
    return text(out.join("\n"));
  } catch (e) { return fail(e); }
});

server.registerTool("list_loadouts", {
  title: "List loadouts",
  description: "List the hunter's 140 equipment loadout slots (page-row, name, weapon). Empty slots are summarised unless include_empty is true.",
  inputSchema: { include_empty: z.boolean().optional().describe("List every empty slot individually") },
}, async ({ include_empty }) => {
  try {
    const inv = loadInventory();
    const lines = [];
    const empties = [];
    for (const l of inv.loadouts) {
      if (l.error) { lines.push(`${slotLabel(l.slot)}  <error: ${l.error}>`); continue; }
      if (l.empty) { empties.push(slotLabel(l.slot)); if (include_empty) lines.push(`${slotLabel(l.slot)}  (empty)`); continue; }
      const w = l.parts.weapon?.name || "-";
      const r = l.parts.reserve_weapon?.name;
      lines.push(`${slotLabel(l.slot).padEnd(5)} ${l.name}  —  ${w}${r ? ` / ${r}` : ""}`);
    }
    if (!include_empty) lines.push(`\n${empties.length} empty slots, first few: ${empties.slice(0, 15).join(", ")}`);
    lines.push(`(exported ${inv.raw.exported_at})`);
    return text(lines.join("\n"));
  } catch (e) { return fail(e); }
});

server.registerTool("get_loadout", {
  title: "Get loadout",
  description: "Show one loadout in full: every piece with box index, decorations, and the combined skill totals.",
  inputSchema: { slot: slotSchema },
}, async ({ slot }) => {
  try {
    const inv = loadInventory();
    const s = parseSlot(slot);
    const l = inv.loadouts[s];
    if (!l || l.empty) return text(`Loadout ${slotLabel(s)} is empty.`);
    const { lines, total } = describeParts(inv, l.parts);
    return text([`Loadout ${slotLabel(s)}: "${l.name}"`, ...lines,
      `Skills: ${total.map(([n, v]) => `${n} ${v}`).join(", ") || "-"}`].join("\n"));
  } catch (e) { return fail(e); }
});

server.registerTool("search_equipment", {
  title: "Search owned equipment",
  description: "Search the equipment box (only gear the hunter owns). Returns box indices to use in queue_loadout_changes. Filter by name text, category, armor part, weapon type or skill name.",
  inputSchema: {
    query: z.string().optional().describe("Text in the item name, e.g. 'Gore' or 'Artian'"),
    category: z.enum(["weapon", "armor", "talisman"]).optional(),
    part: z.enum(["helm", "body", "arm", "waist", "leg"]).optional(),
    weapon_type: z.string().optional().describe("e.g. Bow, Heavy Bowgun, Charge Blade"),
    skill: z.string().optional().describe("Skill name text, e.g. 'Critical Eye'"),
    limit: z.number().int().min(1).max(500).optional(),
  },
}, async ({ query, category, part, weapon_type, skill, limit }) => {
  try {
    const inv = loadInventory();
    const q = query?.toLowerCase(), wt = weapon_type?.toLowerCase(), sk = skill?.toLowerCase();
    const exactType = wt && inv.equipment.some((e) => String(e.weapon_type || "").toLowerCase() === wt);
    const typeOk = (e) => {
      const t = String(e.weapon_type || "").toLowerCase();
      return !wt || (exactType ? t === wt : t.includes(wt));
    };
    const hits = inv.equipment.filter((e) =>
      (!q || (e.name || "").toLowerCase().includes(q)) &&
      (!category || e.category === category) &&
      (!part || e.part === part) &&
      typeOk(e) &&
      (!sk || e.skills.some((s) => (s.name || "").toLowerCase().includes(sk))));
    const max = limit ?? 60;
    const lines = hits.slice(0, max).map(fmtItem);
    if (hits.length > max) lines.push(`… ${hits.length - max} more (raise limit or narrow the search)`);
    return text(lines.length ? lines.join("\n") : "No owned equipment matches.");
  } catch (e) { return fail(e); }
});

server.registerTool("list_decorations", {
  title: "List owned decorations",
  description: "List decorations in the decoration box with counts, skills and slot level. acc_type 0/1 separates weapon vs armor decorations.",
  inputSchema: {
    query: z.string().optional().describe("Text in decoration or skill name"),
    max_slot_level: z.number().int().min(1).max(4).optional(),
  },
}, async ({ query, max_slot_level }) => {
  try {
    const inv = loadInventory();
    const q = query?.toLowerCase();
    const hits = inv.decorations.filter((d) =>
      (!q || d.name.toLowerCase().includes(q) || d.skills.some((s) => (s.name || "").toLowerCase().includes(q))) &&
      (!max_slot_level || (d.slot_level ?? 0) <= max_slot_level));
    return text(hits.map((d) => `${d.name} x${d.num}  [id ${d.id}, Lv${d.slot_level}, type ${d.acc_type}]  ${fmtSkills(d.skills)}`).join("\n") || "No matching decorations.");
  } catch (e) { return fail(e); }
});

const itemRef = z.union([z.number().int(), z.string()]);
const partsSchema = z.object(Object.fromEntries(PARTS.map((p) => [p, itemRef.optional()]))).partial();
const decoSchema = z.object(Object.fromEntries(PARTS.map((p) => [p, z.array(z.union([z.number().int(), z.string(), z.null()])).max(3).optional()]))).partial();

const opSchema = z.object({
  op: z.enum(["set", "copy", "rename"]).describe(
    "set: build loadout in `slot` (optionally starting from `base`) and override `parts`; copy: copy loadout `from` into `slot`; rename: just rename `slot`"),
  slot: slotSchema.describe("Target loadout slot, \"page-row\""),
  name: z.string().max(40).optional().describe("Loadout name to set"),
  from: slotSchema.optional().describe("copy: source slot"),
  base: slotSchema.optional().describe("set: copy this loadout first (keeps its mantle, decorations, colors), then override parts"),
  parts: partsSchema.optional().describe("set: pieces to place. Each value is a box index (number), an exact/unique item name, or -1 / 'empty' to leave that piece empty (not allowed for weapon). Keys: weapon, reserve_weapon, helm, body, arm, waist, leg, talisman"),
  decorations: decoSchema.optional().describe("set: optional decoration list per part (names or ids, null = empty socket). If omitted, decorations are kept from the base loadout when the piece is unchanged, otherwise whatever is currently socketed on that piece."),
});

server.registerTool("queue_loadout_changes", {
  title: "Queue loadout changes",
  description:
    "Validate and queue loadout changes for the game. Nothing changes until the player clicks 'Apply pending' in-game " +
    "(REFramework menu -> Script Generated UI -> Loadout Bridge (MCP)). Only owned equipment can be used. Returns a preview of each resulting loadout. " +
    "Overwriting a non-empty slot requires overwrite=true. By default replaces any not-yet-applied batch; set append=true to add to it.",
  inputSchema: {
    operations: z.array(opSchema).min(1).max(140),
    summary: z.string().max(200).optional().describe("One line shown in-game describing the batch"),
    overwrite: z.boolean().optional().describe("Allow replacing loadouts that are not empty"),
    append: z.boolean().optional().describe("Append to an existing, not-yet-applied pending batch"),
  },
}, async ({ operations, summary, overwrite, append }) => {
  try {
    const inv = loadInventory();
    const state = inv.loadouts.map((l) => structuredClone(l)); // simulated result for previews
    const outOps = [];
    const preview = [];
    const warnings = [];

    for (const [i, op] of operations.entries()) {
      const where = `operation ${i + 1} (${op.op} ${op.slot})`;
      const slot = parseSlot(op.slot);
      const target = state[slot];
      if (!target.empty && !overwrite && op.op !== "rename") {
        throw new Error(`${where}: slot ${slotLabel(slot)} already holds "${target.name}". Pass overwrite=true to replace it, or pick an empty slot.`);
      }
      if (op.name && op.name.length > 24) warnings.push(`${where}: name "${op.name}" is long and may be cut off in-game.`);
      const out = { op: op.op, slot };
      if (op.name) out.name = op.name;

      if (op.op === "rename") {
        if (!op.name) throw new Error(`${where}: rename needs a name`);
        if (target.empty) throw new Error(`${where}: slot ${slotLabel(slot)} is empty`);
        target.name = op.name;
      } else if (op.op === "copy") {
        if (op.from == null) throw new Error(`${where}: copy needs 'from'`);
        const from = parseSlot(op.from);
        if (from === slot) throw new Error(`${where}: from and slot are the same`);
        if (state[from].empty) throw new Error(`${where}: source ${slotLabel(from)} is empty`);
        out.from = from;
        out.to = slot; // the Lua bridge's copy op uses from/to
        state[slot] = { ...structuredClone(state[from]), slot, name: op.name || state[from].name };
      } else if (op.op === "set") {
        let parts = {};
        if (op.base != null) {
          const base = parseSlot(op.base);
          if (state[base].empty) throw new Error(`${where}: base ${slotLabel(base)} is empty`);
          out.base = base;
          parts = structuredClone(state[base].parts);
        } else if (!target.empty) {
          parts = structuredClone(target.parts);
        }
        if (!op.parts || Object.keys(op.parts).length === 0) {
          if (op.base == null) throw new Error(`${where}: set needs parts and/or base`);
        }
        out.parts = {};
        for (const [part, ref] of Object.entries(op.parts || {})) {
          if (ref == null) continue;
          if (ref === -1 || String(ref).toLowerCase() === "empty") {
            if (part === "weapon") throw new Error(`${where}: the primary weapon cannot be empty`);
            out.parts[part] = -1;
            delete parts[part];
            continue;
          }
          const item = resolveItem(inv, part, ref);
          out.parts[part] = item.box;
          const keepDecos = parts[part] && parts[part].box === item.box;
          parts[part] = { box: item.box, name: item.name, decorations: keepDecos ? parts[part].decorations : item.decorations };
        }
        if (op.decorations) {
          out.decorations = {};
          for (const [part, list] of Object.entries(op.decorations)) {
            if (!list) continue;
            const box = out.parts[part] ?? parts[part]?.box;
            if (box == null) throw new Error(`${where}: decorations given for ${part} but the loadout has no ${part}`);
            const item = inv.byBox.get(box);
            const decos = list.map((r) => resolveDecoration(inv, r));
            const slots = item?.slots || [];
            decos.forEach((d, k) => {
              if (!d) return;
              if (k >= slots.length) throw new Error(`${where}: ${item?.name} has only ${slots.length} decoration slot(s)`);
              if (d.slot_level != null && d.slot_level > slots[k]) {
                throw new Error(`${where}: ${d.name} (Lv${d.slot_level}) does not fit slot ${k + 1} of ${item.name} (Lv${slots[k]}). Order decorations to match slot levels: ${slots.map((l) => `Lv${l}`).join("/")}`);
              }
            });
            out.decorations[part] = decos.map((d) => (d ? d.id : -1));
            // always send three entries so stale sockets are cleared
            while (out.decorations[part].length < 3) out.decorations[part].push(-1);
            parts[part] = { ...parts[part], decorations: decos.filter(Boolean) };
          }
        }
        state[slot] = { ...target, slot, empty: false, name: op.name || (op.base != null ? state[parseSlot(op.base)].name : target.name) || "New Loadout", parts };
        if (!op.name && target.empty) out.name = state[slot].name;
      }
      outOps.push(out);
      const res = state[slot];
      const { lines, total } = describeParts(inv, res.parts);
      preview.push([`${slotLabel(slot)} → "${res.name}"`, ...lines, `  Skills: ${total.map(([n, v]) => `${n} ${v}`).join(", ") || "-"}`].join("\n"));
    }

    const { id, count } = writeBatch(inv, outOps, summary, append);

    return text([
      `Queued batch ${id} with ${count} operation(s).`,
      applyHint(),
      ...(warnings.length ? ["", "Warnings:", ...warnings] : []),
      "", "Preview:", ...preview,
    ].join("\n"));
  } catch (e) { return fail(e); }
});

// ================================================================ build planner
server.registerTool("search_catalog", {
  title: "Search all game equipment",
  description:
    "Search every weapon, armor piece and talisman in the game (not just owned) to plan builds. Shows catalog keys " +
    "(w:/a:/t:), stats, slots, skills, whether it's craftable and whether you already own it.",
  inputSchema: {
    query: z.string().optional().describe("Text in the name"),
    category: z.enum(["weapon", "armor", "talisman"]).optional(),
    part: z.enum(["helm", "body", "arm", "waist", "leg"]).optional(),
    weapon_type: z.string().optional(),
    skill: z.string().optional().describe("Skill name text"),
    ownership: z.enum(["any", "owned", "missing"]).optional(),
    include_uncraftable: z.boolean().optional().describe("Include entries with no recipe (default false)"),
    min_rarity: z.number().int().optional(),
    limit: z.number().int().min(1).max(300).optional(),
  },
}, async ({ query, category, part, weapon_type, skill, ownership, include_uncraftable, min_rarity, limit }) => {
  try {
    const inv = loadInventory();
    const cat = loadCatalog();
    const owned = ownedByKey(inv);
    const q = query?.toLowerCase(), wt = weapon_type?.toLowerCase(), sk = skill?.toLowerCase();
    const hits = cat.entries.filter((e) =>
      (!q || e.name.toLowerCase().includes(q)) &&
      (!category || e.category === category) &&
      (!part || e.part === part) &&
      (!wt || String(e.weapon_type || "").toLowerCase() === wt || (!cat.entries.some((x) => String(x.weapon_type || "").toLowerCase() === wt) && String(e.weapon_type || "").toLowerCase().includes(wt))) &&
      (!sk || e.skills.some((s) => (s.name || "").toLowerCase().includes(sk))) &&
      (include_uncraftable || e.craftable !== false || owned.has(e.key)) &&
      (!min_rarity || (e.rarity ?? 0) >= min_rarity) &&
      (!ownership || ownership === "any" || (ownership === "owned") === owned.has(e.key)));
    hits.sort((a, b) => (b.rarity ?? 0) - (a.rarity ?? 0) || a.name.localeCompare(b.name));
    const max = limit ?? 60;
    const lines = hits.slice(0, max).map((e) => fmtCatalog(e, owned.has(e.key)));
    if (hits.length > max) lines.push(`… ${hits.length - max} more`);
    return text(lines.join("\n") || "Nothing matches.");
  } catch (e) { return fail(e); }
});

function validateDecos(where, itemName, slots, decos) {
  decos.forEach((d, k) => {
    if (!d) return;
    if (k >= slots.length) throw new Error(`${where}: ${itemName} has only ${slots.length} decoration slot(s)`);
    if (d.slot_level != null && d.slot_level > slots[k]) {
      throw new Error(`${where}: ${d.name} (Lv${d.slot_level}) does not fit slot ${k + 1} of ${itemName} (Lv${slots[k]}). Slots are ${slots.map((l) => `Lv${l}`).join("/")}`);
    }
  });
}

function sumMaterials(entries) {
  const m = new Map();
  for (const e of entries) for (const x of e.materials) m.set(x.item, (m.get(x.item) || 0) + (x.num || 1));
  return [...m.entries()].sort((a, b) => b[1] - a[1]);
}

function findPlan(plans, ref) {
  const r = String(ref).trim().toLowerCase();
  let p = plans.find((x) => x.id.toLowerCase() === r) || plans.find((x) => x.name.toLowerCase() === r);
  if (!p) { try { const s = parseSlot(ref); p = plans.find((x) => x.slot === s && x.status !== "complete") || plans.find((x) => x.slot === s); } catch { /* not a slot */ } }
  if (!p) p = plans.find((x) => x.name.toLowerCase().includes(r));
  if (!p) throw new Error(`No planned build matches "${ref}". Use list_plans.`);
  return p;
}

server.registerTool("plan_build", {
  title: "Plan a build (owned + not-yet-crafted gear)",
  description:
    "Create a planned build from any game equipment. Pieces you own go into the loadout now; pieces you don't own are left EMPTY " +
    `and the loadout is named with a "${PENDING_MARK.trim()}" mark. Missing craftable pieces are added to the in-game Wishlist. ` +
    "The primary weapon can't be empty: if it's missing, a placeholder weapon you own is used (placeholder_weapon, else the base loadout's weapon). " +
    "When the player says they crafted everything, call complete_plan.",
  inputSchema: {
    name: z.string().min(1).max(30).describe("Build name (without the pending mark)"),
    slot: slotSchema.describe("Loadout slot to create it in, \"page-row\""),
    base: slotSchema.optional().describe("Copy this loadout first (keeps its mantle, colors and any parts you don't specify)"),
    parts: partsSchema.describe("Pieces: catalog key (w:/a:/t:), unique item name, or a box index of an owned item"),
    decorations: decoSchema.optional().describe("Decorations per part (names or ids, null = empty socket). For not-yet-owned pieces they're saved in the plan and applied by complete_plan."),
    placeholder_weapon: itemRef.optional().describe("Owned weapon (box index or name) to use until the planned weapon is crafted"),
    add_to_wishlist: z.boolean().optional().describe("Add missing pieces to the in-game Wishlist (default true)"),
    overwrite: z.boolean().optional().describe("Allow replacing a non-empty loadout slot"),
    append: z.boolean().optional().describe("Append to a not-yet-applied pending batch"),
  },
}, async ({ name, slot, base, parts, decorations, placeholder_weapon, add_to_wishlist, overwrite, append }) => {
  try {
    const inv = loadInventory();
    const cat = loadCatalog();
    const owned = ownedByKey(inv);
    const s = parseSlot(slot);
    const target = inv.loadouts[s];
    if (target && !target.empty && !overwrite) throw new Error(`Slot ${slotLabel(s)} already holds "${target.name}". Pass overwrite=true or pick an empty slot.`);
    let baseSlot = null;
    if (base != null) {
      baseSlot = parseSlot(base);
      if (inv.loadouts[baseSlot]?.empty) throw new Error(`Base ${slotLabel(baseSlot)} is empty`);
    }

    const usedBoxes = new Set();
    const planParts = {};
    const opParts = {};
    const missing = [];
    const warnings = [];
    for (const [part, ref] of Object.entries(parts)) {
      if (ref == null) continue;
      let entry;
      if (typeof ref === "number") {
        const item = resolveItem(inv, part, ref);
        entry = item.key ? cat.byKey.get(item.key) : null;
        planParts[part] = { key: item.key || null, name: item.name, box: item.box, owned: true };
        opParts[part] = item.box;
        usedBoxes.add(item.box);
        continue;
      }
      entry = resolveCatalog(cat, part, ref);
      const have = (owned.get(entry.key) || []).find((x) => !usedBoxes.has(x.box));
      if (have) {
        planParts[part] = { key: entry.key, name: entry.name, box: have.box, owned: true };
        opParts[part] = have.box;
        usedBoxes.add(have.box);
      } else {
        planParts[part] = { key: entry.key, name: entry.name, box: null, owned: false };
        missing.push(entry);
        if (entry.craftable === false) warnings.push(`${entry.name} has no recipe (event/random/unavailable) - it can't be wishlisted or crafted normally.`);
        if (part === "weapon") {
          let ph = null;
          if (placeholder_weapon != null) ph = resolveItem(inv, "weapon", placeholder_weapon);
          else if (baseSlot != null && inv.loadouts[baseSlot].parts.weapon) ph = inv.byBox.get(inv.loadouts[baseSlot].parts.weapon.box);
          else if (target && !target.empty && target.parts.weapon) ph = inv.byBox.get(target.parts.weapon.box);
          if (!ph) throw new Error(`The planned weapon ${entry.name} isn't owned yet and the primary weapon can't be empty. Pass placeholder_weapon (an owned weapon) or a base loadout.`);
          opParts.weapon = ph.box;
          planParts.weapon.placeholder_box = ph.box;
          planParts.weapon.placeholder_name = ph.name;
        } else {
          opParts[part] = -1;
        }
      }
    }

    // decorations: validate and split into now (owned pieces) and later (missing pieces)
    const planDecos = {};
    const opDecos = {};
    for (const [part, list] of Object.entries(decorations || {})) {
      if (!list) continue;
      const pp = planParts[part];
      if (!pp) throw new Error(`decorations given for ${part} but that part isn't in the plan's parts`);
      const decos = list.map((r) => resolveDecoration(inv, r));
      const slots = pp.owned ? (inv.byBox.get(pp.box)?.slots || []) : (cat.byKey.get(pp.key)?.slots || []);
      validateDecos(`decorations.${part}`, pp.name, slots, decos);
      const ids = decos.map((d) => (d ? d.id : -1));
      while (ids.length < 3) ids.push(-1);
      planDecos[part] = ids;
      if (pp.owned) opDecos[part] = ids;
    }

    const complete = missing.length === 0;
    const loadoutName = (complete ? "" : PENDING_MARK) + name;
    const ops = [{ op: "set", slot: s, name: loadoutName, parts: opParts }];
    if (baseSlot != null) ops[0].base = baseSlot;
    if (Object.keys(opDecos).length) ops[0].decorations = opDecos;
    const wishKeys = missing.filter((e) => e.craftable !== false).map((e) => e.key);
    if (wishKeys.length && add_to_wishlist !== false) ops.push({ op: "wishlist_add", keys: wishKeys });

    const { id: batchId } = writeBatch(inv, ops, `${complete ? "Build" : "Planned build"}: ${loadoutName} in ${slotLabel(s)}${wishKeys.length && add_to_wishlist !== false ? ` + wishlist ${wishKeys.length}` : ""}`, append);

    const plans = loadPlans();
    const plan = {
      id: `plan-${Date.now().toString(36)}`, name, slot: s, base: baseSlot, status: complete ? "complete" : "pending",
      parts: planParts, decorations: planDecos, created: new Date().toISOString(), batch: batchId,
    };
    plans.plans.push(plan);
    savePlans(plans);

    // preview: skills of the full planned build
    const skillSrc = [];
    for (const pp of Object.values(planParts)) {
      const e = pp.key ? cat.byKey.get(pp.key) : null;
      const item = pp.owned ? inv.byBox.get(pp.box) : null;
      skillSrc.push(...((e?.skills) || (item?.skills) || []));
    }
    for (const ids of Object.values(planDecos)) for (const idd of ids) { if (idd >= 0) { const d = resolveDecoration(inv, idd); skillSrc.push(...d.skills); } }
    // pieces inherited from the base loadout (not overridden) count too
    const inherited = [];
    if (baseSlot != null) {
      for (const part of PARTS) {
        const bp = inv.loadouts[baseSlot].parts[part];
        if (planParts[part] || !bp) continue;
        inherited.push(`${PART_LABEL[part]}: ${bp.name}`);
        skillSrc.push(...(inv.byBox.get(bp.box)?.skills || []));
        for (const d of arr(bp.decorations)) skillSrc.push(...arr(d.skills));
      }
    }
    // planned pieces keep their decorations from the base only if the piece is the same; otherwise none counted
    const lines = [
      `Plan ${plan.id} "${name}" → loadout ${slotLabel(s)} named "${loadoutName}". Queued batch ${batchId}.`,
      applyHint(), "",
      ...PARTS.filter((p) => planParts[p]).map((p) => {
        const pp = planParts[p];
        return `  ${PART_LABEL[p].padEnd(9)} ${pp.name}  ${pp.owned ? `OWNED [box ${pp.box}]` : `MISSING${pp.placeholder_name ? ` (placeholder: ${pp.placeholder_name})` : " (left empty)"}`}`;
      }),
      ...(inherited.length ? [`  From base ${slotLabel(baseSlot)}: ${inherited.join(", ")}`] : []),
      `  Planned skills (incl. decorations): ${sumSkills(skillSrc).map(([n, v]) => `${n} ${v}`).join(", ") || "-"}`,
    ];
    if (missing.length) {
      lines.push("", `Missing ${missing.length} piece(s)${add_to_wishlist !== false ? `, ${wishKeys.length} being added to the Wishlist` : ""}. Materials needed:`);
      lines.push(...sumMaterials(missing).map(([n, c]) => `  ${n} x${c}`));
      lines.push("", `When you've crafted them, ask to complete plan "${name}".`);
    }
    if (warnings.length) lines.push("", "Warnings:", ...warnings.map((w) => `  ${w}`));
    return text(lines.join("\n"));
  } catch (e) { return fail(e); }
});

server.registerTool("list_plans", {
  title: "List planned builds",
  description: "List planned builds and, using the latest inventory export, which of their pieces are owned now (ready to complete) or still missing.",
  inputSchema: { include_complete: z.boolean().optional() },
}, async ({ include_complete }) => {
  try {
    const inv = loadInventory();
    const owned = ownedByKey(inv);
    const plans = loadPlans().plans.filter((p) => include_complete || p.status !== "complete");
    if (!plans.length) return text("No open planned builds.");
    const out = [];
    for (const p of plans) {
      const ld = inv.loadouts[p.slot];
      const missingNow = Object.entries(p.parts).filter(([, pp]) => !pp.owned && !(owned.get(pp.key) || []).length);
      const newlyOwned = Object.entries(p.parts).filter(([, pp]) => !pp.owned && (owned.get(pp.key) || []).length);
      out.push(`${p.id}  "${p.name}"  slot ${slotLabel(p.slot)} (in game: ${ld?.empty ? "empty" : `"${ld?.name}"`})  status: ${p.status}`);
      if (p.status !== "complete") {
        out.push(`   now owned: ${newlyOwned.map(([, pp]) => pp.name).join(", ") || "-"}`);
        out.push(`   still missing: ${missingNow.map(([, pp]) => pp.name).join(", ") || "none - ready to complete"}`);
      }
    }
    return text(out.join("\n"));
  } catch (e) { return fail(e); }
});

server.registerTool("complete_plan", {
  title: "Complete a planned build",
  description:
    "After the player crafted the missing pieces: fill them into the planned loadout (with planned decorations) and remove the pending mark. " +
    "Fails listing what's still missing unless partial=true (fills what's owned, keeps the mark).",
  inputSchema: {
    plan: z.string().describe("Plan id, build name, or its loadout slot \"page-row\""),
    partial: z.boolean().optional(),
    append: z.boolean().optional(),
  },
}, async ({ plan: ref, partial, append }) => {
  try {
    const inv = loadInventory();
    const cat = loadCatalog();
    const owned = ownedByKey(inv);
    const plans = loadPlans();
    const p = findPlan(plans.plans, ref);
    const usedBoxes = new Set(Object.values(p.parts).filter((pp) => pp.owned).map((pp) => pp.box));
    const opParts = {};
    const opDecos = {};
    const still = [];
    for (const [part, pp] of Object.entries(p.parts)) {
      let box = pp.owned ? pp.box : null;
      if (box == null) {
        const have = (owned.get(pp.key) || []).find((x) => !usedBoxes.has(x.box));
        if (have) { box = have.box; usedBoxes.add(box); }
      }
      if (box == null) { still.push(cat.byKey.get(pp.key) || { name: pp.name, materials: [] }); continue; }
      opParts[part] = box;
      if (p.decorations?.[part]) opDecos[part] = p.decorations[part];
    }
    if (still.length && !partial) {
      return fail(`Plan "${p.name}" still needs: ${still.map((e) => e.name).join(", ")}.\nMaterials: ${sumMaterials(still).map(([n, c]) => `${n} x${c}`).join(", ") || "?"}\n` +
        `(If you just crafted them, make sure the game re-exported: Loadout Bridge -> Export now. Or pass partial=true.)`);
    }
    const ld = inv.loadouts[p.slot];
    const warn = [];
    if (ld && !ld.empty && ld.name !== PENDING_MARK + p.name && ld.name !== p.name) {
      warn.push(`Note: slot ${slotLabel(p.slot)} is now named "${ld.name}", not "${PENDING_MARK}${p.name}". It will be overwritten with this build.`);
    }
    const done = still.length === 0;
    const op = { op: "set", slot: p.slot, name: (done ? "" : PENDING_MARK) + p.name, parts: opParts };
    if ((!ld || ld.empty) && p.base != null) op.base = p.base; // planned loadout was never applied: start from the base again
    if (Object.keys(opDecos).length) op.decorations = opDecos;
    const { id } = writeBatch(inv, [op], `${done ? "Complete" : "Update"} planned build ${p.name} in ${slotLabel(p.slot)}`, append);
    p.status = done ? "complete" : "pending";
    p.completed_batch = id;
    for (const [part, box] of Object.entries(opParts)) { if (p.parts[part]) { p.parts[part].owned = true; p.parts[part].box = box; } }
    savePlans(plans);
    const { lines, total } = describeParts(inv, Object.fromEntries(Object.entries(opParts).map(([k, b]) => [k, { box: b, name: inv.byBox.get(b)?.name, decorations: (opDecos[k] || []).filter((x) => x >= 0).map((x) => resolveDecoration(inv, x)) }])));
    return text([
      `Queued batch ${id}: ${done ? "completing" : "partially filling"} "${p.name}" in ${slotLabel(p.slot)}.`, applyHint(), ...warn, "",
      ...lines, `  Skills: ${total.map(([n, v]) => `${n} ${v}`).join(", ") || "-"}`,
      ...(still.length ? ["", `Still missing: ${still.map((e) => e.name).join(", ")}`] : []),
    ].join("\n"));
  } catch (e) { return fail(e); }
});

server.registerTool("delete_plan", {
  title: "Delete a planned build",
  description: "Forget a planned build (does not change the in-game loadout or Wishlist).",
  inputSchema: { plan: z.string() },
}, async ({ plan: ref }) => {
  try {
    const plans = loadPlans();
    const p = findPlan(plans.plans, ref);
    plans.plans = plans.plans.filter((x) => x !== p);
    savePlans(plans);
    return text(`Deleted plan ${p.id} "${p.name}".`);
  } catch (e) { return fail(e); }
});

server.registerTool("clear_pending", {
  title: "Clear pending batch",
  description: "Delete the queued (not yet applied) batch so nothing gets applied in-game.",
  inputSchema: {},
}, async () => {
  try {
    if (fs.existsSync(PENDING)) fs.unlinkSync(PENDING);
    return text("Pending batch cleared.");
  } catch (e) { return fail(e); }
});

const transport = new StdioServerTransport();
await server.connect(transport);
