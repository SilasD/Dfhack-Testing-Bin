-- gunsound.lua
-- When the player fires any gun, nearby units react to the noise in three tiers:
--
--   Tier 1 - Sleeping camps (army_controller goal=CAMP):
--     Sets ALARM_INTRUDER on the army controller. Same mechanism as fix/sleepers.
--
--   Tier 2 - Wildlife / animals (dfhack.units.isAnimal):
--     Sets unit.flags4.agitated_wilderness_creature = true. DF's built-in
--     creature logic then determines the reaction per species: prey animals
--     (birds, deer) flee, predators (wolves) attack.
--
--   Tier 3 - All nearby non-companion, non-animal units:
--     Adds the unit to S.tracking and re-injects a Move toward the shot origin
--     every tick for ALERT_TICKS ticks. Existing Move actions are cleared each
--     tick before injecting so the NPC AI cannot immediately override the step.
--     Units maneuver.lua is currently handling (reload wander) are skipped.
--
-- Shows "Gun discharged! Enemies alerted!" with a cooldown to prevent spam.
-- Run "gunsound debug" to toggle verbose logging to gunsound_debug.txt.

local eventful   = require('plugins.eventful')
local repeatUtil = require('repeat-util')

local CALLBACK_ID       = "gunsound"
local TICK_ID           = CALLBACK_ID .. "_tick"
local ALERT_RADIUS      = 30
local ALERT_RADIUS2     = ALERT_RADIUS * ALERT_RADIUS
local ALERT_TICKS       = 5    -- game turns to keep nudging each alerted unit
local NUDGE_INTERVAL    = 1    -- game ticks between SeekStation re-applications
local ANNOUNCE_COOLDOWN = 600  -- game ticks (~half a day) between messages
local CLEANUP_INTERVAL  = 1200 -- ticks between S.seen housekeeping
local LOG_PATH          = "gunsound_debug.txt"

-- All mutable state lives in a global so enable/disable/status share it.
local S = _G.__gunsound or {}
_G.__gunsound = S

if S.enabled            == nil then S.enabled            = false end
if S.DEBUG              == nil then S.DEBUG              = false end
if S.seen               == nil then S.seen               = {}    end
if S.last_announce_tick == nil then S.last_announce_tick = -99999 end
if S.tracking           == nil then S.tracking           = {}    end

---------------------------------------------------------------------------
-- Debug logging
---------------------------------------------------------------------------

local function dlog(msg)
    if not S.DEBUG then return end
    local tick = -1
    pcall(function() tick = df.global.cur_year_tick end)
    local line = ("[%d] %s\n"):format(tick, msg)
    local f = io.open(LOG_PATH, "a")
    if f then f:write(line); f:close() end
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function is_loud_ranged_shot(proj)
    local bow_id = -1
    pcall(function() bow_id = proj.bow_id end)
    if bow_id < 0 then
        dlog(("  is_loud: bow_id=%d → not a ranged shot"):format(bow_id))
        return false
    end
    local ok, weapon = pcall(function() return df.item.find(bow_id) end)
    if not ok or not weapon then
        dlog(("  is_loud: bow_id=%d → weapon item not found"):format(bow_id))
        return false
    end
    local ok2, def = pcall(function()
        return df.global.world.raws.itemdefs.weapons[weapon:getSubtype()]
    end)
    if not ok2 or not def then
        dlog(("  is_loud: bow_id=%d → weapon def not found"):format(bow_id))
        return false
    end
    local loud = def.id:sub(-9) ~= "_SILENCED"
    dlog(("  is_loud: weapon=%s → %s"):format(def.id, loud and "LOUD" or "silenced (skip)"))
    return loud
end

local function find_firer(proj)
    local ok1, firer = pcall(function() return proj.firer end)
    if ok1 and firer and firer.id then
        dlog(("  find_firer: found via proj.firer → unit#%d"):format(firer.id))
        return firer
    end
    local bow_id = -1
    pcall(function() bow_id = proj.bow_id end)
    if bow_id < 0 then
        dlog("  find_firer: proj.firer nil and no bow_id → firer unknown")
        return nil
    end
    dlog(("  find_firer: proj.firer nil, scanning inventories for bow_id=%d"):format(bow_id))
    for _, unit in ipairs(df.global.world.units.active) do
        if dfhack.units.isActive(unit) and not dfhack.units.isDead(unit) then
            for _, inv in ipairs(unit.inventory) do
                if inv.item.id == bow_id then
                    dlog(("  find_firer: found via inventory → unit#%d"):format(unit.id))
                    return unit
                end
            end
        end
    end
    dlog("  find_firer: not found in any inventory")
    return nil
end

---------------------------------------------------------------------------
-- SeekStation injection / restoration
---------------------------------------------------------------------------

-- Save a unit's current idle_area into a table with orig_i* keys.
local function save_idle(unit)
    local t = { orig_ix=-30000, orig_iy=-30000, orig_iz=-30000, orig_itype=0, orig_ithresh=-1 }
    pcall(function()
        t.orig_ix      = unit.idle_area.x
        t.orig_iy      = unit.idle_area.y
        t.orig_iz      = unit.idle_area.z
        t.orig_itype   = unit.idle_area_type
        t.orig_ithresh = unit.idle_area_threshold
    end)
    return t
end

-- Restore a unit's idle_area from a tracking entry produced by save_idle.
local function restore_idle(unit, entry)
    pcall(function()
        unit.idle_area.x         = entry.orig_ix
        unit.idle_area.y         = entry.orig_iy
        unit.idle_area.z         = entry.orig_iz
        unit.idle_area_type      = entry.orig_itype
        unit.idle_area_threshold = entry.orig_ithresh
    end)
end

-- Compute a tile 1-3 steps from unit_pos toward shot_pos.
-- Returns nil if the unit is already at or past the origin.
local function compute_alert_target(unit_pos, shot_pos)
    local dx = shot_pos.x - unit_pos.x
    local dy = shot_pos.y - unit_pos.y
    local dist = math.sqrt(dx*dx + dy*dy)
    if dist < 1 then return nil end
    local steps = math.random(1, 3)
    if steps > dist then steps = math.max(1, math.floor(dist)) end
    return {
        x = unit_pos.x + math.floor(dx / dist * steps + 0.5),
        y = unit_pos.y + math.floor(dy / dist * steps + 0.5),
        z = unit_pos.z,
    }
end

-- Point a unit's idle station AND immediate path goal at (tx,ty,tz).
-- SeekStation is more persistent than AdventureMove: the NPC's idle logic
-- keeps wanting to reach the station, so the AI cannot silently discard it.
local function inject_seek(unit, tx, ty, tz)
    pcall(function()
        unit.idle_area.x         = tx
        unit.idle_area.y         = ty
        unit.idle_area.z         = tz
        unit.idle_area_type      = df.unit_station_type.Commander
        unit.idle_area_threshold = 0
        unit.path.dest.x         = tx
        unit.path.dest.y         = ty
        unit.path.dest.z         = tz
        unit.path.goal           = df.unit_path_goal.SeekStation
        unit.path.path.x:resize(0)
        unit.path.path.y:resize(0)
        unit.path.path.z:resize(0)
    end)
end

---------------------------------------------------------------------------
-- Alert logic
---------------------------------------------------------------------------

local function alert_units(pos, player)
    local any_new = false
    local seen_controllers = {}
    local checked = 0
    local tick = df.global.cur_year_tick

    for _, unit in ipairs(df.global.world.units.active) do
        if dfhack.units.isDead(unit) then goto skip end
        if unit.id == player.id then goto skip end

        local dx = unit.pos.x - pos.x
        local dy = unit.pos.y - pos.y
        local dist2 = dx*dx + dy*dy
        if dist2 > ALERT_RADIUS2 then goto skip end

        checked = checked + 1
        local dist_str = ("%.1f"):format(math.sqrt(dist2))
        local uname = "unit#" .. tostring(unit.id)

        -- Tier 1: sleeping camp — wake the whole army group.
        -- Runs before the isActive check: sleeping units may be marked inactive
        -- by the engine even though they are physically present on the map.
        local ac = nil
        pcall(function() ac = unit.enemy.army_controller end)
        if ac and ac.goal == df.army_controller_goal_type.CAMP then
            if not seen_controllers[ac] then
                seen_controllers[ac] = true
                local already = false
                pcall(function() already = ac.data.goal_camp.camp_flag.ALARM_INTRUDER end)
                if not already then
                    pcall(function() ac.data.goal_camp.camp_flag.ALARM_INTRUDER = true end)
                    dlog(("  TIER1 %s dist=%s: set ALARM_INTRUDER on sleeping camp"):format(uname, dist_str))
                    any_new = true
                else
                    dlog(("  TIER1 %s dist=%s: camp already alarmed"):format(uname, dist_str))
                end
            else
                dlog(("  TIER1 %s dist=%s: same army_controller already processed"):format(uname, dist_str))
            end
            goto skip
        end

        -- Tiers 2 & 3 require the unit to be actively simulated.
        -- Sleeping/inactive units were already handled by Tier 1 above.
        if not dfhack.units.isActive(unit) then goto skip end

        -- Tier 2: wildlife/animals — trigger agitated state
        if dfhack.units.isAnimal(unit) then
            if not dfhack.units.isAgitated(unit) then
                pcall(function() unit.flags4.agitated_wilderness_creature = true end)
                dlog(("  TIER2 %s dist=%s: set agitated_wilderness_creature"):format(uname, dist_str))
                any_new = true
            else
                dlog(("  TIER2 %s dist=%s: already agitated, skip"):format(uname, dist_str))
            end
            goto skip
        end

        -- Tier 3: add/refresh tracking entry for sustained movement toward sound.
        local is_companion = false
        pcall(function() is_companion = unit.relationship_ids.GroupLeader == player.id end)
        if is_companion then
            dlog(("  TIER3 %s dist=%s: skipped (party companion)"):format(uname, dist_str))
            goto skip
        end

        local is_maneuvering = false
        pcall(function()
            local ammo = _G.__ammo
            if ammo and ammo.reloading then
                local prefix = tostring(unit.id) .. ":"
                for key in pairs(ammo.reloading) do
                    if key:sub(1, #prefix) == prefix then
                        is_maneuvering = true; return
                    end
                end
            end
        end)

        if is_maneuvering then
            dlog(("  TIER3 %s dist=%s: skipped (maneuver.lua reload wander active)"):format(uname, dist_str))
        else
            local target = compute_alert_target(unit.pos, pos)
            if not target then
                dlog(("  TIER3 %s: already at shot origin, skipping"):format(uname))
                goto skip
            end
            local idle_save = save_idle(unit)
            S.tracking[unit.id] = {
                tx              = target.x,
                ty              = target.y,
                tz              = target.z,
                until_tick      = tick + ALERT_TICKS,
                last_nudge_tick = -99999,
                orig_ix         = idle_save.orig_ix,
                orig_iy         = idle_save.orig_iy,
                orig_iz         = idle_save.orig_iz,
                orig_itype      = idle_save.orig_itype,
                orig_ithresh    = idle_save.orig_ithresh,
            }
            dlog(("  TIER3 %s at (%d,%d,%d) dist=%s: tracking toward (%d,%d,%d) (1-3 steps)"):format(
                uname, unit.pos.x, unit.pos.y, unit.pos.z,
                dist_str, target.x, target.y, target.z))
            any_new = true
        end

        ::skip::
    end

    dlog(("  alert_units done: %d in radius, %d tracked total, any_new=%s"):format(
        checked, (function() local n=0; for _ in pairs(S.tracking) do n=n+1 end; return n end)(),
        tostring(any_new)))
    return any_new
end

---------------------------------------------------------------------------
-- Per-tick tracking processor
---------------------------------------------------------------------------

local function process_tracking()
    if not S.enabled then return end
    if not next(S.tracking) then return end

    local tick = df.global.cur_year_tick

    for unit_id, entry in pairs(S.tracking) do
        -- Expire: restore the unit's original idle state before removing.
        if tick > entry.until_tick then
            dlog(("  TRACK unit#%d: expired, restoring idle"):format(unit_id))
            local u = df.unit.find(unit_id)
            if u then restore_idle(u, entry) end
            S.tracking[unit_id] = nil
            goto next_unit
        end

        -- Rate-limit to NUDGE_INTERVAL game ticks. Uses cur_year_tick, not
        -- frame_counter, because the scheduler fires on a frame cadence.
        if tick - entry.last_nudge_tick < NUDGE_INTERVAL then goto next_unit end

        local unit = df.unit.find(unit_id)
        if not unit or not dfhack.units.isActive(unit) or dfhack.units.isDead(unit) then
            dlog(("  TRACK unit#%d: gone or dead, removing"):format(unit_id))
            S.tracking[unit_id] = nil
            goto next_unit
        end

        local dx = entry.tx - unit.pos.x
        local dy = entry.ty - unit.pos.y
        if dx == 0 and dy == 0 then
            dlog(("  TRACK unit#%d: reached sound source, restoring idle"):format(unit_id))
            restore_idle(unit, entry)
            S.tracking[unit_id] = nil
            goto next_unit
        end

        -- Yield to vanilla combat AI if DF has engaged this unit in combat.
        local in_combat = false
        pcall(function() in_combat = unit.flags1.had_combat_recently end)
        if in_combat then
            dlog(("  TRACK unit#%d: in combat, releasing"):format(unit_id))
            restore_idle(unit, entry)
            S.tracking[unit_id] = nil
            goto next_unit
        end

        inject_seek(unit, entry.tx, entry.ty, entry.tz)
        entry.last_nudge_tick = tick
        dlog(("  TRACK unit#%d at (%d,%d,%d): SeekStation→(%d,%d,%d) ticks_left=%d"):format(
            unit_id, unit.pos.x, unit.pos.y, unit.pos.z,
            entry.tx, entry.ty, entry.tz, entry.until_tick - tick))

        ::next_unit::
    end
end

---------------------------------------------------------------------------
-- Projectile hook
---------------------------------------------------------------------------

local function on_proj_move(proj)
    if not S.enabled then return end
    if S.seen[proj.id] then return end
    S.seen[proj.id] = true

    dlog(("PROJ #%d — first seen"):format(proj.id))

    if not is_loud_ranged_shot(proj) then
        dlog("  → not a loud ranged shot, done")
        return
    end

    local player = dfhack.world.getAdventurer()
    if not player then
        dlog("  → getAdventurer() returned nil, done")
        return
    end

    local firer = find_firer(proj)
    if not firer then
        dlog("  → firer not found, done")
        return
    end

    local is_player    = firer.id == player.id
    local is_companion = false
    pcall(function() is_companion = firer.relationship_ids.GroupLeader == player.id end)
    dlog(("  firer=unit#%d  is_player=%s  is_companion=%s"):format(
        firer.id, tostring(is_player), tostring(is_companion)))

    if not is_player and not is_companion then
        dlog("  → firer is neither player nor companion, done")
        return
    end

    -- Firing a gun breaks stealth.
    local h1, h2 = false, false
    pcall(function() h1 = firer.flags1.hidden_in_ambush end)
    pcall(function() h2 = firer.flags1.hidden_ambusher  end)
    pcall(function()
        firer.flags1.hidden_in_ambush = false
        firer.flags1.hidden_ambusher  = false
    end)
    dlog(("  stealth cleared: hidden_in_ambush was %s, hidden_ambusher was %s"):format(
        tostring(h1), tostring(h2)))

    local pos = {}
    pcall(function()
        pos.x = proj.origin_pos.x
        pos.y = proj.origin_pos.y
        pos.z = proj.origin_pos.z
    end)
    if pos.x then
        dlog(("  pos: origin_pos (%d,%d,%d)"):format(pos.x, pos.y, pos.z))
    else
        pcall(function()
            pos.x = proj.cur_pos.x
            pos.y = proj.cur_pos.y
            pos.z = proj.cur_pos.z
        end)
        if pos.x then
            dlog(("  pos: fell back to cur_pos (%d,%d,%d)"):format(pos.x, pos.y, pos.z))
        end
    end
    if not pos.x then
        dlog("  → could not determine shot position, done")
        return
    end

    local any_new = alert_units(pos, player)

    if any_new then
        local tick  = df.global.cur_year_tick
        local since = tick - S.last_announce_tick
        if since > ANNOUNCE_COOLDOWN then
            dfhack.gui.showAnnouncement("Gun discharged! Enemies alerted!", 6, true)
            S.last_announce_tick = tick
            dlog("  → announcement shown")
        else
            dlog(("  → announcement suppressed (%d ticks left on cooldown)"):format(
                ANNOUNCE_COOLDOWN - since))
        end
    else
        dlog("  → any_new=false, no announcement")
    end
end

---------------------------------------------------------------------------
-- Periodic cleanup of expired projectile IDs from S.seen
---------------------------------------------------------------------------

local function cleanup()
    if not S.enabled then return end
    pcall(function()
        local proj_list = df.global.world.projectiles
        if not proj_list then return end
        local live = {}
        for _, proj in ipairs(proj_list.all) do live[proj.id] = true end
        for pid in pairs(S.seen) do
            if not live[pid] then S.seen[pid] = nil end
        end
    end)
end

---------------------------------------------------------------------------
-- Enable / disable
---------------------------------------------------------------------------

local function enable()
    if S.enabled then return end
    S.enabled            = true
    S.seen               = {}
    S.tracking           = {}
    S.last_announce_tick = -99999
    eventful.onProjItemCheckMovement[CALLBACK_ID] = on_proj_move
    repeatUtil.scheduleEvery(TICK_ID,     NUDGE_INTERVAL,  "ticks", process_tracking)
    repeatUtil.scheduleEvery(CALLBACK_ID, CLEANUP_INTERVAL, "ticks", cleanup)
    print("[gunsound] Enabled.")
end

local function disable()
    if not S.enabled then return end
    for unit_id, entry in pairs(S.tracking) do
        local unit = df.unit.find(unit_id)
        if unit then restore_idle(unit, entry) end
    end
    S.enabled  = false
    S.tracking = {}
    eventful.onProjItemCheckMovement[CALLBACK_ID] = nil
    repeatUtil.cancel(TICK_ID)
    repeatUtil.cancel(CALLBACK_ID)
    S.seen = {}
    print("[gunsound] Disabled.")
end

---------------------------------------------------------------------------
-- State change & argument parsing
---------------------------------------------------------------------------

local args = {...}
local cmd  = args[1] or "enable"
if     cmd == "enable"  then enable()
elseif cmd == "disable" then disable()
elseif cmd == "status"  then
    local tracked = 0
    for _ in pairs(S.tracking) do tracked = tracked + 1 end
    print(("[gunsound] %s | debug=%s | tracking=%d"):format(
        S.enabled and "enabled" or "disabled",
        S.DEBUG and ("ON → " .. LOG_PATH) or "off",
        tracked))
elseif cmd == "debug"   then
    S.DEBUG = not S.DEBUG
    if S.DEBUG then
        local f = io.open(LOG_PATH, "w")
        if f then
            f:write("[gunsound] Debug log started\n")
            f:close()
        end
        print("[gunsound] Debug logging ON → " .. LOG_PATH)
    else
        print("[gunsound] Debug logging OFF")
    end
else
    print("[gunsound] Usage: gunsound [enable|disable|status|debug]")
end
