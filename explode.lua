-- explode.lua
-- Secondary on-impact effects for explosive ammo types

local eventful     = require('plugins.eventful')
local syndromeUtil = require('syndrome-util')
local GCfg = _G.__GunConfig
if not GCfg or not GCfg._loaded then
    dfhack.printerr("[explode] FATAL: __GunConfig not set — bw_autoload must run first")
    return
end

local CALLBACK_ID = "explode"

local enabled = false

-- tracked[proj_id] = { effect, last_pos, mat_type, mat_idx }
local tracked = {}

-- Persistent debug state (survives re-invocations of the script).
local DBG = _G.__explode_dbg or { enabled = false, log_file = nil }
_G.__explode_dbg = DBG

---------------------------------------------------------------------------
-- DEBUG LOGGING
---------------------------------------------------------------------------

local function log(fmt, ...)
    if not DBG.enabled then return end
    local ok, msg = pcall(string.format, fmt, ...)
    if not ok then msg = fmt end
    local frame = -1
    pcall(function() frame = df.global.world.frame_counter end)
    local line = ("[frame=%d] %s"):format(frame, msg)
    print("[explode] " .. line)
    if DBG.log_file then
        DBG.log_file:write(line .. "\n")
        DBG.log_file:flush()
    end
end

local function open_log()
    local path = "explode_debug.txt"
    DBG.log_file = io.open(path, "w")
    if DBG.log_file then
        DBG.log_file:write("=== explode.lua debug log ===\n")
        DBG.log_file:flush()
        print("[explode] Debug log: " .. dfhack.getDFPath() .. "\\" .. path)
    else
        print("[explode] WARNING: Could not open " .. path .. " for writing")
    end
end

local function close_log()
    if DBG.log_file then
        DBG.log_file:close()
        DBG.log_file = nil
    end
end

---------------------------------------------------------------------------
-- AMMO → EFFECT MAPPING (loaded from config_gun.lua)
---------------------------------------------------------------------------

local EFFECT_MAP = GCfg.EFFECT_MAP

---------------------------------------------------------------------------
-- HELPERS
---------------------------------------------------------------------------

local CARDINAL_DIRS = {
    {x= 1, y= 0},
    {x=-1, y= 0},
    {x= 0, y= 1},
    {x= 0, y=-1},
}

local ALL8_DIRS = {
    {x= 1, y= 0},
    {x=-1, y= 0},
    {x= 0, y= 1},
    {x= 0, y=-1},
    {x= 1, y= 1},
    {x= 1, y=-1},
    {x=-1, y= 1},
    {x=-1, y=-1},
}

local function adj(pos, dir)
    return xyz2pos(pos.x + dir.x, pos.y + dir.y, pos.z)
end

local function valid(pos)
    return dfhack.maps.isValidTilePos(pos.x, pos.y, pos.z)
end

local function count_table(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

local function random_dirs(count)
    local dirs = {}
    for i = 1, count do
        local angle = math.random() * 2 * math.pi
        dirs[i] = { x = math.cos(angle), y = math.sin(angle) }
    end
    return dirs
end

local function cardinal_plus_random(extra)
    local dirs = {}
    for _, d in ipairs(ALL8_DIRS) do dirs[#dirs + 1] = d end
    for _, d in ipairs(random_dirs(extra)) do dirs[#dirs + 1] = d end
    return dirs
end


---------------------------------------------------------------------------
-- GAS CLOUD CONFIG (loaded from config_gun.lua)
-- GCfg.GAS_EFFECTS[effect_name] = { material, color, syndrome }
---------------------------------------------------------------------------

-- Gas cloud pulse parameters.
local GAS_PULSE_INTERVAL = 10   -- ticks between seed refreshes
local GAS_PULSE_COUNT    = 50   -- total refreshes (50 × 10 = 500 ticks)

local gas_mat_cache     = {}   -- effect_name → {mat_type, mat_idx}
local gas_syn_cache     = {}   -- effect_name → df.syndrome or false
local gas_color_patched = {}   -- effect_name → true once patched

local function get_gas_mat(effect_name)
    if gas_mat_cache[effect_name] then return table.unpack(gas_mat_cache[effect_name]) end
    local ge     = GCfg.GAS_EFFECTS[effect_name]
    local mat_id = ge and ge.material
    if not mat_id then
        gas_mat_cache[effect_name] = { -1, -1 }
        return -1, -1
    end
    local mi = dfhack.matinfo.find("INORGANIC:" .. mat_id)
    if mi then
        gas_mat_cache[effect_name] = { mi.type, mi.index }
        return mi.type, mi.index
    end
    dfhack.printerr("[explode] gas cloud: INORGANIC '" .. mat_id .. "' not found in raws")
    gas_mat_cache[effect_name] = { -1, -1 }
    return -1, -1
end


-- Grenade gas pattern: 5-tile cross (Manhattan distance ≤ 1).
local GAS_GRENADE_OFFSETS = {
    {0, 0}, {1, 0}, {-1, 0}, {0, 1}, {0, -1},
}

-- Shell gas pattern: 13-tile diamond (Manhattan distance ≤ 2).
local GAS_SHELL_OFFSETS = {
    {0, 0},
    {1, 0}, {-1, 0}, {0, 1}, {0, -1},
    {2, 0}, {-2, 0}, {0, 2}, {0, -2},
    {1, 1}, {1, -1}, {-1, 1}, {-1, -1},
}

local function tile_is_open(x, y, z)
    if not dfhack.maps.isValidTilePos(x, y, z) then return false end
    local ok, result = pcall(function()
        local ttype = dfhack.maps.getTileType(x, y, z)
        if not ttype then return false end
        local shape = df.tiletype.attrs[ttype].shape
        return shape ~= df.tiletype_shape.WALL
            and shape ~= df.tiletype_shape.FORTIFICATION
            and shape ~= df.tiletype_shape.PILLAR
            and shape ~= df.tiletype_shape.NONE
    end)
    return ok and result
end

local function get_gas_syndrome(effect_name)
    if gas_syn_cache[effect_name] ~= nil then return gas_syn_cache[effect_name] end
    local ge       = GCfg.GAS_EFFECTS[effect_name]
    local syn_name = ge and ge.syndrome
    if not syn_name then gas_syn_cache[effect_name] = false; return false end
    local ok, result = pcall(function()
        for _, syn in ipairs(df.global.world.raws.mat_table.syndromes.all) do
            if syn.syn_name == syn_name then return syn end
        end
    end)
    if ok and result then
        log("get_gas_syndrome: found '%s' id=%d", syn_name, result.id)
        gas_syn_cache[effect_name] = result
        return result
    end
    dfhack.printerr("[explode] syndrome not found: " .. effect_name)
    gas_syn_cache[effect_name] = false
    return false
end

-- Searches the world's loaded descriptor color table for a color by name.
-- Returns its array index, or -1 if not found.
local function find_descriptor_color(name)
    local ok, idx = pcall(function()
        local colors = df.global.world.raws.descriptors.colors
        for i = 0, #colors - 1 do
            if colors[i].id == name then return i end
        end
        return -1
    end)
    return (ok and type(idx) == "number") and idx or -1
end

-- Patches state_color[Gas] in the live world raws for one gas material so that
-- spawnFlow renders in the correct color. Called once per effect type.
local function patch_gas_color(effect_name, mat_idx)
    if gas_color_patched[effect_name] then return end
    local ge         = GCfg.GAS_EFFECTS[effect_name]
    local color_name = ge and ge.color
    if not color_name then return end
    local ok, err = pcall(function()
        local color_idx = find_descriptor_color(color_name)
        if color_idx < 0 then
            log("patch_gas_color: descriptor '%s' not found", color_name)
            return
        end
        local inorg = df.global.world.raws.inorganics[mat_idx]
        if not inorg then return end
        local gas_state = df.matter_state.Gas or 3
        inorg.material.state_color[gas_state] = color_idx
        log("patch_gas_color: %s → '%s' (idx=%d)", effect_name, color_name, color_idx)
    end)
    if ok then
        gas_color_patched[effect_name] = true
    else
        log("patch_gas_color ERROR: %s", tostring(err))
    end
end

-- Seeds gas flows across the impact pattern and infects units in range.
-- Called repeatedly via dfhack.timeout until remaining reaches zero.
local function pulse_gas_cloud(pos, mat_type, mat_idx, effect_name, gas_pattern, remaining)
    if not enabled or remaining <= 0 then return end

    local offsets    = (gas_pattern == "shell") and GAS_SHELL_OFFSETS or GAS_GRENADE_OFFSETS
    local infect_r   = (gas_pattern == "shell") and 4 or 2   -- Chebyshev for syndrome

    -- Re-seed gas flows at open pattern tiles (path-checked).
    for _, off in ipairs(offsets) do
        local steps = math.max(math.abs(off[1]), math.abs(off[2]))
        local blocked = false
        for s = 1, steps do
            local fx = pos.x + math.floor(off[1] * s / steps + 0.5)
            local fy = pos.y + math.floor(off[2] * s / steps + 0.5)
            if not tile_is_open(fx, fy, pos.z) then blocked = true; break end
        end
        if not blocked then
            local p = xyz2pos(pos.x + off[1], pos.y + off[2], pos.z)
            dfhack.maps.spawnFlow(p, df.flow_type.MaterialGas, mat_type, mat_idx, 100)
        end
    end

    -- Infect units within the infection radius (Chebyshev, covers natural spread).
    local syndrome = get_gas_syndrome(effect_name)
    if syndrome then
        local infected = 0
        for _, unit in ipairs(df.global.world.units.active) do
            if dfhack.units.isActive(unit) and not dfhack.units.isDead(unit) then
                local dx = math.abs(unit.pos.x - pos.x)
                local dy = math.abs(unit.pos.y - pos.y)
                if unit.pos.z == pos.z
                        and math.max(dx, dy) <= infect_r then
                    local ok, result = pcall(syndromeUtil.infectWithSyndrome,
                        unit, syndrome, syndromeUtil.ResetPolicy.DoNothing)
                    if ok and result then infected = infected + 1 end
                    if not ok then log("infectWithSyndrome ERROR: %s", tostring(result)) end
                end
            end
        end
        if remaining == GAS_PULSE_COUNT or infected > 0 then
            log("pulse_gas_cloud: remaining=%d infected=%d", remaining, infected)
        end
    end

    dfhack.timeout(GAS_PULSE_INTERVAL, "ticks", function()
        pulse_gas_cloud(pos, mat_type, mat_idx, effect_name, gas_pattern, remaining - 1)
    end)
end

---------------------------------------------------------------------------
-- SHRAPNEL SUBTYPE CACHE
---------------------------------------------------------------------------

local shrapnel_subtype_cache = nil

local function get_shrapnel_subtype()
    if shrapnel_subtype_cache ~= nil then return shrapnel_subtype_cache end
    local defs = df.global.world.raws.itemdefs.ammo
    for i = 0, #defs - 1 do
        if defs[i] and defs[i].id == "ITEM_AMMO_SHRAPNEL" then
            shrapnel_subtype_cache = i
            return i
        end
    end
    shrapnel_subtype_cache = -1
    return -1
end

local function get_creator()
    for _, u in ipairs(df.global.world.units.active) do
        if dfhack.units.isActive(u) and not dfhack.units.isDead(u) then return u end
    end
    return nil
end

---------------------------------------------------------------------------
-- EFFECT: CONCUSSIVE
---------------------------------------------------------------------------

local function effect_concussive(pos)
    -- Smoke ring: impact tile + all 8 adjacent
    dfhack.maps.spawnFlow(pos, df.flow_type.Smoke, -1, -1, 100)
    for _, dir in ipairs(ALL8_DIRS) do
        local p = adj(pos, dir)
        if valid(p) then
            dfhack.maps.spawnFlow(p, df.flow_type.Smoke, -1, -1, 100)
        end
    end

    -- Stun + knockback all units within Chebyshev 4 and |dz| <= 1
    for _, unit in ipairs(df.global.world.units.active) do
        local upos = unit.pos
        local dx = upos.x - pos.x
        local dy = upos.y - pos.y
        local dz = upos.z - pos.z
        local dist = math.max(math.abs(dx), math.abs(dy))

        if math.abs(dz) <= 1 and dist <= 4 then
            -- Stun: try counters.stunned first, then counters2.stunned
            local stun_ok = pcall(function()
                unit.counters.stunned = unit.counters.stunned + 100
            end)
            if not stun_ok then
                pcall(function()
                    unit.counters2.stunned = unit.counters2.stunned + 100
                end)
            end
        end
    end
end

---------------------------------------------------------------------------
-- EFFECT: GAS CLOUD (chemical weapon)
-- Spawns MaterialGas flows across the impact pattern for visuals and
-- directly infects units in range via infectWithSyndrome (DF does not
-- trigger SYN_INHALED for Lua-spawned flows natively).
-- Walls block individual pattern tiles via a step-by-step path check.
---------------------------------------------------------------------------

local function effect_gas_cloud(pos, effect_name, gas_pattern)
    local mat_type, mat_idx = get_gas_mat(effect_name)
    if mat_type < 0 then return end
    log("effect_gas_cloud: %s pos=(%d,%d,%d) mat=(%d,%d) pattern=%s",
        effect_name, pos.x, pos.y, pos.z, mat_type, mat_idx, gas_pattern or "grenade")
    patch_gas_color(effect_name, mat_idx)
    pulse_gas_cloud(pos, mat_type, mat_idx, effect_name, gas_pattern, GAS_PULSE_COUNT)
end

---------------------------------------------------------------------------
-- EFFECT: SHRAPNEL (unified — handles small/medium/heavy via count + stun_radius)
---------------------------------------------------------------------------

-- dirs_or_count: a pre-built direction table (fixed spread) or a number (random spread)
local function effect_shrapnel(pos, mat_type, mat_idx, firer_id, dirs_or_count, stun_radius)
    dfhack.maps.spawnFlow(pos, df.flow_type.Smoke, -1, -1, 100)

    -- Detonation-point stun
    if stun_radius and stun_radius > 0 then
        for _, unit in ipairs(df.global.world.units.active) do
            local dist = math.max(math.abs(unit.pos.x - pos.x), math.abs(unit.pos.y - pos.y))
            if math.abs(unit.pos.z - pos.z) <= 1 and dist <= stun_radius then
                local ok = pcall(function() unit.counters.stunned = unit.counters.stunned + 50 end)
                if not ok then pcall(function() unit.counters2.stunned = unit.counters2.stunned + 50 end) end
            end
        end
    end

    local dirs = type(dirs_or_count) == "number" and random_dirs(dirs_or_count) or dirs_or_count

    local firer = (firer_id and firer_id >= 0) and df.unit.find(firer_id) or nil
    if not firer then firer = dfhack.world.getAdventurer() end
    local shrapnel_idx = get_shrapnel_subtype()
    local creator = get_creator()
    local RANGE = 5

    log("effect_shrapnel: pos=(%d,%d,%d) count=%d shrapnel_idx=%d creator=%s mat=(%d,%d)",
        pos.x, pos.y, pos.z, #dirs, shrapnel_idx,
        creator and tostring(creator.id) or "NIL", mat_type, mat_idx)

    for i, dir in ipairs(dirs) do
        local ok, err = pcall(function()
            -- If source ammo has no material, fall back to first inorganic
            local use_mat_type = (mat_type >= 0) and mat_type or 0
            local use_mat_idx  = (mat_idx  >= 0) and mat_idx  or 0
            local items = dfhack.items.createItem(
                creator, df.item_type.AMMO, shrapnel_idx, use_mat_type, use_mat_idx)
            local shard = items and items[1]
            if not shard then
                log("effect_shrapnel: shard %d createItem empty (mat=%d,%d)", i, use_mat_type, use_mat_idx)
                return
            end
            pcall(function() shard:setStackSize(1) end)
            dfhack.items.moveToGround(shard, pos)
            local proj = dfhack.items.makeProjectile(shard)
            if not proj then
                log("effect_shrapnel: shard %d makeProjectile nil", i)
                return
            end
            proj.target_pos.x = pos.x + math.floor(dir.x * RANGE + 0.5)
            proj.target_pos.y = pos.y + math.floor(dir.y * RANGE + 0.5)
            proj.target_pos.z = pos.z
            proj.bow_id  = -1
            proj.speed_x = math.floor(dir.x * 5000 + 0.5)
            proj.speed_y = math.floor(dir.y * 5000 + 0.5)
            proj.speed_z = 0
            if proj.fall_threshold ~= nil then proj.fall_threshold = 4 end
            pcall(function() proj.firer = firer end)
            log("effect_shrapnel: shard %d OK id=%d speed=(%d,%d)", i, shard.id, proj.speed_x, proj.speed_y)
        end)
        if not ok then log("effect_shrapnel: shard %d ERROR: %s", i, tostring(err)) end
    end
end

---------------------------------------------------------------------------
-- EFFECT: SHRAPNEL_HIT (fragment landing stun)
---------------------------------------------------------------------------

local function effect_shrapnel_hit(pos)
    for _, unit in ipairs(df.global.world.units.active) do
        local dist = math.max(math.abs(unit.pos.x - pos.x), math.abs(unit.pos.y - pos.y))
        if math.abs(unit.pos.z - pos.z) <= 1 and dist <= 1 then
            local ok = pcall(function() unit.counters.stunned = unit.counters.stunned + 50 end)
            if not ok then pcall(function() unit.counters2.stunned = unit.counters2.stunned + 50 end) end
        end
    end
end

---------------------------------------------------------------------------
-- EFFECT: INCENDIARY
---------------------------------------------------------------------------

-- Incendiary grenade: single tile only.
local function effect_incendiary_small(pos)
    local fc = _G.__firecontrol
    dfhack.maps.spawnFlow(pos, df.flow_type.Fire, -1, -1, 100)
    if fc and fc.register_fire then fc.register_fire(pos.x, pos.y, pos.z) end
end

-- Incendiary rocket: center + 4 cardinals.
local function effect_incendiary(pos)
    local fc = _G.__firecontrol
    dfhack.maps.spawnFlow(pos, df.flow_type.Fire, -1, -1, 100)
    if fc and fc.register_fire then fc.register_fire(pos.x, pos.y, pos.z) end
    for _, dir in ipairs(CARDINAL_DIRS) do
        local p = adj(pos, dir)
        if valid(p) then
            dfhack.maps.spawnFlow(p, df.flow_type.Fire, -1, -1, 100)
            if fc and fc.register_fire then fc.register_fire(p.x, p.y, p.z) end
        end
    end
end

---------------------------------------------------------------------------
-- EFFECT: HEAVY CONCUSSIVE (doubled AOE — heavy artillery HE shell)
---------------------------------------------------------------------------

local function effect_heavy_concussive(pos)
    -- Smoke fills a 5×5 area (25 tiles)
    for dx = -2, 2 do
        for dy = -2, 2 do
            local p = xyz2pos(pos.x + dx, pos.y + dy, pos.z)
            if valid(p) then
                dfhack.maps.spawnFlow(p, df.flow_type.Smoke, -1, -1, 100)
            end
        end
    end
    -- Stun all units within Chebyshev 8 (doubled from 4)
    for _, unit in ipairs(df.global.world.units.active) do
        local upos = unit.pos
        local dist = math.max(math.abs(upos.x - pos.x), math.abs(upos.y - pos.y))
        if math.abs(upos.z - pos.z) <= 1 and dist <= 8 then
            local stun_ok = pcall(function()
                unit.counters.stunned = unit.counters.stunned + 100
            end)
            if not stun_ok then
                pcall(function()
                    unit.counters2.stunned = unit.counters2.stunned + 100
                end)
            end
        end
    end
end

---------------------------------------------------------------------------
-- EFFECT DISPATCH
---------------------------------------------------------------------------

local function fire_effect(info)
    log("fire_effect: effect=%s pos=(%d,%d,%d) firer=%s",
        info.effect, info.last_pos.x, info.last_pos.y, info.last_pos.z,
        tostring(info.firer_id))
    if info.effect == "concussive" then
        pcall(effect_concussive, info.last_pos)
    elseif info.effect == "shrapnel_small" then
        pcall(effect_shrapnel, info.last_pos, info.mat_type, info.mat_idx, info.firer_id, ALL8_DIRS, 1)
    elseif info.effect == "shrapnel" then
        pcall(effect_shrapnel, info.last_pos, info.mat_type, info.mat_idx, info.firer_id, cardinal_plus_random(8),  2)
    elseif info.effect == "heavy_shrapnel" then
        pcall(effect_shrapnel, info.last_pos, info.mat_type, info.mat_idx, info.firer_id, cardinal_plus_random(16), 4)
    elseif info.effect == "heavy_concussive" then
        pcall(effect_heavy_concussive, info.last_pos)
    elseif info.effect == "shrapnel_hit" then
        pcall(effect_shrapnel_hit, info.last_pos)
    elseif info.effect:sub(1, 4) == "gas_" then
        local ok, err = pcall(effect_gas_cloud, info.last_pos, info.effect, info.gas_pattern)
        if not ok then log("effect_gas_cloud ERROR: %s", tostring(err)) end
    elseif info.effect == "incendiary" then
        pcall(effect_incendiary, info.last_pos)
    elseif info.effect == "incendiary_small" then
        pcall(effect_incendiary_small, info.last_pos)
    end
end

---------------------------------------------------------------------------
-- HIT DETECTION REPEATER
---------------------------------------------------------------------------

local function check_hits()
    if not enabled then return end

    -- A projectile is considered landed when on_proj_move has not updated it
    -- for 2+ frames.  This avoids querying the projectile list (which returns
    -- wrong/empty results in arena and some adventure-mode builds).
    local frame = -1
    pcall(function() frame = df.global.world.frame_counter end)

    for proj_id, info in pairs(tracked) do
        if frame - (info.last_frame or 0) >= 2 then
            -- Guard: never detonate a magazine that ammo.lua intercepted and redirected.
            local is_intercepted = _G.__ammo and _G.__ammo.intercepted
                                   and _G.__ammo.intercepted[proj_id]
            if not is_intercepted then
                log("check_hits: proj=%d landed (last_frame=%d cur=%d), firing %s at (%d,%d,%d)",
                    proj_id, info.last_frame or 0, frame, info.effect,
                    info.last_pos.x, info.last_pos.y, info.last_pos.z)
                fire_effect(info)
            end
            tracked[proj_id] = nil
        end
    end

    dfhack.timeout(1, "ticks", check_hits)
end

---------------------------------------------------------------------------
-- PROJECTILE TRACKING
---------------------------------------------------------------------------

local function on_proj_move(projectile)
    local item = projectile.item
    if not item then return end

    -- Resolve ammo subtype ID string
    local ok, sub_id = pcall(function()
        return dfhack.items.getSubtypeDef(
            df.item_type.AMMO, item:getSubtype()).id
    end)
    if not ok or not sub_id then return end

    local effect = EFFECT_MAP[sub_id]
    if not effect then return end

    -- Determine gas cloud spread pattern from ammo subtype name.
    local gas_pattern = nil
    if effect:sub(1, 4) == "gas_" then
        gas_pattern = sub_id:find("SHELL", 1, true) and "shell" or "grenade"
    end

    -- Grab material for shrapnel boulder creation
    local mat_type, mat_idx = -1, -1
    pcall(function()
        mat_type = item.mat_type
        mat_idx  = item.mat_index
    end)

    -- Track firer so shrapnel boulders have a valid attacker for hit resolution.
    -- Only needs to be resolved once; reuse the cached value on subsequent ticks.
    local firer_id = -1
    local existing = tracked[projectile.id]
    if existing then
        firer_id = existing.firer_id or -1
    else
        local bow_id = -1
        pcall(function() bow_id = projectile.bow_id end)
        -- Skip dropped/falling items and ammo.lua-redirected magazines.
        -- Legitimately fired projectiles always have bow_id >= 0 (the weapon's item ID).
        if bow_id < 0 then return end
        for _, unit in ipairs(df.global.world.units.active) do
            if dfhack.units.isActive(unit) and not dfhack.units.isDead(unit) then
                for _, inv_item in ipairs(unit.inventory) do
                    if inv_item.item.id == bow_id then
                        firer_id = unit.id
                        break
                    end
                end
            end
            if firer_id >= 0 then break end
        end
        -- Fallback: bow_id was valid but the firer unit wasn't in inventory (e.g. NPC).
        if firer_id < 0 then
            local adv = dfhack.world.getAdventurer()
            if adv then firer_id = adv.id end
        end
    end

    -- Update tracking entry every tick (so last_pos is current on impact).
    -- On the very first tick, onProjItemCheckMovement fires BEFORE the engine
    -- moves the projectile, so cur_pos == origin_pos.  For close-range shots
    -- that complete in a single tick, last_pos would be the shooter's tile.
    -- Use the NFF-cached action target as a more accurate impact position.
    local ex = projectile.cur_pos.x
    local ey = projectile.cur_pos.y
    local ez = projectile.cur_pos.z
    if not existing then
        pcall(function()
            local op = projectile.origin_pos
            if ex == op.x and ey == op.y and ez == op.z
                    and firer_id >= 0 then
                local t = _G.__nff_pending_targets
                          and _G.__nff_pending_targets[firer_id]
                if t then
                    log("on_proj_move: proj=%d %s FIRST-TICK cache-HIT firer=%d origin=(%d,%d,%d) -> target=(%d,%d,%d)",
                        projectile.id, sub_id, firer_id, ex, ey, ez, t.x, t.y, t.z)
                    ex, ey, ez = t.x, t.y, t.z
                else
                    log("on_proj_move: proj=%d %s FIRST-TICK cache-MISS firer=%d cur=(%d,%d,%d) nff_table=%s",
                        projectile.id, sub_id, firer_id, ex, ey, ez,
                        tostring(_G.__nff_pending_targets ~= nil))
                end
            else
                log("on_proj_move: proj=%d %s tick+ firer=%d cur=(%d,%d,%d) stored_last=(%d,%d,%d)",
                    projectile.id, sub_id, firer_id, ex, ey, ez, ex, ey, ez)
            end
        end)
    else
        log("on_proj_move: proj=%d %s mid-flight firer=%d cur=(%d,%d,%d)",
            projectile.id, sub_id, firer_id, ex, ey, ez)
    end

    -- For lobbed AOE projectiles (grenades, shells, rockets, gas) force-stop at
    -- the intended target tile so the shell doesn't overshoot to the far wall.
    -- Secondary shrapnel fragments ("shrapnel_hit") fly freely and are excluded.
    --
    -- First tick (not existing): capture target_pos and the direction vector
    --   (origin → target, unnormalized) for the dot-product overshoot check.
    -- Subsequent ticks (existing): if (stop - cur) · dir ≤ 0 the projectile has
    --   reached or passed the stop tile; snap it there and zero its velocity.
    local stop_x, stop_y, stop_z = nil, nil, nil
    local dir_x,  dir_y           = nil, nil

    if effect ~= "shrapnel_hit" then
        if existing and existing.stop_x then
            local remaining = (existing.stop_x - ex) * existing.dir_x
                            + (existing.stop_y - ey) * existing.dir_y
            if remaining <= 0 then
                ex, ey, ez = existing.stop_x, existing.stop_y, existing.stop_z
                pcall(function()
                    projectile.speed_x      = 0
                    projectile.speed_y      = 0
                    projectile.speed_z      = 0
                    projectile.velocity     = 1
                    projectile.target_pos.x = ex
                    projectile.target_pos.y = ey
                    projectile.target_pos.z = ez
                end)
                log("on_proj_move: proj=%d %s FORCE-STOP at (%d,%d,%d)",
                    projectile.id, sub_id, ex, ey, ez)
            end
            -- Carry forward stop/dir so they persist in the tracked table.
            stop_x, stop_y, stop_z = existing.stop_x, existing.stop_y, existing.stop_z
            dir_x,  dir_y           = existing.dir_x,  existing.dir_y
        elseif not existing then
            -- First tick: cur_pos == origin before DF moves the projectile.
            pcall(function()
                stop_x = projectile.target_pos.x
                stop_y = projectile.target_pos.y
                stop_z = projectile.target_pos.z
                dir_x  = stop_x - projectile.cur_pos.x
                dir_y  = stop_y - projectile.cur_pos.y
            end)
        end
    end

    local cur_frame = -1
    pcall(function() cur_frame = df.global.world.frame_counter end)
    tracked[projectile.id] = {
        effect      = effect,
        last_pos    = xyz2pos(ex, ey, ez),
        mat_type    = mat_type,
        mat_idx     = mat_idx,
        firer_id    = firer_id,
        last_frame  = cur_frame,
        stop_x      = stop_x,
        stop_y      = stop_y,
        stop_z      = stop_z,
        dir_x       = dir_x,
        dir_y       = dir_y,
        gas_pattern = gas_pattern,
    }
end

---------------------------------------------------------------------------
-- ENABLE / DISABLE / STATUS
---------------------------------------------------------------------------

local function enable()
    if enabled then
        print("[explode] Already enabled")
        return
    end
    eventful.onProjItemCheckMovement[CALLBACK_ID] = on_proj_move
    enabled = true
    tracked = {}
    dfhack.timeout(1, "ticks", check_hits)
    print("[explode] Enabled - explosive ammo will trigger secondary impact effects")
end

local function disable()
    if not enabled then
        print("[explode] Already disabled")
        return
    end
    eventful.onProjItemCheckMovement[CALLBACK_ID] = nil
    enabled = false
    tracked = {}
    shrapnel_subtype_cache = nil
    gas_mat_cache     = {}
    gas_syn_cache     = {}
    gas_color_patched = {}
    print("[explode] Disabled")
end


local function status()
    print(("[explode] Status: %s | Tracked projectiles: %d | Debug: %s"):format(
        enabled and "ENABLED" or "DISABLED", count_table(tracked),
        DBG.enabled and "ON" or "OFF"))
end

local function toggle_debug()
    DBG.enabled = not DBG.enabled
    if DBG.enabled then
        open_log()
        print("[explode] Debug ON — logging to explode_debug.txt")
    else
        close_log()
        print("[explode] Debug OFF")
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
elseif command == "debug" then
    toggle_debug()
else
    print("[explode] Usage: explode [enable|disable|status|debug]")
end
