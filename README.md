# MH Wilds Loadout MCP

Lets Claude (via Claude Code) create Monster Hunter Wilds equipment loadouts and plan builds for you. Two parts:

| Part | File | What it does |
|---|---|---|
| In-game bridge | `reframework/autorun/loadout_bridge.lua` | Exports your gear, loadouts and the full equipment catalog; applies queued changes |
| MCP server | `loadout_mcp/server.js` (registered in `.mcp.json` as `mhwilds-loadouts`) | The tools Claude uses |

Requires REFramework. Keep the game running with your hunter loaded while you use it.

## Everyday use

1. Open a Claude Code session in the game folder (approve `mhwilds-loadouts` the first time).
2. Ask for what you want, for example:
   - "Make 2-1 to 2-5: copy Bow Raw 50 but with each of my bows, named by element"
   - "Rename 1-4 to Bow CL Pierce v2"
   - "Plan a raw bow build with Weakness Exploit 5 and Agitator 5, in 3-1"
3. Claude shows a preview and queues the change.
4. In-game: Insert -> Script Generated UI -> **Loadout Bridge (MCP)** -> **Apply pending**
   (or tick **Auto-apply new batches** once and skip this step).
5. Reopen the Equipment Loadouts menu. **Undo last apply** reverts the last batch (loadouts and Wishlist).

## Planned builds (gear you haven't crafted yet)

- `plan_build` creates the loadout now, named `[P] <name>`: pieces you own are filled in, missing pieces are left
  empty (a missing primary weapon uses a placeholder weapon you own), and missing pieces are added to the Wishlist.
- Craft the pieces, then tell Claude "I crafted everything for <name>" -> `complete_plan` fills them in, applies the
  planned decorations and removes `[P]`.
- `list_plans` shows what's crafted vs still missing. Plans are stored in `loadout_mcp/plans.json` (not committed).

## Tools

`loadout_status`, `list_loadouts`, `get_loadout`, `search_equipment` (owned), `list_decorations`,
`queue_loadout_changes` (set / copy / rename), `search_catalog` (all game gear), `plan_build`, `list_plans`,
`complete_plan`, `delete_plan`, `clear_pending`.

## Files (in `reframework/data`)

- `loadout_bridge_inventory.json`: your equipment box, decorations and 140 loadouts (written by the game)
- `loadout_bridge_catalog.json`: every weapon, armor piece and talisman (written by the game)
- `loadout_bridge_pending.json`: queued changes (written by the MCP)
- `loadout_bridge_result.json`: result of the last apply (written by the game)
- `loadout_bridge_config.json`: auto-apply setting

## Safety notes

- Only gear you own goes into a loadout; nothing is spawned.
- Changes are written to the save in memory and saved by the game's normal saving.
- Save backup from before this was built: `Documents\MHWilds_SaveBackups\2026-11-28_before_loadout_mcp`.
- After a game update, if something breaks: re-run the probe (`loadout_probe.lua`, read-only) and have Claude adjust the bridge.

## Install

1. Install [REFramework](https://github.com/praydog/REFramework-nightly/releases) for Monster Hunter Wilds.
2. Copy `reframework/autorun/loadout_bridge.lua` into the game's `reframework/autorun/` folder.
3. Copy `loadout_mcp/` and `.mcp.json` into the game folder, then run `npm install` inside `loadout_mcp/` (needs Node 18+).
4. Fix the path in `.mcp.json` if your game is installed somewhere else.
5. Start the game, load your hunter (the bridge exports your gear automatically), and open Claude Code in the game folder.
