-- ammo.lua
-- Magazine/Belt ammunition system: multi-round ammo containers returned to shooter on impact.
-- Each shot launches a real bullet projectile; the magazine is redirected to drop in place
-- and returned to the shooter until its round count is exhausted.
--
-- All mutable state lives in _G.__ammo so that enable/disable/debug commands can be
-- issued as separate script invocations and still share the same runtime state.

local eventful   = require('plugins.eventful')
local repeatUtil = require('repeat-util')
local utils      = require('utils')

local CALLBACK_ID = "ammo"
local CALLBACK_ID_CLEANUP = "ammo:cleanup"
local CLEANUP_INTERVAL = 1200

-- Persistent state shared across ALL invocations of this script
local S = _G.__ammo or {}
_G.__ammo = S

if S.enabled              == nil then S.enabled              = false end
if S.DEBUG                == nil then S.DEBUG                = false end
if S.intercepted          == nil then S.intercepted          = {} end
if S.rounds_remaining     == nil then S.rounds_remaining     = {} end
if S.bullet_subtype_cache == nil then S.bullet_subtype_cache = {} end
if S.reloading            == nil then S.reloading            = {} end
if S.pellet_subtype_cache == nil then S.pellet_subtype_cache = {} end
-- S.log_file is intentionally not persisted (file handles can't survive re-init)

---@class (exact) ammo_spawn
---@field bullet_id string              # not an id integer; ex: TODO
---@field shell_cfg { pellet: string, count: integer, cone_tan: number, }
---@field barrel_count integer
---@field pellet_id? string
---@field count? integer
---@field cone_tan? number              # tangent half-angle of the cone in x/y only.
---@field cur_x integer                 # firer's tile
---@field cur_y integer
---@field cur_z integer
---@field target_x integer              # target's tile
---@field target_y integer
---@field target_z integer
---@field velocity integer              # per df.projectile field
---@field accel_x integer               # per df.projectile field
---@field accel_y integer
---@field accel_z integer
---@field hit_rating integer            # per df.projectile field
---@field hit_chance_modifier integer   # per df.projectile field
---@field min_hit_distance integer      # per df.projectile field
---@field bow_id df.item.id
---@field firer_unit_id? df.unit.id
---@field spec_target_unit df.unit.id   # which unit we're aming at
---@field target_bp integer             # which body part we're aming at, presumably as raw body part index
---@field mat_type integer
---@field mat_idx integer
---@field fall_threshold? integer       # maximum distance?
---@field orig_speed number             # projectile speed in xy only

---------------------------------------------------------------------------
-- CONFIG (loaded from config_gun.lua)
---------------------------------------------------------------------------

local GCfg = _G.__GunConfig
if not GCfg or not GCfg._loaded then
    dfhack.printerr("[ammo] FATAL: __GunConfig not set — bw_autoload must run first")
    return
end

local MAGAZINE_CAPACITY        = GCfg.MAGAZINE_CAPACITY
local BULLET_FOR_MAGAZINE      = GCfg.BULLET_FOR_MAGAZINE
local RELOAD_PENALTY_TICKS     = GCfg.RELOAD_PENALTY_TICKS
local RELOAD_PENALTY_TICKS_ADV = GCfg.RELOAD_PENALTY_TICKS_ADV
local SHELL_CONFIG             = GCfg.SHELL_CONFIG
local SHOTGUN_SHELL_TYPES      = GCfg.SHOTGUN_SHELL_TYPES
local SUPPRESS_RELOAD_MESSAGE  = GCfg.SUPPRESS_RELOAD_MESSAGE
local NO_HITS_FRIENDS_WEAPONS  = GCfg.NO_HITS_FRIENDS_WEAPONS
local MULTIBARREL_WEAPONS      = GCfg.MULTIBARREL_WEAPONS
local BULLET_MATERIAL_OVERRIDE = GCfg.BULLET_MATERIAL_OVERRIDE

-- Extra ticks of dead-time imposed on the firer after each magazine is exhausted.
-- Simulates the reload being slower than the between-shot cycling time.
--
-- Two sets of values: fortress/arena mode and adventure mode.
-- Fortress/arena: 1 tick = 72 in-game seconds. 15-25 ticks is a noticeable pause.
-- Adventure mode: 1 tick = 0.5 in-game seconds (144× more granular). A typical
-- player action costs ~100 ticks, so penalties must be in that range to register.
local RELOAD_PENALTY_DEFAULT     = 200   -- fortress/arena: box/detachable magazines
local RELOAD_PENALTY_DEFAULT_ADV = 50  -- adventure mode: box/detachable magazines

---@return boolean
local function is_adventure_mode()
    local ok, result = pcall(function()
        return df.global.gamemode == df.game_mode.ADVENTURE
    end)
    return ok and result
end

---@param sub_id string
---@return integer
local function get_reload_penalty(sub_id)
    if is_adventure_mode() then
        return RELOAD_PENALTY_TICKS_ADV[sub_id] or RELOAD_PENALTY_DEFAULT_ADV
    end
    return RELOAD_PENALTY_TICKS[sub_id] or RELOAD_PENALTY_DEFAULT
end

---------------------------------------------------------------------------
-- INVENTORY MODE SHIM (same pattern as sidearm.lua)
---------------------------------------------------------------------------

local MODE_HAULED
local ok_new, inv_role = pcall(function() return df.inv_item_role_type end)
local ok_old, t_mode   = pcall(function() return df.unit_inventory_item.T_mode end)
if ok_new and inv_role then
    MODE_HAULED = inv_role.Hauled
elseif ok_old and t_mode then
    MODE_HAULED = t_mode.Hauled
else
    print("[ammo] WARNING: Cannot resolve inventory mode enum!")
    MODE_HAULED = 0
end

---------------------------------------------------------------------------
-- DEBUG LOGGING
---------------------------------------------------------------------------

local function log(fmt, ...)
    if not S.DEBUG then return end
    local ok, msg = pcall(string.format, fmt, ...)
    if not ok then msg = fmt end
    local frame = -1
    pcall(function() frame = df.global.world.frame_counter end)
    local line = ("[frame=%d] %s"):format(frame, msg)
    -- Console output so we can see even if file write fails
    print("[ammo] " .. line)
    if S.log_file then
        S.log_file:write(line .. "\n")
        -- TODO repeated flushes really slow down the game.  that's because flush is
        --   synchronous; it can't return until the file has been updated on disk.
        --   consider only enabling flush when you're seeing DF itself crash.
        S.log_file:flush()
    end
end

local function open_log()
    local path = "ammo_debug.txt"
    S.log_file = io.open(path, "w")
    if S.log_file then
        S.log_file:write("=== ammo.lua debug log ===\n")
        S.log_file:flush()
        print("[ammo] Debug log: " .. dfhack.getDFPath() .. "\\" .. path)
    else
        print("[ammo] WARNING: Could not open " .. path .. " for writing")
    end
end

local function close_log()
    if S.log_file then
        S.log_file:close()
        S.log_file = nil
    end
end

---------------------------------------------------------------------------
-- HELPERS
---------------------------------------------------------------------------

local function count_table(t)
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n
end

---@return nil
local function cleanup_intercepted()
    if not S.enabled then return end
    pcall(function()
        ---@type table<df.projectile.id, true>
        local live = {}
        for _, proj in utils.listpairs(df.global.world.projectiles.all) do
            ---@cast proj df.projectile
            if proj and proj:getType() == df.projectile_type.Item then
                ---@cast proj df.proj_itemst
                live[proj.id] = true
            end
        end
        for pid in pairs(S.intercepted) do
            if not live[pid] then
                S.intercepted[pid] = nil
            end
        end
    end)
end

-- Returns true if item_id is still owned by an active proj_itemst.
---@nodiscard
---@param item_id df.item.id
---@return boolean
local function item_is_projectile(item_id)
    local funcname = "item_is_projectile:"
    for link,proj in utils.listpairs(df.global.world.projectiles.all) do
        log("%s listpairs returned %s, %s", funcname, tostring(link), tostring(proj))
        log("%s this projectile's id == %d, getType() == %d", funcname, proj and proj.id or -1, proj and proj:getType() or -1)
        ---@cast link df.proj_list_link
        ---@cast proj df.projectile
        if proj and proj:getType() == df.projectile_type.Item
            ---@cast proj df.proj_itemst
            and proj.item and proj.item.id == item_id
        then
            log("%s this projectile is an item and the item.id matches the requested item_id. returning true", funcname)
            return true
        end
    end
    log("%s no projectile was found that matches the requested item_id. returning false", funcname)
    return false
end

--[[  very slow code
-- Find the ID of the unit currently holding the weapon with the given item ID.
---@nodiscard
---@param bow_id df.item.id
---@return df.unit.id | -1
local function find_firer_id(bow_id)
    if bow_id < 0 then return -1 end
    for _, unit in ipairs(df.global.world.units.active) do
        if dfhack.units.isActive(unit) and not dfhack.units.isDead(unit) then
            for _, inv_item in ipairs(unit.inventory) do
                if inv_item.item.id == bow_id then
                    return unit.id
                end
            end
        end
    end
    return -1
end
]]

-- Find the ID of the unit currently holding the weapon with the given item ID.
---@nodiscard
---@param bow_id df.item.id
---@return df.unit.id | -1
local function find_firer_id(bow_id)
    local item = df.item.find(bow_id)
    local gref = item and dfhack.items.getGeneralRef(item, df.general_ref_type.UNIT_HOLDER) or nil
    local unit = gref and gref:getUnit()
    local unit_id = unit and unit.id or -1
    return unit_id
end

-- Find the quiver in a unit's inventory.
---@nodiscard
---@param unit df.unit
---@return df.item_quiverst?
local function get_quiver(unit)
    for _, inv_item in ipairs(unit.inventory) do
        local item = inv_item.item
        if item:getType() == df.item_type.QUIVER then
            ---@cast item df.item_quiverst
            return item
        end
    end
    return nil
end

-- Find the first ammo stack inside a quiver whose subtype and material match.
-- Quiver contains items via CONTAINS_ITEM general_refs.
---@nodiscard
---@param quiver df.item
---@param sub integer
---@param mat_t integer
---@param mat_i integer
---@return df.item_ammost?
local function find_mag_stack_in_quiver(quiver, sub, mat_t, mat_i)
    local found = nil
    pcall(function()
        for _, ref in ipairs(quiver.general_refs) do
        -- TODO why not use dfhack.items.getContainedItems(container) ?
            if ref:getType() == df.general_ref_type.CONTAINS_ITEM then
                ---@cast ref df.general_ref_contains_itemst
                local c = df.item.find(ref.item_id)
                if c and c:getType() == df.item_type.AMMO
                    ---@cast c df.item_ammost
                      and c:getSubtype() == sub
                      and c.mat_type == mat_t
                      and c.mat_index == mat_i then
                    found = c
                    return  -- break out of pcall (Lua doesn't have break for ipairs)
                end
            end
        end
    end)
    return found
end

-- Find matching ammo stack anywhere on a unit: quiver, direct inventory, or any
-- container they're carrying (bag, backpack, etc.). Excludes exclude_id so we
-- never accidentally match the projectile item itself.
---@nodiscard
---@param unit df.unit
---@param sub integer
---@param mat_t integer
---@param mat_i integer
---@param exclude_id df.item.id
---@return df.item_ammost?
local function find_mag_stack_on_unit(unit, sub, mat_t, mat_i, exclude_id)
    local found = nil
    pcall(function()
        for _, inv_item in ipairs(unit.inventory) do
            local it = inv_item.item
            if it and it.id ~= exclude_id then
                -- Direct ammo item in inventory
                if it:getType() == df.item_type.AMMO
                    ---@cast it df.item_ammost
                      and it:getSubtype() == sub
                      and it.mat_type == mat_t
                      and it.mat_index == mat_i then
                    found = it
                    return
                end
                -- Container (quiver, bag, etc.): search its contents
                local nested = find_mag_stack_in_quiver(it, sub, mat_t, mat_i)
                if nested and nested.id ~= exclude_id then
                    found = nested
                    return
                end
            end
        end
    end)
    return found
end

-- True if unit is the player-controlled adventurer.
---@nodiscard
---@param unit df.unit
---@return boolean
local function is_player_unit(unit)
    local adv = dfhack.world.getAdventurer()
    return adv ~= nil and adv.id == unit.id
end

-- Apply a reload delay to the firer after their magazine is exhausted.
-- sub_idx/mat_t/mat_i: when provided, the next ammo stack in the quiver is
-- temporarily zeroed so DF's combat AI won't queue ShootRangedWeapon during the
-- reload window, allowing setPathGoal(ArcherReposition) to execute naturally.
---@param round_key string
---@param firer_unit_id df.unit.id
---@param sub_id string         # ammo subtype index
---@param sub_idx integer
---@param mat_t integer
---@param mat_i integer
---@return nil
local function apply_reload_penalty(round_key, firer_unit_id, sub_id, sub_idx, mat_t, mat_i)
    if not sub_id then return end
    local penalty = get_reload_penalty(sub_id)
    if penalty <= 0 then return end

    local firer = df.unit.find(firer_unit_id)
    if not firer or dfhack.units.isDead(firer) then return end

    -- Close the 1-tick gap before maneuver.lua's repeat-util callback runs.
    -- Prevents the AI from queuing a new action in the first tick of the reload window.
    pcall(function()
        if not is_player_unit(firer) then
            firer.counters.think_counter = math.max(2, firer.counters.think_counter)
        end
    end)

    local until_frame = df.global.world.frame_counter + penalty
    S.reloading[round_key] = until_frame
    log("apply_reload_penalty: unit=%d penalty=%d ticks (until frame %d)",
        firer_unit_id, penalty, until_frame)

    -- Hide the next ammo stack so DF's combat AI can't shoot during reload.
    if sub_idx and mat_t and mat_i then
        local quiver = get_quiver(firer)
        if quiver then
            local stack = find_mag_stack_in_quiver(quiver, sub_idx, mat_t, mat_i)
            if stack then
                local saved = stack:getStackSize()
                if saved > 0 then
                    pcall(function() stack:setStackSize(0) end)
                    log("apply_reload_penalty: hid ammo stack %d (saved=%d)", stack.id, saved)
                    local stack_id = stack.id
                    dfhack.timeout(penalty, "ticks", function()
                        if not S.enabled then return end
                        local s = df.item.find(stack_id)
                        if s and s:getStackSize() == 0 then
                            pcall(function() s:setStackSize(saved) end)
                            log("apply_reload_penalty: restored ammo stack %d to %d", stack_id, saved)
                        end
                    end)
                end
            end
        end
    end

    -- Notify maneuver.lua so it can start repositioning this unit.
    ---@diagnostic disable-next-line: undefined-field
    if _G.__maneuver and _G.__maneuver.on_reload_start then
        ---@diagnostic disable-next-line: undefined-field
        _G.__maneuver.on_reload_start(firer_unit_id, round_key, until_frame)
    end
end


-- Cached lookup: matinfo token string → { mat_type, mat_idx }.
---@type [ integer, integer ][]
local bullet_mat_override_cache = {}
---@param token string      # a matinfo descriptor
---@return integer?, integer?
local function resolve_mat_override(token)
    if bullet_mat_override_cache[token] then
        ---@diagnostic disable-next-line redundant-return-value
        return table.unpack(bullet_mat_override_cache[token])
    end
    local mi = dfhack.matinfo.find(token)
    if mi then
        bullet_mat_override_cache[token] = { mi.type, mi.index }
        return mi.type, mi.index
    end
    return nil, nil
end

-- Cached lookup: bullet ID string → ammo subtype index.
---@return integer | -1     # ammo subtype aka index into itemdefs.ammo
local function get_bullet_subtype(bullet_id)
    if S.bullet_subtype_cache[bullet_id] then
        return S.bullet_subtype_cache[bullet_id]
    end
    local ammo_defs = df.global.world.raws.itemdefs.ammo
    for i = 0, #ammo_defs - 1 do
        local def = ammo_defs[i]
        if def and def.id == bullet_id then
            S.bullet_subtype_cache[bullet_id] = i
            return i
        end
    end
    return -1
end

-- Returns barrel count from the weapon that fired this shot, or 1.
---@param bow_id df.item.id
---@return integer
local function get_barrel_count(bow_id)
    if bow_id < 0 then return 1 end
    local bow = df.item.find(bow_id)
    ---@cast bow df.item_weaponst?
    if not bow then return 1 end
    local ok, weapon_id = pcall(function()
        return dfhack.items.getSubtypeDef(df.item_type.WEAPON, bow:getSubtype()).id
    end)
    if not ok or not weapon_id then return 1 end
    return MULTIBARREL_WEAPONS[weapon_id] or 1
end

-- Returns true if bullets from this weapon should get hits_friends=true,
-- meaning they can hit neutrals and allies in the line of fire.
-- Weapons in NO_HITS_FRIENDS_WEAPONS are excluded (enemies only).
---@param bow_id df.item.id
---@return boolean
local function bullet_hits_friends(bow_id)
    if bow_id < 0 then return true end
    local bow = df.item.find(bow_id)
    ---@cast bow df.item_weaponst?
    if not bow then return true end
    local ok, weapon_id = pcall(function()
        return dfhack.items.getSubtypeDef(df.item_type.WEAPON, bow:getSubtype()).id
    end)
    if not ok or not weapon_id then return true end
    return not NO_HITS_FRIENDS_WEAPONS[weapon_id]
end

-- Cached lookup: pellet ID string → ammo subtype index.
---@param pellet_id string
---@return integer | -1
local function get_pellet_subtype(pellet_id)
    if S.pellet_subtype_cache[pellet_id] then
        return S.pellet_subtype_cache[pellet_id]
    end
    local ammo_defs = df.global.world.raws.itemdefs.ammo
    for i = 0, #ammo_defs - 1 do
        local def = ammo_defs[i]
        if def and def.id == pellet_id then
            S.pellet_subtype_cache[pellet_id] = i
            return i
        end
    end
    return -1
end

---------------------------------------------------------------------------
-- CONE SPREAD (shell ammo)
-- ammo.lua owns SHOT/FLECHETTE/SLUG magazine behavior; shotgun.lua owns SHELL4.
---------------------------------------------------------------------------

---@param cx integer
---@param cy integer
---@param tx integer
---@param ty integer
---@param tz integer
---@param count integer
---@param cone_tan number
---@return df.coord[]
local function compute_spread(cx, cy, tx, ty, tz, count, cone_tan)
    local dx, dy = tx - cx, ty - cy
    local range  = math.sqrt(dx * dx + dy * dy)
    if range < 0.5 then range = 0.5 end
    local px, py = -dy / range, dx / range
    local spread_radius = range * cone_tan
    local targets = {}
    for _ = 1, count do
        local r    = (math.random() + math.random() - 1) * spread_radius
        local offx = math.floor(px * r + 0.5)
        local offy = math.floor(py * r + 0.5)
        table.insert(targets, { x = tx + offx, y = ty + offy, z = tz })
    end
    return targets
end

---@param spawn ammo_spawn
---@return nil
local function launch_pellets(spawn)
    local pellet_idx = get_pellet_subtype(spawn.pellet_id)
    log("[ammo/shell] launch_pellets: %s -> subtype_idx=%d count=%d barrel_count=%d",
        spawn.pellet_id, pellet_idx, spawn.count, spawn.barrel_count or 1)
    if pellet_idx < 0 then
        log("[ammo/shell] launch_pellets: pellet type not found in raws, aborting")
        return
    end

    local total = spawn.count * (spawn.barrel_count or 1)

    local pellet_mat_type, pellet_mat_idx = spawn.mat_type, spawn.mat_idx
    local pellet_mat_tok = BULLET_MATERIAL_OVERRIDE[spawn.pellet_id]
    if pellet_mat_tok then
        local ot, oi = resolve_mat_override(pellet_mat_tok)
        if ot and oi then
            pellet_mat_type, pellet_mat_idx = ot, oi
            log("[ammo/shell] launch_pellets: mat overridden to %s (%d/%d)", pellet_mat_tok, ot, oi)
        else
            log("[ammo/shell] launch_pellets: mat override '%s' not found in raws, using container mat", pellet_mat_tok)
        end
    end

    local creator = df.unit.find(spawn.firer_unit_id)
    if not creator then
        for _, u in ipairs(df.global.world.units.active) do
            if dfhack.units.isActive(u) and not dfhack.units.isDead(u) then
                creator = u
                break
            end
        end
    end

    local cx, cy, cz = spawn.cur_x, spawn.cur_y, spawn.cur_z
    local origin     = xyz2pos(cx, cy, cz)
    local targets    = compute_spread(cx, cy,
                                      spawn.target_x, spawn.target_y, spawn.target_z,
                                      total, spawn.cone_tan)
    local launched = 0

    -- Pre-scan: collect non-allied units within the shot cone once per shot.
    -- Per-pellet checks then iterate only this small list rather than all
    -- active units, mirroring the geometry used in no-friendly-fire.lua.
    local cone_units = {}
    local cone_ok, cone_err = pcall(function()
        local fu = df.unit.find(spawn.firer_unit_id)
        if not fu then fu = dfhack.world.getAdventurer() end
        if fu then
            local dx        = spawn.target_x - cx
            local dy        = spawn.target_y - cy
            local shot_dist = math.sqrt(dx * dx + dy * dy)
            if shot_dist >= 0.5 then
                local nx    = dx / shot_dist
                local ny    = dy / shot_dist
                local c_tan = spawn.cone_tan or 0
                for _, u in ipairs(df.global.world.units.active) do
                    if dfhack.units.isActive(u) and not dfhack.units.isDead(u)
                            and u.id ~= fu.id
                            and math.abs(u.pos.z - cz) <= 1 then
                        local is_ally =
                            (fu.civ_id ~= -1 and fu.civ_id == u.civ_id)
                            or (fu.military.squad_id ~= -1 and fu.military.squad_id == u.military.squad_id)
                            or (dfhack.units.isCitizen(fu) and dfhack.units.isCitizen(u))
                        if not is_ally then
                            local ux    = u.pos.x - cx
                            local uy    = u.pos.y - cy
                            local along = ux * nx + uy * ny
                            if along >= 1 and along <= shot_dist + 3 then
                                local perp = math.abs(ux * ny - uy * nx)
                                if perp <= along * c_tan + 1 then
                                    table.insert(cone_units, u)
                                end
                            end
                        end
                    end
                end
            end
        end
    end)
    if not cone_ok then
        dfhack.printerr("[ammo/shell] cone_units scan error: " .. tostring(cone_err))
    end
    log("[ammo/shell] launch_pellets: cone_units=%d", #cone_units)

    -- Proactively assign one pellet per cone unit based on best angular match.
    -- The old per-pellet ray check (perp<=0.5) almost never fires because random
    -- spread tiles rarely pass within 0.5 tiles of a nearby neutral. Pre-assignment
    -- guarantees each non-allied unit in the cone gets at least one pellet aimed
    -- directly at their tile with spec_target_unit set.
    ---@type { id: df.unit.id, pos: df.coord }[]
    local assignments = {}  -- targets[] index → { id, pos }
    for _, u in ipairs(cone_units) do
        local ux = u.pos.x - cx
        local uy = u.pos.y - cy
        local ud = math.sqrt(ux * ux + uy * uy)
        if ud >= 0.5 then
            local unx = ux / ud
            local uny = uy / ud
            local best_idx   = nil
            local best_cross = math.huge
            for i, tgt in ipairs(targets) do
                if not assignments[i] then
                    local tdx = tgt.x - cx
                    local tdy = tgt.y - cy
                    local td  = math.sqrt(tdx * tdx + tdy * tdy)
                    if td >= 0.5 then
                        local cross = math.abs(unx * (tdy / td) - uny * (tdx / td))
                        if cross < best_cross then
                            best_cross = cross
                            best_idx   = i
                        end
                    end
                end
            end
            if best_idx then
                assignments[best_idx] = { id = u.id, pos = u.pos }
                log("[ammo/shell] assigned pellet %d to unit %d (angular_err=%.3f)", best_idx, u.id, best_cross)
            end
        end
    end

    for i, tgt in ipairs(targets) do
        local ok, err = pcall(function()
            local items  = dfhack.items.createItem(
                creator, df.item_type.AMMO, pellet_idx, pellet_mat_type, pellet_mat_idx)
            local pellet = items and items[1]
            if not pellet then return end
            pellet:setStackSize(1)

            dfhack.items.moveToGround(pellet, origin)

            local proj = dfhack.items.makeProjectile(pellet)
            if not proj then return end

            proj.origin_pos.x = cx;  proj.origin_pos.y = cy;  proj.origin_pos.z = cz
            proj.prev_pos.x   = cx;  proj.prev_pos.y   = cy;  proj.prev_pos.z   = cz
            proj.cur_pos.x    = cx;  proj.cur_pos.y    = cy;  proj.cur_pos.z    = cz

            proj.target_pos.x = tgt.x
            proj.target_pos.y = tgt.y
            proj.target_pos.z = tgt.z

            -- Set directional speed components so DF moves this projectile
            -- tile-by-tile.  makeProjectile() leaves speed_x/y/z = 0; without
            -- them the pellet never traverses tiles and hit detection never fires.
            pcall(function()
                local pdx   = tgt.x - cx
                local pdy   = tgt.y - cy
                local pdist = math.sqrt(pdx * pdx + pdy * pdy)
                if pdist < 0.5 then pdist = 0.5 end
                local spd   = spawn.orig_speed
                proj.speed_x = math.floor(pdx / pdist * spd + 0.5)
                proj.speed_y = math.floor(pdy / pdist * spd + 0.5)
                proj.speed_z = 0
            end)

            proj.velocity  = spawn.velocity
            proj.accel_x   = spawn.accel_x
            proj.accel_y   = spawn.accel_y
            proj.accel_z   = spawn.accel_z

            proj.hit_rating          = spawn.hit_rating
            proj.hit_chance_modifier = spawn.hit_chance_modifier
            proj.min_hit_distance    = spawn.min_hit_distance

            proj.bow_id         = spawn.bow_id
            proj.distance_flown = 1

            if spawn.fall_threshold then
                pcall(function() proj.fall_threshold = spawn.fall_threshold end)
            end

            pcall(function()
                local firer = df.unit.find(spawn.firer_unit_id)
                if not firer then firer = dfhack.world.getAdventurer() end
                proj.firer = firer
            end)
            -- Allow this pellet to hit neutral units (traders, wildlife, etc.)
            -- not just declared enemies. Without this flag DF skips hit checks
            -- for anyone who isn't an active combat target of the firer.
            pcall(function() proj.flags.hits_friends = true end)
            -- Use the pre-assigned unit for this pellet slot (if any).
            -- Assigned pellets are redirected to the unit's actual tile so DF
            -- performs a hit-roll; unassigned pellets fly free to their spread tile.
            pcall(function()
                local assign    = assignments[i]
                local effective = assign and { x = assign.pos.x, y = assign.pos.y, z = assign.pos.z } or tgt
                proj.target_pos.x = effective.x
                proj.target_pos.y = effective.y
                proj.target_pos.z = effective.z
                local pdx   = effective.x - cx
                local pdy   = effective.y - cy
                local pdist = math.sqrt(pdx * pdx + pdy * pdy)
                if pdist >= 0.5 then
                    local spd    = spawn.orig_speed
                    proj.speed_x = math.floor(pdx / pdist * spd + 0.5)
                    proj.speed_y = math.floor(pdy / pdist * spd + 0.5)
                end
                proj.spec_target_unit = assign and assign.id or -1
                proj.target_bp        = -1
            end)

            -- Mark in ammo.lua's intercepted set to prevent re-interception.
            S.intercepted[proj.id] = true

            launched = launched + 1
        end)
        if not ok then
            log("[ammo/shell] launch_pellets: error — %s", tostring(err))
        end
    end

    log("[ammo/shell] launch_pellets: launched %d/%d from (%d,%d,%d)",
        launched, total, cx, cy, cz)
end

-- Consume `count` extra ammo from the firer's inventory (for extra barrels).
-- Reuses ammo.lua's existing inventory-search functions.
---@param firer_id df.unit.id
---@param sub_idx integer
---@param mat_t integer
---@param mat_i integer
---@param exclude_id df.item.id
---@param count integer
---@return nil
local function consume_extra_ammo(firer_id, sub_idx, mat_t, mat_i, exclude_id, count)
    local firer = df.unit.find(firer_id)
    if not firer or dfhack.units.isDead(firer) then
        log("[ammo/shell] consume_extra_ammo: firer_id=%d not found or dead", firer_id)
        return
    end

    local stack = nil
    local quiver = get_quiver(firer)
    if quiver then
        stack = find_mag_stack_in_quiver(quiver, sub_idx, mat_t, mat_i)
        if stack and stack.id == exclude_id then stack = nil end
    end
    if not stack then
        stack = find_mag_stack_on_unit(firer, sub_idx, mat_t, mat_i, exclude_id)
    end
    if not stack then
        log("[ammo/shell] consume_extra_ammo: no stack found sub=%d mat=%d/%d", sub_idx, mat_t, mat_i)
        return
    end
    ---@cast stack df.item_ammost

    local sz = 0
    pcall(function() sz = stack:getStackSize() end)
    log("[ammo/shell] consume_extra_ammo: stack_id=%d size=%d consuming=%d", stack.id, sz, count)

    if sz <= count then
        pcall(dfhack.items.remove, stack)
    else
        pcall(function() stack:setStackSize(sz - count) end)
    end
end

---------------------------------------------------------------------------
-- BULLET SUBSTITUTION
---------------------------------------------------------------------------

-- `spawn` is a plain data table captured on the magazine's first movement tick.
-- Bullet creation is deferred to a timeout callback so we never modify the
-- projectile list while DF is iterating it.
---@param spawn ammo_spawn
local function launch_bullet(spawn)
    local bullet_id = spawn.bullet_id
    if not bullet_id then
        log("launch_bullet: no bullet_id mapping")
        return
    end

    local bullet_idx = get_bullet_subtype(bullet_id)
    log("launch_bullet: %s -> subtype_idx=%d", bullet_id, bullet_idx)
    if bullet_idx < 0 then
        log("launch_bullet: bullet type not found in raws, aborting")
        return
    end

    -- createItem requires a real unit as creator; nil can cause errors.
    local creator = df.unit.find(spawn.firer_unit_id)
    if not creator then
        -- Fallback: any active unit will do (just for item creation credit)
        for _, u in ipairs(df.global.world.units.active) do
            if dfhack.units.isActive(u) and not dfhack.units.isDead(u) then
                creator = u
                break
            end
        end
    end
    log("launch_bullet: creator unit=%s mat_type=%d mat_idx=%d",
        creator and tostring(creator.id) or "NIL",
        spawn.mat_type, spawn.mat_idx)

    -- Step 1: create the item
    local use_mat_type, use_mat_idx = spawn.mat_type, spawn.mat_idx
    local mat_tok = BULLET_MATERIAL_OVERRIDE[bullet_id]
    if mat_tok then
        local ot, oi = resolve_mat_override(mat_tok)
        if ot and oi then
            use_mat_type, use_mat_idx = ot, oi
            log("launch_bullet: mat overridden to %s (%d/%d)", mat_tok, ot, oi)
        else
            log("launch_bullet: mat override '%s' not found in raws, using container mat", mat_tok)
        end
    end
    local bullet_item
    local ok1, err1 = pcall(function()
        local items = dfhack.items.createItem(
            creator, df.item_type.AMMO, bullet_idx, use_mat_type, use_mat_idx)
        bullet_item = items and #items > 0 and items[1]
        ---@cast bullet_item df.item_ammost
    end)
    if not ok1 then
        log("launch_bullet: createItem ERROR - %s", tostring(err1))
        dfhack.printerr("[ammo] createItem error: " .. tostring(err1))
        return
    end
    if not bullet_item then
        log("launch_bullet: createItem returned empty list")
        return
    end
    log("launch_bullet: item created id=%d", bullet_item.id)
    pcall(function() bullet_item:setStackSize(1) end)

    -- Step 2: place on ground
    local gpos = xyz2pos(spawn.cur_x, spawn.cur_y, spawn.cur_z)
    local ok2, err2 = pcall(function()
        dfhack.items.moveToGround(bullet_item, gpos)
    end)
    if not ok2 then
        log("launch_bullet: moveToGround ERROR - %s", tostring(err2))
    else
        log("launch_bullet: moveToGround OK at (%d,%d,%d)", spawn.cur_x, spawn.cur_y, spawn.cur_z)
    end

    -- Step 3: make projectile
    ---@type df.proj_itemst
    local bullet_proj
    local ok3, err3 = pcall(function()
        bullet_proj = dfhack.items.makeProjectile(bullet_item)
    end)
    if not ok3 then
        log("launch_bullet: makeProjectile ERROR - %s", tostring(err3))
        dfhack.printerr("[ammo] makeProjectile error: " .. tostring(err3))
        return
    end
    if not bullet_proj then
        log("launch_bullet: makeProjectile returned nil")
        return
    end
    log("launch_bullet: projectile created proj_id=%d", bullet_proj.id)

    -- Step 4: set trajectory and targeting
    local ok4, err4 = pcall(function()
        bullet_proj.origin_pos.x = spawn.cur_x
        bullet_proj.origin_pos.y = spawn.cur_y
        bullet_proj.origin_pos.z = spawn.cur_z
        bullet_proj.prev_pos.x   = spawn.cur_x
        bullet_proj.prev_pos.y   = spawn.cur_y
        bullet_proj.prev_pos.z   = spawn.cur_z
        bullet_proj.cur_pos.x    = spawn.cur_x
        bullet_proj.cur_pos.y    = spawn.cur_y
        bullet_proj.cur_pos.z    = spawn.cur_z

        bullet_proj.target_pos.x = spawn.target_x
        bullet_proj.target_pos.y = spawn.target_y
        bullet_proj.target_pos.z = spawn.target_z

        -- Set directional speed so DF can move this bullet/shell tile-by-tile.
        -- makeProjectile() leaves speed_x/y/z = 0; without them the projectile
        -- never traverses tiles (wall/terrain hits never resolve, gas never fires).
        local pdx   = spawn.target_x - spawn.cur_x
        local pdy   = spawn.target_y - spawn.cur_y
        local pdist = math.sqrt(pdx * pdx + pdy * pdy)
        if pdist >= 0.5 then
            local spd = spawn.orig_speed
            bullet_proj.speed_x = math.floor(pdx / pdist * spd + 0.5)
            bullet_proj.speed_y = math.floor(pdy / pdist * spd + 0.5)
            bullet_proj.speed_z = 0
        end

        bullet_proj.velocity            = spawn.velocity
        bullet_proj.accel_x             = spawn.accel_x
        bullet_proj.accel_y             = spawn.accel_y
        bullet_proj.accel_z             = spawn.accel_z

        -- Combat roll: must match the magazine's value or the bullet always misses
        bullet_proj.hit_rating          = spawn.hit_rating
        bullet_proj.hit_chance_modifier = spawn.hit_chance_modifier
        bullet_proj.min_hit_distance    = spawn.min_hit_distance

        bullet_proj.bow_id = spawn.bow_id

        -- Prevents collision with shooter on the first movement check
        bullet_proj.distance_flown = 1

        if spawn.fall_threshold then
            bullet_proj.fall_threshold = spawn.fall_threshold
        end
    end)
    if not ok4 then
        log("launch_bullet: trajectory ERROR - %s", tostring(err4))
    else
        log("launch_bullet: vel=%d target=(%d,%d,%d)",
            spawn.velocity, spawn.target_x, spawn.target_y, spawn.target_z)
    end

    -- Step 5: link firer and targeting (each in its own pcall — field names vary by version)
    pcall(function()
        -- firer is a unit pointer, not an ID
        local firer = df.unit.find(spawn.firer_unit_id)
        if not firer then firer = dfhack.world.getAdventurer() end
        bullet_proj.firer = firer
    end)
    pcall(function()
        -- Aimed-shot targeting: which unit and body part we're aiming at
        bullet_proj.spec_target_unit = spawn.spec_target_unit
        bullet_proj.target_bp        = spawn.target_bp
    end)

    -- Step 6: friendly fire — allow bullet to hit neutrals and allies in the
    -- line of fire, unless the weapon is in NO_HITS_FRIENDS_WEAPONS.
    local hf = bullet_hits_friends(spawn.bow_id)
    if hf then
        pcall(function() bullet_proj.flags.hits_friends = true end)
    end

    log("launch_bullet: firer=%d spec_target=%d bp=%d hits_friends=%s",
        spawn.firer_unit_id, spawn.spec_target_unit, spawn.target_bp, tostring(hf))
end

---@class (exact) try_return_info
---@field item_id df.item.id        # the flying magazine item
---@field firer_id df.unit.id       # unit who fired
---@field remaining integer         # pre-computed rounds left (decremented at shot time in on_proj_move)
---@field sub integer               # ammo subtype index
---@field mat_t integer             # mat_type
---@field mat_i integer             # mat_index
---@field origin_pos df.coord       # fallback ground position
---@field sub_id string             # ammo subtype definition id
---@field firer_is_player? boolean
---@field round_key? string

---------------------------------------------------------------------------
-- RETURN ITEM TO SHOOTER
---------------------------------------------------------------------------

---@param info try_return_info
---@param item df.item
local function return_item(info, item)
    local firer = info.firer_id >= 0 and df.unit.find(info.firer_id) or nil

    if firer and dfhack.units.isActive(firer) and not dfhack.units.isDead(firer) then
        local quiver = get_quiver(firer)
        if quiver then
            -- pcall returns (status, fn_result); we need BOTH to confirm success
            local pcall_ok, moved = pcall(dfhack.items.moveToContainer, item, quiver)
            log("return_item: moveToContainer(quiver) pcall_ok=%s moved=%s", tostring(pcall_ok), tostring(moved))
            if pcall_ok and moved then return end
        else
            log("return_item: no quiver on firer %d", info.firer_id)
        end
        local pcall_ok, moved = pcall(dfhack.items.moveToInventory, item, firer, MODE_HAULED, -1)
        log("return_item: moveToInventory(hauled) pcall_ok=%s moved=%s", tostring(pcall_ok), tostring(moved))
        if pcall_ok and moved then return end
    else
        log("return_item: firer_id=%d not found or dead", info.firer_id)
    end

    log("return_item: ground fallback at (%d,%d,%d)",
        info.origin_pos.x, info.origin_pos.y, info.origin_pos.z)
    pcall(dfhack.items.moveToGround, item, info.origin_pos)
end

---------------------------------------------------------------------------
-- DEFERRED MAGAZINE RETURN
-- Scheduled directly from on_proj_move; no background polling loop needed.
---------------------------------------------------------------------------

-- Polls until the magazine item is no longer a projectile, then processes the return.
--
-- info fields:
--   item_id    - the flying magazine item
--   firer_id   - unit who fired
--   remaining  - pre-computed rounds left (decremented at shot time in on_proj_move)
--   sub        - ammo subtype index
--   mat_t      - mat_type
--   mat_i      - mat_index
--   origin_pos - fallback ground position
--
-- Strategy: increment the existing quiver stack by 1 and destroy the landed magazine
-- item, so no new stack appears.  On the last shot (remaining==0) we skip the
-- increment — one physical magazine is consumed from the quiver stack naturally.
---@param info try_return_info
---@param attempt integer
local function try_return(info, attempt)
    if not S.enabled then return end

    local item = df.item.find(info.item_id)
    if not item then
        log("try_return: item_id=%d destroyed after %d attempts", info.item_id, attempt)
        return
    end

    local still_proj = false
    pcall(function() still_proj = item_is_projectile(info.item_id) end)

    if still_proj then
        log("try_return: item_id=%d still projectile, attempt=%d", info.item_id, attempt)
        if attempt <= 30 then
            dfhack.timeout(1, "ticks", function() try_return(info, attempt + 1) end)
        else
            log("try_return: item_id=%d timed out", info.item_id)
        end
        return
    end

    log("try_return: item_id=%d landed after %d attempts, remaining=%d",
        info.item_id, attempt, info.remaining)

    if info.remaining > 0 then
        -- Rounds left: find the quiver stack and add 1 back to it (reversing DF's
        -- decrement when it fired), then destroy the magazine item so there is no
        -- second stack in the quiver.
        local firer = df.unit.find(info.firer_id)
        local incremented = false
        if firer and dfhack.units.isActive(firer) and not dfhack.units.isDead(firer) then
            local quiver = get_quiver(firer)
            if quiver then
                local stack = find_mag_stack_in_quiver(quiver, info.sub, info.mat_t, info.mat_i)
                if stack then
                    pcall(function()
                        stack:setStackSize(stack:getStackSize() + 1)
                    end)
                    incremented = true
                    log("try_return: quiver stack %d size +1 -> %d", stack.id, stack:getStackSize())
                else
                    log("try_return: no matching quiver stack found")
                end
            else
                log("try_return: firer has no quiver")
            end
        else
            log("try_return: firer %d gone or dead", info.firer_id)
        end

        if not incremented then
            -- Fallback: search the full inventory (direct items + containers).
            -- Covers units with no quiver (arena fighters, adventurers, etc.)
            local stack = find_mag_stack_on_unit(firer, info.sub, info.mat_t, info.mat_i, info.item_id)
            if stack then
                pcall(function() stack:setStackSize(stack:getStackSize() + 1) end)
                incremented = true
                log("try_return: inventory/container stack %d size +1 -> %d", stack.id, stack:getStackSize())
            else
                log("try_return: no matching stack found anywhere on unit")
            end
        end

        if not incremented then
            -- Last resort: physically return the item rather than losing it.
            return_item(info, item)
            return
        end
    else
        log("try_return: magazine expended — quiver stack decrements naturally")
        local firer = df.unit.find(info.firer_id)
        local has_ammo = firer and dfhack.units.isActive(firer) and not dfhack.units.isDead(firer)
            and find_mag_stack_on_unit(firer, info.sub, info.mat_t, info.mat_i, info.item_id) ~= nil
        if has_ammo then
            apply_reload_penalty(info.round_key, info.firer_id, info.sub_id, info.sub, info.mat_t, info.mat_i)
            if info.firer_is_player
                    and not SUPPRESS_RELOAD_MESSAGE[info.sub_id] then
                local penalty = get_reload_penalty(info.sub_id)
                dfhack.gui.showAnnouncement("Reloading!", 4, true)  -- COLOR_RED
                dfhack.timeout(penalty, "ticks", function()
                    if S.enabled then
                        dfhack.gui.showAnnouncement("Reloaded!", 10, true)  -- COLOR_LIGHTGREEN
                    end
                end)
            end
        else
            log("try_return: firer %d has no ammo remaining", info.firer_id)
            if info.firer_is_player then
                dfhack.gui.showAnnouncement("No Ammo!", 4, true)  -- COLOR_RED
            end
        end
    end

    -- Destroy the landed magazine item (it has been merged into the quiver stack
    -- or was the last round of this magazine — either way it must not litter).
    local ok, err = pcall(dfhack.items.remove, item)
    if not ok then
        log("try_return: remove failed (%s), leaving on ground", tostring(err))
        -- Leave it; it's cosmetic litter at worst
    end
end

---------------------------------------------------------------------------
-- PROJECTILE TRACKING
---------------------------------------------------------------------------

---@param projectile df.projectile
local function on_proj_move(projectile)
    if projectile:getType() ~= df.projectile_type.Item then
        log("on_proj_move: proj_id=%d the projectile is a Unit or a Magic, not an Item", projectile.id)
        return
    end
    local item = projectile.item
    if not item then
        log("on_proj_move: proj_id=%d no item", projectile.id)
        return
    end

    -- Skip non-ammo projectiles silently (thrown rocks, enemy bolts, etc.)
    if item:getType() ~= df.item_type.AMMO then return end
    ---@cast item df.item_ammost

    local ok, sub_id = pcall(function()
        return dfhack.items.getSubtypeDef(df.item_type.AMMO, item:getSubtype()).id
    end)
    if not ok or not sub_id then
        log("on_proj_move: proj_id=%d getSubtypeDef failed ok=%s sub=%s",
            projectile.id, tostring(ok), tostring(sub_id))
        return
    end


    local capacity = MAGAZINE_CAPACITY[sub_id]
    if not capacity then
        return  -- regular bullet or other non-magazine ammo: pass through silently
    end

    local shell_cfg = SHELL_CONFIG[sub_id]
    local is_shell  = SHOTGUN_SHELL_TYPES[sub_id]

    local proj_id = projectile.id

    -- Skip magazines we've already intercepted (still in their 1-tile flight)
    if S.intercepted[proj_id] then return end

    do
        -- FIRST intercept tick. velocity (the scalar speed driver) is set at
        -- projectile creation time, before any callback fires, so it is already
        -- valid here. Capturing and redirecting on the first callback means even
        -- short-range shots (projectile hits in 1 tile) are handled correctly.

        local bow_id = -1
        pcall(function() bow_id = projectile.bow_id end)

        local firer_unit_id = find_firer_id(bow_id)

        -- Capture adventurer status at intercept time to avoid the timing window
        -- in try_return where df.unit.find(firer_id) can return nil for shotgun
        -- shells (bow_id may not resolve, leaving firer_unit_id=-1).
        local adv_now = dfhack.world.getAdventurer()
        local firer_is_player = adv_now ~= nil and (
            (firer_unit_id >= 0 and firer_unit_id == adv_now.id)
            or (firer_unit_id == -1)  -- bow search failed; assume adventurer fired it
        )

        -- Barrel count only relevant for shell ammo.
        local barrel_count = 1
        if is_shell then
            barrel_count = get_barrel_count(bow_id)
        end

        local mat_type_val, mat_idx_val = -1, -1
        pcall(function()
            mat_type_val = item.mat_type
            mat_idx_val  = item.mat_index
        end)

        -- For multibarrel weapons, cap barrel_count to the ammo actually available.
        -- DF already consumed the first shell (now the projectile); count what's left
        -- in inventory (excluding that item) to determine how many extra barrels can fire.
        if is_shell and barrel_count > 1 then
            local firer_unit = firer_unit_id >= 0 and df.unit.find(firer_unit_id) or nil
            if firer_unit then
                local extra_available = 0
                local stack = find_mag_stack_on_unit(
                    firer_unit, item:getSubtype(), mat_type_val, mat_idx_val, item.id)
                if stack then
                    pcall(function() extra_available = stack:getStackSize() end)
                end
                barrel_count = 1 + math.min(barrel_count - 1, extra_available)
                log("on_proj_move: multibarrel effective barrel_count=%d (extra_avail=%d)",
                    barrel_count, extra_available)
            end
        end

        local spec_target_unit, target_bp = -1, -1
        pcall(function()
            spec_target_unit = projectile.spec_target_unit
            target_bp        = projectile.target_bp
        end)

        local vel, ax, ay, az = 0, 0, 0, 0
        pcall(function()
            vel = projectile.velocity
            ax  = projectile.accel_x
            ay  = projectile.accel_y
            az  = projectile.accel_z
        end)

        -- Capture the native speed magnitude before we zero it out in the redirect.
        -- makeProjectile() leaves speed_x/y/z = 0 on spawned items; without
        -- explicitly setting them DF cannot move the projectile tile-by-tile and
        -- hit detection never fires.  We use the original shot's speed as the
        -- magnitude, then apply it per-direction in launch_pellets / launch_bullet.
        local orig_sx, orig_sy = 0, 0
        pcall(function()
            orig_sx = projectile.speed_x
            orig_sy = projectile.speed_y
        end)
        local orig_speed = math.sqrt(orig_sx * orig_sx + orig_sy * orig_sy)
        if orig_speed < 1 then orig_speed = 50000 end  -- fallback if capture failed

        local ft = nil
        pcall(function() ft = projectile.fall_threshold end)

        -- hit_rating is DF's per-shot combat roll (firer skill + weapon stats).
        -- We must copy it to the bullet or it defaults to 0 and always misses.
        local hit_rating, hit_chance_mod, min_hit_dist = 0, 0, 1
        pcall(function()
            hit_rating     = projectile.hit_rating
            hit_chance_mod = projectile.hit_chance_modifier
            min_hit_dist   = projectile.min_hit_distance
        end)

        local ox, oy, oz = projectile.cur_pos.x, projectile.cur_pos.y, projectile.cur_pos.z
        pcall(function()
            ox = projectile.origin_pos.x
            oy = projectile.origin_pos.y
            oz = projectile.origin_pos.z
        end)

        log("on_proj_move: proj_id=%d item_id=%d sub=%s bow_id=%d firer=%d vel=%d hit=%d target_unit=%d bp=%d",
            proj_id, item.id, sub_id, bow_id, firer_unit_id, vel, hit_rating, spec_target_unit, target_bp)
        log("on_proj_move: cur=(%d,%d,%d) target=(%d,%d,%d) mat=%d/%d",
            projectile.cur_pos.x, projectile.cur_pos.y, projectile.cur_pos.z,
            projectile.target_pos.x, projectile.target_pos.y, projectile.target_pos.z,
            mat_type_val, mat_idx_val)

        local spawn = {
            bullet_id           = BULLET_FOR_MAGAZINE[sub_id],
            shell_cfg           = shell_cfg,
            barrel_count        = barrel_count,
            pellet_id           = shell_cfg and shell_cfg.pellet   or nil,
            count               = shell_cfg and shell_cfg.count    or nil,
            cone_tan            = shell_cfg and shell_cfg.cone_tan or nil,
            cur_x               = projectile.cur_pos.x,
            cur_y               = projectile.cur_pos.y,
            cur_z               = projectile.cur_pos.z,
            target_x            = projectile.target_pos.x,
            target_y            = projectile.target_pos.y,
            target_z            = projectile.target_pos.z,
            velocity            = vel,
            accel_x             = ax,
            accel_y             = ay,
            accel_z             = az,
            hit_rating          = hit_rating,
            hit_chance_modifier = hit_chance_mod,
            min_hit_distance    = min_hit_dist,
            bow_id              = bow_id,
            firer_unit_id       = firer_unit_id,
            spec_target_unit    = spec_target_unit,
            target_bp           = target_bp,
            mat_type            = mat_type_val,
            mat_idx             = mat_idx_val,
            fall_threshold      = ft,
            orig_speed          = orig_speed,
        }

        -- Compute round key early so we can check reload state before launching a bullet.
        -- Key encodes firer + ammo subtype + material so different types don't collide.
        local round_key  = firer_unit_id .. ":" .. sub_id .. ":" .. mat_type_val .. ":" .. mat_idx_val

        -- Check whether this firer is still in a reload window from their last empty magazine.
        local frame_now   = df.global.world.frame_counter
        local reload_until = S.reloading[round_key]
        local in_reload   = reload_until and (frame_now < reload_until)
        if reload_until and not in_reload then
            S.reloading[round_key] = nil  -- window expired; clean up
        end

        if not in_reload then
            if shell_cfg then
                -- Cone shells: launch pellet spread (barrel_count multiplied inside launch_pellets)
                dfhack.timeout(1, "ticks", function()
                    if S.enabled then launch_pellets(spawn) end
                end)
            elseif spawn.bullet_id then
                -- Slug or regular magazine: launch bullet(s)
                -- Multibarrel slug fires barrel_count slugs at same target tile.
                local n = (is_shell and barrel_count) or 1
                dfhack.timeout(1, "ticks", function()
                    if S.enabled then
                        for _ = 1, n do launch_bullet(spawn) end
                    end
                end)
            end

            -- Extra-barrel ammo consumption (shells only, extra barrels only)
            if barrel_count > 1 and is_shell then
                local cap_item_id = item.id
                local cap_sub_idx = item:getSubtype()
                dfhack.timeout(3, "ticks", function()
                    if S.enabled and firer_unit_id >= 0 then
                        consume_extra_ammo(firer_unit_id, cap_sub_idx,
                            mat_type_val, mat_idx_val, cap_item_id, barrel_count - 1)
                    end
                end)
            end
        end

        -- Redirect magazine to land immediately at the shooter's tile.
        -- velocity=1 (not 0): with velocity=0 DF may leave the projectile alive
        -- forever in projectiles.all; velocity=1 with target already reached causes
        -- DF to trigger impact on this same tick, cleaning up the projectile.
        -- Zeroing speed_x/y/z and setting target=cur_pos prevents any visible flight.
        -- bow_id=-1 detaches from the firer; no_impact_destroy keeps the item alive
        -- so try_return can destroy it after incrementing the quiver stack.
        pcall(function()
            projectile.speed_x        = 0
            projectile.speed_y        = 0
            projectile.speed_z        = 0
            projectile.velocity       = 1
            projectile.target_pos.x   = projectile.cur_pos.x
            projectile.target_pos.y   = projectile.cur_pos.y
            projectile.target_pos.z   = projectile.cur_pos.z
            projectile.bow_id         = -1
            projectile.spec_target_unit = -1   -- prevent cover.lua from seeing this as player-targeting
            projectile.target_bp        = -1   -- clear body part target too
            projectile.flags.no_impact_destroy = true
        end)
        log("on_proj_move: magazine redirected vel=%d hit_rating=%d in_reload=%s",
            vel, hit_rating, tostring(in_reload or false))

        -- Mark intercepted so re-entry from the 1-tile flight is ignored
        S.intercepted[proj_id] = true

        -- Decrement round counter NOW (at shot time) so rapid-fire shots each see
        -- the correct count without waiting for try_return to run.
        -- During a reload window we do NOT consume a round: pass remaining=1 so
        -- try_return takes the stack-restore path and no ammo is wasted.
        local remaining
        if in_reload then
            remaining = 1  -- positive: triggers stack restore in try_return
            log("on_proj_move: round_key=%s reload suppressed (no decrement)", round_key)
        else
            local cur = S.rounds_remaining[round_key] or capacity
            remaining = cur - 1
            if remaining <= 0 then
                S.rounds_remaining[round_key] = nil   -- reset; next shot starts a fresh mag
            else
                S.rounds_remaining[round_key] = remaining
            end
            log("on_proj_move: round_key=%s remaining=%d/%d", round_key, remaining, capacity)
        end

        -- Schedule the return directly (no background polling loop).
        -- try_return polls until the projectile is cleaned up, then acts.
        local ret_info = {
            item_id         = item.id,
            firer_id        = firer_unit_id,
            firer_is_player = firer_is_player,
            remaining       = remaining,   -- pre-computed; don't re-read rounds_remaining later
            sub        = item:getSubtype(),
            sub_id     = sub_id,
            round_key  = round_key,
            mat_t      = mat_type_val,
            mat_i      = mat_idx_val,
            origin_pos = xyz2pos(ox, oy, oz),
        }
        dfhack.timeout(2, "ticks", function() try_return(ret_info, 1) end)
    end
end

---------------------------------------------------------------------------
-- ENABLE / DISABLE / STATUS / DEBUG
---------------------------------------------------------------------------

local function enable()
    if S.enabled then
        print("[ammo] Already enabled")
        return
    end
    repeatUtil.cancel(CALLBACK_ID_CLEANUP)
    eventful.onProjItemCheckMovement[CALLBACK_ID] = on_proj_move
    repeatUtil.scheduleEvery(CALLBACK_ID_CLEANUP, CLEANUP_INTERVAL, "ticks", cleanup_intercepted)
    S.enabled              = true
    S.intercepted          = {}
    S.rounds_remaining     = {}
    S.bullet_subtype_cache = {}
    S.pellet_subtype_cache = {}
    S.reloading            = {}
    print("[ammo] Enabled")
    log("=== enabled ===")
end

local function disable()
    if not S.enabled then
        print("[ammo] Already disabled")
        return
    end
    repeatUtil.cancel(CALLBACK_ID_CLEANUP)
    eventful.onProjItemCheckMovement[CALLBACK_ID] = nil
    S.enabled              = false
    S.intercepted          = {}
    S.rounds_remaining     = {}
    S.bullet_subtype_cache = {}
    S.pellet_subtype_cache = {}
    S.reloading            = {}
    print("[ammo] Disabled")
    log("=== disabled ===")
    close_log()
    S.DEBUG = false
end

local function status()
    print(("[ammo] Status: %s | Debug: %s | In-flight: %d | Active magazines: %d"):format(
        S.enabled and "ENABLED" or "DISABLED",
        S.DEBUG and "ON" or "OFF",
        count_table(S.intercepted),
        count_table(S.rounds_remaining)))
end

local function toggle_debug()
    if S.DEBUG then
        S.DEBUG = false
        close_log()
        print("[ammo] Debug logging OFF")
    else
        S.DEBUG = true
        open_log()
        -- Confirm the state that is now active
        print(("[ammo] Debug ON — enabled=%s, hook registered=%s"):format(
            tostring(S.enabled),
            tostring(eventful.onProjItemCheckMovement[CALLBACK_ID] ~= nil)))
        print("[ammo] Fire a magazine weapon; output will appear in console AND in the log file.")
    end
end

---------------------------------------------------------------------------
-- ARGUMENT PARSING
---------------------------------------------------------------------------

local args    = { ... }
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
    print("[ammo] Usage: ammo [enable|disable|status|debug]")
end
