---
name: mcpmhwilds
description: Create, copy, rename and plan Monster Hunter Wilds equipment loadouts through the mhwilds-loadouts MCP and the in-game REFramework bridge. Use when the user asks for MH Wilds loadouts, builds, set planning, wishlist items, or says they crafted the pieces for a planned build.
---

# MH Wilds loadouts (mhwilds-loadouts MCP)

Everything is already built and verified in-game. Do not re-explore the codebase or re-probe the game. Use the MCP tools
(`mcp__mhwilds-loadouts__*`, load them with ToolSearch "+mhwilds-loadouts" if deferred) and follow this playbook.
Talk to the user in the language they use (often Indonesian).

## How it works (one paragraph)

The game runs `reframework/autorun/loadout_bridge.lua`. When a hunter is loaded it exports the equipment box, decorations
and all 140 loadouts to `reframework/data/loadout_bridge_inventory.json`, and every weapon/armor/talisman in the game to
`loadout_bridge_catalog.json`. The MCP server (`loadout_mcp/server.js`) reads those, validates requests, and writes a batch to
`loadout_bridge_pending.json`. The bridge applies the batch when the user clicks **Apply pending** (REFramework menu, Insert
key -> Script Generated UI -> Loadout Bridge (MCP)), or automatically if **Auto-apply new batches** is ticked. Result goes to
`loadout_bridge_result.json`. **Undo last apply** reverts the last batch (loadouts and Wishlist).

## Workflow

1. `loadout_status` first: export age, auto-apply setting, pending/last result, plans. If the export is missing or
   stale (user changed gear since), ask them to load the hunter or click **Export now** in the bridge menu.
2. Look things up:
   - `list_loadouts` / `get_loadout` for existing loadouts. Slots are `"page-row"` strings: page 1-14, row 1-10 (e.g. `"2-1"`).
   - `search_equipment` for gear the user OWNS (returns box indices).
   - `search_catalog` for ANY game gear (keys `w:<type>:<id>`, `a:<series>:<part>`, `t:<amuletType>:<lv>`), with
     `ownership: owned|missing`.
   - `list_decorations` for jewels.
3. Make changes:
   - Owned gear only -> `queue_loadout_changes` with ops `set` (base + parts + decorations), `copy` (from/to), `rename`.
     Parts accept a box index, or `-1`/`"empty"` to leave a piece empty (not the weapon).
   - Includes gear not crafted yet -> `plan_build` (see below).
   - Use empty slots by default. Replacing a non-empty slot needs `overwrite: true`, and only when the user asked for it.
   - One batch at a time: a new queue call replaces an unapplied batch unless `append: true`. Several loadouts in one
     request -> one call with many operations.
4. Show the preview (pieces + skill totals) to the user, then tell them the next step:
   - auto-apply off: "Apply pending" in the bridge menu, then reopen the Equipment Loadouts menu.
   - auto-apply on: it applies within a second while the hunter is loaded.
5. When they confirm (or ask), check `loadout_status` for the result (failed count, per-op errors).

## Planned builds (gear the user doesn't have yet)

- `plan_build {name, slot, base?, parts, decorations?, placeholder_weapon?}` creates the loadout now named `[P] <name>`:
  owned pieces are filled, missing pieces stay EMPTY, a missing primary weapon gets a placeholder weapon the user owns,
  and missing craftable pieces are added to the in-game Wishlist. Plans are saved in `loadout_mcp/plans.json`.
- When the user says they crafted everything ("udah craft semua", "done"), call `list_plans` to check, then
  `complete_plan {plan}`. It fills the pieces + planned decorations and removes `[P]`. If something is still missing it
  lists it; `partial: true` fills what's owned and keeps the mark.
- `delete_plan` forgets a plan (does not touch the game). Undo in-game for the loadout/Wishlist.

## Known facts and gotchas

- `list_decorations` counts only jewels in the box (unsocketed). Jewels socketed in other gear are fine to use, since
  applying a loadout moves them. Don't swap a jewel for a worse one just because the box count is 0.
- Loadouts store their own decoration layout per piece. If decorations aren't given for a changed piece, the piece's
  sockets come out empty, so pass decorations explicitly when building a set.
- Loadout names longer than about 24 characters may be cut off in-game.
- The title screen has a blank save; the bridge only exports once a hunter is loaded (HunterId check).
- Changes live in the in-memory save until the game saves normally. Save backup from before the tool existed:
  `Documents\MHWilds_SaveBackups\2026-11-28_before_loadout_mcp`.
- User plays mostly Bow (weapon type 11).

## If something breaks (e.g. after a game update)

- Check `re2_framework_log.txt` in the game folder and `loadout_bridge_result.json` for errors.
- Script errors: the user can press **Reset Scripts** (REFramework menu -> ScriptRunner) after a fix.
- Field/method changes: `reframework/autorun/loadout_probe.lua` (read-only) dumps save structure via "Run probe" /
  "Run probe v2" to `reframework/data/loadout_probe*.json`. Prove any new write path with a `selftest` op (rebuild slot A
  into B, diff, restore) before real writes.
- Code lives in git (game folder root, whitelist `.gitignore`), remote: private `github.com/bayurmdn/mhwilds-loadout-mcp`.
  Commit/push only when the user asks.
