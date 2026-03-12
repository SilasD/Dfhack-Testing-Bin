-- no-friendly-fire.lua
-- Prevents NPC units from firing explosive weapons when friendly units are
-- within blast radius of the target position.
--
-- eventful.onInventoryChange maintains a set of NPC units carrying explosive
-- ammo. Each tick, only those units have their pending ShootRangedWeapon
-- actions checked and pruned. A slow fallback rescan runs every 1000 ticks.
--
-- Player exemption:
--   - Adventure mode PC is always exempt.
--   - Fortress citizens are exempt by default (fire at will).
--   - If a RADIO_TOWER workshop is present on the map, fortress citizens
--     are also subject to the restriction (checked once per month).

local repeatUtil = require("repeat-util")
local eventful   = require("plugins.eventful")

local CALLBACK_ID         = "no-friendly-fire"
local CALLBACK_ID_MONTHLY = "no-friendly-fire:monthly"
local CALLBACK_ID_RESCAN  = "no-friendly-fire:rescan"

local enabled = false

---------------------------------------------------------------------------
-- CONFIG
---------------------------------------------------------------------------

-- Ammo subtypes with area-of-effect on impact (mirrors explode.lua).
local EXPLOSIVE_AMMO = {
    ITEM_AMMO_GRENADE1  = true,
    ITEM_AMMO_GRENADE2  = true,
    ITEM_AMMO_GRENADE3  = true,
    -- Gas grenades (primed, fired versions — substituted from unprimed by ammo.lua)
    ITEM_AMMO_GRENADE_GAS_NERVE   = true,
    ITEM_AMMO_GRENADE_GAS_BLISTER = true,
    ITEM_AMMO_GRENADE_GAS_CHOKE   = true,
    ITEM_AMMO_GRENADE_GAS_BLOOD   = true,
    ITEM_AMMO_GRENADE_GAS_TEAR    = true,
    ITEM_AMMO_ROCKET1   = true,
    ITEM_AMMO_ROCKET3   = true,
    ITEM_AMMO_FUEL_CELL = true,
    -- Artillery shell cartridges (citizens restricted only when Artillery Center active)
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_GAS_NERVE   = true,
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_GAS_BLISTER = true,
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_GAS_CHOKE   = true,
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_GAS_BLOOD   = true,
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_GAS_TEAR    = true,
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_EXPLOSIVE = true,
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_SHRAPNEL  = true,
    ITEM_AMMO_SHELL_CARTRIDGE_HEAVY_EXPLOSIVE = true,
    ITEM_AMMO_SHELL_CARTRIDGE_HEAVY_SHRAPNEL  = true,
}

-- Shotgun shell types that spray a cone of pellets (mirrors shotgun.lua config).
-- Value is cone_tan = tan(half-angle): the cone half-width at range R is R * cone_tan.
local SHOTGUN_AMMO = {
    ITEM_AMMO_SHOTGUN_SHOT      = 0.268,   -- 15° half-angle
    ITEM_AMMO_SHOTGUN_FLECHETTE = 0.268,
    -- Artillery canister cartridges
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_CANISTER = 0.577,
    ITEM_AMMO_SHELL_CARTRIDGE_HEAVY_CANISTER = 0.577,
}

-- Chebyshev radius to check for friendly units around the target position.
local BLAST_RADIUS       = 4
local HEAVY_BLAST_RADIUS = 8   -- doubled for heavy artillery HE/shrapnel

-- Extra tiles beyond BLAST_RADIUS within which the shooter is considered
-- at risk from their own blast. 1 = also blocked when adjacent to blast edge.
local SELF_BLAST_BUFFER = 1

-- Heavy artillery types that use HEAVY_BLAST_RADIUS instead of BLAST_RADIUS.
local HEAVY_BLAST_AMMO = {
    ITEM_AMMO_SHELL_CARTRIDGE_HEAVY_EXPLOSIVE = true,
    ITEM_AMMO_SHELL_CARTRIDGE_HEAVY_SHRAPNEL  = true,
}

-- Conservative max jet length for flamethrower line checks (matches heavy flamethrower).
local FLAMETHROWER_RANGE = 10

-- How often (ticks) to do a full carrier rescan as a fallback (event-driven
-- onInventoryChange handles normal add/remove; this catches arena units placed
-- after map load, where the inventory event does not fire on placement).
local RESCAN_INTERVAL = 100

-- Minimum DISCIPLINE skill level an NPC must have for friendly-fire
-- safeguards to apply to it.  0 so all soldiers observe discipline regardless
-- of skill — even untrained recruits should not shoot through their comrades.
-- 0 = Dabbling, 1 = Novice, 2 = Adequate, ...
local MIN_NPC_DISCIPLINE = 0

-- Regular bullet ammo (from magazine, belt, drum, or single-shot weapons) that
-- triggers a line-of-fire check: the shot is blocked when an ally lies squarely
-- on the direct path between shooter and target.
local LINE_OF_FIRE_AMMO = {
    ITEM_AMMO_CARTRIDGE_AM              = true,
    ITEM_AMMO_CARTRIDGE_AM_2            = true,
    ITEM_AMMO_CARTRIDGE_AM_3            = true,
    ITEM_AMMO_MAGAZINE_SMALL_3          = true,
    ITEM_AMMO_MAGAZINE_MEDIUM_3         = true,
    ITEM_AMMO_MAGAZINE_LARGE_3          = true,
    ITEM_AMMO_MAGAZINE_SMALL_4          = true,
    ITEM_AMMO_MAGAZINE_MEDIUM_4         = true,
    ITEM_AMMO_MAGAZINE_LARGE_4          = true,
    ITEM_AMMO_MAGAZINE_SMALL_5          = true,
    ITEM_AMMO_MAGAZINE_MEDIUM_5         = true,
    ITEM_AMMO_MAGAZINE_LARGE_5          = true,
    ITEM_AMMO_MAGAZINE_SMALL_6          = true,
    ITEM_AMMO_MAGAZINE_MEDIUM_6         = true,
    ITEM_AMMO_MAGAZINE_LARGE_6          = true,
    ITEM_AMMO_BELT_SMALL_10             = true,
    ITEM_AMMO_BELT_MEDIUM_10            = true,
    ITEM_AMMO_BELT_LARGE_10             = true,
    ITEM_AMMO_BELT_SMALL_20             = true,
    ITEM_AMMO_BELT_MEDIUM_20            = true,
    ITEM_AMMO_BELT_LARGE_20             = true,
    ITEM_AMMO_BELT_SMALL_30             = true,
    ITEM_AMMO_BELT_MEDIUM_30            = true,
    ITEM_AMMO_BELT_LARGE_30             = true,
    ITEM_AMMO_DRUM_SMALL_10             = true,
    ITEM_AMMO_DRUM_MEDIUM_10            = true,
    ITEM_AMMO_DRUM_LARGE_10             = true,
    ITEM_AMMO_DRUM_SMALL_20             = true,
    ITEM_AMMO_DRUM_MEDIUM_20            = true,
    ITEM_AMMO_DRUM_LARGE_20             = true,
    ITEM_AMMO_DRUM_SMALL_30             = true,
    ITEM_AMMO_DRUM_MEDIUM_30            = true,
    ITEM_AMMO_DRUM_LARGE_30             = true,
    ITEM_AMMO_BOX_LARGE_100             = true,
    ITEM_AMMO_SHOTGUN_SLUG              = true,   -- single slug: point weapon, no spread
    -- AP artillery shells: single penetrator, no area effect
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_ANTIARMOR = true,
    ITEM_AMMO_SHELL_CARTRIDGE_HEAVY_ANTIARMOR = true,
}

-- Weapons whose bullets are precise enough that line-of-fire blocking does NOT
-- apply.  Mirrors ammo.lua's NO_HITS_FRIENDS_WEAPONS: snipers, pistols, revolvers.
local SAFE_LOF_WEAPONS = {
    ITEM_WEAPON_GUNPOWDER_SNIPERRIFLE_BAYONET  = true,
    ITEM_WEAPON_GUNPOWDER_SNIPERRIFLE_SCOPED   = true,
    ITEM_WEAPON_GUNPOWDER_SNIPERRIFLE_LASER    = true,
    ITEM_WEAPON_GUNPOWDER_PISTOL_BAYONET       = true,
    ITEM_WEAPON_GUNPOWDER_PISTOL_SWORD         = true,
    ITEM_WEAPON_GUNPOWDER_PISTOL_AXE           = true,
    ITEM_WEAPON_GUNPOWDER_PISTOL_CAPTIVEBOLT   = true,
    ITEM_WEAPON_GUNPOWDER_PISTOL_FIRELANCE     = true,
    ITEM_WEAPON_GUNPOWDER_PISTOL_SCOPED        = true,
    ITEM_WEAPON_GUNPOWDER_HANDCANNON_BAYONET   = true,
    ITEM_WEAPON_GUNPOWDER_HANDCANNON_SCOPED    = true,
    ITEM_WEAPON_GUNPOWDER_REVOLVER_BAYONET     = true,
    ITEM_WEAPON_GUNPOWDER_REVOLVER_SWORD       = true,
    ITEM_WEAPON_GUNPOWDER_REVOLVER_AXE         = true,
    ITEM_WEAPON_GUNPOWDER_REVOLVER_FIRELANCE   = true,
    ITEM_WEAPON_GUNPOWDER_REVOLVER_CAPTIVEBOLT = true,
    ITEM_WEAPON_GUNPOWDER_REVOLVER_SCOPED      = true,
    ITEM_WEAPON_GUNPOWDER_MAGNUM_BAYONET       = true,
    ITEM_WEAPON_GUNPOWDER_MAGNUM_SCOPED        = true,
}

-- Max perpendicular distance (tiles) from the shot centreline for the
-- line-of-fire ally check.  0.5 catches units squarely on the path.
local LOF_PERP_TOLERANCE = 0.5

-- Ammo subtypes that enforce friendly-fire discipline for ALL units
-- (citizens included) regardless of whether an Artillery Center is built.
-- Shotgun and flamethrower go here; shells/grenades/rockets go in
-- EXPLOSIVE_AMMO and only restrict citizens when an Artillery Center exists.
local ALWAYS_CITIZEN_RESTRICT = {
    ITEM_AMMO_SHOTGUN_SHOT      = true,
    ITEM_AMMO_SHOTGUN_FLECHETTE = true,
    ITEM_AMMO_FUEL_CELL         = true,   -- flamethrower
    -- Artillery canister (wide cone, always restricted like SHELL4)
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_CANISTER = true,
    ITEM_AMMO_SHELL_CARTRIDGE_HEAVY_CANISTER = true,
}

---------------------------------------------------------------------------
-- STATE
---------------------------------------------------------------------------

-- unit_id -> true for every NPC (or restricted citizen) carrying explosive ammo.
local explosive_carriers = {}

-- True when a RADIO_TOWER workshop exists on the map; citizens are then
-- subject to the same friendly-fire restrictions as NPCs.
local player_restricted = false

---------------------------------------------------------------------------
-- HELPERS
---------------------------------------------------------------------------

local function get_ammo_subtype_id(item)
    local ok, id = pcall(function()
        return dfhack.items.getSubtypeDef(
            df.item_type.AMMO, item:getSubtype()).id
    end)
    return ok and id or nil
end

-- Returns true if unit_b is an ally of unit_a (i.e. unit_a would not want
-- to harm unit_b with area fire).  Uses three independent checks so that
-- cross-civ adventure companions (same squad) and foreign-civ fortress
-- mercenaries (both citizens) are protected, while bandits, necromancers,
-- and other non-affiliated units are not.
-- Returns true if `u` is in the adventurer's party: either IS the adventurer,
-- or carries a UNIT_FOLLOWSUNIT general ref pointing at the adventurer.
local function is_adv_party_member(u, adv_id)
    if u.id == adv_id then return true end
    local ok, result = pcall(function()
        for _, ref in ipairs(u.general_refs) do
            local ok2, t = pcall(function() return ref:getType() end)
            if ok2 and tostring(t) == "UNIT_FOLLOWSUNIT" and ref.unit_id == adv_id then
                return true
            end
        end
        return false
    end)
    return ok and result
end

local function are_allies(unit_a, unit_b)
    if unit_a.id == unit_b.id then return false end
    -- Same non-wildcard civilization
    if unit_a.civ_id ~= -1 and unit_a.civ_id == unit_b.civ_id then return true end
    -- Same military squad (covers cross-civ adventure mode companions)
    if unit_a.military.squad_id ~= -1 and unit_a.military.squad_id == unit_b.military.squad_id then return true end
    -- Both are fortress citizens (covers foreign-civ mercenaries in fortress mode)
    if dfhack.units.isCitizen(unit_a) and dfhack.units.isCitizen(unit_b) then return true end
    -- Adventure mode: adventurer and all companions are allies of each other.
    -- Companions hold a UNIT_FOLLOWSUNIT ref pointing at the adventurer.
    local adv = dfhack.world.getAdventurer()
    if adv and is_adv_party_member(unit_a, adv.id) and is_adv_party_member(unit_b, adv.id) then
        return true
    end
    return false
end

local function unit_carries_restricted_ammo(unit)
    for _, inv_item in ipairs(unit.inventory) do
        local item = inv_item.item
        if item:getType() == df.item_type.AMMO then
            local sub_id = get_ammo_subtype_id(item)
            if sub_id and (EXPLOSIVE_AMMO[sub_id] or SHOTGUN_AMMO[sub_id] or LINE_OF_FIRE_AMMO[sub_id]) then
                return true
            end
        end
    end
    return false
end

-- Checks whether any same-civ unit lies within 1 tile of the line segment
-- from the shooter to the target, up to FLAMETHROWER_RANGE tiles out.
-- Used for FUEL_CELL ammo, where the danger zone is the jet path, not a
-- radius around the target.
local function has_friendly_in_jet(shooter, tx, ty, tz)
    local sx, sy, sz = shooter.pos.x, shooter.pos.y, shooter.pos.z
    local dx = tx - sx
    local dy = ty - sy
    local dist = math.sqrt(dx * dx + dy * dy)
    if dist < 0.5 then return false end

    local nx = dx / dist
    local ny = dy / dist
    local jet_len = math.min(dist, FLAMETHROWER_RANGE)

    for _, u in ipairs(df.global.world.units.active) do
        if are_allies(shooter, u) then
            if math.abs(u.pos.z - sz) <= 1 then
                local ux = u.pos.x - sx
                local uy = u.pos.y - sy
                -- How far along the jet direction this unit projects.
                local along = ux * nx + uy * ny
                -- Only consider units actually inside the jet arc (skip
                -- the shooter's tile and the 1-tile buffer by requiring along >= 2).
                if along >= 2 and along <= jet_len then
                    -- Perpendicular distance from the jet centreline.
                    local perp = math.abs(ux * ny - uy * nx)
                    if perp <= 1.0 then
                        return true
                    end
                end
            end
        end
    end
    return false
end

local function has_friendly_in_blast(shooter, tx, ty, tz, radius)
    radius = radius or BLAST_RADIUS
    for _, u in ipairs(df.global.world.units.active) do
        if are_allies(shooter, u) then
            if math.abs(u.pos.z - tz) <= 1 then
                local dist = math.max(
                    math.abs(u.pos.x - tx),
                    math.abs(u.pos.y - ty))
                if dist <= radius then
                    return true
                end
            end
        end
    end
    return false
end

-- Returns true if the shooter's own position is within or adjacent to
-- the blast radius of the target position.
local function is_self_in_blast(unit, tx, ty, tz, radius)
    if math.abs(unit.pos.z - tz) > 1 then return false end
    local dist = math.max(
        math.abs(unit.pos.x - tx),
        math.abs(unit.pos.y - ty))
    return dist <= radius + SELF_BLAST_BUFFER
end

-- Returns true if any same-civ unit lies inside the shotgun cone from shooter
-- to target.  The cone half-width at distance D along the shot axis is D * cone_tan,
-- matching the spread geometry in shotgun.lua.  A 0.5-tile buffer is added so
-- units on the edge of the spread are still caught.
local function has_friendly_in_cone(shooter, tx, ty, tz, cone_tan)
    local sx, sy, sz = shooter.pos.x, shooter.pos.y, shooter.pos.z
    local dx = tx - sx
    local dy = ty - sy
    local dist = math.sqrt(dx * dx + dy * dy)
    if dist < 0.5 then return false end

    local nx = dx / dist  -- unit direction vector
    local ny = dy / dist

    for _, u in ipairs(df.global.world.units.active) do
        if are_allies(shooter, u) then
            if math.abs(u.pos.z - sz) <= 1 then
                local ux = u.pos.x - sx
                local uy = u.pos.y - sy
                -- Component of (unit - shooter) along the shot direction
                local along = ux * nx + uy * ny
                -- Must be between 2 tiles out (skip adjacent allies) and the target
                if along >= 2 and along <= dist + 1 then
                    -- Perpendicular distance from the shot centreline
                    local perp = math.abs(ux * ny - uy * nx)
                    -- Cone half-width at this range, plus a 0.5-tile margin
                    local half_width = along * cone_tan + 0.5
                    if perp <= half_width then
                        return true
                    end
                end
            end
        end
    end
    return false
end

-- Returns the raw weapon ID string of the ranged weapon in a unit's inventory,
-- or nil if none found.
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
                if ok and wid then
                    result = wid
                    return
                end
            end
        end
    end)
    return result
end

-- Checks whether any allied unit lies within LOF_PERP_TOLERANCE tiles of the
-- straight line from the shooter to the target, between 2 tiles out and the
-- target distance.  Used for regular bullet weapons (non-area-effect).
local function has_friendly_in_line(shooter, tx, ty, tz)
    local sx, sy, sz = shooter.pos.x, shooter.pos.y, shooter.pos.z
    local dx = tx - sx
    local dy = ty - sy
    local dist = math.sqrt(dx * dx + dy * dy)
    if dist < 0.5 then return false end
    local nx = dx / dist
    local ny = dy / dist
    for _, u in ipairs(df.global.world.units.active) do
        if are_allies(shooter, u) then
            if math.abs(u.pos.z - sz) <= 1 then
                local ux = u.pos.x - sx
                local uy = u.pos.y - sy
                local along = ux * nx + uy * ny
                if along >= 2 and along <= dist then
                    local perp = math.abs(ux * ny - uy * nx)
                    if perp <= LOF_PERP_TOLERANCE then
                        return true
                    end
                end
            end
        end
    end
    return false
end

---------------------------------------------------------------------------
-- MONTHLY: RADIO TOWER SCAN
---------------------------------------------------------------------------

local function check_radio_tower()
    if not enabled then return end

    local found = false
    for _, b in ipairs(df.global.world.buildings.all) do
        if b:getType() ~= df.building_type.Workshop then goto continue end
        pcall(function()
            local def = df.global.world.raws.buildings.workshops[b.custom_type]
            if def and def.id == "ARTILLERY_CENTER" then
                found = true
            end
        end)
        if found then break end
        ::continue::
    end

    if found ~= player_restricted then
        player_restricted = found
        if found then
            print("[no-friendly-fire] Artillery Center online — fortress citizens now observe fire discipline")
        else
            print("[no-friendly-fire] Artillery Center offline — fortress citizens free to fire at will")
        end
        -- Immediately rebuild the carrier set so citizen inclusion
        -- reflects the new restriction state.
        refresh_carriers()
    end
end

---------------------------------------------------------------------------
-- CARRIER REFRESH (full scan — called on enable and as slow fallback)
---------------------------------------------------------------------------

local function refresh_carriers()
    explosive_carriers = {}
    local adv = dfhack.world.getAdventurer()
    for _, unit in ipairs(df.global.world.units.active) do
        if adv and adv.id == unit.id then goto continue end

        if dfhack.units.isCitizen(unit) then
            -- Include citizen if they carry always-enforce ammo (shotgun/flamethrower),
            -- OR Artillery Center is active and they carry any restricted ammo.
            for _, inv_item in ipairs(unit.inventory) do
                local item = inv_item.item
                if item:getType() ~= df.item_type.AMMO then goto next_item end
                local sub_id = get_ammo_subtype_id(item)
                if sub_id then
                    if ALWAYS_CITIZEN_RESTRICT[sub_id] or LINE_OF_FIRE_AMMO[sub_id] then
                        explosive_carriers[unit.id] = true
                        break
                    elseif player_restricted and
                           (EXPLOSIVE_AMMO[sub_id] or SHOTGUN_AMMO[sub_id]) then
                        explosive_carriers[unit.id] = true
                        break
                    end
                end
                ::next_item::
            end
        else
            -- NPC: must meet discipline threshold, then carry restricted ammo.
            local disc = dfhack.units.getEffectiveSkill(unit, df.job_skill.DISCIPLINE)
            if disc >= MIN_NPC_DISCIPLINE and unit_carries_restricted_ammo(unit) then
                explosive_carriers[unit.id] = true
            end
        end
        ::continue::
    end
end

---------------------------------------------------------------------------
-- INVENTORY CHANGE HANDLER (event-driven carrier maintenance)
-- Fired by eventful.onInventoryChange when any unit's inventory changes.
-- Re-evaluates only the affected unit, keeping explosive_carriers current
-- without a periodic full scan.
---------------------------------------------------------------------------

local function on_inventory_change(unit_id, item_id, old_equip, new_equip)
    if not enabled then return end
    local unit = df.unit.find(unit_id)
    if not unit then
        explosive_carriers[unit_id] = nil
        return
    end
    local adv = dfhack.world.getAdventurer()
    if adv and adv.id == unit.id then return end

    local should_be = false
    if dfhack.units.isCitizen(unit) then
        for _, inv_item in ipairs(unit.inventory) do
            local item = inv_item.item
            if item:getType() ~= df.item_type.AMMO then goto next_item end
            local sub_id = get_ammo_subtype_id(item)
            if sub_id then
                if ALWAYS_CITIZEN_RESTRICT[sub_id] or LINE_OF_FIRE_AMMO[sub_id] then
                    should_be = true; break
                elseif player_restricted and
                       (EXPLOSIVE_AMMO[sub_id] or SHOTGUN_AMMO[sub_id]) then
                    should_be = true; break
                end
            end
            ::next_item::
        end
    else
        local disc = dfhack.units.getEffectiveSkill(unit, df.job_skill.DISCIPLINE)
        if disc >= MIN_NPC_DISCIPLINE and unit_carries_restricted_ammo(unit) then
            should_be = true
        end
    end

    if should_be then
        explosive_carriers[unit_id] = true
    else
        explosive_carriers[unit_id] = nil
    end
end

-- Slow fallback: full rescan every RESCAN_INTERVAL ticks to catch any desync.
local function rescan_carriers()
    if not enabled then return end
    refresh_carriers()
end

---------------------------------------------------------------------------
-- TICK HANDLER
-- Runs every tick only to intercept pending ShootRangedWeapon actions.
-- Carrier set is maintained by onInventoryChange (event-driven).
---------------------------------------------------------------------------

local function check_carriers()
    if not enabled then return end

    for unit_id in pairs(explosive_carriers) do
        local unit = df.unit.find(unit_id)
        if not unit then
            explosive_carriers[unit_id] = nil
            goto continue
        end

        for i = #unit.actions - 1, 0, -1 do
            local action = unit.actions[i]
            if action.type ~= df.unit_action_type.ShootRangedWeapon then
                goto next_action
            end

            pcall(function()
                local d = action.data.shootrangedweapon
                local ammo = df.item.find(d.ammo_itid)
                if not ammo then return end

                local sub_id = get_ammo_subtype_id(ammo)
                if not sub_id then return end

                local dangerous
                local self_blast = false
                if sub_id == "ITEM_AMMO_FUEL_CELL" then
                    dangerous = has_friendly_in_jet(
                        unit, d.target_lx, d.target_ly, d.target_lz)
                elseif SHOTGUN_AMMO[sub_id] then
                    dangerous = has_friendly_in_cone(
                        unit, d.target_lx, d.target_ly, d.target_lz,
                        SHOTGUN_AMMO[sub_id])
                    if _G.__nff_debug then
                        dfhack.print(("[no-friendly-fire] cone check: unit=%d %s target=(%d,%d,%d) dangerous=%s\n"):format(
                            unit.id, sub_id, d.target_lx, d.target_ly, d.target_lz, tostring(dangerous)))
                    end
                elseif EXPLOSIVE_AMMO[sub_id] then
                    -- Citizens are only restricted for artillery-type explosives when an
                    -- Artillery Center is active. (Shotgun/flamethrower are always restricted
                    -- because those sub_ids are in ALWAYS_CITIZEN_RESTRICT and never reach here.)
                    if dfhack.units.isCitizen(unit) and not player_restricted then return end
                    -- Cache intended target so explode.lua can fire effects at the correct
                    -- position even when the projectile completes its flight in a single tick.
                    if not _G.__nff_pending_targets then _G.__nff_pending_targets = {} end
                    _G.__nff_pending_targets[unit.id] = { x = d.target_lx, y = d.target_ly, z = d.target_lz }
                    if _G.__nff_debug then
                        dfhack.print(("[no-friendly-fire] cache: unit=%d %s target=(%d,%d,%d)\n"):format(
                            unit.id, sub_id, d.target_lx, d.target_ly, d.target_lz))
                    end
                    local blast_r = HEAVY_BLAST_AMMO[sub_id] and HEAVY_BLAST_RADIUS or BLAST_RADIUS
                    if is_self_in_blast(unit, d.target_lx, d.target_ly, d.target_lz, blast_r) then
                        dangerous  = true
                        self_blast = true
                    else
                        dangerous = has_friendly_in_blast(
                            unit, d.target_lx, d.target_ly, d.target_lz, blast_r)
                    end
                    -- Also block if an ally lies squarely on the direct flight path.
                    -- A projectile can intercept an ally en route to the blast target.
                    if not dangerous then
                        dangerous = has_friendly_in_line(
                            unit, d.target_lx, d.target_ly, d.target_lz)
                    end
                elseif LINE_OF_FIRE_AMMO[sub_id] then
                    -- Regular bullet: block only if the weapon is not "safe" (sniper/pistol)
                    -- and an ally is squarely on the shot centreline.
                    local weapon_id = get_unit_weapon_id(unit)
                    if weapon_id and SAFE_LOF_WEAPONS[weapon_id] then return end
                    dangerous = has_friendly_in_line(
                        unit, d.target_lx, d.target_ly, d.target_lz)
                else
                    return  -- not a restricted ammo type
                end

                if dangerous then
                    unit.actions:erase(i)
                    if self_blast then
                        if _G.__maneuver and _G.__maneuver.on_self_blast_retreat then
                            _G.__maneuver.on_self_blast_retreat(unit.id, {
                                tx = d.target_lx, ty = d.target_ly, tz = d.target_lz,
                                frame = df.global.world.frame_counter,
                            })
                        end
                    else
                        if _G.__maneuver and _G.__maneuver.on_blocked_shot then
                            _G.__maneuver.on_blocked_shot(unit.id, {
                                tx = d.target_lx, ty = d.target_ly, tz = d.target_lz,
                                frame = df.global.world.frame_counter,
                            })
                        end
                    end
                end
            end)

            ::next_action::
        end

        ::continue::
    end
end

---------------------------------------------------------------------------
-- ENABLE / DISABLE / STATUS
---------------------------------------------------------------------------

local function enable()
    if enabled then
        print("[no-friendly-fire] Already enabled")
        return
    end
    enabled = true
    explosive_carriers = {}
    player_restricted = false
    refresh_carriers()  -- initial build; events maintain it thereafter
    eventful.enableEvent(eventful.eventType.INVENTORY_CHANGE, 5)
    eventful.onInventoryChange[CALLBACK_ID] = on_inventory_change
    repeatUtil.scheduleEvery(CALLBACK_ID, 1, "ticks", check_carriers)
    repeatUtil.scheduleEvery(CALLBACK_ID_MONTHLY, 1, "months", check_radio_tower)
    repeatUtil.scheduleEvery(CALLBACK_ID_RESCAN, RESCAN_INTERVAL, "ticks", rescan_carriers)
    print("[no-friendly-fire] Enabled")
end

local function disable()
    if not enabled then
        print("[no-friendly-fire] Already disabled")
        return
    end
    enabled = false
    explosive_carriers = {}
    player_restricted = false
    eventful.onInventoryChange[CALLBACK_ID] = nil
    repeatUtil.cancel(CALLBACK_ID)
    repeatUtil.cancel(CALLBACK_ID_MONTHLY)
    repeatUtil.cancel(CALLBACK_ID_RESCAN)
    print("[no-friendly-fire] Disabled")
end

local function status()
    local count = 0
    for _ in pairs(explosive_carriers) do count = count + 1 end
    print(("[no-friendly-fire] Status: %s | Artillery Center: %s | Min NPC discipline: %d | Tracked carriers: %d"):format(
        enabled and "ENABLED" or "DISABLED",
        player_restricted and "YES (citizens restricted for explosives)" or "NO",
        MIN_NPC_DISCIPLINE,
        count))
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
    _G.__nff_debug = not _G.__nff_debug
    print(("[no-friendly-fire] Debug %s"):format(_G.__nff_debug and "ON" or "OFF"))
else
    print("[no-friendly-fire] Usage: no-friendly-fire [enable|disable|status|debug]")
end
