-- loadout_bridge.lua
-- Bridge between the "mhwilds-loadouts" MCP server and Monster Hunter Wilds.
--
--  * EXPORT (read-only): writes reframework/data/loadout_bridge_inventory.json with
--    your equipment box and all 140 equipment loadouts. Runs each time a hunter
--    is loaded, after every apply, and from the "Export now" button. Nothing is
--    exported or applied while no hunter is loaded (title screen).
--  * APPLY: reads reframework/data/loadout_bridge_pending.json and changes loadout
--    slots ONLY when you click "Apply pending". Each touched slot is snapshotted
--    first; "Undo last apply" restores them. Result -> loadout_bridge_result.json
--
-- Loadout slots are 0-based here (0..139). Page p (1..14), row r (1..10) = (p-1)*10 + (r-1).

local sdk, re, imgui, json, log = sdk, re, imgui, json, log

local VERSION = 3
local INVENTORY_FILE = "loadout_bridge_inventory.json"
local PENDING_FILE = "loadout_bridge_pending.json"
local RESULT_FILE = "loadout_bridge_result.json"

-- app.EquipDef.EQUIP_INDEX
local EQ = { weapon = 0, helm = 1, body = 2, arm = 3, waist = 4, leg = 5, talisman = 6, reserve_weapon = 7, mantle = 8, kinsect = 9 }
local EQ_NAME = {}
for k, v in pairs(EQ) do EQ_NAME[v] = k end
-- parts we let the MCP set from box indices (mantle/kinsect only via base/copy)
local SETTABLE = { "weapon", "reserve_weapon", "helm", "body", "arm", "waist", "leg", "talisman" }
-- app.EquipDef.CATEGORY
local CAT = { [0] = "armor", [1] = "weapon", [2] = "talisman", [3] = "mantle", [4] = "kinsect" }
local ARMOR_PART = { [0] = "helm", [1] = "body", [2] = "arm", [3] = "waist", [4] = "leg" }
local WEAPON_TYPE = { [0] = "Great Sword", [1] = "Sword and Shield", [2] = "Dual Blades", [3] = "Long Sword",
    [4] = "Hammer", [5] = "Hunting Horn", [6] = "Lance", [7] = "Gunlance", [8] = "Switch Axe",
    [9] = "Charge Blade", [10] = "Insect Glaive", [11] = "Bow", [12] = "Heavy Bowgun", [13] = "Light Bowgun" }

local status = "idle"
local last_applied_id = nil
local undo_stack = nil -- { {slot=, snap=cEquipMyset}, ... }
local undo_owner = nil -- HunterId the undo snapshots were taken from
local exported_hunter = nil -- HunterId of the last auto export; nil while no hunter is loaded
local hunter_checked_at = -10
local pending_cache, pending_checked_at = nil, -10

---------------------------------------------------------------------------
-- small helpers
---------------------------------------------------------------------------
local function safe(fn, ...)
    local ok, r = pcall(fn, ...)
    if ok then return r end
    return nil
end

local function tname(obj)
    local td = obj and safe(obj.get_type_definition, obj)
    return td and safe(td.get_full_name, td) or "?"
end

local function td_method(type_name, sig)
    local td = sdk.find_type_definition(type_name)
    return td and td:get_method(sig) or nil
end

local M = {
    msg_get = td_method("via.gui.message", "get(System.Guid)"),
    weapon_name = td_method("app.WeaponUtil", "getWeaponName(app.user_data.WeaponData.cData)"),
    get_weapon_data = td_method("app.EquipUtil", "getEquipWeaponData(app.savedata.cEquipWork)"),
    get_armor_data = td_method("app.EquipUtil", "getEquipArmorData(app.savedata.cEquipWork)"),
    weapon_skills = td_method("app.EquipUtil", "getWeaponSkillList(app.user_data.WeaponData.cData)"),
    armor_skills = td_method("app.EquipUtil", "getArmorSkillList(app.user_data.ArmorData.cData)"),
    amulet_skills = td_method("app.EquipUtil", "getAmuletSkillList(app.user_data.AmuletData.cData)"),
    acc_skills = td_method("app.EquipUtil", "getAccessorySkillList(app.EquipDef.ACCESSORY_ID)"),
    acc_name = td_method("app.EquipDef", "Name(app.EquipDef.ACCESSORY_ID)"),
    rare_w = td_method("app.EquipUtil", "getRare(app.user_data.WeaponData.cData)"),
    rare_a = td_method("app.EquipUtil", "getRare(app.user_data.ArmorData.cData)"),
    skill_name = td_method("app.MessageUtil", "getHunterSkillName(app.HunterDef.Skill)"),
    equipset_1 = td_method("app.EquipUtil", "getEquipSet(System.Int32)"),
    equipset_2 = td_method("app.EquipUtil", "getEquipSet(app.EquipDef.EQUIP_INDEX, System.Int32)"),
    to_myset_work = td_method("app.savedata.cMysetEquipWork",
        "convertEquipWork2MysetEquipWork(app.EquipDef.EQUIP_INDEX, app.savedata.cEquipWork)"),
    myset_create = td_method("app.savedata.cEquipMyset", "create()"),
    slot_lv = td_method("app.EquipUtil", "getSlotLevel(app.EquipDef.SlotLevel_Serializable)"),
    acc_slot = td_method("app.EquipDef", "SlotLevelAcc(app.EquipDef.ACCESSORY_ID)"),
    acc_type = td_method("app.EquipDef", "AccessoryType(app.EquipDef.ACCESSORY_ID)"),
    hunter_skill = td_method("app.EquipUtil", "getHunterSkill(app.HunterDef.Skill_Serializable)"),
    item_name = td_method("app.ItemDef", "RawName(app.ItemDef.ID)"),
    acc_data = td_method("app.EquipDef", "Data(app.EquipDef.ACCESSORY_ID)"),
    askill_data = td_method("app.EquipUtil", "getEquipASkillDataForFixed(System.Int32)"),
    check_insect = td_method("app.EquipUtil", "checkMysetInsect(app.savedata.cMysetEquipWork)"),
}

local function text(guid)
    if guid == nil or not M.msg_get then return nil end
    local s = safe(M.msg_get.call, M.msg_get, nil, guid)
    if s == nil or s == "" then return nil end
    return tostring(s)
end

local function count(arr)
    if arr == nil then return 0 end
    return safe(arr.get_Count, arr) or safe(arr.get_size, arr) or 0
end

local function at(arr, i)
    local v = safe(arr.get_Item, arr, i)
    if v == nil then v = safe(arr.get_element, arr, i) end
    return v
end

local function set_int(arr, i, v)
    -- try the array accessors REFramework exposes; verify by reading back
    local tries = {
        function() arr:set_Item(i, v) end,
        function() arr:call("set_Item", i, v) end,
        function() arr:call("Set", i, v) end,
        function() arr[i] = v end,
    }
    for _, t in ipairs(tries) do
        pcall(t)
        if at(arr, i) == v then return true end
    end
    return false
end

local function field(obj, name)
    if obj == nil then return nil end
    local v = safe(function() return obj[name] end)
    if v == nil then v = safe(obj.get_field, obj, name) end
    return v
end

-- enums sometimes come back wrapped as ValueType; unwrap to a plain number
local function num(v)
    if v == nil or type(v) == "number" then return v end
    if type(v) == "boolean" then return v and 1 or 0 end
    if type(v) == "userdata" then
        local x = safe(function() return v.value__ end) or safe(v.get_field, v, "value__")
        if type(x) == "number" then return x end
        x = safe(v.read_dword, v, 0)
        if type(x) == "number" then return x end
        x = tonumber(tostring(safe(v.call, v, "ToString()") or ""))
        if x then return x end
    end
    return nil
end

-- shallow reflection of an object's instance fields, primitives only (+ nested type names)
local function reflect(obj, depth)
    depth = depth or 1
    if obj == nil then return nil end
    if type(obj) ~= "userdata" then return obj end
    local td = safe(obj.get_type_definition, obj)
    if not td then return tostring(obj) end
    local full = safe(td.get_full_name, td) or "?"
    if full:find("%[%]$") then
        local arr = { __type = full }
        for i = 0, count(obj) - 1 do
            local v = at(obj, i)
            arr[i + 1] = type(v) == "userdata" and (depth > 1 and reflect(v, depth - 1) or "<" .. tname(v) .. ">") or v
        end
        return arr
    end
    if full == "System.String" then return tostring(safe(obj.ToString, obj) or obj) end
    local out = { __type = full }
    local cur, guard = td, 0
    while cur and guard < 8 do
        local n = safe(cur.get_full_name, cur)
        if n == "System.Object" or n == "System.ValueType" then break end
        for _, f in ipairs(safe(cur.get_fields, cur) or {}) do
            if not safe(f.is_static, f) then
                local fname = f:get_name()
                local v = safe(f.get_data, f, obj)
                if v == nil then v = safe(obj.get_field, obj, fname) end
                if type(v) == "userdata" then
                    if depth > 1 then
                        out[fname] = reflect(v, depth - 1)
                    else
                        out[fname] = "<" .. tname(v) .. ">"
                    end
                else
                    out[fname] = v
                end
            end
        end
        cur = safe(cur.get_parent_type, cur)
        guard = guard + 1
    end
    return out
end

local function get_save()
    local mgr = sdk.get_managed_singleton("app.SaveDataManager")
    if not mgr then return nil end
    return safe(mgr.call, mgr, "getCurrentUserSaveData()")
end

-- At the title screen the game already returns a blank save (empty box, empty
-- loadouts) whose HunterId is only dashes. Returns nil until a real hunter is loaded.
local function loaded_hunter(save)
    if not save then return nil end
    local id = safe(function() return save.HunterId end) or safe(save.get_field, save, "HunterId")
    if id == nil then return nil end
    id = tostring(id)
    if id:match("^[%-%s]*$") then return nil end
    return id
end

---------------------------------------------------------------------------
-- naming / skills
---------------------------------------------------------------------------
local skill_name_cache = {}
local function skill_name(id)
    if id == nil then return nil end
    if skill_name_cache[id] == nil then
        skill_name_cache[id] = text(safe(M.skill_name.call, M.skill_name, nil, id)) or ("Skill#" .. tostring(id))
    end
    return skill_name_cache[id]
end

-- EquipSkillInfo layout is discovered by reflection: first app.HunterDef.Skill-typed
-- field is the skill, first integer field with Lv/Level in its name is the level.
local skill_info_layout = nil
local function skills_from_list(list)
    local out = {}
    local n = count(list)
    for i = 0, n - 1 do
        local info = at(list, i)
        if info ~= nil then
            if skill_info_layout == nil then
                skill_info_layout = { skill = nil, level = nil }
                local td = info:get_type_definition()
                for _, f in ipairs(td:get_fields()) do
                    local ft = f:get_type():get_full_name()
                    local fname = f:get_name()
                    if not skill_info_layout.skill and ft == "app.HunterDef.Skill" then skill_info_layout.skill = fname end
                    if not skill_info_layout.level and (fname:find("Lv") or fname:find("Level")) then skill_info_layout.level = fname end
                end
            end
            local sid = num(skill_info_layout.skill and field(info, skill_info_layout.skill))
            local lv = num(skill_info_layout.level and field(info, skill_info_layout.level))
            if lv ~= nil and (lv < 0 or lv > 10) then lv = nil end -- unreadable, don't guess
            if sid ~= nil and sid > 0 then
                table.insert(out, { name = skill_name(sid), level = lv, id = sid })
            end
        end
    end
    return out
end

-- Preferred: read the parallel _Skill / _SkillLevel arrays on the item's cData.
-- Falls back to the game's skill-info list (levels may be unknown there).
local function skills_from_data(data, fallback_list)
    local sk, lv = field(data, "_Skill"), field(data, "_SkillLevel")
    if sk ~= nil and lv ~= nil and count(sk) > 0 then
        local out = {}
        for i = 0, count(sk) - 1 do
            local s = at(sk, i)
            local sid = num(safe(M.hunter_skill.call, M.hunter_skill, nil, s)) or num(field(s, "_Value"))
            local level = num(at(lv, i))
            if sid and sid > 0 and level and level > 0 then
                table.insert(out, { name = skill_name(sid), level = level, id = sid })
            end
        end
        return out
    end
    return skills_from_list(fallback_list)
end

local deco_cache = {}
local function decoration(id)
    if id == nil or id < 0 then return nil end
    if deco_cache[id] == nil then
        local name = text(safe(M.acc_name.call, M.acc_name, nil, id)) or ("Decoration#" .. id)
        local skills = skills_from_data(safe(M.acc_data.call, M.acc_data, nil, id),
            safe(M.acc_skills.call, M.acc_skills, nil, id))
        deco_cache[id] = { id = id, name = name, skills = skills,
            slot_level = num(safe(M.acc_slot.call, M.acc_slot, nil, id)),
            acc_type = num(safe(M.acc_type.call, M.acc_type, nil, id)) }
    end
    return deco_cache[id]
end

local function decorations_of(work)
    local out = {}
    local arr = field(work, "EquipmentAccessoryIdArray")
    for i = 0, count(arr) - 1 do
        local d = decoration(num(at(arr, i)))
        if d then table.insert(out, d) end
    end
    return out
end

-- Find a display name inside an EquipDef.EquipSet (or similar) by looking for cData members
local function name_in(obj, depth)
    if obj == nil or type(obj) ~= "userdata" or depth <= 0 then return nil end
    local tn = tname(obj)
    if tn == "app.user_data.WeaponData.cData" then
        return text(safe(M.weapon_name.call, M.weapon_name, nil, obj))
    end
    local nm = field(obj, "_Name")
    if nm ~= nil and type(nm) == "userdata" then
        local s = text(nm)
        if s then return s end
    end
    local td = safe(obj.get_type_definition, obj)
    if not td then return nil end
    for _, f in ipairs(safe(td.get_fields, td) or {}) do
        local ft = f:get_type():get_full_name()
        if not f:is_static() and (ft:find("cData") or ft:find("EquipSet")) then
            local s = name_in(safe(f.get_data, f, obj) or field(obj, f:get_name()), depth - 1)
            if s then return s end
        end
    end
    return nil
end

local function slot_levels(data)
    local out = {}
    local arr = field(data, "_SlotLevel")
    for i = 0, count(arr) - 1 do
        local el = at(arr, i)
        local v = num(safe(M.slot_lv.call, M.slot_lv, nil, el)) or num(field(el, "_Value")) or num(el)
        if v and v > 0 then table.insert(out, v) end
    end
    return out
end

---------------------------------------------------------------------------
-- catalog: every weapon / armor piece / talisman in the game data tables
---------------------------------------------------------------------------
local WEAPON_TABLE = { [0] = "_WeaponLongSword", [1] = "_WeaponShortSword", [2] = "_WeaponTwinSword",
    [3] = "_WeaponTachi", [4] = "_WeaponHammer", [5] = "_WeaponWhistle", [6] = "_WeaponLance",
    [7] = "_WeaponGunLance", [8] = "_WeaponSlashAxe", [9] = "_WeaponChargeAxe", [10] = "_WeaponRod",
    [11] = "_WeaponBow", [12] = "_WeaponHeavyBowgun", [13] = "_WeaponLightBowgun" }

local catalog = nil -- { entries = {...}, by_key = {key -> {entry, data}}, by_addr = {addr -> key} }

local function addr(obj)
    return obj and safe(obj.get_address, obj) or nil
end

local recipe_layout = nil
local function materials_of(recipe_list)
    local out = {}
    for i = 0, count(recipe_list) - 1 do
        local r = at(recipe_list, i)
        if r then
            if recipe_layout == nil then
                recipe_layout = {}
                local td = r:get_type_definition()
                for _, f in ipairs(td:get_fields()) do
                    local ft, fname = f:get_type():get_full_name(), f:get_name()
                    if not recipe_layout.item and ft:find("^app%.ItemDef%.ID") then recipe_layout.item = fname end
                    if not recipe_layout.num and fname:lower():find("num") then recipe_layout.num = fname end
                end
            end
            local id = num(recipe_layout.item and field(r, recipe_layout.item))
            local n = num(recipe_layout.num and field(r, recipe_layout.num))
            if id and id > 0 then
                table.insert(out, { item = text(safe(M.item_name.call, M.item_name, nil, id)) or ("Item#" .. id), num = n })
            end
        end
    end
    return out
end

local function recipe_materials(data, kind)
    local sig_recipe = ({
        weapon = "getRecipeData(app.user_data.WeaponData.cData)",
        armor = "getRecipeData(app.user_data.ArmorData.cData)",
        talisman = "getRecipeData(app.user_data.AmuletData.cData)",
    })[kind]
    local sig_mats = ({
        weapon = "getRecipeMaterialDatas(app.user_data.WeaponRecipeData.cData)",
        armor = "getRecipeMaterialDatas(app.user_data.ArmorRecipeData.cData)",
        talisman = "getRecipeMaterialDatas(app.user_data.AmuletRecipeData.cData)",
    })[kind]
    local eu = sdk.find_type_definition("app.EquipUtil")
    local m1, m2 = eu:get_method(sig_recipe), eu:get_method(sig_mats)
    if not m1 or not m2 then return nil end
    local recipe = safe(m1.call, m1, nil, data)
    if not recipe then return nil end
    return materials_of(safe(m2.call, m2, nil, recipe))
end

local function has_recipe(data, kind)
    local sig = ({
        weapon = "hasRecipe(app.user_data.WeaponData.cData)",
        armor = "hasRecipe(app.user_data.ArmorData.cData, System.Boolean)",
        talisman = "hasRecipe(app.user_data.AmuletData.cData)",
    })[kind]
    local m = td_method("app.WishlistUtil", sig)
    if not m then return nil end
    if kind == "armor" then return safe(m.call, m, nil, data, false) end
    return safe(m.call, m, nil, data)
end

local function build_catalog()
    if catalog then return catalog end
    local vdm = sdk.get_managed_singleton("app.VariousDataManager")
    local ed = vdm and vdm._Setting and vdm._Setting._EquipDatas
    if not ed then return nil end
    local c = { entries = {}, by_key = {}, by_addr = {} }
    local function add(entry, data)
        if not entry.name or entry.name == "" then return end
        table.insert(c.entries, entry)
        c.by_key[entry.key] = { entry = entry, data = data }
        local a = addr(data)
        if a then c.by_addr[a] = entry.key end
    end
    -- weapons
    for t = 0, 13 do
        local tbl = field(ed, WEAPON_TABLE[t])
        local vals = tbl and field(tbl, "_Values")
        for i = 0, count(vals) - 1 do
            local data = at(vals, i)
            if data then
                local r = num(safe(M.rare_w.call, M.rare_w, nil, data))
                add({
                    key = string.format("w:%d:%d", t, i), category = "weapon", weapon_type = WEAPON_TYPE[t],
                    name = text(safe(M.weapon_name.call, M.weapon_name, nil, data)),
                    rarity = r and (r + 1) or nil,
                    attack = num(field(data, "_Attack")), affinity = num(field(data, "_Critical")),
                    element_value = num(field(data, "_AttributeValue")),
                    skills = skills_from_data(data), slots = slot_levels(data),
                    craftable = has_recipe(data, "weapon"),
                    materials = safe(recipe_materials, data, "weapon"),
                }, data)
            end
        end
    end
    -- armor
    local get_series = td_method("app.ArmorUtil", "getSeries(app.user_data.ArmorData.cData)")
    local get_part = td_method("app.ArmorUtil", "getPartsType(app.user_data.ArmorData.cData)")
    local avals = field(field(ed, "_ArmorData"), "_Values")
    for i = 0, count(avals) - 1 do
        local data = at(avals, i)
        if data then
            local series = num(safe(get_series.call, get_series, nil, data))
            local part = num(safe(get_part.call, get_part, nil, data))
            local r = num(safe(M.rare_a.call, M.rare_a, nil, data))
            if series and part and ARMOR_PART[part] then
                add({
                    key = string.format("a:%d:%d", series, part), category = "armor", part = ARMOR_PART[part],
                    series = series, name = text(field(data, "_Name")), rarity = r and (r + 1) or nil,
                    defense = num(field(data, "_Defense")),
                    skills = skills_from_data(data), slots = slot_levels(data),
                    craftable = has_recipe(data, "armor"),
                    materials = safe(recipe_materials, data, "armor"),
                }, data)
            end
        end
    end
    -- talismans
    local get_amulet_type = td_method("app.AmuletUtil", "getAmuletType(app.ArmorDef.AmuletType_Serializable)")
    local rare_ser = td_method("app.EquipUtil", "getRare(app.ItemDef.RARE_Serializable)")
    local tvals = field(field(ed, "_AmuletData"), "_Values")
    for i = 0, count(tvals) - 1 do
        local data = at(tvals, i)
        if data then
            local atype = num(safe(get_amulet_type.call, get_amulet_type, nil, field(data, "_AmuletType")))
            local lv = num(field(data, "_Lv"))
            local r = num(safe(rare_ser.call, rare_ser, nil, field(data, "_Rare")))
            if atype and lv then
                add({
                    key = string.format("t:%d:%d", atype, lv), category = "talisman", amulet_type = atype, level = lv,
                    name = text(field(data, "_Name")), rarity = r and (r + 1) or nil,
                    skills = skills_from_data(data),
                    craftable = has_recipe(data, "talisman"),
                    materials = safe(recipe_materials, data, "talisman"),
                }, data)
            end
        end
    end
    catalog = c
    return c
end

local function catalog_key(data)
    local c = catalog
    local a = addr(data)
    return c and a and c.by_addr[a] or nil
end

local function describe_work(work, box_index)
    local cat = safe(work.get_Category, work)
    if cat == nil or cat < 0 then return nil end
    local item = { box = box_index, category = CAT[cat] or tostring(cat) }
    if cat == 1 then
        local data = safe(M.get_weapon_data.call, M.get_weapon_data, nil, work)
        if not data then return nil end
        item.name = text(safe(M.weapon_name.call, M.weapon_name, nil, data))
        item.weapon_type = WEAPON_TYPE[field(work, "FreeVal0")] or field(work, "FreeVal0")
        local r = safe(M.rare_w.call, M.rare_w, nil, data)
        r = num(r); item.rarity = r and (r + 1) or nil
        item.skills = skills_from_data(data, safe(M.weapon_skills.call, M.weapon_skills, nil, data))
        item.slots = slot_levels(data)
        item.key = catalog_key(data)
    elseif cat == 0 then
        local data = safe(M.get_armor_data.call, M.get_armor_data, nil, work)
        if not data then return nil end
        item.name = text(field(data, "_Name"))
        item.part = ARMOR_PART[field(work, "FreeVal1")] or field(work, "FreeVal1")
        local r = safe(M.rare_a.call, M.rare_a, nil, data)
        r = num(r); item.rarity = r and (r + 1) or nil
        item.skills = skills_from_data(data, safe(M.armor_skills.call, M.armor_skills, nil, data))
        item.slots = slot_levels(data)
        item.key = catalog_key(data)
        item.gender = num(safe(work.get_GenderType, work))
    elseif cat == 2 then
        local es = safe(M.equipset_1.call, M.equipset_1, nil, box_index)
        item.name = name_in(es, 3)
        local data = field(es, "<AmuletData>k__BackingField")
        if data then
            item.skills = skills_from_data(data, safe(M.amulet_skills.call, M.amulet_skills, nil, data))
            item.key = catalog_key(data)
            local ce = item.key and catalog.by_key[item.key]
            item.rarity = ce and ce.entry.rarity or nil
        end
    end
    if item.name == nil or item.name == "" then
        if cat == 1 or cat == 0 then return nil end -- empty / unknown entry
        item.name = (CAT[cat] or "item") .. " #" .. box_index
        item.name_unresolved = true
    end
    item.decorations = decorations_of(work)
    return item
end

---------------------------------------------------------------------------
-- export
---------------------------------------------------------------------------
local function myset_list(save)
    return save._Equip._EquipMySet
end

local function describe_myset(myset, slot, box_by_index)
    local param = myset._MysetParam
    local empty = field(param, "IsEmpty")
    local entry = {
        slot = slot, page = slot // 10 + 1, row = slot % 10 + 1,
        name = tostring(field(param, "MysetName") or ""),
        empty = (empty ~= nil and empty ~= 0) or false,
        parts = {},
    }
    if entry.empty then return entry end
    local idx = field(field(param, "_EquipIndex"), "Index")
    local works = myset._MysetEquipWork
    for eq = 0, 7 do
        local bi = at(idx, eq)
        if bi ~= nil and bi >= 0 then
            local part = { box = bi }
            part.name = box_by_index[bi] and box_by_index[bi].name or nil
            local mw = at(works, eq)
            if mw and eq ~= 6 then part.decorations = decorations_of(mw) end
            entry.parts[EQ_NAME[eq]] = part
        end
    end
    -- mantle: not a box item; Index[8] is the mantle's fixed id
    local mantle_id = at(idx, 8)
    if mantle_id ~= nil and mantle_id >= 0 then
        local data = safe(M.askill_data.call, M.askill_data, nil, mantle_id)
        local item_id = num(field(data, "<ItemId>k__BackingField"))
        local mname = item_id and text(safe(M.item_name.call, M.item_name, nil, item_id)) or name_in(data, 2)
        entry.parts.mantle = { id = mantle_id, name = mname }
    end
    return entry
end

local function export_inventory(reason)
    local save = get_save()
    -- never overwrite a good export with the title screen's blank save
    if not loaded_hunter(save) then status = "Export: no hunter loaded"; return false end
    pcall(build_catalog)
    local box = save._Equip._EquipBox
    local items, by_index = {}, {}
    local debug_amulet = nil
    for i = 0, count(box) - 1 do
        local work = at(box, i)
        if work then
            local ok, item = pcall(describe_work, work, i)
            if ok and item then
                table.insert(items, item)
                by_index[i] = item
                if item.category == "talisman" and debug_amulet == nil then
                    debug_amulet = {
                        work = reflect(work, 2),
                        equipset_1 = reflect(safe(M.equipset_1.call, M.equipset_1, nil, i), 2),
                        equipset_2 = reflect(safe(M.equipset_2.call, M.equipset_2, nil, 6, i), 2),
                    }
                end
            elseif not ok then
                table.insert(items, { box = i, error = tostring(item) })
            end
        end
    end
    local loadouts = {}
    local list = myset_list(save)
    local debug_mantle = nil
    for s = 0, count(list) - 1 do
        local ms = at(list, s)
        local ok, entry = pcall(describe_myset, ms, s, by_index)
        loadouts[s + 1] = ok and entry or { slot = s, error = tostring(entry) }
        if ok and not entry.empty and debug_mantle == nil then
            local mid = at(ms._MysetParam._EquipIndex.Index, 8)
            debug_mantle = { index8 = mid, mw8 = reflect(at(ms._MysetEquipWork, 8), 2),
                askill = reflect(safe(M.askill_data.call, M.askill_data, nil, mid), 1) }
        end
    end
    -- owned decorations (Num = count in the decoration box)
    local decos = {}
    local abox = save._Equip._AccessoryBox
    for i = 0, count(abox) - 1 do
        local w = at(abox, i)
        local id, n = num(field(w, "ID")), num(field(w, "Num"))
        if id and id >= 0 and n and n > 0 then
            local d = decoration(id)
            table.insert(decos, { id = id, name = d.name, num = n, skills = d.skills,
                slot_level = d.slot_level, acc_type = d.acc_type })
        end
    end
    json.dump_file(INVENTORY_FILE, {
        bridge_version = VERSION,
        exported_at = os.date("%Y-%m-%d %H:%M:%S"),
        reason = reason,
        last_applied_id = last_applied_id,
        hunter = tostring(field(save, "HunterId") or ""),
        equipment = items,
        loadouts = loadouts,
        decorations = decos,
        debug ={ talisman_sample = debug_amulet, mantle_sample = debug_mantle, skill_info_layout = skill_info_layout },
    })
    status = string.format("Exported %d items, %d loadouts (%s)", #items, #loadouts, reason)
    log.info("[loadout_bridge] " .. status)
    return true
end

local CATALOG_FILE = "loadout_bridge_catalog.json"
local function export_catalog()
    local c = build_catalog()
    if not c then status = "Catalog: equipment data not available yet"; return false end
    json.dump_file(CATALOG_FILE, {
        bridge_version = VERSION,
        exported_at = os.date("%Y-%m-%d %H:%M:%S"),
        entries = c.entries,
    })
    status = string.format("Catalog exported: %d entries", #c.entries)
    return true
end

---------------------------------------------------------------------------
-- apply
---------------------------------------------------------------------------
local function snapshot(myset)
    local snap = M.myset_create:call(nil)
    safe(snap.add_ref, snap)
    snap:call("copyFrom(ace.cSaveDataBase)", myset)
    return snap
end

local function set_name(myset, name)
    if name == nil then return end
    local param = myset._MysetParam
    local s = sdk.create_managed_string(tostring(name))
    if not pcall(function() param:set_field("MysetName", s) end) then
        param.MysetName = s
    end
end

local function deco_ids(mw)
    local out = {}
    local arr = field(mw, "EquipmentAccessoryIdArray")
    for i = 0, count(arr) - 1 do out[i + 1] = num(at(arr, i)) or -1 end
    return out
end

local function set_part(save, myset, part, box_index, decos)
    local eq = EQ[part]
    local box = save._Equip._EquipBox
    if box_index < 0 or box_index >= count(box) then error("box index out of range: " .. box_index) end
    local work = at(box, box_index)
    local cat = work:get_Category()
    local want = (part == "weapon" or part == "reserve_weapon") and 1 or (part == "talisman" and 2 or 0)
    if cat ~= want then
        error(string.format("box %d is a %s, cannot go in %s", box_index, CAT[cat] or tostring(cat), part))
    end
    if want == 0 then
        local p = ARMOR_PART[field(work, "FreeVal1")]
        if p ~= part then error(string.format("box %d is a %s armor piece, not %s", box_index, tostring(p), part)) end
    end
    local idx = myset._MysetParam._EquipIndex.Index
    -- decorations: explicit list wins; otherwise keep the loadout's own layout when the
    -- piece is unchanged; otherwise whatever is socketed on the piece right now.
    if decos == nil and at(idx, eq) == box_index then
        decos = deco_ids(at(myset._MysetEquipWork, eq))
    end
    local mw = M.to_myset_work:call(nil, eq, work)
    if M.check_insect then pcall(M.check_insect.call, M.check_insect, nil, mw) end
    if want == 0 then
        local sp = safe(work.call, work, "isSpUpgrade()")
        if sp ~= nil then pcall(mw.call, mw, "setIsSpUpgrade(System.Boolean)", sp) end
    end
    myset:call("setMyset(app.EquipDef.EQUIP_INDEX, app.savedata.cMysetEquipWork)", eq, mw)
    if at(idx, eq) ~= box_index and not set_int(idx, eq, box_index) then
        error("could not write equip index for " .. part)
    end
    -- loadouts registered in-game store InsectId 0 (not -1) on every non-Glaive part
    local stored = at(myset._MysetEquipWork, eq)
    local is_glaive = (want == 1 and field(work, "FreeVal0") == 10)
    if not is_glaive and num(field(stored, "InsectId")) == -1 then
        if not pcall(function() stored:set_field("InsectId", 0) end) then pcall(function() stored.InsectId = 0 end) end
    end
    if decos ~= nil then
        local arr = field(stored, "EquipmentAccessoryIdArray")
        for i = 0, count(arr) - 1 do
            local v = decos[i + 1] or -1
            if num(at(arr, i)) ~= v and not set_int(arr, i, v) then
                error(string.format("could not write decoration %d for %s", i + 1, part))
            end
        end
    end
end

local function mark_not_empty(myset)
    local param = myset._MysetParam
    if field(param, "IsEmpty") ~= 0 then
        if not pcall(function() param:set_field("IsEmpty", 0) end) then param.IsEmpty = 0 end
    end
end

local function compare_works(a, b)
    local ra, rb = reflect(a, 2), reflect(b, 2)
    local diffs = {}
    local function cmp(x, y, path)
        if type(x) == "table" and type(y) == "table" then
            for k, v in pairs(x) do cmp(v, y[k], path .. "." .. k) end
        elseif x ~= y then
            table.insert(diffs, string.format("%s: %s vs %s", path, tostring(x), tostring(y)))
        end
    end
    cmp(ra, rb, "")
    return diffs
end

-- make one part of a loadout empty, exactly like an unused loadout slot stores it
local function clear_part(save, list, myset, part)
    if part == "weapon" then error("the primary weapon cannot be empty") end
    local eq = EQ[part]
    local template = nil
    for s = 0, count(list) - 1 do
        local ms = at(list, s)
        if ms ~= myset and field(ms._MysetParam, "IsEmpty") ~= 0 then
            template = at(ms._MysetEquipWork, eq)
            break
        end
    end
    if template == nil then error("no empty loadout slot available as a template for an empty part") end
    at(myset._MysetEquipWork, eq):call("copyFrom(ace.cSaveDataBase)", template)
    local idx = myset._MysetParam._EquipIndex.Index
    if at(idx, eq) ~= -1 and not set_int(idx, eq, -1) then error("could not clear index for " .. part) end
end

local function hunter_gender(save)
    local box = save._Equip._EquipBox
    for i = 0, count(box) - 1 do
        local w = at(box, i)
        if w and safe(w.get_Category, w) == 0 then
            local g = num(safe(w.get_GenderType, w))
            if g and g >= 0 then return g end
        end
    end
    return 0
end

local function wishlist_one(save, key)
    local c = build_catalog()
    local ce = c and c.by_key[key]
    if not ce then return { key = key, ok = false, error = "unknown catalog key" } end
    local e, data = ce.entry, ce.data
    if e.craftable == false then return { key = key, name = e.name, ok = false, error = "no recipe (not craftable)" } end
    local wl = save._Equip._Wishlist
    local is_listed, add
    if e.category == "armor" then
        local part, series, g = num(field(field(data, "_PartsType"), "_Value")), e.series, hunter_gender(save)
        part = ({ helm = 0, body = 1, arm = 2, waist = 3, leg = 4 })[e.part]
        local sig = "(app.ArmorDef.ARMOR_PARTS, app.ArmorDef.SERIES, app.CharacterDef.GENDER, System.Boolean)"
        is_listed = function() return wl:call("isWishlisted" .. sig, part, series, g, false) end
        add = function() wl:call("addWishlist" .. sig, part, series, g, false) end
    elseif e.category == "talisman" then
        local sig = "(app.ArmorDef.AmuletType, System.UInt32)"
        is_listed = function() return wl:call("isWishlisted" .. sig, e.amulet_type, e.level) end
        add = function() wl:call("addWishlist" .. sig, e.amulet_type, e.level) end
    elseif e.category == "weapon" then
        local isw = td_method("app.WishlistUtil", "isWishlisted(app.user_data.WeaponData.cData)")
        local addw = td_method("app.WishlistUtil", "addWishlist(app.user_data.WeaponData.cData, System.Boolean, System.Boolean)")
        is_listed = function() return isw:call(nil, data) end
        add = function() addw:call(nil, data, false, false) end
    else
        return { key = key, ok = false, error = "unsupported category" }
    end
    if is_listed() then return { key = key, name = e.name, ok = true, already = true } end
    add()
    local ok = is_listed() and true or false
    return { key = key, name = e.name, ok = ok, error = (not ok) and "game did not accept the wishlist entry" or nil }
end

local function run_op(save, list, op, touched)
    local function slot_obj(s)
        if type(s) ~= "number" or s < 0 or s >= count(list) then error("invalid slot " .. tostring(s)) end
        return at(list, s)
    end
    local function touch(s)
        if not touched[s] then
            touched[s] = snapshot(slot_obj(s))
        end
    end

    if op.op == "rename" then
        touch(op.slot)
        set_name(slot_obj(op.slot), op.name)
        return { ok = true }

    elseif op.op == "copy" then
        if op.from == op.to then error("from and to are the same slot") end
        touch(op.to)
        local dst = slot_obj(op.to)
        dst:call("copyFrom(ace.cSaveDataBase)", slot_obj(op.from))
        if op.name then set_name(dst, op.name) end
        return { ok = true }

    elseif op.op == "set" then
        touch(op.slot)
        local dst = slot_obj(op.slot)
        if op.base ~= nil and op.base ~= op.slot then
            dst:call("copyFrom(ace.cSaveDataBase)", slot_obj(op.base))
        end
        for _, part in ipairs(SETTABLE) do
            local bi = op.parts and op.parts[part]
            if bi ~= nil and bi < 0 then
                clear_part(save, list, dst, part)
            elseif bi ~= nil then
                set_part(save, dst, part, bi, op.decorations and op.decorations[part])
            end
        end
        mark_not_empty(dst)
        if op.name then set_name(dst, op.name) end
        return { ok = true }

    elseif op.op == "wishlist_add" then
        if not touched.__wishlist then
            local wl = save._Equip._Wishlist
            local create = td_method("app.savedata.cWishlistParam", "create()")
            local snap = create:call(nil)
            safe(snap.add_ref, snap)
            snap:call("copyFrom(ace.cSaveDataBase)", wl)
            touched.__wishlist = snap
        end
        local res = { ok = true, items = {} }
        for _, key in ipairs(op.keys or {}) do
            local ok, r = pcall(wishlist_one, save, key)
            r = ok and r or { key = key, ok = false, error = tostring(r) }
            table.insert(res.items, r)
            if not r.ok then res.ok = false end
        end
        return res

    elseif op.op == "selftest" then
        -- rebuild loadout `from` into `to` part by part, compare, then restore `to`
        local src, dst = slot_obj(op.from), slot_obj(op.to)
        local snap = snapshot(dst)
        local report = { diffs = {}, parts = {} }
        local ok, err = pcall(function()
            local idx = src._MysetParam._EquipIndex.Index
            local srcw = src._MysetEquipWork
            for _, part in ipairs(SETTABLE) do
                local eq = EQ[part]
                local bi = at(idx, eq)
                if bi ~= nil and bi >= 0 then
                    set_part(save, dst, part, bi, deco_ids(at(srcw, eq)))
                    local d = compare_works(at(srcw, eq), at(dst._MysetEquipWork, eq))
                    report.parts[part] = { box = bi, diffs = d }
                    for _, x in ipairs(d) do table.insert(report.diffs, part .. x) end
                    if at(dst._MysetParam._EquipIndex.Index, eq) ~= bi then
                        table.insert(report.diffs, part .. ": index not written")
                    end
                end
            end
        end)
        dst:call("copyFrom(ace.cSaveDataBase)", snap)
        if not ok then error(err) end
        report.ok = true
        report.passed = (#report.diffs == 0)
        return report
    end
    error("unknown op " .. tostring(op.op))
end

local function apply_pending()
    local pending = json.load_file(PENDING_FILE)
    if not pending or type(pending.operations) ~= "table" then
        status = "Nothing pending (no " .. PENDING_FILE .. ")"; return
    end
    if pending.id and pending.id == last_applied_id then
        status = "Pending batch " .. tostring(pending.id) .. " was already applied"; return
    end
    local save = get_save()
    if not loaded_hunter(save) then status = "Apply: no hunter loaded"; return end
    local list = myset_list(save)
    local touched = {}
    local results = {}
    local failures = 0
    for i, op in ipairs(pending.operations) do
        local ok, r = pcall(run_op, save, list, op, touched)
        if ok then
            results[i] = r
        else
            failures = failures + 1
            results[i] = { ok = false, error = tostring(r) }
        end
    end
    undo_stack = {}
    undo_owner = loaded_hunter(save)
    for s, snap in pairs(touched) do
        if s == "__wishlist" then table.insert(undo_stack, { wishlist = snap })
        else table.insert(undo_stack, { slot = s, snap = snap }) end
    end
    last_applied_id = pending.id
    json.dump_file(RESULT_FILE, {
        id = pending.id, applied_at = os.date("%Y-%m-%d %H:%M:%S"),
        failures = failures, results = results,
    })
    export_inventory("after apply")
    status = string.format("Applied batch %s: %d ops, %d failed. Slots touched: %d",
        tostring(pending.id), #pending.operations, failures, #undo_stack)
    log.info("[loadout_bridge] " .. status)
end

local function undo_last()
    if not undo_stack or #undo_stack == 0 then status = "Nothing to undo"; return end
    local save = get_save()
    if not loaded_hunter(save) then status = "Undo: no hunter loaded"; return end
    local list = myset_list(save)
    for _, u in ipairs(undo_stack) do
        if u.wishlist then
            save._Equip._Wishlist:call("copyFrom(ace.cSaveDataBase)", u.wishlist)
        else
            at(list, u.slot):call("copyFrom(ace.cSaveDataBase)", u.snap)
        end
    end
    status = string.format("Restored %d snapshot(s) (loadouts/wishlist)", #undo_stack)
    undo_stack = nil
    export_inventory("after undo")
end

---------------------------------------------------------------------------
-- UI, auto export, auto apply
---------------------------------------------------------------------------
local CONFIG_FILE = "loadout_bridge_config.json"
local config = json.load_file(CONFIG_FILE) or {}
if config.auto_apply == nil then config.auto_apply = false end

-- remember what was applied across game restarts so a batch is never applied twice
do
    local r = json.load_file(RESULT_FILE)
    if r and r.id then last_applied_id = r.id end
end

local function refresh_pending()
    if os.clock() - pending_checked_at > 1.0 then
        pending_checked_at = os.clock()
        pending_cache = json.load_file(PENDING_FILE)
    end
    return pending_cache
end

local current_hunter = nil

re.on_frame(function()
    if os.clock() - hunter_checked_at > 1.0 then
        hunter_checked_at = os.clock()
        local save = get_save()
        current_hunter = loaded_hunter(save)
        if current_hunter == nil then
            exported_hunter = nil -- back at the title screen: export again on the next load
        elseif current_hunter ~= exported_hunter
            and save._Equip and count(save._Equip._EquipBox) > 0 then
            -- undo snapshots belong to the hunter they were taken from
            if undo_owner and undo_owner ~= current_hunter then undo_stack = nil end
            exported_hunter = current_hunter
            local ok, err = pcall(export_inventory, "hunter loaded")
            if not ok then status = "Auto export failed: " .. tostring(err) end
            local ok2, err2 = pcall(export_catalog)
            if not ok2 then status = "Catalog export failed: " .. tostring(err2) end
            return
        end
    end
    if current_hunter == nil or current_hunter ~= exported_hunter then return end
    if config.auto_apply then
        local p = refresh_pending()
        if p and p.operations and p.id and p.id ~= last_applied_id then
            local ok, err = pcall(apply_pending)
            if not ok then status = "Auto-apply error: " .. tostring(err) end
            pending_cache = nil
        end
    end
end)

re.on_draw_ui(function()
    if imgui.tree_node("Loadout Bridge (MCP)") then
        local changed, v = imgui.checkbox("Auto-apply new batches", config.auto_apply)
        if changed then
            config.auto_apply = v
            json.dump_file(CONFIG_FILE, config)
        end
        if imgui.button("Export now") then
            local ok, err = pcall(export_inventory, "manual")
            if not ok then status = "Export error: " .. tostring(err) end
            local ok2, err2 = pcall(export_catalog)
            if not ok2 then status = "Catalog export error: " .. tostring(err2) end
        end
        imgui.same_line()
        if imgui.button("Apply pending") then
            local ok, err = pcall(apply_pending)
            if not ok then status = "Apply error: " .. tostring(err) end
        end
        imgui.same_line()
        if imgui.button("Undo last apply") then
            local ok, err = pcall(undo_last)
            if not ok then status = "Undo error: " .. tostring(err) end
        end
        local p = refresh_pending()
        if p and p.operations then
            imgui.text(string.format("Pending batch: %s (%d operations)%s", tostring(p.id), #p.operations,
                p.id == last_applied_id and " - already applied" or ""))
            if p.summary then imgui.text(tostring(p.summary)) end
        else
            imgui.text("Pending batch: none")
        end
        imgui.text("Status: " .. status)
        imgui.tree_pop()
    end
end)
