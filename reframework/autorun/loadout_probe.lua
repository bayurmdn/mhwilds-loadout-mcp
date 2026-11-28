-- loadout_probe.lua  (read-only)
-- Dumps the structure of the hunter's equipment save data so the loadout bridge
-- can be written against the real field names. It NEVER writes to the save.
-- Use: load your hunter, open the REFramework menu (Insert key) -> "Loadout Probe"
-- -> "Run probe". Output: reframework/data/loadout_probe.json

local sdk, re, imgui, json, log = sdk, re, imgui, json, log

local OUT_FILE = "loadout_probe.json"
local status = "not run yet"

local function lower(s) return string.lower(tostring(s or "")) end

local function safe(fn, ...)
    local ok, r = pcall(fn, ...)
    if ok then return r end
    return nil
end

local function type_name(td)
    if not td then return "?" end
    return safe(td.get_full_name, td) or "?"
end

-- All fields of a type including inherited ones (stops at System.Object)
local function all_fields(td)
    local out = {}
    local guard = 0
    while td and guard < 10 do
        local name = type_name(td)
        if name == "System.Object" or name == "System.ValueType" then break end
        for _, f in ipairs(safe(td.get_fields, td) or {}) do
            if not safe(f.is_static, f) then table.insert(out, f) end
        end
        td = safe(td.get_parent_type, td)
        guard = guard + 1
    end
    return out
end

local function methods_of(td)
    local out = {}
    for _, m in ipairs(safe(td.get_methods, td) or {}) do
        local params = {}
        local ptypes = safe(m.get_param_types, m) or {}
        local pnames = safe(m.get_param_names, m) or {}
        for i, pt in ipairs(ptypes) do
            table.insert(params, type_name(pt) .. " " .. tostring(pnames[i] or ""))
        end
        table.insert(out, string.format("%s%s %s(%s)",
            safe(m.is_static, m) and "static " or "",
            type_name(safe(m.get_return_type, m)),
            tostring(safe(m.get_name, m)),
            table.concat(params, ", ")))
    end
    table.sort(out)
    return out
end

local seen_types = {}   -- type name -> true, to collect methods once per type
local method_dump = {}

local function note_type(td)
    local n = type_name(td)
    if n ~= "?" and not seen_types[n] and n:find("^app%.") then
        seen_types[n] = true
        method_dump[n] = methods_of(td)
    end
end

local function is_array(obj, td)
    local n = type_name(td)
    return n:find("%[%]$") ~= nil or (safe(obj.get_Count, obj) ~= nil and safe(obj.get_Item, obj, 0) ~= nil)
end

local dump -- forward

local function dump_value(v, depth, max_elems)
    local t = type(v)
    if t ~= "userdata" then
        return v
    end
    return dump(v, depth, max_elems)
end

-- Generic reflection dump of a managed object / value type
dump = function(obj, depth, max_elems)
    if obj == nil then return nil end
    local td = safe(obj.get_type_definition, obj)
    if not td then return tostring(obj) end
    local tname = type_name(td)
    note_type(td)

    if tname == "System.String" then
        return safe(obj.ToString, obj) or safe(obj.call, obj, "ToString()") or "<string>"
    end

    if is_array(obj, td) then
        local count = safe(obj.get_Count, obj) or safe(obj.get_size, obj) or 0
        local res = { __type = tname, __count = count, __items = {} }
        if depth <= 0 then return res end
        local n = math.min(count, max_elems)
        for i = 0, n - 1 do
            local el = safe(obj.get_Item, obj, i)
            if el == nil then el = safe(obj.get_element, obj, i) end
            res.__items[i + 1] = dump_value(el, depth - 1, max_elems)
        end
        return res
    end

    local res = { __type = tname }
    if depth <= 0 then
        res.__fields = {}
        for _, f in ipairs(all_fields(td)) do
            res.__fields[f:get_name()] = type_name(f:get_type())
        end
        return res
    end
    for _, f in ipairs(all_fields(td)) do
        local fname = f:get_name()
        local v = safe(f.get_data, f, obj)
        if v == nil then v = safe(obj.get_field, obj, fname) end
        local ok, d = pcall(dump_value, v, depth - 1, max_elems)
        res[fname] = ok and d or ("<error: " .. tostring(d) .. ">")
    end
    return res
end

-- Walk the save looking for anything named like a loadout ("myset")
local function find_myset_paths(obj, path, depth, out)
    if obj == nil or depth <= 0 or type(obj) ~= "userdata" then return end
    local td = safe(obj.get_type_definition, obj)
    if not td then return end
    for _, f in ipairs(all_fields(td)) do
        local fname = f:get_name()
        local ftype = type_name(f:get_type())
        local p = path .. "." .. fname
        if lower(fname):find("myset") or lower(ftype):find("myset") then
            table.insert(out, { path = p, type = ftype })
        end
        if ftype:find("^app%.") then
            find_myset_paths(safe(f.get_data, f, obj), p, depth - 1, out)
        end
    end
end

local CANDIDATE_TYPES = {
    "app.MysetLinkUtil", "app.MysetUtil", "app.EquipUtil", "app.EquipDef",
    "app.HunterMysetUtil", "app.savedata.cEquipParam", "app.savedata.cHunterMySetParam",
    "app.savedata.cEquipMySetParam", "app.savedata.cMysetParam", "app.GUI080201HunterMyset",
    "app.savedata.cOtAppearanceMySet", "app.ArmorDef", "app.WeaponDef", "app.AccessoryDef",
    "app.savedata.cEquipWork", "app.savedata.cAccessoryWork", "app.savedata.cAmuletWork",
}

local function run_probe()
    local mgr = sdk.get_managed_singleton("app.SaveDataManager")
    if not mgr then status = "SaveDataManager not found (are you in game?)"; return end
    local save = safe(mgr.call, mgr, "getCurrentUserSaveData()")
    if not save then status = "No current save data - load your hunter first"; return end

    seen_types = {}
    method_dump = {}
    local result = { generated = os.date("%Y-%m-%d %H:%M:%S") }

    -- 1) top-level save fields (names/types only)
    result.save_top = dump(save, 0, 0)

    -- 2) equipment section: shallow with a couple of elements per box
    local equip = save._Equip
    result.equip = dump(equip, 4, 2)

    -- 3) anything named myset anywhere near the top of the save, dumped deeper
    local paths = {}
    find_myset_paths(save, "save", 3, paths)
    result.myset_paths = paths
    result.myset_dumps = {}
    for _, p in ipairs(paths) do
        local obj = save
        for seg in p.path:gmatch("%.([^%.]+)") do
            obj = obj and safe(function() return obj[seg] end)
        end
        if obj ~= nil and type(obj) == "userdata" then
            result.myset_dumps[p.path] = dump(obj, 7, 3)
        end
    end

    -- 4) method signatures of candidate utility types + every app.* type we touched
    for _, n in ipairs(CANDIDATE_TYPES) do
        local td = sdk.find_type_definition(n)
        if td then method_dump[n] = methods_of(td) else method_dump[n] = "<not found>" end
    end
    result.methods = method_dump

    json.dump_file(OUT_FILE, result)
    status = string.format("Done: %d loadout-related fields found. Wrote reframework/data/%s", #paths, OUT_FILE)
    log.info("[loadout_probe] " .. status)
end

-- v2: wishlist layout, full equipment data tables, empty loadout parts
local function run_probe2()
    local mgr = sdk.get_managed_singleton("app.SaveDataManager")
    local save = mgr and safe(mgr.call, mgr, "getCurrentUserSaveData()")
    if not save then status = "No current save data - load your hunter first"; return end
    seen_types = {}
    method_dump = {}
    local result = { generated = os.date("%Y-%m-%d %H:%M:%S") }

    -- wishlist as stored in the save (deep, a few entries)
    result.wishlist = dump(save._Equip._Wishlist, 6, 6)

    -- equipment data tables (shallow, 2 entries per array)
    local vdm = sdk.get_managed_singleton("app.VariousDataManager")
    local setting = vdm and vdm._Setting
    result.equip_datas = setting and dump(setting._EquipDatas, 3, 2) or "<VariousDataManager not found>"
    result.equip_datas_fields = setting and dump(setting._EquipDatas, 0, 0) or nil
    result.setting_fields = setting and dump(setting, 0, 0) or nil

    -- how an empty loadout slot stores its parts
    local list = save._Equip._EquipMySet
    for s = 0, list:get_Count() - 1 do
        local ms = list:get_Item(s)
        if ms._MysetParam.IsEmpty ~= 0 then
            result.empty_myset = { slot = s, myset = dump(ms, 5, 15) }
            break
        end
    end

    -- methods of wishlist / facility / data helper types
    local names = {
        "app.WishlistUtil", "app.WishlistManager", "app.cWishlist", "app.WishlistDef",
        "app.savedata.cWishlistParam", "app.savedata.cWishlistData", "app.savedata.cWishlistEntry",
        "app.WishlistBufferUtil", "app.GUI080104Wishlist", "app.FacilityUtil", "app.FacilityManager",
        "app.ArmorDef", "app.WeaponDef", "app.AmuletDef", "app.ArmorUtil", "app.WeaponUtil", "app.AmuletUtil",
        "app.ItemDef", "app.EquipDataHolder", "app.VariousDataManager",
    }
    for _, n in ipairs(names) do
        local td = sdk.find_type_definition(n)
        method_dump[n] = td and methods_of(td) or "<not found>"
    end
    result.methods = method_dump

    json.dump_file("loadout_probe2.json", result)
    status = "Probe v2 done. Wrote reframework/data/loadout_probe2.json"
end

re.on_draw_ui(function()
    if imgui.tree_node("Loadout Probe (read-only)") then
        if imgui.button("Run probe") then
            local ok, err = pcall(run_probe)
            if not ok then status = "Error: " .. tostring(err) end
        end
        imgui.same_line()
        if imgui.button("Run probe v2") then
            local ok, err = pcall(run_probe2)
            if not ok then status = "Error: " .. tostring(err) end
        end
        imgui.text(status)
        imgui.tree_pop()
    end
end)
