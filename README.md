<p align="center">
  <img src="assets/banner.png" alt="Monster Hunter Wilds Loadout MCP" width="100%">
</p>

<p align="center">
  <b>Stop building equipment loadouts one by one.</b><br>
  Tell Claude the build you want. It fills the loadout slots, adds the gear you're missing to your Wishlist,<br>
  and finishes the build once you've crafted it.
</p>

<p align="center">
  <img alt="Monster Hunter Wilds" src="https://img.shields.io/badge/Monster%20Hunter-Wilds-f5a03a">
  <img alt="REFramework" src="https://img.shields.io/badge/REFramework-Lua-2b3240">
  <img alt="MCP" src="https://img.shields.io/badge/MCP-server-2b3240">
  <img alt="Claude Code" src="https://img.shields.io/badge/Claude%20Code-skill-d97757">
</p>

---

## Why

Monster Hunter Wilds gives you 140 equipment loadout slots, and filling them is slow: pick a slot, pick every piece,
socket every decoration, name it, repeat. Making one set per element, or planning a build you can't craft yet, means
doing that over and over.

This project lets you do it in plain words:

> "Copy my *Bow Raw* set into 2-1 to 2-5, one for each of my bows, named by element."

> "Plan a Weakness Exploit 5 + Agitator 5 bow build in 3-1. I don't have the helm or the charm yet."

> "I crafted everything for *Gore Bow*. Finish it."

## What it does

| | |
|---|---|
| **Batch loadouts** | Create, copy and rename many loadouts at once, with weapon, armor, talisman and decorations. |
| **Build from anything** | Search every weapon, armor piece and talisman in the game, not just what you own: skills, slots, rarity, craftability. |
| **Planned builds** | Gear you don't have yet is left empty, the loadout is marked `[P]`, and the missing pieces go straight to your in-game **Wishlist**. |
| **Finish later** | Say you've crafted it. The missing pieces and their planned decorations are filled in and the `[P]` mark is removed. |
| **Preview first** | Every change shows the resulting pieces and skill totals before anything touches the game. |
| **Safe by design** | Uses only gear you own (nothing is spawned). You apply each batch in-game, and **Undo last apply** reverts it, Wishlist included. |

## How it works

```
 You ──► Claude Code ──► mhwilds-loadouts MCP ──► pending batch ──► in-game bridge ──► your loadouts
                               ▲                                        │
                               └──── gear, loadouts, full catalog ◄─────┘
```

- **In-game bridge** ([`reframework/autorun/loadout_bridge.lua`](reframework/autorun/loadout_bridge.lua)): a REFramework
  script. When your hunter loads it exports your equipment box, decorations, all 140 loadouts and the game's full
  equipment catalog. It applies queued changes when you click **Apply pending**, or automatically if you turn that on.
- **MCP server** ([`loadout_mcp/server.js`](loadout_mcp/server.js)): validates requests against your real inventory,
  previews the result, and queues the batch for the bridge.
- **Claude Code skill** ([`.claude/skills/mcpmhwilds`](.claude/skills/mcpmhwilds/SKILL.md)): tells Claude how to use the
  tools, so a new chat knows the workflow right away (`/mcpmhwilds`).

## Install

Requirements: Monster Hunter Wilds on PC, [REFramework](https://github.com/praydog/REFramework-nightly/releases),
[Node.js](https://nodejs.org) 18+, and [Claude Code](https://claude.com/claude-code).

1. Install REFramework for Monster Hunter Wilds.
2. Copy this repo's files into the game folder (the one with `MonsterHunterWilds.exe`):
   - `reframework/autorun/loadout_bridge.lua` → `reframework/autorun/`
   - `loadout_mcp/`, `.mcp.json` and `.claude/` → the game folder root
3. Run `npm install` inside `loadout_mcp/`.
4. If the game isn't in the default Steam location, fix the path in `.mcp.json`.
5. **Back up your save** (`Steam\userdata\<your id>\2246340`) before the first write.

## Usage

1. Start the game and load your hunter. The bridge exports your data automatically.
2. Open Claude Code in the game folder (approve `mhwilds-loadouts` the first time) and ask for what you want,
   or start with `/mcpmhwilds`.
3. Check the preview. Then in-game press **Insert** → *Script Generated UI* → **Loadout Bridge (MCP)** → **Apply pending**
   (or tick **Auto-apply new batches** once and skip this step).
4. Reopen the Equipment Loadouts menu. Don't like it? **Undo last apply**.

Slots are written `page-row`, e.g. `2-1` is page 2, row 1.

### Tools

| Tool | Purpose |
|---|---|
| `loadout_status` | Export age, pending batch, last result, auto-apply, plans |
| `list_loadouts` / `get_loadout` | Your 140 slots / one loadout in full with skill totals |
| `search_equipment` / `list_decorations` | Gear and decorations you own |
| `search_catalog` | Every weapon, armor piece and talisman in the game |
| `queue_loadout_changes` | Set, copy and rename loadouts in one batch |
| `plan_build` / `list_plans` / `complete_plan` / `delete_plan` | Planned builds with the Wishlist |
| `clear_pending` | Drop a batch that hasn't been applied |

### Files the bridge writes (`reframework/data`)

`loadout_bridge_inventory.json` (your gear and loadouts), `loadout_bridge_catalog.json` (all game equipment),
`loadout_bridge_pending.json` (queued batch, written by the MCP), `loadout_bridge_result.json` (last apply result),
`loadout_bridge_config.json` (auto-apply). Planned builds are kept in `loadout_mcp/plans.json`.

## Notes

- Changes are made to the save in memory and stored by the game's own saving.
- Built by reading the game's data at runtime, so a game update can break it. `reframework/autorun/loadout_probe.lua`
  (read-only) dumps the save structure to help fix it.
- Offline, single-player tool. Use mods at your own risk and keep backups.

This is a fan-made project, not affiliated with or endorsed by Capcom. Monster Hunter is a trademark of Capcom Co., Ltd.
