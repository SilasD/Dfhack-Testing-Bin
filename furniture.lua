-- furniture.lua
-- Converts NPC site furniture materials on map load:
--   grates -> iron
--   doors in concrete buildings -> steel

local CONCRETE_TOKEN = "INORGANIC:CONCRETE"
local IRON_TOKEN = "INORGANIC:IRON"
local STEEL_TOKEN = "INORGANIC:STEEL"
local INITIAL_FORCE_DELAY_TICKS = 100

local CONCRETE_MAT_TYPE
local CONCRETE_MAT_INDEX
local IRON_MAT_TYPE
local IRON_MAT_INDEX
local STEEL_MAT_TYPE
local STEEL_MAT_INDEX

local S = rawget(_G, "__furniture_state")
if not S then
    S = {
        debug = false,
        last_map_key = nil,
        watcher_enabled = false,
        watcher_gen = 0,
        watcher_interval = 5,
        init_force_gen = 0,
    }
    _G.__furniture_state = S
end

local function log(msg)
    print("[furniture] " .. msg)
end

local function dlog(msg)
    if S.debug then
        log("DIAG: " .. msg)
    end
end

local function key_xyz(x, y, z)
    return ("%d,%d,%d"):format(x, y, z)
end

local function block_key(x, y, z)
    local bx = x - (x % 16)
    local by = y - (y % 16)
    return ("%d,%d,%d"):format(bx, by, z)
end

local function get_block_and_local(block_cache, x, y, z)
    local bk = block_key(x, y, z)
    local block = block_cache[bk]
    if block == nil then
        block = dfhack.maps.getTileBlock(x, y, z)
        block_cache[bk] = block or false
    elseif block == false then
        block = nil
    end
    if not block then return nil end
    return block, x % 16, y % 16
end

local function map_key()
    if not dfhack.isMapLoaded() then return nil end
    local wm = df.global.world.map
    local cons = df.global.world.event.constructions
    return ("%d,%d,%d,%d,%d,%d"):format(
        wm.region_x, wm.region_y, wm.x_count, wm.y_count, #wm.map_blocks, #cons)
end

local function find_materials()
    local concrete = dfhack.matinfo.find(CONCRETE_TOKEN)
    if not concrete then
        log(CONCRETE_TOKEN .. " material not found in raws")
        return false
    end
    local iron = dfhack.matinfo.find(IRON_TOKEN)
    if not iron then
        log(IRON_TOKEN .. " material not found in raws")
        return false
    end
    local steel = dfhack.matinfo.find(STEEL_TOKEN)
    if not steel then
        log(STEEL_TOKEN .. " material not found in raws")
        return false
    end

    CONCRETE_MAT_TYPE = concrete.type
    CONCRETE_MAT_INDEX = concrete.index
    IRON_MAT_TYPE = iron.type
    IRON_MAT_INDEX = iron.index
    STEEL_MAT_TYPE = steel.type
    STEEL_MAT_INDEX = steel.index
    return true
end

local function is_loaded_construction(c)
    return dfhack.maps.getTileBlock(c.pos) ~= nil
end

local function tile_name_at_construction(c, block_cache)
    local b, lx, ly = get_block_and_local(block_cache, c.pos.x, c.pos.y, c.pos.z)
    if not b then return "" end
    return tostring(df.tiletype[b.tiletype[lx][ly]] or "")
end

local function is_concrete_wall_construction(c, tile_name)
    local is_concrete = c.mat_type == CONCRETE_MAT_TYPE and c.mat_index == CONCRETE_MAT_INDEX
    -- Iron fortifications on concrete buildings were rewritten by building.lua Pass 3A;
    -- their mat_type was changed to iron but they still mark a concrete structure.
    local is_iron_fortif = c.mat_type == IRON_MAT_TYPE and c.mat_index == IRON_MAT_INDEX
        and tile_name:find("^ConstructedFortification") ~= nil
    if not is_concrete and not is_iron_fortif then
        return false
    end
    return tile_name:find("^ConstructedWall") ~= nil
        or tile_name:find("^ConstructedFortification") ~= nil
        or tile_name == "ConstructedPillar"
end

local function is_grate_construction(c, tile_name)
    if c.item_type == df.item_type.GRATE then
        return true
    end
    return tile_name:find("Grate") ~= nil
end

local function is_door_construction(c, tile_name)
    if c.item_type == df.item_type.DOOR then
        return true
    end
    return tile_name:find("Door") ~= nil
end

local function set_construction_material(c, mat_type, mat_index)
    if c.mat_type == mat_type and c.mat_index == mat_index then
        return false
    end
    c.mat_type = mat_type
    c.mat_index = mat_index
    return true
end

local function door_is_in_concrete_building(c, concrete_walls)
    local x, y, z = c.pos.x, c.pos.y, c.pos.z
    for _, d in ipairs({{1,0,0}, {-1,0,0}, {0,1,0}, {0,-1,0}, {0,0,1}, {0,0,-1}}) do
        if concrete_walls[key_xyz(x + d[1], y + d[2], z + d[3])] then
            return true
        end
    end
    return false
end

local function convert_furniture(force, quiet)
    if not dfhack.isMapLoaded() then
        if quiet then return end
        log("No map loaded.")
        return
    end

    if not find_materials() then return end

    local this_map_key = map_key()
    if not force and S.last_map_key == this_map_key then
        if quiet then return end
        log("Already processed this map; skipping. Use 'furniture force' to run again.")
        return
    end

    local constructions = df.global.world.event.constructions
    local block_cache = {}
    local concrete_walls = {}
    local considered = 0
    local loaded = 0
    local grate_seen = 0
    local grate_changed = 0
    local grate_already_iron = 0
    local door_seen = 0
    local door_in_concrete = 0
    local door_stone = 0
    local door_changed = 0
    local door_already_steel = 0
    local hatch_seen = 0
    local hatch_changed = 0
    local hatch_already_steel = 0

    -- Build lookup of concrete wall/pillar/fortification constructions.
    for i = 0, #constructions - 1 do
        local c = constructions[i]
        considered = considered + 1
        if is_loaded_construction(c) then
            loaded = loaded + 1
            local tile_name = tile_name_at_construction(c, block_cache)
            if is_concrete_wall_construction(c, tile_name) then
                concrete_walls[key_xyz(c.pos.x, c.pos.y, c.pos.z)] = true
            end
        end
    end

    -- Convert grates and doors: these are building objects, not constructions.
    -- The displayed material comes from the item at contained_items[0].item,
    -- not from the building's own mat_type/mat_index fields.
    dlog(("building scan: total buildings=%d"):format(#df.global.world.buildings.all))
    for _, bld in ipairs(df.global.world.buildings.all) do
        local btype = bld:getType()

        if btype == df.building_type.GrateWall or btype == df.building_type.GrateFloor then
            grate_seen = grate_seen + 1
            if #bld.contained_items > 0 then
                local item = bld.contained_items[0].item
                dlog(("  grate x1=%d y1=%d z=%d item_mat=%d:%d"):format(
                    bld.x1, bld.y1, bld.z, item.mat_type, item.mat_index))
                if item.mat_type ~= IRON_MAT_TYPE or item.mat_index ~= IRON_MAT_INDEX then
                    item.mat_type = IRON_MAT_TYPE
                    item.mat_index = IRON_MAT_INDEX
                    bld.mat_type = IRON_MAT_TYPE
                    bld.mat_index = IRON_MAT_INDEX
                    grate_changed = grate_changed + 1
                else
                    grate_already_iron = grate_already_iron + 1
                end
            end

        elseif btype == df.building_type.Door then
            door_seen = door_seen + 1
            if #bld.contained_items > 0 then
                local item = bld.contained_items[0].item
                local x, y, z = bld.x1, bld.y1, bld.z
                -- Stone: inorganic material that is not iron, steel, or concrete.
                local is_stone = item.mat_type == 0
                    and item.mat_index ~= IRON_MAT_INDEX
                    and item.mat_index ~= STEEL_MAT_INDEX
                    and item.mat_index ~= CONCRETE_MAT_INDEX
                local in_concrete = false
                for _, d in ipairs({{1,0,0},{-1,0,0},{0,1,0},{0,-1,0}}) do
                    if concrete_walls[key_xyz(x+d[1], y+d[2], z+d[3])] then
                        in_concrete = true; break
                    end
                end
                if in_concrete then door_in_concrete = door_in_concrete + 1 end
                if is_stone then door_stone = door_stone + 1 end
                if in_concrete or is_stone then
                    dlog(("  door x1=%d y1=%d z=%d item_mat=%d:%d concrete=%s stone=%s"):format(
                        x, y, z, item.mat_type, item.mat_index, tostring(in_concrete), tostring(is_stone)))
                    if item.mat_type ~= STEEL_MAT_TYPE or item.mat_index ~= STEEL_MAT_INDEX then
                        item.mat_type = STEEL_MAT_TYPE
                        item.mat_index = STEEL_MAT_INDEX
                        bld.mat_type = STEEL_MAT_TYPE
                        bld.mat_index = STEEL_MAT_INDEX
                        door_changed = door_changed + 1
                    else
                        door_already_steel = door_already_steel + 1
                    end
                end
            end

        elseif btype == df.building_type.Hatch then
            hatch_seen = hatch_seen + 1
            if #bld.contained_items > 0 then
                local item = bld.contained_items[0].item
                local is_stone = item.mat_type == 0
                    and item.mat_index ~= IRON_MAT_INDEX
                    and item.mat_index ~= STEEL_MAT_INDEX
                    and item.mat_index ~= CONCRETE_MAT_INDEX
                if is_stone then
                    dlog(("  hatch(stone) x1=%d y1=%d z=%d item_mat=%d:%d"):format(
                        bld.x1, bld.y1, bld.z, item.mat_type, item.mat_index))
                    if item.mat_type ~= STEEL_MAT_TYPE or item.mat_index ~= STEEL_MAT_INDEX then
                        item.mat_type = STEEL_MAT_TYPE
                        item.mat_index = STEEL_MAT_INDEX
                        bld.mat_type = STEEL_MAT_TYPE
                        bld.mat_index = STEEL_MAT_INDEX
                        hatch_changed = hatch_changed + 1
                    else
                        hatch_already_steel = hatch_already_steel + 1
                    end
                end
            end
        end
    end

    S.last_map_key = this_map_key

    dlog(("scan: considered=%d loaded=%d concrete_wall_nodes=%d"):format(
        considered, loaded, (function() local n=0 for _ in pairs(concrete_walls) do n=n+1 end return n end)()))
    log(("Converted furniture: grates_seen=%d grates_to_iron=%d grates_already_iron=%d doors_seen=%d doors_in_concrete=%d doors_stone=%d doors_to_steel=%d doors_already_steel=%d hatches_seen=%d hatches_to_steel=%d hatches_already_steel=%d"):format(
        grate_seen, grate_changed, grate_already_iron, door_seen, door_in_concrete, door_stone, door_changed, door_already_steel, hatch_seen, hatch_changed, hatch_already_steel))
end

local function tick_watch(gen)
    if not S.watcher_enabled then return end
    if gen ~= S.watcher_gen then return end

    if dfhack.isMapLoaded() then
        convert_furniture(false, true)
    end

    dfhack.timeout(S.watcher_interval, "ticks", function()
        tick_watch(gen)
    end)
end

local function start_watcher()
    if S.watcher_enabled then return end
    S.watcher_enabled = true
    S.watcher_gen = S.watcher_gen + 1
    tick_watch(S.watcher_gen)
end

local function stop_watcher()
    if not S.watcher_enabled then return end
    S.watcher_enabled = false
    S.watcher_gen = S.watcher_gen + 1
end

local function schedule_initial_force()
    S.init_force_gen = S.init_force_gen + 1
    local gen = S.init_force_gen
    dfhack.timeout(INITIAL_FORCE_DELAY_TICKS, "ticks", function()
        if gen ~= S.init_force_gen then return end
        if not dfhack.isMapLoaded() then return end
        convert_furniture(true, true)
    end)
end

local function status()
    log(("Status: debug=%s watcher=%s interval=%d last_map_key=%s"):format(
        tostring(S.debug), tostring(S.watcher_enabled), S.watcher_interval, tostring(S.last_map_key)))
end

local args = {...}
local cmd = args[1] or "enable"

if cmd == "enable" then
    convert_furniture(false)
    start_watcher()
    schedule_initial_force()
elseif cmd == "force" then
    convert_furniture(true)
elseif cmd == "disable" then
    S.init_force_gen = S.init_force_gen + 1
    S.last_map_key = nil
    stop_watcher()
elseif cmd == "status" then
    status()
elseif cmd == "debug" then
    local mode = args[2] or "toggle"
    if mode == "on" then
        S.debug = true
    elseif mode == "off" then
        S.debug = false
    else
        S.debug = not S.debug
    end
    log("Debug " .. (S.debug and "ON" or "OFF"))
else
    log("Usage: furniture [enable|force|disable|status|debug [on|off]]")
end
