-- equip_monster.lua
-- Auto-equips wild (civ_id == -1) creatures of specified races with
-- randomized gear when they appear on the map. Tracks equipped units
-- via persistent site data so they aren't re-processed on save/load.

local eventful = require("plugins.eventful")

local CALLBACK_ID = "equip_monster"

---------------------------------------------------------------------------
-- CREATURE LOADOUTS (user-editable)
---------------------------------------------------------------------------
-- Each race key maps to a table of equipment slots.
-- Each slot is a list of possible items — one is picked at random per spawn.
--
-- Format per entry (single item):
--   { id = "ITEM_TYPE:ITEM_SUBTYPE", material = "MAT_SPEC", mode = "Weapon"|"Worn"|"Strapped" }
--
-- Format per entry (kit — multiple items created together):
--   { kit = {
--       { id = "WEAPON:...", material = "...", mode = "Weapon" },
--       { id = "QUIVER:NONE", material = "...", mode = "Strapped" },
--       { id = "AMMO:...", material = "...", mode = "InContainer", count = {10, 30} },
--   }}
--
-- Ammo count: use count = {min, max} to spawn a random number of ammo items.
-- Each ammo item is created individually. If omitted, creates 1.
--
-- Use "InContainer" mode to place items inside the last container created
-- in the same kit (e.g. arrows inside a quiver). For ammo carried in-hand
-- (e.g. blowgun darts), just use "Weapon" mode.
--
-- Melee weapons and ranged kits can share the same slot — the script picks
-- one entry at random, so a creature might get a club OR a bow kit.
--
-- Use "none" as an entry for a chance of getting nothing in that slot.

local CREATURE_LOADOUTS = {
    OGRE = {
        weapons = {
            "none",
            { id = "WEAPON:ITEM_WEAPON_CLUB1", material = "INORGANIC:METAL_FERROUS", mode = "Weapon" },
            { id = "WEAPON:ITEM_WEAPON_CLUB2", material = "INORGANIC:METAL_FERROUS", mode = "Weapon" },
            { id = "WEAPON:ITEM_WEAPON_SPEAR1", material = "INORGANIC:METAL_FERROUS", mode = "Weapon" },
            { id = "WEAPON:ITEM_WEAPON_SPEAR2", material = "INORGANIC:METAL_FERROUS", mode = "Weapon" },
            { kit = {
                { id = "WEAPON:ITEM_WEAPON_GREATBOW",    material = "INORGANIC:METAL_FERROUS",  mode = "Weapon" },
                { id = "QUIVER:NONE",                    material = "CREATURE:HUMAN_TEMPLATE:LEATHER",   mode = "Strapped" },
                { id = "AMMO:ITEM_AMMO_ARROWS_GREAT",   material = "INORGANIC:METAL_FERROUS",  mode = "InContainer", count = {10, 30} },
            }},
            { kit = {
                { id = "WEAPON:ITEM_WEAPON_SPEAR_LAST",  material = "INORGANIC:METAL_FERROUS",  mode = "Weapon" },
                { id = "AMMO:ITEM_AMMO_SPEAR",           material = "INORGANIC:METAL_FERROUS",  mode = "Weapon", count = {3, 10} },
            }},
        },
        pants = {
            { id = "PANTS:ITEM_PANTS_LOINCLOTH_SHORT", material = "CREATURE:HUMAN_TEMPLATE:LEATHER", mode = "Worn" },
            { id = "PANTS:ITEM_PANTS_LOINCLOTH_LONG",  material = "CREATURE:HUMAN_TEMPLATE:LEATHER", mode = "Worn" },
            { id = "PANTS:ITEM_PANTS_PANTS_WRAPS",     material = "CREATURE:HUMAN_TEMPLATE:LEATHER", mode = "Worn" },
        },
        shoes = {
            "none",
            { id = "SHOES:ITEM_SHOES_WRAPS", material = "CREATURE:HUMAN_TEMPLATE:LEATHER", mode = "Worn" },
        },
    },

    VAMPIRE = {
        weapons = {
            "none",
            { id = "WEAPON:ITEM_WEAPON_CLUB1", material = "INORGANIC:METAL_FERROUS", mode = "Weapon" },
            { id = "WEAPON:ITEM_WEAPON_CLUB2", material = "INORGANIC:METAL_FERROUS", mode = "Weapon" },
            { id = "WEAPON:ITEM_WEAPON_SPEAR1", material = "INORGANIC:METAL_FERROUS", mode = "Weapon" },
            { id = "WEAPON:ITEM_WEAPON_SPEAR2", material = "INORGANIC:METAL_FERROUS", mode = "Weapon" },
            { kit = {
                { id = "WEAPON:ITEM_WEAPON_GREATBOW",    material = "INORGANIC:METAL_FERROUS",  mode = "Weapon" },
                { id = "QUIVER:NONE",                    material = "CREATURE:HUMAN_TEMPLATE:LEATHER",   mode = "Strapped" },
                { id = "AMMO:ITEM_AMMO_ARROWS_GREAT",   material = "INORGANIC:METAL_FERROUS",  mode = "InContainer", count = {10, 30} },
            }},
            { kit = {
                { id = "WEAPON:ITEM_WEAPON_BLOWGUN",    material = "INORGANIC:METAL_FERROUS",  mode = "Weapon" },
                { id = "AMMO:ITEM_AMMO_SPEAR",           material = "INORGANIC:METAL_FERROUS",  mode = "Weapon", count = {3, 10} },
            }},
        },
        armor = {
            "none",
            { id = "ARMOR:ITEM_ARMOR_MAIL_SHIRT", material = "INORGANIC:METAL_FERROUS", mode = "Worn" },
        },
        helm = {
            "none",
            { id = "HELM:ITEM_HELM_HELM", material = "INORGANIC:METAL_FERROUS", mode = "Worn" },
        },
        pants = {
            "none",
            { id = "PANTS:ITEM_PANTS_LOINCLOTH_SHORT", material = "CREATURE:HUMAN_TEMPLATE:LEATHER", mode = "Worn" },
            { id = "PANTS:ITEM_PANTS_LOINCLOTH_LONG",  material = "CREATURE:HUMAN_TEMPLATE:LEATHER", mode = "Worn" },
            { id = "PANTS:ITEM_PANTS_PANTS_WRAPS",     material = "CREATURE:HUMAN_TEMPLATE:LEATHER", mode = "Worn" },
        },
        shield = {
            "none",
            { id = "SHIELD:ITEM_SHIELD_SHIELD", material = "INORGANIC:METAL_FERROUS", mode = "Strapped" },
        },
        gloves = {
            "none",
            { id = "GLOVES:ITEM_GLOVES_GAUNTLETS", material = "INORGANIC:METAL_FERROUS", mode = "Worn" },
        },
        shoes = {
            "none",
            { id = "SHOES:ITEM_SHOES_BOOTS", material = "INORGANIC:METAL_FERROUS", mode = "Worn" },
        },
    },
    -- Add more creature race IDs here with their own loadout tables
}

---------------------------------------------------------------------------
-- STATE
---------------------------------------------------------------------------

local enabled = false
local processed_units = {} -- { [unit_id_number] = true }

---------------------------------------------------------------------------
-- INVENTORY MODE CONSTANTS
---------------------------------------------------------------------------

local MODE_MAP = {
    Weapon   = df.inv_item_role_type.Weapon,
    Worn     = df.inv_item_role_type.Worn,
    Strapped = df.inv_item_role_type.Strapped,
}

---------------------------------------------------------------------------
-- ITEM CREATION & EQUIP
---------------------------------------------------------------------------

-- Parse an id string like "WEAPON:ITEM_WEAPON_SWORD_SHORT" into type and subtype.
-- dfhack.items.findType/findSubtype both take the full "TYPE:SUBTYPE" string.
local function resolve_item_type(id_str)
    local item_type = dfhack.items.findType(id_str)
    if item_type < 0 then
        qerror(("[equip_monster] Unknown item type in: '%s'"):format(id_str))
    end
    local item_subtype = dfhack.items.findSubtype(id_str)
    -- subtype -1 is valid for items with no subtype (e.g. QUIVER:NONE)
    return item_type, item_subtype
end

local function resolve_material(mat_str)
    local matinfo = dfhack.matinfo.find(mat_str)
    if not matinfo then
        qerror(("[equip_monster] Unknown material: '%s'"):format(mat_str))
    end
    return matinfo.type, matinfo.index
end

-- Create a single item and equip it onto a unit.
-- last_container: if provided, used for "InContainer" mode items.
-- Returns the list of created items (for kit chaining), or nil on failure.
local function create_and_equip(unit, entry, last_container)
    local item_type, item_subtype = resolve_item_type(entry.id)
    local mat_type, mat_index = resolve_material(entry.material)

    local items = dfhack.items.createItem(unit, item_type, item_subtype, mat_type, mat_index)
    if not items or #items == 0 then
        dfhack.printerr(("[equip_monster] Failed to create item '%s'"):format(entry.id))
        return nil
    end

    if entry.mode == "InContainer" then
        -- Place items inside the last container from this kit
        for _, item in ipairs(items) do
            if last_container then
                if not dfhack.items.moveToContainer(item, last_container) then
                    dfhack.printerr(("[equip_monster] Failed to place item %d in container %d"):format(item.id, last_container.id))
                end
            else
                -- No container available, fall back to Weapon mode (held)
                dfhack.items.moveToInventory(item, unit, MODE_MAP.Weapon, -1)
            end
        end
    else
        local mode = MODE_MAP[entry.mode]
        if mode == nil then
            qerror(("[equip_monster] Unknown equip mode: '%s'"):format(entry.mode))
        end
        for _, item in ipairs(items) do
            if not dfhack.items.moveToInventory(item, unit, mode, -1) then
                dfhack.printerr(("[equip_monster] Failed to equip item %d onto unit %d"):format(item.id, unit.id))
            end
        end
    end

    return items
end

-- Create and equip all items in a kit entry.
-- Supports count = {min, max} on entries to create multiple items (e.g. ammo).
local function create_and_equip_kit(unit, kit)
    local last_container = nil
    for _, entry in ipairs(kit) do
        local num = 1
        if entry.count then
            num = math.random(entry.count[1], entry.count[2])
        end
        for n = 1, num do
            local items = create_and_equip(unit, entry, last_container)
            -- Track the last container-type item for "InContainer" entries
            if items and n == 1 then
                for _, item in ipairs(items) do
                    if df.item_quiverst:is_instance(item)
                       or df.item_backpackst:is_instance(item)
                       or df.item_flaskst:is_instance(item) then
                        last_container = item
                    end
                end
            end
        end
    end
end

-- Equip a unit with a full loadout from a loadout table.
local function equip_unit(unit, loadout)
    local count = 0
    for slot, options in pairs(loadout) do
        if type(options) == "table" and #options > 0 then
            local entry = options[math.random(#options)]
            if entry ~= "none" then
                local ok, err
                if type(entry) == "table" and entry.kit then
                    ok, err = pcall(create_and_equip_kit, unit, entry.kit)
                else
                    ok, err = pcall(create_and_equip, unit, entry, nil)
                end
                if ok then
                    count = count + 1
                else
                    dfhack.printerr(("[equip_monster] Error equipping slot '%s': %s"):format(slot, tostring(err)))
                end
            end
        end
    end
    return count
end

---------------------------------------------------------------------------
-- CORE SCAN
---------------------------------------------------------------------------

local function get_race_token(unit)
    local race = df.creature_raw.find(unit.race)
    if race then
        return race.creature_id
    end
    return nil
end

-- Skip units that already carry equipment (bandits, merchants, etc.)
local function has_inventory(unit)
    return unit.inventory and #unit.inventory > 0
end

local function scan_units()
    local units = df.global.world.units.active
    local equipped_count = 0

    for i = 0, #units - 1 do
        local unit = units[i]
        if unit
           and unit.civ_id == -1
           and dfhack.units.isAlive(unit)
           and not has_inventory(unit)
           and not processed_units[unit.id]
        then
            local race_token = get_race_token(unit)
            if race_token then
                local loadout = CREATURE_LOADOUTS[race_token]
                if loadout then
                    local slots = equip_unit(unit, loadout)
                    processed_units[unit.id] = true
                    equipped_count = equipped_count + 1
                    print(("[equip_monster] Equipped %s (unit %d) with %d gear slots"):format(
                        race_token, unit.id, slots))
                end
            end
        end
    end
end

---------------------------------------------------------------------------
-- EVENT HANDLER
---------------------------------------------------------------------------

local function on_unit_new_active(unit_id)
    if not enabled then return end
    local unit = df.unit.find(unit_id)
    if not unit then return end
    if unit.civ_id ~= -1 then return end
    if not dfhack.units.isAlive(unit) then return end
    if has_inventory(unit) then return end
    if processed_units[unit.id] then return end

    local race_token = get_race_token(unit)
    if not race_token then return end
    local loadout = CREATURE_LOADOUTS[race_token]
    if not loadout then return end

    local slots = equip_unit(unit, loadout)
    processed_units[unit.id] = true
    print(("[equip_monster] Equipped %s (unit %d) with %d gear slots"):format(
        race_token, unit.id, slots))
end

---------------------------------------------------------------------------
-- ENABLE / DISABLE / STATUS
---------------------------------------------------------------------------

local function enable()
    if enabled then
        print("[equip_monster] Already enabled")
        return
    end

    processed_units = {}
    enabled = true

    -- One-time startup scan to catch units already present on the map.
    scan_units()

    -- Switch to event-driven: equip new units as they become active.
    eventful.enableEvent(eventful.eventType.UNIT_NEW_ACTIVE, 1)
    eventful.onUnitNewActive[CALLBACK_ID] = on_unit_new_active

    print("[equip_monster] Enabled — event-driven (startup scan complete)")
end

local function disable()
    if not enabled then
        print("[equip_monster] Already disabled")
        return
    end
    eventful.onUnitNewActive[CALLBACK_ID] = nil
    enabled = false
    processed_units = {}
    print("[equip_monster] Disabled")
end

local function status()
    print(("[equip_monster] Status: %s (event-driven)"):format(enabled and "ENABLED" or "DISABLED"))

    local n = 0
    for _ in pairs(processed_units) do n = n + 1 end
    print(("[equip_monster] Processed units: %d"):format(n))

    print("[equip_monster] Configured races:")
    local races = {}
    for k in pairs(CREATURE_LOADOUTS) do
        table.insert(races, k)
    end
    table.sort(races)
    for _, race in ipairs(races) do
        local loadout = CREATURE_LOADOUTS[race]
        local slots = 0
        for _, options in pairs(loadout) do
            if type(options) == "table" and #options > 0 then
                slots = slots + 1
            end
        end
        print(("[equip_monster]   %-20s %d slots configured"):format(race, slots))
    end
end

---------------------------------------------------------------------------
-- ARGUMENT PARSING
---------------------------------------------------------------------------

local args = { ... }
local command = args[1] or "enable"

if command == "enable" then
    enable()
elseif command == "disable" then
    disable()
elseif command == "status" then
    status()
else
    print("[equip_monster] Usage: equip_monster [enable|disable|status]")
end
