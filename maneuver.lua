-- maneuver.lua
-- Tactical repositioning for the reload window and blocked-shot response.
--
-- Feature 1: Reload repositioning (NPCs only)
--   For any NPC in a reload window (_G.__ammo.reloading):
--   - Pending ShootRangedWeapon actions are erased each tick (stops flicker).
--     Target position is captured before erasure for LOF awareness.
--   - If an ally is in the line of fire to the last known target:
--       DF's native pathfinder is directed to a laterally-selected cover tile,
--       sidestepping the ally without crossing the line of fire.
--   - If no ally in LOF: general reload wander toward cover.
--       Pistol/revolver/handcannon users (AGGRESSIVE_WEAPONS) bias forward.
--       All others: lateral or random repositioning toward covered tiles.
--   Player adventurer is left entirely untouched.
--
-- Feature 2: Blocked-shot lateral drift (NPCs only)
--   When no-friendly-fire.lua erases a ShootRangedWeapon action it writes
--   the blocked target coords to _G.__nff_blocked[unit_id].  This script
--   reads that signal, computes a nudge direction, and injects a Move.
--   Standard units: perpendicular (left/right biased), then backward, then forward.
--   Blowgunner-skilled units: FORWARD first, then perpendicular, then backward.
--   This makes blowgunners (sawnoff shotgun) dart in, fire, then fall back or
--   sidestep — aggressive CQB behaviour.
--
-- Feature 4: Cover-advance for ranged soldiers (requires cover.lua)
--   While a ranged NPC is moving and their current tile has poor cover (score < 2),
--   injects a soft ArcherReposition toward the best-covered adjacent tile in the
--   unit's movement direction. ArcherReposition is DF's weakest path goal, so
--   siege/combat AI overrides it freely — units take covered routes opportunistically
--   but never let it block their main objective. Runs every 2 ticks. Skips units
--   currently in a reload window (Feature 1) or gunsound tracking.

local repeatUtil = require("repeat-util")
local eventful   = require("plugins.eventful")
local GCfg = _G.__GunConfig
if not GCfg or not GCfg._loaded then
    dfhack.printerr("[maneuver] FATAL: __GunConfig not set — bw_autoload must run first")
    return
end

local CALLBACK_ID              = "maneuver"
local CALLBACK_ID_PRONE        = "maneuver:prone"
local CALLBACK_ID_ADVANCE      = "maneuver:advance"
local CALLBACK_ID_RANGED_RESCAN = "maneuver:ranged_rescan"

local S = _G.__maneuver or {}
_G.__maneuver = S

if S.enabled            == nil then S.enabled            = false end
if S.nudge_state        == nil then S.nudge_state        = {} end
if S.prone_units        == nil then S.prone_units        = {} end
if S.prone_check_timers == nil then S.prone_check_timers = {} end
if S.advance_state      == nil then S.advance_state      = {} end
if S.active_reloads     == nil then S.active_reloads     = {} end
if S.DEBUG              == nil then S.DEBUG              = false end
if S.ranged_carriers    == nil then S.ranged_carriers    = {} end
-- S.log_file intentionally not persisted (file handles can't survive re-init)
-- reload_tick_active reflects repeatUtil registration state — always reset on load.
S.reload_tick_active = false
repeatUtil.cancel(CALLBACK_ID)  -- cancel any orphaned callback from a previous load

---------------------------------------------------------------------------
-- CONFIG
---------------------------------------------------------------------------

-- Fallback ticks/tile for single-step injected moves (Features 2/2b/2c).
local MOVE_INTERVAL_FALLBACK = 10

-- How far ahead (tiles) to search for a covered reload destination.
local DASH_SEARCH_DIST = 10

-- Probability a MOBILE-tier unit steps laterally during wander (vs. forward/backward).
local MOBILE_LATERAL_BIAS = 0.70
-- Of the non-lateral rolls, probability of stepping forward rather than backward.
local MOBILE_FORWARD_BIAS = 0.70

-- Minimum ticks between consecutive blocked-shot nudges (Feature 2).
local BLOCKED_NUDGE_COOLDOWN = 2

-- Probability of trying left-perpendicular before right.
local LATERAL_BIAS = 0.65

-- Perpendicular tolerance (tiles) for the reload LOF ally check.
local LOF_PERP_TOLERANCE = 0.5

-- Probability that an AGGRESSIVE_WEAPONS unit moves toward the last target
-- (rather than randomly) during general reload wander.
local PISTOL_FORWARD_BIAS = 0.70

-- Probability of preferring a diagonal (oblique) step over a pure cardinal step
-- when a movement function has a directional reference (forward, lateral, backward).
local DIAGONAL_BIAS = 0.60

-- Minimum blowgunner skill level to receive the forward-dash bonus in Feature 2.
-- 1 = Novice+.  (getEffectiveSkill returns 0 for units with no skill entry,
-- so 0 would match everyone; keep this at 1 or above.)
local MIN_BLOWGUNNER_SKILL = 1

-- Minimum ticks between cover-advance checks per unit (Feature 4).
local COVER_ADVANCE_INTERVAL = 2
-- Cover score threshold below which a unit seeks a better tile (Feature 4).
-- 0=none, 1=light, 2=medium, 3=heavy, 4=full. Units at >= this score are skipped.
local COVER_ADVANCE_THRESHOLD = 2

-- Probability of holding position at the start of a reload window, keyed by
-- (tier → cover_score).  Score 0=none 1=light 2=medium 3=heavy 4=full.
-- Units in no cover (0) never hold — they always move to find cover.
-- Units in good cover hold more often; heavy weapons hold most aggressively.
-- This drives "move from cover to cover, hold advantageous positions" behaviour.
local COVER_HOLD_BY_SCORE = {
    --                      [0]    [1]    [2]    [3]    [4]
    aggressive     = { [0]=0.00, [1]=0.10, [2]=0.35, [3]=0.65, [4]=0.85 },
    mobile         = { [0]=0.00, [1]=0.30, [2]=0.65, [3]=0.87, [4]=0.95 },
    suppression    = { [0]=0.00, [1]=0.20, [2]=0.40, [3]=0.60, [4]=0.75 },
    direct_support = { [0]=0.00, [1]=0.45, [2]=0.72, [3]=0.90, [4]=0.97 },
    anti_armor     = { [0]=0.00, [1]=0.25, [2]=0.50, [3]=0.70, [4]=0.80 },
    heavy          = { [0]=0.00, [1]=0.50, [2]=0.80, [3]=0.93, [4]=0.98 },
}

-- Ally crowding: penalise dash destinations that already have allied units nearby.
-- ALLY_CROWD_RADIUS: Chebyshev radius around the candidate tile to check for allies.
-- ALLY_CROWD_PENALTY: score subtracted per ally found (same scale as cover: cs * 10).
-- One ally within radius costs 8 points — about the same as losing one cover tier.
-- Two allies makes a full-cover tile score like a light-cover one; three makes it negative.
local ALLY_CROWD_RADIUS  = 2
local ALLY_CROWD_PENALTY = 8

-- Preferred minimum separation (tiles) from the nearest enemy per tier.
-- If closer than this during reload wander, units prefer lateral movement
-- (perpendicular to enemy direction) rather than advancing — encouraging a
-- loose battle line instead of a disorganised brawl.
-- Aggressive-tier weapons ignore this (advancing is their intended role).
local ENGAGEMENT_RANGE = {
    aggressive     = 4,
    mobile         = 12,
    suppression    = 15,
    direct_support = 18,
    anti_armor     = 20,
    heavy          = 18,
}

-- Probability of stepping into worse cover to get a blocked shot off.
-- Checked in on_blocked_shot when the unit is in medium or better cover (score >= 2).
-- 0 = never leave cover for a shot; 1 = always nudge regardless of cover.
-- Heavy weapons strongly prefer holding cover and waiting for a clear angle.
-- Aggressive weapons are willing to lean out and fire.
local COVER_SACRIFICE_CHANCE = {
    aggressive     = 0.85,
    mobile         = 0.40,
    suppression    = 0.55,
    direct_support = 0.20,
    anti_armor     = 0.50,
    heavy          = 0.10,
}

-- Weapon tier classifications (loaded from config_gun.lua).
-- "mobile" is the default for any weapon not listed here.
-- Short-range sidearm weapons whose users advance during reload wander.
local AGGRESSIVE_WEAPONS     = GCfg.AGGRESSIVE_WEAPONS
-- Heavy weapons: maximum cover-hold, minimal repositioning.
local HEAVY_WEAPONS          = GCfg.HEAVY_WEAPONS
-- Infantry support gun: fixed area-fire, heavier cover-hold than rockets.
local DIRECT_SUPPORT_WEAPONS = GCfg.DIRECT_SUPPORT_WEAPONS
-- Rockets: mobile-ish area suppressors.
local SUPPRESSION_WEAPONS    = GCfg.SUPPRESSION_WEAPONS
-- Anti-materiel rifles: seek flanking shots on ARMOR creatures.
-- GCfg.AMR_WEAPONS is the authoritative set (same weapons, no duplicate table needed).
local ANTI_ARMOR_WEAPONS     = GCfg.AMR_WEAPONS
-- All anti-armor ammo (CARTRIDGE_AM variants + ROCKET2_UNPRIMED + SHELL_*_ANTIARMOR).
-- Superset of the old local table: CARTRIDGE_AM entries never load into suppression-tier
-- weapons, so including them here is inert but eliminates the naming split.
local ANTI_ARMOR_AMMO        = GCfg.ANTI_ARMOR_AMMO

-- Armor escort / anti-armor
local ARMOR_ESCORT_RANGE   = 20  -- infantry stays within this of nearest allied ARMOR
local ARMOR_FLANK_RANGE    = 30  -- anti-armor seeks enemy ARMOR within this range
local ARMOR_ESCORT_PENALTY = 12  -- score penalty for candidates outside escort range
local ARMOR_THREAT_RANGE   = 8   -- aggressive units intercept enemy infantry this close to allied armor

-- Suppression-tier area targeting
local AREA_TARGET_RANGE    = 20  -- tiles to scan for enemy clusters / covered enemies
local CLUSTER_RADIUS       = 4   -- Chebyshev radius to count enemies as a cluster

-- Suppression awareness (mobile tier soft bias)
local UNSUPPRESSED_ADVANCE_PROB = 0.25  -- chance mobile advances without detected suppression

-- Flanking destination bonuses (same scale as cover * 10)
local FLANK_LOF_BONUS   = 5   -- bonus for candidate with approximate LOF to enemy
local FLANK_ANGLE_BONUS = 5   -- bonus for candidate >= 60 degrees off enemy's facing

-- Short cover-seek when not suppressed
local COVER_SEEK_DIST = 4     -- max tiles for cautious cover-seeking move

-- Prone behavior
local PRONE_ENEMY_RANGE    = 5     -- tiles; closer enemy triggers stand-up
local PRONE_COMBAT_RANGE   = 30    -- tiles; no enemy within this = combat over, stand up
local PRONE_CHECK_INTERVAL = 40    -- ticks between per-unit prone decisions
local PRONE_CHANCE_HEAVY   = 0.75  -- probability heavy-tier goes prone per check
local PRONE_CHANCE_NORMAL  = 0.30  -- probability mobile-tier goes prone per check
local PRONE_MIN_OPEN_TILES = 3     -- min open cardinal tiles required (avoids corridors)

-- Ticks for a single forced-move step (move action timer).
-- ~10 approximates a standard walking pace (one tile per 10 ticks).

-- Passable tile shapes — built once at load time.
local PASSABLE_SHAPES = {}
pcall(function()
    PASSABLE_SHAPES = {
        [df.tiletype_shape.FLOOR]        = true,
        [df.tiletype_shape.RAMP]         = true,
        [df.tiletype_shape.RAMP_TOP]     = true,  -- open tile directly above a ramp; walkable at z+1
        [df.tiletype_shape.STAIR_UP]     = true,
        [df.tiletype_shape.STAIR_DOWN]   = true,
        [df.tiletype_shape.STAIR_UPDOWN] = true,
        [df.tiletype_shape.BROOK_BED]    = true,
    }
end)

---------------------------------------------------------------------------
-- DEBUG LOGGING
---------------------------------------------------------------------------

local function count_table(t)
    local n = 0; for _ in pairs(t) do n = n + 1 end; return n
end

local function log(fmt, ...)
    if not S.DEBUG then return end
    local ok, msg = pcall(string.format, fmt, ...)
    if not ok then msg = fmt end
    local frame, ytick = -1, -1
    pcall(function()
        frame = df.global.world.frame_counter
        ytick = df.global.cur_year_tick
    end)
    local line = ("[f=%d yt=%d] %s"):format(frame, ytick, msg)
    print("[maneuver] " .. line)
    if S.log_file then S.log_file:write(line .. "\n"); S.log_file:flush() end
end

local function open_log()
    pcall(function()
        S.log_file = io.open("maneuver_debug.txt", "a")
        if S.log_file then
            S.log_file:write(("=== maneuver debug session opened ===\n"))
            S.log_file:flush()
        end
    end)
end

local function close_log()
    if S.log_file then
        pcall(function()
            S.log_file:write("=== maneuver debug session closed ===\n")
            S.log_file:close()
        end)
        S.log_file = nil
    end
end

local function probe_api()
    local has_setPathGoal = type(dfhack.units.setPathGoal) == "function"
    local archer_val = nil
    pcall(function() archer_val = df.unit_path_goal.ArcherReposition end)
    local msg = ("API probe: setPathGoal=%s  ArcherReposition=%s"):format(
        tostring(has_setPathGoal), tostring(archer_val))
    print("[maneuver] " .. msg)
    if S.log_file then
        S.log_file:write(msg .. "\n")
        S.log_file:flush()
    end
end

---------------------------------------------------------------------------
-- HELPERS
---------------------------------------------------------------------------

local function is_safe_tile(x, y, z)
    if not dfhack.maps.isValidTilePos(x, y, z) then return false end
    local ok, result = pcall(function()
        local tt = dfhack.maps.getTileType(x, y, z)
        if not tt then return false end
        local attrs = df.tiletype.attrs[tt]
        if not attrs then return false end
        if not PASSABLE_SHAPES[attrs.shape] then return false end
        -- Fully-flooded tiles (level 7) are impassable for non-swimmers.
        local block = dfhack.maps.getTileBlock(x, y, z)
        if block and block.designation[x % 16][y % 16].flow_size >= 7 then
            return false
        end
        return true
    end)
    return ok and result
end

-- Snap a 2D vector to one of the 8 cardinal/diagonal unit directions.
local function best_dir_for_vector(vx, vy)
    local dx = vx > 0 and 1 or (vx < 0 and -1 or 0)
    local dy = vy > 0 and 1 or (vy < 0 and -1 or 0)
    return dx, dy
end

-- Standard ranked direction list for blocked-shot nudge: perps first, then
-- backward, then forward.  Used by all units without blowgunner skill.
local function lateral_dirs(sx, sy, tx, ty)
    local fdx, fdy = best_dir_for_vector(tx - sx, ty - sy)
    local bdx, bdy = -fdx, -fdy
    local ldx, ldy = -fdy,  fdx  -- 90° CCW
    local rdx, rdy =  fdy, -fdx  -- 90° CW
    local primary_perp, other_perp
    if math.random() < LATERAL_BIAS then
        primary_perp = {ldx, ldy}
        other_perp   = {rdx, rdy}
    else
        primary_perp = {rdx, rdy}
        other_perp   = {ldx, ldy}
    end
    return { primary_perp, other_perp, {bdx, bdy}, {fdx, fdy} }
end

-- Aggressive ranked direction list for blowgunner units: FORWARD first, then
-- perps, then backward.  Creates the dart-in / sidestep-or-fallback pattern.
local function aggressive_dirs(sx, sy, tx, ty)
    local fdx, fdy = best_dir_for_vector(tx - sx, ty - sy)
    local bdx, bdy = -fdx, -fdy
    local ldx, ldy = -fdy,  fdx
    local rdx, rdy =  fdy, -fdx
    local primary_perp, other_perp
    if math.random() < LATERAL_BIAS then
        primary_perp = {ldx, ldy}
        other_perp   = {rdx, rdy}
    else
        primary_perp = {rdx, rdy}
        other_perp   = {ldx, ldy}
    end
    -- Forward leads; perpendiculars and backward follow.
    return { {fdx, fdy}, primary_perp, other_perp, {bdx, bdy} }
end

-- Adjacent directions split by type for diagonal-biased random movement.
local DIAGONAL_DIRS = { {-1,-1}, {1,-1}, {-1,1}, {1,1} }
local CARDINAL_DIRS = { {0,-1}, {-1,0}, {1,0}, {0,1} }

-- All 8 directions for cover-advance forward-half-plane scan (Feature 4).
local ADVANCE_DIRS = { {0,-1},{0,1},{1,0},{-1,0},{1,-1},{-1,1},{-1,-1},{1,1} }

-- Set DF's native pathfinder toward (tx,ty,tz).
-- Writes path.dest + idle_area and clears the cached path so the engine
-- recomputes a route on the next simulation tick.  path.goal is write-only
-- (never read by DF for movement decisions — confirmed by DFHack devs); we
-- set SeekStation for consistency with gunsound.lua's working usage.
local function inject_path(unit, tx, ty, tz)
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
    log("inject_path: unit=%d -> (%d,%d,%d)", unit.id, tx, ty, tz)
end

-- Set unit.path to a single-step path to (x, y, z).
-- Move actions read their destination from path.path[0], not from the action struct.
-- Clears path.dest to invalid coords so the pathfinder doesn't re-route us.
local function setPathStep(unit, x, y, z)
    pcall(function()
        unit.path.dest.x = -30000
        unit.path.dest.y = -30000
        unit.path.dest.z = -30000
        unit.path.goal = df.unit_path_goal.None
        unit.path.path.x:resize(1)
        unit.path.path.y:resize(1)
        unit.path.path.z:resize(1)
        unit.path.path.x[0] = x
        unit.path.path.y[0] = y
        unit.path.path.z[0] = z
    end)
end

-- inject_move: single-step native Move action injection for one-shot nudges.
-- Used by Features 2, 2b, 2c (blocked-shot nudge, flame backstep, self-blast retreat).
-- Feature 1 (reload repositioning) uses inject_path for multi-tile navigation.
local function inject_move(unit, nx, ny, nz, timer_init)
    local ux, uy, uz = unit.pos.x, unit.pos.y, unit.pos.z
    if ux == nx and uy == ny and uz == nz then
        log("inject_move: unit=%d already at (%d,%d,%d)", unit.id, nx, ny, nz)
        return false
    end

    -- Skip if a Move action is already in progress (engine is executing it).
    local move_pending = false
    pcall(function()
        for i = 0, #unit.actions - 1 do
            if unit.actions[i].type == df.unit_action_type.Move then
                move_pending = true; return
            end
        end
    end)
    if move_pending then return false end

    local t_init = timer_init or MOVE_INTERVAL_FALLBACK
    local dz = nz - uz

    -- Vertical step: unit is on a stair or ramp and destination is at a different z.
    -- Takes priority so the unit climbs/descends as soon as it reaches the stair tile.
    if dz ~= 0 then
        local moved_vertically = false
        pcall(function()
            local tt = dfhack.maps.getTileType(ux, uy, uz)
            if not tt then return end
            local shape = df.tiletype.attrs[tt].shape
            local vz = nil
            if dz > 0 and (shape == df.tiletype_shape.STAIR_UP or
                           shape == df.tiletype_shape.STAIR_UPDOWN or
                           shape == df.tiletype_shape.RAMP) then
                vz = uz + 1
            elseif dz < 0 and (shape == df.tiletype_shape.STAIR_DOWN or
                                shape == df.tiletype_shape.STAIR_UPDOWN) then
                vz = uz - 1
            end
            if not vz then return end
            if not dfhack.maps.isValidTilePos(ux, uy, vz) then return end
            if not is_safe_tile(ux, uy, vz) then return end
            setPathStep(unit, ux, uy, vz)
            local usable_none
            for i = 0, #unit.actions - 1 do
                if unit.actions[i].type == df.unit_action_type.None then
                    usable_none = unit.actions[i]; break
                end
            end
            local action
            if usable_none then
                action = usable_none
            else
                action = df.unit_action:new()
                unit.actions:insert("#", action)
            end
            action.type = df.unit_action_type.Move
            action.id = unit.next_action_id
            unit.next_action_id = unit.next_action_id + 1
            action.data.move.x = ux
            action.data.move.y = uy
            action.data.move.z = uz
            action.data.move.timer_init = t_init
            action.data.move.timer = t_init
            action.data.move.fatigue = 0
            action.data.move.flags.whole = 0
            log("inject_move: unit=%d vertical (%d,%d,%d)->(%d,%d,%d)",
                unit.id, ux, uy, uz, ux, uy, vz)
            moved_vertically = true
        end)
        if moved_vertically then return true end
    end

    -- Horizontal step: move one tile toward (nx,ny) at current z.
    -- Stair/ramp tiles are treated as normal floor here; z changes on the next call.
    local dx = (nx > ux) and 1 or (nx < ux) and -1 or 0
    local dy = (ny > uy) and 1 or (ny < uy) and -1 or 0
    if dx == 0 and dy == 0 then
        log("inject_move: unit=%d at target xy (%d,%d) but z blocked", unit.id, nx, ny)
        return false
    end
    local step_x, step_y = ux + dx, uy + dy
    if not is_safe_tile(step_x, step_y, uz) then
        log("inject_move: unit=%d step (%d,%d,%d) not safe", unit.id, step_x, step_y, uz)
        return false
    end
    -- DF handles tile collision for native Move actions; no occupancy pre-check needed.
    local inject_ok = false
    local ok, err = pcall(function()
        setPathStep(unit, step_x, step_y, uz)
        local usable_none
        for i = 0, #unit.actions - 1 do
            if unit.actions[i].type == df.unit_action_type.None then
                usable_none = unit.actions[i]; break
            end
        end
        local action
        if usable_none then
            action = usable_none
        else
            action = df.unit_action:new()
            unit.actions:insert("#", action)
        end
        action.type = df.unit_action_type.Move
        action.id = unit.next_action_id
        unit.next_action_id = unit.next_action_id + 1
        action.data.move.x = ux
        action.data.move.y = uy
        action.data.move.z = uz
        action.data.move.timer_init = t_init
        action.data.move.timer = t_init
        action.data.move.fatigue = 0
        action.data.move.flags.whole = 0
        inject_ok = true
    end)
    log("inject_move: unit=%d (%d,%d,%d)->dest(%d,%d,%d) step(%d,%d,%d) inject=%s",
        unit.id, ux, uy, uz, nx, ny, nz, step_x, step_y, uz, tostring(inject_ok))
    if not ok and err then
        dfhack.printerr("[maneuver] inject_move error: " .. tostring(err))
    end
    return ok and inject_ok
end

-- Pick the best-covered safe tile from a ranked direction list.
-- Looks at up to `lookahead` safe candidates, scoring each as:
--   position_score = (lookahead - rank + 1) * dir_weight
--   cover_score    = _G.__cover.score_at(nx, ny, uz)   (0 if cover.lua unloaded)
-- Higher dir_weight → direction priority dominates; 0 → pure cover selection.
-- Calls inject_move on the winner and returns its result, or false if no safe tile.
local function best_covered_dir(unit, dirs, lookahead, dir_weight, timer_init)
    local ux, uy, uz = unit.pos.x, unit.pos.y, unit.pos.z
    local score_fn   = _G.__cover and _G.__cover.score_at
    local best_nx, best_ny, best_score = nil, nil, -1
    local found = 0
    for _, d in ipairs(dirs) do
        local nx, ny = ux + d[1], uy + d[2]
        if is_safe_tile(nx, ny, uz) then
            found = found + 1
            local total = (lookahead - found + 1) * dir_weight
                        + (score_fn and score_fn(nx, ny, uz) or 0)
            if total > best_score then
                best_score = total; best_nx, best_ny = nx, ny
            end
            if found >= lookahead then break end
        end
    end
    if best_nx then return inject_move(unit, best_nx, best_ny, uz, timer_init) end
    return false
end

---------------------------------------------------------------------------
-- Direction list builders (used by both inject functions and pick_dash_dest)
---------------------------------------------------------------------------

-- Lateral-biased direction list for MOBILE-tier: mostly perpendicular to target,
-- occasional forward or backward step. Same randomised logic as before, now
-- separated so pick_dash_dest can reuse it for distant destination selection.
local function lateral_biased_dirs(unit, target)
    local ux, uy = unit.pos.x, unit.pos.y
    local fdx, fdy = best_dir_for_vector(target.x - ux, target.y - uy)
    local ldx, ldy = -fdy,  fdx
    local rdx, rdy =  fdy, -fdx
    local fldx, fldy = best_dir_for_vector(fdx + ldx, fdy + ldy)
    local frdx, frdy = best_dir_for_vector(fdx + rdx, fdy + rdy)
    local bldx, bldy = best_dir_for_vector(-fdx + ldx, -fdy + ldy)
    local brdx, brdy = best_dir_for_vector(-fdx + rdx, -fdy + rdy)
    local roll = math.random()
    if roll < MOBILE_LATERAL_BIAS then
        if math.random() < 0.5 then
            if math.random() < DIAGONAL_BIAS then
                return { {fldx,fldy}, {ldx,ldy}, {frdx,frdy}, {rdx,rdy}, {fdx,fdy}, {-fdx,-fdy} }
            else
                return { {ldx,ldy}, {fldx,fldy}, {rdx,rdy}, {frdx,frdy}, {fdx,fdy}, {-fdx,-fdy} }
            end
        else
            if math.random() < DIAGONAL_BIAS then
                return { {frdx,frdy}, {rdx,rdy}, {fldx,fldy}, {ldx,ldy}, {fdx,fdy}, {-fdx,-fdy} }
            else
                return { {rdx,rdy}, {frdx,frdy}, {ldx,ldy}, {fldx,fldy}, {fdx,fdy}, {-fdx,-fdy} }
            end
        end
    elseif roll < MOBILE_LATERAL_BIAS + (1 - MOBILE_LATERAL_BIAS) * MOBILE_FORWARD_BIAS then
        if math.random() < DIAGONAL_BIAS then
            if math.random() < 0.5 then
                return { {fldx,fldy}, {frdx,frdy}, {fdx,fdy}, {ldx,ldy}, {rdx,rdy} }
            else
                return { {frdx,frdy}, {fldx,fldy}, {fdx,fdy}, {ldx,ldy}, {rdx,rdy} }
            end
        else
            return { {fdx,fdy}, {fldx,fldy}, {frdx,frdy}, {ldx,ldy}, {rdx,rdy} }
        end
    else
        if math.random() < DIAGONAL_BIAS then
            if math.random() < 0.5 then
                return { {bldx,bldy}, {brdx,brdy}, {-fdx,-fdy}, {ldx,ldy}, {rdx,rdy} }
            else
                return { {brdx,brdy}, {bldx,bldy}, {-fdx,-fdy}, {ldx,ldy}, {rdx,rdy} }
            end
        else
            return { {-fdx,-fdy}, {bldx,bldy}, {brdx,brdy}, {ldx,ldy}, {rdx,rdy} }
        end
    end
end

-- Forward-biased direction list for AGGRESSIVE-tier: advances toward target,
-- diagonal variants, laterals as fallback.
local function forward_biased_dirs(unit, target)
    local ux, uy = unit.pos.x, unit.pos.y
    local fdx, fdy = best_dir_for_vector(target.x - ux, target.y - uy)
    if fdx == 0 and fdy == 0 then return nil end
    local ldx, ldy = -fdy,  fdx
    local rdx, rdy =  fdy, -fdx
    local fldx, fldy = best_dir_for_vector(fdx + ldx, fdy + ldy)
    local frdx, frdy = best_dir_for_vector(fdx + rdx, fdy + rdy)
    if math.random() < DIAGONAL_BIAS then
        if math.random() < 0.5 then
            return { {fldx,fldy}, {frdx,frdy}, {fdx,fdy}, {ldx,ldy}, {rdx,rdy} }
        else
            return { {frdx,frdy}, {fldx,fldy}, {fdx,fdy}, {ldx,ldy}, {rdx,rdy} }
        end
    else
        return { {fdx,fdy}, {fldx,fldy}, {frdx,frdy}, {ldx,ldy}, {rdx,rdy} }
    end
end

-- Shuffled random direction list, diagonal-biased.
local function random_dirs()
    local diags = {}
    for i, d in ipairs(DIAGONAL_DIRS) do diags[i] = d end
    for i = #diags, 2, -1 do
        local j = math.random(i); diags[i], diags[j] = diags[j], diags[i]
    end
    local cards = {}
    for i, d in ipairs(CARDINAL_DIRS) do cards[i] = d end
    for i = #cards, 2, -1 do
        local j = math.random(i); cards[i], cards[j] = cards[j], cards[i]
    end
    local all_dirs = {}
    if math.random() < DIAGONAL_BIAS then
        for _, d in ipairs(diags) do all_dirs[#all_dirs+1] = d end
        for _, d in ipairs(cards) do all_dirs[#all_dirs+1] = d end
    else
        for _, d in ipairs(cards) do all_dirs[#all_dirs+1] = d end
        for _, d in ipairs(diags) do all_dirs[#all_dirs+1] = d end
    end
    return all_dirs
end

---------------------------------------------------------------------------
-- Inject helpers (single-step, used by Feature 2 and Feature 4)
---------------------------------------------------------------------------

-- Lateral-biased single-step move (Feature 2 blocked-shot nudge).
local function inject_lateral_biased_move(unit, target, timer_init)
    return best_covered_dir(unit, lateral_biased_dirs(unit, target), 3, 2, timer_init)
end

-- Random single-step move, diagonal-biased (fallback nudge).
local function inject_random_move(unit, timer_init)
    return best_covered_dir(unit, random_dirs(), 8, 1, timer_init)
end

-- Forward-biased single-step move, PISTOL_FORWARD_BIAS chance forward else random.
local function inject_forward_biased_move(unit, target, timer_init)
    if math.random() < PISTOL_FORWARD_BIAS then
        local dirs = forward_biased_dirs(unit, target)
        if dirs and best_covered_dir(unit, dirs, 3, 2, timer_init) then return true end
    end
    return inject_random_move(unit, timer_init)
end

---------------------------------------------------------------------------
-- Dash-destination picker (Feature 1 reload wander)
---------------------------------------------------------------------------

-- Find a covered destination up to max_dist tiles away in the given direction
-- list. Walks each direction outward to find the furthest safe tile, then
-- scores candidates by cover (heavily weighted) with direction order as tiebreaker.
-- Also searches z±1 when adjacent cardinal tiles contain stairs or ramps that
-- connect to those levels.  inject_move handles the actual z traversal.
-- Returns {x,y,z} or nil.
local function pick_dash_dest(unit, dirs, max_dist)
    local ux, uy, uz = unit.pos.x, unit.pos.y, unit.pos.z
    local score_fn   = _G.__cover and _G.__cover.score_at
    local best_nx, best_ny, best_nz, best_score = nil, nil, uz, -1
    local checked = 0

    -- Build set of z-levels to search: always the current level, plus z±1 if
    -- adjacent cardinal tiles have stair/ramp connectivity to those levels.
    local search_zs = {uz}
    pcall(function()
        local has_up, has_down = false, false
        for _, d in ipairs(CARDINAL_DIRS) do
            local ax, ay = ux + d[1], uy + d[2]
            local tt = dfhack.maps.getTileType(ax, ay, uz)
            if tt then
                local shape = df.tiletype.attrs[tt].shape
                if not has_up and (shape == df.tiletype_shape.STAIR_UP or
                                   shape == df.tiletype_shape.STAIR_UPDOWN or
                                   shape == df.tiletype_shape.RAMP) then
                    search_zs[#search_zs + 1] = uz + 1
                    has_up = true
                end
                if not has_down and (shape == df.tiletype_shape.STAIR_DOWN or
                                     shape == df.tiletype_shape.STAIR_UPDOWN) then
                    search_zs[#search_zs + 1] = uz - 1
                    has_down = true
                end
            end
            if has_up and has_down then break end
        end
    end)

    for _, sz in ipairs(search_zs) do
        for _, d in ipairs(dirs) do
            -- Walk outward; take the furthest safe tile in this direction at sz.
            local fx, fy = nil, nil
            for n = max_dist, 1, -1 do
                if is_safe_tile(ux + d[1]*n, uy + d[2]*n, sz) then
                    fx, fy = ux + d[1]*n, uy + d[2]*n; break
                end
            end
            if fx then
                checked = checked + 1
                local cs = score_fn and score_fn(fx, fy, sz) or 0
                -- Count allied units within ALLY_CROWD_RADIUS of this candidate.
                local ally_count = 0
                pcall(function()
                    for _, other in ipairs(df.global.world.units.active) do
                        if dfhack.units.isActive(other) and not dfhack.units.isDead(other)
                                and is_ally_of(unit, other) then
                            local adx = math.abs(other.pos.x - fx)
                            local ady = math.abs(other.pos.y - fy)
                            if math.max(adx, ady) <= ALLY_CROWD_RADIUS then
                                ally_count = ally_count + 1
                            end
                        end
                    end
                end)
                -- Cover strongly preferred; direction order breaks ties.
                -- Ally proximity penalises crowded tiles, spreading units along cover.
                local total = cs * 10 + (5 - checked) - ally_count * ALLY_CROWD_PENALTY
                if total > best_score then
                    best_score = total; best_nx, best_ny, best_nz = fx, fy, sz
                end
                if checked >= 4 then goto pick_done end
            end
        end
    end
    ::pick_done::
    if best_nx then return {x=best_nx, y=best_ny, z=best_nz} end
    return nil
end

-- Flanking variant of pick_dash_dest.  Adds LOF-to-enemy and angle bonuses to
-- the cover score so units prefer positions that threaten the enemy's flank.
-- enemy_pos: {x,y,z} for LOF/angle scoring (nil = no bonuses).
-- allied_armor: unit reference for escort constraint (nil = no penalty).
local function pick_flank_dest(unit, dirs, max_dist, enemy_pos, allied_armor)
    local ux, uy, uz = unit.pos.x, unit.pos.y, unit.pos.z
    local score_fn = _G.__cover and _G.__cover.score_at
    local best_nx, best_ny, best_nz, best_score = nil, nil, uz, -math.huge
    local checked = 0

    -- Enemy facing: assume enemy faces toward us (they're shooting at us).
    local efx, efy = 0, 0
    if enemy_pos then
        efx, efy = best_dir_for_vector(ux - enemy_pos.x, uy - enemy_pos.y)
    end

    local search_zs = {uz}
    pcall(function()
        local has_up, has_down = false, false
        for _, d in ipairs(CARDINAL_DIRS) do
            local ax, ay = ux + d[1], uy + d[2]
            local tt = dfhack.maps.getTileType(ax, ay, uz)
            if tt then
                local shape = df.tiletype.attrs[tt].shape
                if not has_up and (shape == df.tiletype_shape.STAIR_UP or
                                   shape == df.tiletype_shape.STAIR_UPDOWN or
                                   shape == df.tiletype_shape.RAMP) then
                    search_zs[#search_zs+1] = uz+1; has_up = true
                end
                if not has_down and (shape == df.tiletype_shape.STAIR_DOWN or
                                     shape == df.tiletype_shape.STAIR_UPDOWN) then
                    search_zs[#search_zs+1] = uz-1; has_down = true
                end
            end
            if has_up and has_down then break end
        end
    end)

    for _, sz in ipairs(search_zs) do
        for _, d in ipairs(dirs) do
            local fx, fy = nil, nil
            for n = max_dist, 1, -1 do
                if is_safe_tile(ux + d[1]*n, uy + d[2]*n, sz) then
                    fx, fy = ux + d[1]*n, uy + d[2]*n; break
                end
            end
            if fx then
                checked = checked + 1
                local cs = score_fn and score_fn(fx, fy, sz) or 0
                local ally_count = 0
                pcall(function()
                    for _, other in ipairs(df.global.world.units.active) do
                        if dfhack.units.isActive(other) and not dfhack.units.isDead(other)
                                and is_ally_of(unit, other) then
                            if math.max(math.abs(other.pos.x - fx),
                                        math.abs(other.pos.y - fy)) <= ALLY_CROWD_RADIUS then
                                ally_count = ally_count + 1
                            end
                        end
                    end
                end)
                local total = cs * 10 + (5 - checked) - ally_count * ALLY_CROWD_PENALTY
                -- Flanking bonuses
                if enemy_pos then
                    if has_approx_lof(fx, fy, sz, enemy_pos.x, enemy_pos.y, enemy_pos.z) then
                        total = total + FLANK_LOF_BONUS
                    end
                    local ecx = fx - enemy_pos.x; local ecy = fy - enemy_pos.y
                    local elen = math.sqrt(ecx*ecx + ecy*ecy)
                    if elen > 0.5 and (efx ~= 0 or efy ~= 0) then
                        -- dot < 0.5 means angle > 60 degrees from enemy facing = flank
                        if (ecx/elen)*efx + (ecy/elen)*efy < 0.5 then
                            total = total + FLANK_ANGLE_BONUS
                        end
                    end
                end
                -- Armor escort penalty: discourage candidates too far from allied armor
                if allied_armor then
                    local adx = fx - allied_armor.pos.x
                    local ady = fy - allied_armor.pos.y
                    if adx*adx + ady*ady > ARMOR_ESCORT_RANGE * ARMOR_ESCORT_RANGE then
                        total = total - ARMOR_ESCORT_PENALTY
                    end
                end
                if total > best_score then
                    best_score = total; best_nx, best_ny, best_nz = fx, fy, sz
                end
                if checked >= 4 then goto flank_done end
            end
        end
    end
    ::flank_done::
    if best_nx then return {x=best_nx, y=best_ny, z=best_nz} end
    return nil
end

-- Inject a Move toward the first safe tile in a ranked direction list.
-- When cover.lua is loaded, compares the first 2 safe candidates, preferring
-- the more-covered tile when cover advantage outweighs positional priority.
local function inject_directed_move(unit, ranked_dirs, timer_init)
    return best_covered_dir(unit, ranked_dirs, 2, 2, timer_init)
end

-- Lightweight ally check (mirrors NFF's are_allies).
local function is_ally_of(unit_a, unit_b)
    if unit_a.id == unit_b.id then return false end
    if unit_a.civ_id ~= -1 and unit_a.civ_id == unit_b.civ_id then return true end
    local ok, same_squad = pcall(function()
        return unit_a.military.squad_id ~= -1 and unit_a.military.squad_id == unit_b.military.squad_id
    end)
    if ok and same_squad then return true end
    if dfhack.units.isCitizen(unit_a) and dfhack.units.isCitizen(unit_b) then return true end
    return false
end

-- Returns true if an allied unit lies on the direct line from shooter to target.
local function ally_in_lof(shooter, tx, ty, tz)
    local sx, sy, sz = shooter.pos.x, shooter.pos.y, shooter.pos.z
    local dx, dy = tx - sx, ty - sy
    local dist = math.sqrt(dx * dx + dy * dy)
    if dist < 0.5 then return false end
    local nx, ny = dx / dist, dy / dist
    for _, u in ipairs(df.global.world.units.active) do
        if dfhack.units.isActive(u) and not dfhack.units.isDead(u)
                and is_ally_of(shooter, u) then
            if math.abs(u.pos.z - sz) <= 1 then
                local ux = u.pos.x - sx
                local uy = u.pos.y - sy
                local along = ux * nx + uy * ny
                if along >= 1 and along <= dist then
                    if math.abs(ux * ny - uy * nx) <= LOF_PERP_TOLERANCE then
                        return true
                    end
                end
            end
        end
    end
    return false
end

-- Pick a safe lateral direction (left or right perp to shooter→target axis).
-- Returns {dx, dy} or nil if both sides are terrain-blocked.
local function pick_lateral_dir(unit, target)
    local fdx, fdy = best_dir_for_vector(
        target.x - unit.pos.x, target.y - unit.pos.y)
    local ldx, ldy = -fdy,  fdx
    local rdx, rdy =  fdy, -fdx
    local ux, uy, uz = unit.pos.x, unit.pos.y, unit.pos.z
    if math.random() < LATERAL_BIAS then
        if is_safe_tile(ux + ldx, uy + ldy, uz) then return {ldx, ldy} end
        if is_safe_tile(ux + rdx, uy + rdy, uz) then return {rdx, rdy} end
    else
        if is_safe_tile(ux + rdx, uy + rdy, uz) then return {rdx, rdy} end
        if is_safe_tile(ux + ldx, uy + ldy, uz) then return {ldx, ldy} end
    end
    return nil
end

-- Returns the mobility tier string for a weapon ID.
local function get_weapon_tier(weapon_id)
    if not weapon_id then return "mobile" end
    if AGGRESSIVE_WEAPONS[weapon_id]     then return "aggressive" end
    if ANTI_ARMOR_WEAPONS[weapon_id]     then return "anti_armor" end
    if DIRECT_SUPPORT_WEAPONS[weapon_id] then return "direct_support" end
    if SUPPRESSION_WEAPONS[weapon_id]    then return "suppression" end
    if HEAVY_WEAPONS[weapon_id]          then return "heavy" end
    return "mobile"
end

-- Returns the raw weapon ID string of the ranged weapon in a unit's inventory.
local function get_unit_weapon_id(unit)
    local result = nil
    pcall(function()
        for _, inv_item in ipairs(unit.inventory) do
            local item = inv_item.item
            if item:getType() == df.item_type.WEAPON then
                local ok, wid = pcall(function()
                    return dfhack.items.getSubtypeDef(
                        df.item_type.WEAPON, item:getSubtype()).id
                end)
                if ok and wid then result = wid; return end
            end
        end
    end)
    return result
end

-- Returns the raw ammo ID string of the first AMMO item in a unit's inventory.
local function get_loaded_ammo_id(unit)
    local result = nil
    pcall(function()
        for _, inv_item in ipairs(unit.inventory) do
            local item = inv_item.item
            if item:getType() == df.item_type.AMMO then
                local ok, aid = pcall(function()
                    return dfhack.items.getSubtypeDef(
                        df.item_type.AMMO, item:getSubtype()).id
                end)
                if ok and aid then result = aid; return end
            end
        end
    end)
    return result
end

-- Returns true if weapon_id belongs to a ranged weapon.
-- Fast-path: checks AGGRESSIVE_WEAPONS and HEAVY_WEAPONS tables.
-- Fallback: scans weapon raws for a non-negative skill_ranged field.
local function is_ranged_weapon_id(weapon_id)
    if not weapon_id then return false end
    if AGGRESSIVE_WEAPONS[weapon_id] or HEAVY_WEAPONS[weapon_id]
            or SUPPRESSION_WEAPONS[weapon_id] or ANTI_ARMOR_WEAPONS[weapon_id]
            or DIRECT_SUPPORT_WEAPONS[weapon_id] then
        return true
    end
    local ok, result = pcall(function()
        local subtypes = df.global.world.raws.itemdefs.weapons
        for i = 0, #subtypes - 1 do
            if subtypes[i].id == weapon_id then
                local sr = subtypes[i].skill_ranged
                return type(sr) == "number" and sr >= 0
            end
        end
        return false
    end)
    return ok and result
end

-- Returns true if a unit carries a ranged weapon (used for cache population).
local function unit_is_ranged_carrier(unit)
    local wid = get_unit_weapon_id(unit)
    return wid ~= nil and is_ranged_weapon_id(wid)
end

-- Rebuilds S.ranged_carriers from scratch (called on enable and periodically).
local function refresh_ranged_carriers()
    S.ranged_carriers = {}
    local adv = dfhack.world.getAdventurer()
    for _, unit in ipairs(df.global.world.units.active) do
        if adv and adv.id == unit.id then goto continue end
        if not dfhack.units.isActive(unit) or dfhack.units.isDead(unit) then goto continue end
        if unit_is_ranged_carrier(unit) then
            S.ranged_carriers[unit.id] = true
        end
        ::continue::
    end
end

-- Keeps the cache current when a unit's inventory changes.
local function on_inventory_change_maneuver(unit_id, item_id, old_equip, new_equip)
    if not S.enabled then return end
    local unit = df.unit.find(unit_id)
    if not unit then
        S.ranged_carriers[unit_id] = nil
        return
    end
    local adv = dfhack.world.getAdventurer()
    if adv and adv.id == unit.id then return end
    if unit_is_ranged_carrier(unit) then
        S.ranged_carriers[unit_id] = true
    else
        S.ranged_carriers[unit_id] = nil
    end
end

-- Returns true if a unit has BLOWGUNNER skill >= MIN_BLOWGUNNER_SKILL.
local function has_blowgunner_skill(unit)
    local ok, level = pcall(function()
        return dfhack.units.getEffectiveSkill(unit, df.skill.BLOWGUNNER)
    end)
    return ok and type(level) == "number" and level >= MIN_BLOWGUNNER_SKILL
end

-- Returns true if any non-allied active unit is within range tiles (same z-level ±1).
-- Uses squared distance to avoid math.sqrt per candidate.
local function has_enemy_nearby(unit, range)
    local ux, uy, uz = unit.pos.x, unit.pos.y, unit.pos.z
    local r2 = range * range
    for _, other in ipairs(df.global.world.units.active) do
        if dfhack.units.isActive(other) and not dfhack.units.isDead(other)
                and other.id ~= unit.id
                and not is_ally_of(unit, other)
                and math.abs(other.pos.z - uz) <= 1 then
            local dx = other.pos.x - ux
            local dy = other.pos.y - uy
            if dx * dx + dy * dy <= r2 then return true end
        end
    end
    return false
end

-- Returns true if at least PRONE_MIN_OPEN_TILES cardinal neighbours are passable.
-- Prevents going prone in corridors or enclosed rooms.
local function has_open_sight_lines(unit)
    local x, y, z = unit.pos.x, unit.pos.y, unit.pos.z
    local open = 0
    for _, d in ipairs(CARDINAL_DIRS) do
        if is_safe_tile(x + d[1], y + d[2], z) then
            open = open + 1
        end
    end
    return open >= PRONE_MIN_OPEN_TILES
end

-- Returns true if `unit` is a companion in the adventurer's current party.
-- Companions carry a UNIT_FOLLOWSUNIT general ref pointing at the adventurer.
local function is_adv_party_member(unit)
    local adv = dfhack.world.getAdventurer()
    if not adv or unit.id == adv.id then return false end
    local ok, result = pcall(function()
        for _, ref in ipairs(unit.general_refs) do
            local ok2, t = pcall(function() return ref:getType() end)
            if ok2 and tostring(t) == "UNIT_FOLLOWSUNIT" and ref.unit_id == adv.id then
                return true
            end
        end
        return false
    end)
    return ok and result
end

---------------------------------------------------------------------------
-- DOCTRINAL HELPERS (Feature 1 decision tree)
---------------------------------------------------------------------------

-- Bresenham approximate LOF: returns true if the path from (sx,sy,sz) to (tx,ty,tz)
-- has at most 1 blocking tile (treats near-misses as usable LOF).
local function has_approx_lof(sx, sy, sz, tx, ty, tz)
    if math.abs(sz - tz) > 2 then return false end
    local dx, dy = tx - sx, ty - sy
    local steps = math.max(math.abs(dx), math.abs(dy))
    if steps == 0 then return true end
    if steps > 40 then steps = 40 end
    local blocked = 0
    for i = 1, steps - 1 do
        local ix = math.floor(sx + dx * i / steps + 0.5)
        local iy = math.floor(sy + dy * i / steps + 0.5)
        if not is_safe_tile(ix, iy, sz) then
            blocked = blocked + 1
            if blocked > 1 then return false end
        end
    end
    return true
end

-- Returns true if at least one non-reloading allied ranged unit has approximate
-- LOF to `target`. Used as the suppression gate for the mobile tier.
local function ally_suppressing(unit, target)
    if not target then return false end
    local tx, ty, tz = target.x, target.y, target.z
    for _, other in ipairs(df.global.world.units.active) do
        if dfhack.units.isActive(other) and not dfhack.units.isDead(other)
                and is_ally_of(unit, other) then
            local pfx = tostring(other.id) .. ":"
            local reloading = false
            for key in pairs(S.active_reloads) do
                if key:sub(1, #pfx) == pfx then reloading = true; break end
            end
            if not reloading then
                local wid = get_unit_weapon_id(other)
                if wid and is_ranged_weapon_id(wid) then
                    if has_approx_lof(other.pos.x, other.pos.y, other.pos.z,
                                      tx, ty, tz) then
                        return true
                    end
                end
            end
        end
    end
    return false
end

-- Returns true if the unit's creature raw has CREATURE_CLASS:ARMOR.
local function is_armor_creature(unit)
    local ok, result = pcall(function()
        local craw = df.creature_raw.find(unit.race)
        if not craw then return false end
        for _, cc in ipairs(craw.creature_class) do
            if cc.value == "ARMOR" then return true end
        end
        return false
    end)
    return ok and result
end

-- Returns the nearest allied ARMOR creature within `range` tiles, or nil.
local function get_nearest_allied_armor(unit, range)
    local ux, uy = unit.pos.x, unit.pos.y
    local r2 = range * range
    local best, best_d2 = nil, r2 + 1
    for _, other in ipairs(df.global.world.units.active) do
        if dfhack.units.isActive(other) and not dfhack.units.isDead(other)
                and is_ally_of(unit, other) and is_armor_creature(other) then
            local dx = other.pos.x - ux; local dy = other.pos.y - uy
            local d2 = dx*dx + dy*dy
            if d2 < best_d2 then best_d2 = d2; best = other end
        end
    end
    return best
end

-- Returns the nearest enemy ARMOR creature within `range` tiles, or nil.
local function get_nearest_enemy_armor(unit, range)
    local ux, uy = unit.pos.x, unit.pos.y
    local r2 = range * range
    local best, best_d2 = nil, r2 + 1
    for _, other in ipairs(df.global.world.units.active) do
        if dfhack.units.isActive(other) and not dfhack.units.isDead(other)
                and not is_ally_of(unit, other) and is_armor_creature(other) then
            local dx = other.pos.x - ux; local dy = other.pos.y - uy
            local d2 = dx*dx + dy*dy
            if d2 < best_d2 then best_d2 = d2; best = other end
        end
    end
    return best
end

-- Returns the nearest non-allied unit within `range` tiles of `pos`, or nil.
local function get_nearest_enemy_near(pos, range, ref_unit)
    local r2 = range * range
    local best, best_d2 = nil, r2 + 1
    for _, other in ipairs(df.global.world.units.active) do
        if dfhack.units.isActive(other) and not dfhack.units.isDead(other)
                and not is_ally_of(ref_unit, other) then
            local dx = other.pos.x - pos.x; local dy = other.pos.y - pos.y
            local d2 = dx*dx + dy*dy
            if d2 < best_d2 then best_d2 = d2; best = other end
        end
    end
    return best
end

-- Returns {x,y,z} of the enemy position that best combines cluster density and
-- cover score — the ideal suppression target. Returns nil if no enemies in range.
local function find_area_target(unit, range)
    local ux, uy = unit.pos.x, unit.pos.y
    local r2 = range * range
    local score_fn = _G.__cover and _G.__cover.score_at
    local best_pos, best_score = nil, -1
    for _, other in ipairs(df.global.world.units.active) do
        if dfhack.units.isActive(other) and not dfhack.units.isDead(other)
                and not is_ally_of(unit, other) then
            local dx = other.pos.x - ux; local dy = other.pos.y - uy
            if dx*dx + dy*dy <= r2 then
                local cluster = 0
                for _, third in ipairs(df.global.world.units.active) do
                    if not is_ally_of(unit, third) and not dfhack.units.isDead(third) then
                        local cx = math.abs(third.pos.x - other.pos.x)
                        local cy = math.abs(third.pos.y - other.pos.y)
                        if math.max(cx, cy) <= CLUSTER_RADIUS then cluster = cluster + 1 end
                    end
                end
                local ecov = score_fn and score_fn(other.pos.x, other.pos.y, other.pos.z) or 0
                local total = cluster * 10 + ecov
                if total > best_score then
                    best_score = total
                    best_pos = {x=other.pos.x, y=other.pos.y, z=other.pos.z}
                end
            end
        end
    end
    return best_pos
end

---------------------------------------------------------------------------
-- FEATURE 1: Reload repositioning
---------------------------------------------------------------------------

local function handle_reload(frame)
    local player    = dfhack.world.getAdventurer()
    local player_id = player and player.id or -1
    local tick      = df.global.cur_year_tick

    for round_key, entry in pairs(S.active_reloads) do
        local unit_id     = entry.unit_id
        local until_frame = entry.until_frame
        if frame >= until_frame then
            S.active_reloads[round_key] = nil
            goto next_key
        end

        if unit_id == player_id then goto next_key end

        local unit = df.unit.find(unit_id)
        if not unit or dfhack.units.isDead(unit) then goto next_key end

        -- Suppress DF's combat-AI shooting decision during reload windows.
        -- think_counter drives when the unit picks a new action; clamping it at >= 2
        -- prevents re-queuing ShootRangedWeapon while we control the unit's movement.
        pcall(function()
            unit.counters.think_counter = math.max(2, unit.counters.think_counter)
        end)

        local ns = S.nudge_state[unit_id]
            or { last_nudge_tick = -99999 }
        S.nudge_state[unit_id] = ns

        -- Detect a new reload window and reset per-window state.
        if ns.reload_until ~= until_frame then
            ns.reload_until = until_frame
            ns.dash_dest    = nil
            ns.tier         = get_weapon_tier(get_unit_weapon_id(unit))
            -- Ammo override: suppression/direct_support weapons carrying anti-armor ammo
            -- switch to anti_armor behavior for this reload window.
            if ns.tier == "suppression" or ns.tier == "direct_support" then
                local ammo_id = get_loaded_ammo_id(unit)
                if ammo_id and ANTI_ARMOR_AMMO[ammo_id] then
                    ns.tier = "anti_armor"
                    log("handle_reload: unit=%d ammo_override tier=anti_armor ammo=%s",
                        unit_id, ammo_id)
                end
            end
            -- Cover hold: roll per-window to stay in position.
            -- Probability scales with both tier and current cover score so that
            -- units in heavy cover are very reluctant to leave, and units in no
            -- cover always move to find some.
            local sf      = _G.__cover and _G.__cover.score_at
            local cur_cov = sf and sf(unit.pos.x, unit.pos.y, unit.pos.z) or 0
            local hold_t  = COVER_HOLD_BY_SCORE[ns.tier] or COVER_HOLD_BY_SCORE.mobile
            ns.cover_hold = math.random() < (hold_t[cur_cov] or 0)
            log("handle_reload: unit=%d new_window tier=%s cover=%d hold=%s",
                unit_id, ns.tier, cur_cov, tostring(ns.cover_hold))
        end

        -- Erase ShootRangedWeapon actions, capturing target before erasure.
        local erased_count = 0
        for i = #unit.actions - 1, 0, -1 do
            local action = unit.actions[i]
            if action.type == df.unit_action_type.ShootRangedWeapon then
                pcall(function()
                    local d = action.data.shootrangedweapon
                    ns.last_target = { x = d.target_lx, y = d.target_ly, z = d.target_lz }
                end)
                unit.actions:erase(i)
                erased_count = erased_count + 1
            end
        end
        if erased_count > 0 then
            local t_str = ns.last_target and ("(%d,%d,%d)"):format(
                ns.last_target.x, ns.last_target.y, ns.last_target.z) or "nil"
            log("handle_reload: unit=%d erased_shoot=%d last_target=%s",
                unit_id, erased_count, t_str)
        end

        if ns.tier == nil then ns.tier = get_weapon_tier(get_unit_weapon_id(unit)) end
        local tier = ns.tier
        local t    = ns.last_target

        -- Arrive check: clear destination when within 2 tiles.
        if ns.dash_dest then
            if math.abs(ns.dash_dest.x - unit.pos.x) <= 2
                    and math.abs(ns.dash_dest.y - unit.pos.y) <= 2 then
                ns.dash_dest = nil
            end
        end

        -- Destination picking: only runs when dash_dest is nil.
        -- Expensive O(n) checks (ally_in_lof, enemy scan) are amortized across many ticks.
        if not ns.dash_dest then
            local blocking = t and ally_in_lof(unit, t.x, t.y, t.z)
            log("handle_reload: unit=%d tier=%s blocking=%s cover_hold=%s",
                unit_id, tier, tostring(blocking or false), tostring(ns.cover_hold))

            if blocking then
                -- Ally in LOF: sidestep laterally to find a clear angle.
                ns.dash_dest = pick_dash_dest(
                    unit, lateral_biased_dirs(unit, t), DASH_SEARCH_DIST)

            elseif ns.cover_hold then
                log("handle_reload: unit=%d cover_hold skip", unit_id)
                goto next_key

            elseif tier == "anti_armor" then
                local enemy_armor = get_nearest_enemy_armor(unit, ARMOR_FLANK_RANGE)
                if enemy_armor then
                    log("handle_reload: unit=%d tier=anti_armor targeting ARMOR id=%d",
                        unit_id, enemy_armor.id)
                    ns.dash_dest = pick_flank_dest(unit,
                        lateral_biased_dirs(unit, enemy_armor.pos),
                        DASH_SEARCH_DIST, enemy_armor.pos, nil)
                end
                -- No enemy armor visible: fall through to cover-quality check below
                -- (ns.dash_dest remains nil; unit holds position this window)

            elseif tier == "suppression" then
                local area_tgt = find_area_target(unit, AREA_TARGET_RANGE)
                if area_tgt then
                    log("handle_reload: unit=%d tier=suppression area_target=(%d,%d,%d)",
                        unit_id, area_tgt.x, area_tgt.y, area_tgt.z)
                    ns.dash_dest = pick_flank_dest(unit,
                        lateral_biased_dirs(unit, area_tgt),
                        DASH_SEARCH_DIST, area_tgt, nil)
                else
                    ns.dash_dest = pick_dash_dest(unit, random_dirs(), DASH_SEARCH_DIST)
                end

            elseif tier == "direct_support" then
                -- Fixed area-fire system: same targeting logic as suppression but
                -- cover_hold table keeps it stationary far more often.
                local area_tgt = find_area_target(unit, AREA_TARGET_RANGE)
                if area_tgt then
                    log("handle_reload: unit=%d tier=direct_support area_target=(%d,%d,%d)",
                        unit_id, area_tgt.x, area_tgt.y, area_tgt.z)
                    ns.dash_dest = pick_flank_dest(unit,
                        lateral_biased_dirs(unit, area_tgt),
                        DASH_SEARCH_DIST, area_tgt, nil)
                else
                    ns.dash_dest = pick_dash_dest(unit, random_dirs(), DASH_SEARCH_DIST)
                end

            elseif tier == "heavy" then
                local allied_armor = get_nearest_allied_armor(unit, ARMOR_ESCORT_RANGE)
                local dirs = allied_armor and lateral_biased_dirs(unit, allied_armor.pos)
                          or random_dirs()
                if allied_armor then
                    log("handle_reload: unit=%d tier=heavy escorting armor id=%d",
                        unit_id, allied_armor.id)
                end
                ns.dash_dest = pick_dash_dest(unit, dirs, DASH_SEARCH_DIST)

            elseif tier == "aggressive" then
                local allied_armor = get_nearest_allied_armor(unit, ARMOR_ESCORT_RANGE)
                local dirs
                if allied_armor then
                    local threat = get_nearest_enemy_near(allied_armor.pos, ARMOR_THREAT_RANGE, unit)
                    log("handle_reload: unit=%d tier=aggressive escorting armor id=%d threat=%s",
                        unit_id, allied_armor.id, threat and tostring(threat.id) or "nil")
                    dirs = (threat and forward_biased_dirs(unit, threat.pos))
                        or (t     and forward_biased_dirs(unit, t))
                        or random_dirs()
                else
                    local nearest_ep, nearest_ed = nil, math.huge
                    pcall(function()
                        for _, other in ipairs(df.global.world.units.active) do
                            if dfhack.units.isActive(other) and not dfhack.units.isDead(other)
                                    and other.id ~= unit.id and not is_ally_of(unit, other) then
                                local edx = other.pos.x - unit.pos.x
                                local edy = other.pos.y - unit.pos.y
                                local ed = math.sqrt(edx*edx + edy*edy)
                                if ed < nearest_ed then nearest_ed=ed; nearest_ep={x=other.pos.x,y=other.pos.y} end
                            end
                        end
                    end)
                    local too_close = nearest_ep and nearest_ed < ENGAGEMENT_RANGE.aggressive
                    log("handle_reload: unit=%d tier=aggressive nearest_enemy=%.1f too_close=%s",
                        unit_id, nearest_ep and nearest_ed or -1, tostring(too_close or false))
                    dirs = (too_close and lateral_biased_dirs(unit, nearest_ep))
                        or (t          and forward_biased_dirs(unit, t))
                        or random_dirs()
                end
                ns.dash_dest = pick_dash_dest(unit, dirs, DASH_SEARCH_DIST)

            else  -- mobile (and anti_armor fallback when no enemy ARMOR visible)
                local nearest_ep, nearest_ed = nil, math.huge
                pcall(function()
                    for _, other in ipairs(df.global.world.units.active) do
                        if dfhack.units.isActive(other) and not dfhack.units.isDead(other)
                                and other.id ~= unit.id and not is_ally_of(unit, other) then
                            local edx = other.pos.x - unit.pos.x
                            local edy = other.pos.y - unit.pos.y
                            local ed = math.sqrt(edx*edx + edy*edy)
                            if ed < nearest_ed then nearest_ed=ed; nearest_ep={x=other.pos.x,y=other.pos.y} end
                        end
                    end
                end)
                local pref_range   = ENGAGEMENT_RANGE[tier] or 12
                local too_close    = nearest_ep and nearest_ed < pref_range
                local allied_armor = get_nearest_allied_armor(unit, ARMOR_ESCORT_RANGE)
                local suppressed   = ally_suppressing(unit, t)
                local will_advance = suppressed or (math.random() < UNSUPPRESSED_ADVANCE_PROB)
                log("handle_reload: unit=%d tier=%s nearest_enemy=%.1f too_close=%s suppressed=%s will_advance=%s",
                    unit_id, tier, nearest_ep and nearest_ed or -1,
                    tostring(too_close or false), tostring(suppressed), tostring(will_advance))

                if too_close then
                    ns.dash_dest = pick_flank_dest(unit,
                        lateral_biased_dirs(unit, nearest_ep),
                        DASH_SEARCH_DIST, t, allied_armor)
                elseif will_advance then
                    local dirs = (t and lateral_biased_dirs(unit, t)) or random_dirs()
                    ns.dash_dest = pick_flank_dest(unit, dirs, DASH_SEARCH_DIST, t, allied_armor)
                else
                    -- Not suppressed: hold in cover or make a short cautious move
                    local csf = _G.__cover and _G.__cover.score_at
                    local cur_cov = csf and csf(unit.pos.x, unit.pos.y, unit.pos.z) or 0
                    if cur_cov >= 1 then
                        log("handle_reload: unit=%d mobile hold in cover (cov=%d)", unit_id, cur_cov)
                        goto next_key  -- already in light cover, hold position
                    end
                    -- In the open: short cautious move toward cover (backward or lateral to enemy)
                    local fdx, fdy = 0, 0
                    if t then fdx, fdy = best_dir_for_vector(t.x - unit.pos.x, t.y - unit.pos.y) end
                    local cover_dirs = { {-fdx,-fdy}, {-fdy,fdx}, {fdy,-fdx} }
                    ns.dash_dest = pick_dash_dest(unit, cover_dirs, COVER_SEEK_DIST)
                end
            end

            -- Reject destination if it has lower cover than the current tile.
            -- Units should only leave their position to reach equal or better cover.
            local csf = _G.__cover and _G.__cover.score_at
            if ns.dash_dest and csf then
                local dest_cov = csf(ns.dash_dest.x, ns.dash_dest.y, ns.dash_dest.z)
                local cur_cov2 = csf(unit.pos.x, unit.pos.y, unit.pos.z)
                if dest_cov < cur_cov2 then
                    log("handle_reload: unit=%d reject_dest cover=%d < current=%d",
                        unit_id, dest_cov, cur_cov2)
                    ns.dash_dest = nil
                    goto next_key
                end
            end

            log("handle_reload: unit=%d dest=%s",
                unit_id,
                ns.dash_dest and ("(%d,%d,%d)"):format(
                    ns.dash_dest.x, ns.dash_dest.y, ns.dash_dest.z) or "nil")
            if ns.dash_dest then
                pcall(function()
                    if is_adv_party_member(unit) then
                        local name = dfhack.units.getReadableName(unit) or "Companion"
                        dfhack.gui.showAnnouncement(
                            name .. " moves to gain line of sight!", COLOR_WHITE, false)
                    end
                end)
            end
        end

        -- Inject one step toward the destination when no Move action is executing.
        -- Checking pending here avoids calling inject_move every tick just to have
        -- it return false — keeping the per-tick cost to a cheap action-list scan.
        -- Move actions execute independently of think_counter, which is why this
        -- works while inject_path (AI-driven) does not.
        if ns.dash_dest then
            local move_pending = false
            pcall(function()
                for i = 0, #unit.actions - 1 do
                    if unit.actions[i].type == df.unit_action_type.Move then
                        move_pending = true; return
                    end
                end
            end)
            if not move_pending then
                inject_move(unit, ns.dash_dest.x, ns.dash_dest.y, ns.dash_dest.z, MOVE_INTERVAL_FALLBACK)
            end
        end

        ::next_key::
    end
end

---------------------------------------------------------------------------
-- FEATURE 2: Blocked-shot lateral drift (push API — called directly by NFF)
---------------------------------------------------------------------------

-- Called by no-friendly-fire.lua immediately when it erases a blocked shot.
-- Processes the nudge synchronously; no polling required.
function S.on_blocked_shot(unit_id, info)
    if not S.enabled then return end

    local player    = dfhack.world.getAdventurer()
    local player_id = player and player.id or -1
    if unit_id == player_id then return end

    local unit = df.unit.find(unit_id)
    if not unit or dfhack.units.isDead(unit) then return end

    local tick = df.global.cur_year_tick
    local ns   = S.nudge_state[unit_id] or { last_nudge_tick = -99999 }
    S.nudge_state[unit_id] = ns

    log("on_blocked_shot: unit=%d target=(%d,%d,%d) blowgunner=%s cooldown_remaining=%d",
        unit_id, info.tx, info.ty, info.tz,
        tostring(has_blowgunner_skill(unit)),
        BLOCKED_NUDGE_COOLDOWN - (tick - ns.last_nudge_tick))

    if tick - ns.last_nudge_tick < BLOCKED_NUDGE_COOLDOWN then return end

    -- Cover sacrifice check: units in medium or better cover may choose to hold
    -- their position and wait for a clear angle rather than stepping into the open.
    -- Probability of accepting the cover downgrade scales by weapon tier.
    local score_fn = _G.__cover and _G.__cover.score_at
    if score_fn then
        local cur_cov = score_fn(unit.pos.x, unit.pos.y, unit.pos.z)
        if cur_cov >= 2 then
            local tier            = get_weapon_tier(get_unit_weapon_id(unit))
            local sacrifice_chance = COVER_SACRIFICE_CHANCE[tier] or 0.40
            if math.random() >= sacrifice_chance then
                log("on_blocked_shot: unit=%d cover=%d tier=%s holding position",
                    unit_id, cur_cov, tier)
                return
            end
        end
    end

    local ranked
    if has_blowgunner_skill(unit) then
        ranked = aggressive_dirs(unit.pos.x, unit.pos.y, info.tx, info.ty)
    else
        ranked = lateral_dirs(unit.pos.x, unit.pos.y, info.tx, info.ty)
    end

    if inject_directed_move(unit, ranked) then
        ns.last_nudge_tick = tick
    end
end

---------------------------------------------------------------------------
-- FEATURE 2b: Flamethrower backstep (push API — called directly by flamethrower.lua)
---------------------------------------------------------------------------

-- Called by flamethrower.lua the moment a flame jet fires.
-- Steps the shooter 1–2 tiles back opposite the fire direction
-- so they don't walk into the jet they just created.
-- fire_sx, fire_sy: raw direction vector of the flame (any scale).
function S.on_flame_fired(unit_id, fire_sx, fire_sy)
    if not S.enabled then return end

    local player    = dfhack.world.getAdventurer()
    local player_id = player and player.id or -1
    if unit_id == player_id then return end

    local unit = df.unit.find(unit_id)
    if not unit or dfhack.units.isDead(unit) then return end

    -- Snap fire direction to nearest 8-way; backstep is the opposite.
    local bdx, bdy = best_dir_for_vector(-fire_sx, -fire_sy)
    if bdx == 0 and bdy == 0 then return end

    local steps = math.random(1, 2)
    log("on_flame_fired: unit=%d back=(%d,%d) steps=%d", unit_id, bdx, bdy, steps)
    for _ = 1, steps do
        if not inject_move(unit, unit.pos.x + bdx, unit.pos.y + bdy, unit.pos.z) then
            break  -- terrain or unit blocking; stop here
        end
    end
end

---------------------------------------------------------------------------
-- FEATURE 2c: Self-blast retreat (push API — called directly by NFF)
---------------------------------------------------------------------------

-- Called by no-friendly-fire.lua when the shooter's own explosive target
-- is within or adjacent to their blast radius.  Retreats the unit away
-- from the target (backward-biased) rather than laterally.
function S.on_self_blast_retreat(unit_id, info)
    if not S.enabled then return end

    local player    = dfhack.world.getAdventurer()
    local player_id = player and player.id or -1
    if unit_id == player_id then return end

    local unit = df.unit.find(unit_id)
    if not unit or dfhack.units.isDead(unit) then return end

    local tick = df.global.cur_year_tick
    local ns   = S.nudge_state[unit_id] or { last_nudge_tick = -99999 }
    S.nudge_state[unit_id] = ns

    log("on_self_blast_retreat: unit=%d target=(%d,%d,%d) cooldown_remaining=%d",
        unit_id, info.tx, info.ty, info.tz,
        BLOCKED_NUDGE_COOLDOWN - (tick - ns.last_nudge_tick))

    if tick - ns.last_nudge_tick < BLOCKED_NUDGE_COOLDOWN then return end

    local sx, sy = unit.pos.x, unit.pos.y
    local fdx, fdy = best_dir_for_vector(info.tx - sx, info.ty - sy)
    if fdx == 0 and fdy == 0 then return end   -- unit is on top of target; skip
    local bdx, bdy = -fdx, -fdy
    local ldx, ldy = -fdy,  fdx
    local rdx, rdy =  fdy, -fdx

    -- Backward-biased ranked directions: retreat first, then diagonals,
    -- perpendiculars, and forward as last resort.
    local ranked
    if math.random() < 0.5 then
        ranked = {
            {bdx, bdy},
            {best_dir_for_vector(bdx + ldx, bdy + ldy)},
            {best_dir_for_vector(bdx + rdx, bdy + rdy)},
            {ldx, ldy},
            {rdx, rdy},
            {fdx, fdy},
        }
    else
        ranked = {
            {bdx, bdy},
            {best_dir_for_vector(bdx + rdx, bdy + rdy)},
            {best_dir_for_vector(bdx + ldx, bdy + ldy)},
            {rdx, rdy},
            {ldx, ldy},
            {fdx, fdy},
        }
    end

    -- dir_weight=3 with lookahead=3: direction priority strongly favours backward,
    -- but cover can shift choice to a diagonal backstepping tile.
    if best_covered_dir(unit, ranked, 3, 3) then
        ns.last_nudge_tick = tick
    end
end

---------------------------------------------------------------------------
-- FEATURE 3: Prone behavior
---------------------------------------------------------------------------

local function handle_prone(frame)
    local player    = dfhack.world.getAdventurer()
    local player_id = player and player.id or -1

    -- Maintenance pass: enforce prone or stand up tracked units.
    for unit_id in pairs(S.prone_units) do
        local unit = df.unit.find(unit_id)
        if not unit or dfhack.units.isDead(unit) then
            S.prone_units[unit_id] = nil
        else
            local currently_prone = false
            pcall(function() currently_prone = unit.flags1.on_ground end)

            if not currently_prone then
                -- Engine stood them up (e.g. they moved); stop tracking
                S.prone_units[unit_id] = nil
            elseif has_enemy_nearby(unit, PRONE_ENEMY_RANGE) then
                -- Enemy closed in: stand up
                pcall(function() unit.flags1.on_ground = false end)
                S.prone_units[unit_id] = nil
            elseif not has_enemy_nearby(unit, PRONE_COMBAT_RANGE) then
                -- No enemies within combat range: combat is over, stand up
                pcall(function() unit.flags1.on_ground = false end)
                S.prone_units[unit_id] = nil
            else
                -- Re-enforce prone, but yield if a Move action is pending
                -- (lets handle_reload reposition without fighting us)
                local has_move = false
                pcall(function()
                    for i = 0, #unit.actions - 1 do
                        if unit.actions[i].type == df.unit_action_type.Move then
                            has_move = true; return
                        end
                    end
                end)
                if not has_move then
                    pcall(function() unit.flags1.on_ground = true end)
                end
            end
        end
    end

    -- Decision pass: should idle NPC ranged units go prone?
    for _, unit in ipairs(df.global.world.units.active) do
        if not dfhack.units.isActive(unit) or dfhack.units.isDead(unit) then goto next_unit end
        if unit.id == player_id   then goto next_unit end
        if S.prone_units[unit.id] then goto next_unit end  -- already managed above

        local last_check = S.prone_check_timers[unit.id] or 0
        if frame - last_check < PRONE_CHECK_INTERVAL then goto next_unit end
        S.prone_check_timers[unit.id] = frame

        -- Must currently be upright
        local already_prone = false
        pcall(function() already_prone = unit.flags1.on_ground end)
        if already_prone then goto next_unit end

        -- Only ranged weapon users; melee units and aggressive-tier (sidearms) stay mobile
        if not S.ranged_carriers[unit.id] then goto next_unit end
        local weapon_id = get_unit_weapon_id(unit)  -- still needed for tier lookup
        local tier = get_weapon_tier(weapon_id)
        if tier == "aggressive" then goto next_unit end

        -- Conditions: enemies present at combat range but not in melee range, not boxed in
        if not has_enemy_nearby(unit, PRONE_COMBAT_RANGE) then goto next_unit end
        if has_enemy_nearby(unit, PRONE_ENEMY_RANGE)      then goto next_unit end
        if not has_open_sight_lines(unit)                 then goto next_unit end

        local chance = (tier == "heavy") and PRONE_CHANCE_HEAVY or PRONE_CHANCE_NORMAL
        if math.random() < chance then
            pcall(function() unit.flags1.on_ground = true end)
            S.prone_units[unit.id] = true
        end

        ::next_unit::
    end

    -- Prune stale timers for dead/gone units
    for unit_id in pairs(S.prone_check_timers) do
        if not df.unit.find(unit_id) then
            S.prone_check_timers[unit_id] = nil
        end
    end
end

---------------------------------------------------------------------------
-- FEATURE 4: Cover-advance for ranged soldiers
---------------------------------------------------------------------------

local function handle_cover_advance()
    local score_fn = _G.__cover and _G.__cover.score_at
    if not score_fn then return end

    local player    = dfhack.world.getAdventurer()
    local player_id = player and player.id or -1
    local tick      = df.global.cur_year_tick

    for _, unit in ipairs(df.global.world.units.active) do
        if not dfhack.units.isActive(unit) or dfhack.units.isDead(unit) then goto next_unit end
        if unit.id == player_id then goto next_unit end

        -- Per-unit rate limit and movement check first (cheap) before inventory scan.
        local uid = unit.id
        local cx, cy, cz = unit.pos.x, unit.pos.y, unit.pos.z
        local ns  = S.advance_state[uid]
        if not ns then
            S.advance_state[uid] = { lx=cx, ly=cy, lz=cz, last_tick=tick }
            goto next_unit
        end
        if tick - ns.last_tick < COVER_ADVANCE_INTERVAL then goto next_unit end

        -- Snap movement delta; update state even if stationary (keeps last_tick fresh).
        local mx, my = best_dir_for_vector(cx - ns.lx, cy - ns.ly)
        ns.lx, ns.ly, ns.lz, ns.last_tick = cx, cy, cz, tick

        -- Only act when moving (skip before expensive weapon check).
        if mx == 0 and my == 0 then goto next_unit end

        -- Only ranged weapon holders (cache updated via inventory-change events)
        if not S.ranged_carriers[uid] then goto next_unit end

        -- Skip units in a reload window (Feature 1 owns their movement)
        if next(S.active_reloads) then
            local prefix = tostring(unit.id) .. ":"
            for key in pairs(S.active_reloads) do
                if key:sub(1, #prefix) == prefix then goto next_unit end
            end
        end

        -- Skip units gunsound is currently redirecting
        local gs = _G.__gunsound
        if gs and gs.tracking and gs.tracking[unit.id] then goto next_unit end

        -- Only act when current cover is poor
        local cur_score = score_fn(cx, cy, cz)
        if cur_score >= COVER_ADVANCE_THRESHOLD then goto next_unit end

        -- Find the best-covered safe tile in the forward half-plane.
        -- A tile at offset (dx, dy) is "forward" when dot((dx,dy),(mx,my)) > 0.
        -- Using ArcherReposition (DF's softest goal) so siege/combat AI overrides
        -- it freely — cover is taken opportunistically, never at the cost of the goal.
        local best_nx, best_ny, best_score = nil, nil, cur_score
        for _, d in ipairs(ADVANCE_DIRS) do
            if d[1]*mx + d[2]*my > 0 then
                local nx, ny = cx + d[1], cy + d[2]
                if is_safe_tile(nx, ny, cz) then
                    local cs = score_fn(nx, ny, cz)
                    if cs > best_score then
                        best_score = cs; best_nx, best_ny = nx, ny
                    end
                end
            end
        end

        if best_nx then inject_move(unit, best_nx, best_ny, cz) end

        ::next_unit::
    end

    -- Occasional prune of stale entries for dead/departed units
    if math.random(60) == 1 then
        for uid in pairs(S.advance_state) do
            if not df.unit.find(uid) then S.advance_state[uid] = nil end
        end
    end
end

---------------------------------------------------------------------------
-- TICK HANDLERS
---------------------------------------------------------------------------

-- Per-tick reload handler. Registered on-demand by on_reload_start when the
-- first reload window opens; self-cancels when all windows expire.
-- This means the 1-tick scheduler is only active during actual combat reloads.
local function reload_tick()
    if not S.enabled then
        repeatUtil.cancel(CALLBACK_ID)
        S.reload_tick_active = false
        return
    end
    local frame    = df.global.world.frame_counter
    local any_active = next(S.active_reloads) ~= nil
    if not any_active then
        log("reload_tick: no active reloads, cancelling callback")
        repeatUtil.cancel(CALLBACK_ID)
        S.reload_tick_active = false
        return
    end
    log("reload_tick: active_reloads=%d", count_table(S.active_reloads))
    handle_reload(frame)
end

-- Called by ammo.lua when a reload window opens for a unit.
-- Registers the per-tick callback on first call; subsequent calls just add entries.
function S.on_reload_start(unit_id, round_key, until_frame)
    if not S.enabled then return end
    log("on_reload_start: unit=%d round_key=%s until_frame=%d",
        unit_id, round_key, until_frame)
    S.active_reloads[round_key] = { unit_id = unit_id, until_frame = until_frame }
    if not S.reload_tick_active then
        repeatUtil.scheduleEvery(CALLBACK_ID, 1, "ticks", reload_tick)
        S.reload_tick_active = true
    end
end

-- Separate 10-tick handler for the prone system, which does not need to run
-- every tick and would otherwise contribute to 1-tick scheduler saturation.
local function tick_prone()
    if not S.enabled then return end
    handle_prone(df.global.cur_year_tick)
end

-- 2-tick handler for cover-advance. No-ops when cover.lua is not loaded.
local function tick_advance()
    if not S.enabled then return end
    if not (_G.__cover and _G.__cover.score_at) then return end
    handle_cover_advance()
end

---------------------------------------------------------------------------
-- ENABLE / DISABLE / STATUS
---------------------------------------------------------------------------

local function enable()
    if S.enabled then
        print("[maneuver] Already enabled")
        return
    end
    S.enabled            = true
    S.nudge_state        = {}
    S.prone_units        = {}
    S.prone_check_timers = {}
    S.advance_state      = {}
    S.active_reloads     = {}
    S.reload_tick_active = false
    repeatUtil.cancel(CALLBACK_ID)  -- ensure clean slate
    repeatUtil.scheduleEvery(CALLBACK_ID_PRONE, 10, "ticks", tick_prone)
    repeatUtil.scheduleEvery(CALLBACK_ID_ADVANCE, 2, "ticks", tick_advance)
    refresh_ranged_carriers()
    eventful.enableEvent(eventful.eventType.INVENTORY_CHANGE, 5)
    eventful.onInventoryChange[CALLBACK_ID] = on_inventory_change_maneuver
    repeatUtil.scheduleEvery(CALLBACK_ID_RANGED_RESCAN, 100, "ticks", function()
        if S.enabled then refresh_ranged_carriers() end
    end)
    print("[maneuver] Enabled")
end

local function disable()
    if not S.enabled then
        print("[maneuver] Already disabled")
        return
    end
    -- Stand up any units we've set prone before shutting down
    for unit_id in pairs(S.prone_units) do
        local unit = df.unit.find(unit_id)
        if unit then pcall(function() unit.flags1.on_ground = false end) end
    end
    S.enabled            = false
    S.nudge_state        = {}
    S.prone_units        = {}
    S.prone_check_timers = {}
    S.advance_state      = {}
    S.active_reloads     = {}
    S.reload_tick_active = false
    eventful.onInventoryChange[CALLBACK_ID] = nil
    repeatUtil.cancel(CALLBACK_ID)
    repeatUtil.cancel(CALLBACK_ID_PRONE)
    repeatUtil.cancel(CALLBACK_ID_ADVANCE)
    repeatUtil.cancel(CALLBACK_ID_RANGED_RESCAN)
    S.ranged_carriers = {}
    _G.__nff_blocked = nil
    print("[maneuver] Disabled")
end

local function status()
    local nudge_count, reload_count, prone_count, advance_count = 0, 0, 0, 0
    for _ in pairs(S.nudge_state)    do nudge_count   = nudge_count   + 1 end
    for _ in pairs(S.prone_units)    do prone_count   = prone_count   + 1 end
    for _ in pairs(S.advance_state)  do advance_count = advance_count + 1 end
    for _ in pairs(S.active_reloads) do reload_count  = reload_count  + 1 end
    print(("[maneuver] Status: %s | Nudge-tracked: %d | Prone: %d | Advance-tracked: %d | Active reloads: %d | reload_tick=%s"):format(
        S.enabled and "ENABLED" or "DISABLED",
        nudge_count, prone_count, advance_count, reload_count,
        tostring(S.reload_tick_active)))
    local frame, ytick = -1, -1
    pcall(function() frame = df.global.world.frame_counter; ytick = df.global.cur_year_tick end)
    print(("[maneuver] frame_counter=%d  cur_year_tick=%d  DEBUG=%s"):format(
        frame, ytick, tostring(S.DEBUG)))
    probe_api()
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
    if S.DEBUG then
        S.DEBUG = false
        close_log()
        print("[maneuver] Debug logging OFF")
    else
        S.DEBUG = true
        open_log()
        probe_api()
        print("[maneuver] Debug logging ON -> maneuver_debug.txt")
    end
else
    print("[maneuver] Usage: maneuver [enable|disable|status|debug]")
end
