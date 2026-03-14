--@ module = true
-- config_gun.lua
-- Single source of truth for all per-weapon and per-ammo configuration.
-- Engine scripts (ammo.lua, shotgun.lua, explode.lua, flamethrower.lua,
-- targeting.lua) load this via dfhack.reqscript("config_gun") and consume
-- the pre-built derived lookup tables.
--
-- To add new equipment, edit only this file:
--   New gun      → add entry to WEAPONS
--   New magazine → add entry to AMMO with capacity/bullet/reload fields
--   New explosive projectile → add entry to AMMO with explode_effect
--   New gas agent → add entry to GAS_EFFECTS + AMMO entries pointing to it

---------------------------------------------------------------------------
-- AMMO TABLE
-- One entry per ammo token. Only include fields that apply to that item.
--
-- Container fields (ammo.lua):
--   capacity           (int)    rounds per container
--   bullet             (string) projectile ammo ID spawned per shot
--   reload_fort        (int)    fortress/arena reload ticks (nil = default 200)
--   reload_adv         (int)    adventure reload ticks (nil = default 50)
--   is_shotgun         (bool)   single-shot shell behavior in ammo.lua
--   suppress_reload_msg (bool)  suppress "Reloading!" message on exhaustion
-- Spread fields (ammo.lua / shotgun.lua):
--   spread = { pellet="ITEM_AMMO_...", count=N, cone_tan=F }
-- Explosion fields (explode.lua) on the PROJECTILE entry:
--   explode_effect     (string) effect name key into GAS_EFFECTS or a named effect
-- Targeting fields (targeting.lua):
--   aoe_radius         (int)    blast radius in Chebyshev tiles
--   anti_armor         (bool)   penetrator round, seek ARMORED targets
-- Multi-barrel slug (shotgun.lua) on the PROJECTILE entry:
--   multibarrel_slug   (bool)   fires one copy per barrel from a multi-barrel weapon
---------------------------------------------------------------------------

-- feels crazy to have a class where every field is optional.  but it's used to init other tables.
---@class (exact) ammo_table
---@field capacity? integer         # rounds per container
---@field bullet? string            # projectile ammo ID spawned per shot
---@field reload_fort? integer      # fortress/arena reload ticks (nil = default 200)
---@field reload_adv? integer       # adventure reload ticks (nil = default 50)
---@field is_shotgun? boolean       # single-shot shell behavior in ammo.lua
---@field suppress_reload_msg? boolean # suppress "Reloading!" message on exhaustion
---@field spread? { pellet: string, count: integer, cone_tan: number, }
---@field explode_effect? string    # effect name key into GAS_EFFECTS or a named effect
---@field aoe_radius? integer       # blast radius in Chebyshev tiles
---@field anti_armor? boolean       # penetrator round, seek ARMORED targets
---@field multibarrel_slug? boolean # fires one copy per barrel from a multi-barrel weapon
---@field bullet_mat_override? string   # the material used when the bullet item is spawned by launch_bullet.

---@type { [string]: ammo_table }
local AMMO = {
    ---------------------------------------------------------------------------
    -- AMR CARTRIDGES (anti-materiel rifle)
    ---------------------------------------------------------------------------
    ITEM_AMMO_CARTRIDGE_AM   = { capacity=1, bullet="ITEM_AMMO_BULLET_AM", reload_fort=300, reload_adv=100, anti_armor=true },
    ITEM_AMMO_CARTRIDGE_AM_2 = { capacity=2, bullet="ITEM_AMMO_BULLET_AM", reload_fort=300, reload_adv=100, anti_armor=true },
    ITEM_AMMO_CARTRIDGE_AM_3 = { capacity=3, bullet="ITEM_AMMO_BULLET_AM", reload_fort=300, reload_adv=100, anti_armor=true },

    ---------------------------------------------------------------------------
    -- BOX MAGAZINES (small/medium/large)
    ---------------------------------------------------------------------------
    ITEM_AMMO_MAGAZINE_SMALL_3  = { capacity=3,  bullet="ITEM_AMMO_BULLET_SMALL"  },
    ITEM_AMMO_MAGAZINE_MEDIUM_3 = { capacity=3,  bullet="ITEM_AMMO_BULLET_MEDIUM" },
    ITEM_AMMO_MAGAZINE_LARGE_3  = { capacity=3,  bullet="ITEM_AMMO_BULLET_LARGE"  },
    ITEM_AMMO_MAGAZINE_SMALL_4  = { capacity=4,  bullet="ITEM_AMMO_BULLET_SMALL"  },
    ITEM_AMMO_MAGAZINE_MEDIUM_4 = { capacity=4,  bullet="ITEM_AMMO_BULLET_MEDIUM" },
    ITEM_AMMO_MAGAZINE_LARGE_4  = { capacity=4,  bullet="ITEM_AMMO_BULLET_LARGE"  },
    ITEM_AMMO_MAGAZINE_SMALL_5  = { capacity=5,  bullet="ITEM_AMMO_BULLET_SMALL"  },
    ITEM_AMMO_MAGAZINE_MEDIUM_5 = { capacity=5,  bullet="ITEM_AMMO_BULLET_MEDIUM" },
    ITEM_AMMO_MAGAZINE_LARGE_5  = { capacity=5,  bullet="ITEM_AMMO_BULLET_LARGE"  },
    ITEM_AMMO_MAGAZINE_SMALL_6  = { capacity=6,  bullet="ITEM_AMMO_BULLET_SMALL"  },
    ITEM_AMMO_MAGAZINE_MEDIUM_6 = { capacity=6,  bullet="ITEM_AMMO_BULLET_MEDIUM" },
    ITEM_AMMO_MAGAZINE_LARGE_6  = { capacity=6,  bullet="ITEM_AMMO_BULLET_LARGE"  },

    ---------------------------------------------------------------------------
    -- CYLINDERS (revolver)
    ---------------------------------------------------------------------------
    ITEM_AMMO_CYLINDER_MEDIUM_4 = { capacity=4, bullet="ITEM_AMMO_BULLET_MEDIUM" },
    ITEM_AMMO_CYLINDER_LARGE_4  = { capacity=4, bullet="ITEM_AMMO_BULLET_LARGE"  },
    ITEM_AMMO_CYLINDER_MEDIUM_5 = { capacity=5, bullet="ITEM_AMMO_BULLET_MEDIUM" },
    ITEM_AMMO_CYLINDER_LARGE_5  = { capacity=5, bullet="ITEM_AMMO_BULLET_LARGE"  },
    ITEM_AMMO_CYLINDER_MEDIUM_6 = { capacity=6, bullet="ITEM_AMMO_BULLET_MEDIUM" },
    ITEM_AMMO_CYLINDER_LARGE_6  = { capacity=6, bullet="ITEM_AMMO_BULLET_LARGE"  },

    ---------------------------------------------------------------------------
    -- BELTS (small/medium/large)
    ---------------------------------------------------------------------------
    ITEM_AMMO_BELT_SMALL_10  = { capacity=10, bullet="ITEM_AMMO_BULLET_SMALL",  reload_fort=200, reload_adv=100 },
    ITEM_AMMO_BELT_MEDIUM_10 = { capacity=10, bullet="ITEM_AMMO_BULLET_MEDIUM", reload_fort=300, reload_adv=100 },
    ITEM_AMMO_BELT_LARGE_10  = { capacity=10, bullet="ITEM_AMMO_BULLET_LARGE",  reload_fort=300, reload_adv=100 },
    ITEM_AMMO_BELT_SMALL_20  = { capacity=20, bullet="ITEM_AMMO_BULLET_SMALL",  reload_fort=200, reload_adv=100 },
    ITEM_AMMO_BELT_MEDIUM_20 = { capacity=20, bullet="ITEM_AMMO_BULLET_MEDIUM", reload_fort=300, reload_adv=100 },
    ITEM_AMMO_BELT_LARGE_20  = { capacity=20, bullet="ITEM_AMMO_BULLET_LARGE",  reload_fort=300, reload_adv=100 },
    ITEM_AMMO_BELT_SMALL_30  = { capacity=30, bullet="ITEM_AMMO_BULLET_SMALL",  reload_fort=200, reload_adv=100 },
    ITEM_AMMO_BELT_MEDIUM_30 = { capacity=30, bullet="ITEM_AMMO_BULLET_MEDIUM", reload_fort=300, reload_adv=100 },
    ITEM_AMMO_BELT_LARGE_30  = { capacity=30, bullet="ITEM_AMMO_BULLET_LARGE",  reload_fort=300, reload_adv=100 },

    ---------------------------------------------------------------------------
    -- DRUMS (small/medium/large)
    ---------------------------------------------------------------------------
    ITEM_AMMO_DRUM_SMALL_10  = { capacity=10, bullet="ITEM_AMMO_BULLET_SMALL",  reload_fort=200, reload_adv=100 },
    ITEM_AMMO_DRUM_MEDIUM_10 = { capacity=10, bullet="ITEM_AMMO_BULLET_MEDIUM", reload_fort=300, reload_adv=100 },
    ITEM_AMMO_DRUM_LARGE_10  = { capacity=10, bullet="ITEM_AMMO_BULLET_LARGE",  reload_fort=300, reload_adv=100 },
    ITEM_AMMO_DRUM_SMALL_20  = { capacity=20, bullet="ITEM_AMMO_BULLET_SMALL",  reload_fort=200, reload_adv=100 },
    ITEM_AMMO_DRUM_MEDIUM_20 = { capacity=20, bullet="ITEM_AMMO_BULLET_MEDIUM", reload_fort=300, reload_adv=100 },
    ITEM_AMMO_DRUM_LARGE_20  = { capacity=20, bullet="ITEM_AMMO_BULLET_LARGE",  reload_fort=300, reload_adv=100 },
    ITEM_AMMO_DRUM_SMALL_30  = { capacity=30, bullet="ITEM_AMMO_BULLET_SMALL",  reload_fort=200, reload_adv=100 },
    ITEM_AMMO_DRUM_MEDIUM_30 = { capacity=30, bullet="ITEM_AMMO_BULLET_MEDIUM", reload_fort=300, reload_adv=100 },
    ITEM_AMMO_DRUM_LARGE_30  = { capacity=30, bullet="ITEM_AMMO_BULLET_LARGE",  reload_fort=300, reload_adv=100 },

    ---------------------------------------------------------------------------
    -- AMMO BOX
    ---------------------------------------------------------------------------
    ITEM_AMMO_BOX_LARGE_100 = { capacity=100, bullet="ITEM_AMMO_BULLET_LARGE" },

    ---------------------------------------------------------------------------
    -- SHOTGUN SHELLS (single-shot, handled by ammo.lua)
    ---------------------------------------------------------------------------
    ITEM_AMMO_SHOTGUN_SHOT      = { capacity=1, is_shotgun=true,
                                    spread={ pellet="ITEM_AMMO_PELLET", count=10, cone_tan=0.268 } },
    ITEM_AMMO_SHOTGUN_FLECHETTE = { capacity=1, is_shotgun=true,
                                    spread={ pellet="ITEM_AMMO_DART",   count=10, cone_tan=0.268 } },
    ITEM_AMMO_SHOTGUN_SLUG      = { capacity=1, bullet="ITEM_AMMO_SLUG", is_shotgun=true },

    ---------------------------------------------------------------------------
    -- ARTILLERY CARTRIDGES — LIGHT (containers; bullet = the flying shell)
    ---------------------------------------------------------------------------
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_GAS_NERVE   = { capacity=1, bullet="ITEM_AMMO_SHELL_LIGHT_GAS_NERVE",   reload_fort=400, reload_adv=200, aoe_radius=4 },
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_GAS_BLISTER = { capacity=1, bullet="ITEM_AMMO_SHELL_LIGHT_GAS_BLISTER", reload_fort=400, reload_adv=200, aoe_radius=4 },
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_GAS_CHOKE   = { capacity=1, bullet="ITEM_AMMO_SHELL_LIGHT_GAS_CHOKE",   reload_fort=400, reload_adv=200, aoe_radius=4 },
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_GAS_BLOOD   = { capacity=1, bullet="ITEM_AMMO_SHELL_LIGHT_GAS_BLOOD",   reload_fort=400, reload_adv=200, aoe_radius=4 },
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_GAS_TEAR    = { capacity=1, bullet="ITEM_AMMO_SHELL_LIGHT_GAS_TEAR",    reload_fort=400, reload_adv=200, aoe_radius=4 },
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_EXPLOSIVE   = { capacity=1, bullet="ITEM_AMMO_SHELL_LIGHT_EXPLOSIVE",   reload_fort=400, reload_adv=200, aoe_radius=4 },
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_SHRAPNEL    = { capacity=1, bullet="ITEM_AMMO_SHELL_LIGHT_SHRAPNEL",    reload_fort=400, reload_adv=200, aoe_radius=4 },
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_ANTIARMOR   = { capacity=1, bullet="ITEM_AMMO_SHELL_LIGHT_ANTIARMOR",   reload_fort=400, reload_adv=200, anti_armor=true },
    -- Canister: spreads pellets directly (no separate bullet projectile)
    ITEM_AMMO_SHELL_CARTRIDGE_LIGHT_CANISTER    = { capacity=1, is_shotgun=true, reload_fort=400, reload_adv=200,
                                                     spread={ pellet="ITEM_AMMO_PELLET", count=30, cone_tan=0.577 } },

    ---------------------------------------------------------------------------
    -- ARTILLERY CARTRIDGES — HEAVY
    ---------------------------------------------------------------------------
    ITEM_AMMO_SHELL_CARTRIDGE_HEAVY_EXPLOSIVE = { capacity=1, bullet="ITEM_AMMO_SHELL_HEAVY_EXPLOSIVE", reload_fort=400, reload_adv=300, aoe_radius=8 },
    ITEM_AMMO_SHELL_CARTRIDGE_HEAVY_SHRAPNEL  = { capacity=1, bullet="ITEM_AMMO_SHELL_HEAVY_SHRAPNEL",  reload_fort=400, reload_adv=300, aoe_radius=8 },
    ITEM_AMMO_SHELL_CARTRIDGE_HEAVY_ANTIARMOR = { capacity=1, bullet="ITEM_AMMO_SHELL_HEAVY_ANTIARMOR", reload_fort=400, reload_adv=300, anti_armor=true },
    -- Canister: spreads pellets directly
    ITEM_AMMO_SHELL_CARTRIDGE_HEAVY_CANISTER  = { capacity=1, is_shotgun=true, reload_fort=400, reload_adv=300,
                                                   spread={ pellet="ITEM_AMMO_PELLET", count=100, cone_tan=0.577 } },

    ---------------------------------------------------------------------------
    -- ARTILLERY SHELL PROJECTILES (substituted by ammo.lua; trigger explode.lua)
    ---------------------------------------------------------------------------
    ITEM_AMMO_SHELL_LIGHT_GAS_NERVE   = { explode_effect="gas_nerve"         },
    ITEM_AMMO_SHELL_LIGHT_GAS_BLISTER = { explode_effect="gas_blister"       },
    ITEM_AMMO_SHELL_LIGHT_GAS_CHOKE   = { explode_effect="gas_choke"         },
    ITEM_AMMO_SHELL_LIGHT_GAS_BLOOD   = { explode_effect="gas_blood"         },
    ITEM_AMMO_SHELL_LIGHT_GAS_TEAR    = { explode_effect="gas_tear"          },
    ITEM_AMMO_SHELL_LIGHT_EXPLOSIVE   = { explode_effect="concussive"        },
    ITEM_AMMO_SHELL_LIGHT_SHRAPNEL    = { explode_effect="shrapnel"          },
    ITEM_AMMO_SHELL_HEAVY_EXPLOSIVE   = { explode_effect="heavy_concussive"  },
    ITEM_AMMO_SHELL_HEAVY_SHRAPNEL    = { explode_effect="heavy_shrapnel"    },

    ---------------------------------------------------------------------------
    -- GRENADES — unprimed (containers held in quiver; bullet = flying grenade)
    ---------------------------------------------------------------------------
    ITEM_AMMO_GRENADE1_UNPRIMED = { capacity=1, bullet="ITEM_AMMO_GRENADE1", reload_fort=200, reload_adv=100 },
    ITEM_AMMO_GRENADE2_UNPRIMED = { capacity=1, bullet="ITEM_AMMO_GRENADE2", reload_fort=200, reload_adv=100 },
    ITEM_AMMO_GRENADE3_UNPRIMED = { capacity=1, bullet="ITEM_AMMO_GRENADE3", reload_fort=200, reload_adv=100 },
    ITEM_AMMO_GRENADE_GAS_NERVE_UNPRIMED   = { capacity=1, bullet="ITEM_AMMO_GRENADE_GAS_NERVE",   reload_fort=200, reload_adv=100 },
    ITEM_AMMO_GRENADE_GAS_BLISTER_UNPRIMED = { capacity=1, bullet="ITEM_AMMO_GRENADE_GAS_BLISTER", reload_fort=200, reload_adv=100 },
    ITEM_AMMO_GRENADE_GAS_CHOKE_UNPRIMED   = { capacity=1, bullet="ITEM_AMMO_GRENADE_GAS_CHOKE",   reload_fort=200, reload_adv=100 },
    ITEM_AMMO_GRENADE_GAS_BLOOD_UNPRIMED   = { capacity=1, bullet="ITEM_AMMO_GRENADE_GAS_BLOOD",   reload_fort=200, reload_adv=100 },
    ITEM_AMMO_GRENADE_GAS_TEAR_UNPRIMED    = { capacity=1, bullet="ITEM_AMMO_GRENADE_GAS_TEAR",    reload_fort=200, reload_adv=100 },

    ---------------------------------------------------------------------------
    -- GRENADE PROJECTILES (primed, flying; trigger explode.lua)
    -- aoe_radius here is used by targeting.lua when the action's ammo item
    -- is already the primed grenade (grenade launcher behavior).
    ---------------------------------------------------------------------------
    ITEM_AMMO_GRENADE1          = { explode_effect="concussive",      aoe_radius=4 },
    ITEM_AMMO_GRENADE2          = { explode_effect="shrapnel_small",  aoe_radius=4 },
    ITEM_AMMO_GRENADE3          = { explode_effect="incendiary_small", aoe_radius=4 },
    ITEM_AMMO_GRENADE_GAS_NERVE   = { explode_effect="gas_nerve",   aoe_radius=4 },
    ITEM_AMMO_GRENADE_GAS_BLISTER = { explode_effect="gas_blister", aoe_radius=4 },
    ITEM_AMMO_GRENADE_GAS_CHOKE   = { explode_effect="gas_choke",   aoe_radius=4 },
    ITEM_AMMO_GRENADE_GAS_BLOOD   = { explode_effect="gas_blood",   aoe_radius=4 },
    ITEM_AMMO_GRENADE_GAS_TEAR    = { explode_effect="gas_tear",    aoe_radius=4 },

    ---------------------------------------------------------------------------
    -- ROCKETS — unprimed (containers in quiver; bullet = flying rocket)
    ---------------------------------------------------------------------------
    ITEM_AMMO_ROCKET1_UNPRIMED = { capacity=1, bullet="ITEM_AMMO_ROCKET1", reload_fort=300, reload_adv=200 },
    ITEM_AMMO_ROCKET2_UNPRIMED = { capacity=1, bullet="ITEM_AMMO_ROCKET2", reload_fort=300, reload_adv=200, anti_armor=true },
    ITEM_AMMO_ROCKET3_UNPRIMED = { capacity=1, bullet="ITEM_AMMO_ROCKET3", reload_fort=300, reload_adv=200 },

    ---------------------------------------------------------------------------
    -- ROCKET PROJECTILES (flying; trigger explode.lua)
    -- multibarrel_slug: shotgun.lua fires one copy per barrel for multi-barrel launchers.
    ---------------------------------------------------------------------------
    ITEM_AMMO_ROCKET1 = { explode_effect="shrapnel",    aoe_radius=4, multibarrel_slug=true },
    ITEM_AMMO_ROCKET2 = { multibarrel_slug=true },
    ITEM_AMMO_ROCKET3 = { explode_effect="incendiary",  aoe_radius=4, multibarrel_slug=true },

    ---------------------------------------------------------------------------
    -- SECONDARY PROJECTILES
    ---------------------------------------------------------------------------
    ITEM_AMMO_SHRAPNEL = { explode_effect="shrapnel_hit" },

    ---------------------------------------------------------------------------
    -- FLAMETHROWER FUEL CELL
    -- Not an explosive (no explode_effect); aoe_radius is for targeting.lua only.
    ---------------------------------------------------------------------------
    ITEM_AMMO_FUEL_CELL = { aoe_radius=3 },

    ---------------------------------------------------------------------------
    -- BULLET PROJECTILE MATERIAL OVERRIDES
    -- These are not containers (no capacity); entries exist only to set the
    -- material used when the bullet item is spawned by launch_bullet.
    ---------------------------------------------------------------------------
    ITEM_AMMO_BULLET_SMALL  = { bullet_mat_override="INORGANIC:LEAD" },
    ITEM_AMMO_BULLET_MEDIUM = { bullet_mat_override="INORGANIC:LEAD" },
    ITEM_AMMO_BULLET_LARGE  = { bullet_mat_override="INORGANIC:LEAD" },
    ITEM_AMMO_PELLET        = { bullet_mat_override="INORGANIC:LEAD" },
    ITEM_AMMO_SLUG          = { bullet_mat_override="INORGANIC:LEAD" },
}

---------------------------------------------------------------------------
-- WEAPONS TABLE
-- One entry per weapon token. Only include fields that apply.
--
--   barrels         (int)    multi-barrel count (nil = 1)
--   flame_range     (int)    flamethrower jet length in tiles
--   targeting       (string) "spray" | "aoe" | "amr" | nil
--   no_hits_friends (bool)   bullets can only hit declared enemies
--   maneuver_tier   (string) "aggressive" | "heavy" | "direct_support" | "suppression" | "anti_armor"
--                            nil = "mobile" (default). Used by maneuver.lua for cover/movement AI.
--   cover_pen       (int)    degrees of cover ignored when this weapon fires at the player (cover.lua).
---------------------------------------------------------------------------
---@alias _targetting "spray" | "aoe" | "amr"

---@alias _maneuver_tier "aggressive" | "heavy" | "direct_support" | "suppression" | "anti_armor" | "mobile" | nil    # nil == "mobile"

-- again, feels crazy to have a class where every field is optional.
---@class (exact) weapons_table
---@field barrels? integer          # multi-barrel count (nil = 1)
---@field flame_range? integer      # flamethrower jet length in tiles
---@field targeting? _targetting
---@field no_hits_friends? boolean  # bullets can only hit declared enemies
---@field maneuver_tier? _maneuver_tier     # nil == "mobile"
---@field cover_pen? integer        # degrees of cover ignored when this weapon fires at the player (cover.lua).

---@type { [string]: weapons_table }
local WEAPONS = {
    ---------------------------------------------------------------------------
    -- MULTI-BARREL WEAPONS
    ---------------------------------------------------------------------------
    ITEM_WEAPON_GUNPOWDER_SHOTGUN_DOUBLEBARREL = { barrels=2 },
    ITEM_WEAPON_ROCKET2                        = { barrels=2, targeting="aoe", maneuver_tier="suppression" },
    ITEM_WEAPON_ROCKET3                        = { barrels=3, targeting="aoe", maneuver_tier="suppression" },
    ITEM_WEAPON_ROCKET4                        = { barrels=4, targeting="aoe", maneuver_tier="suppression" },
    ITEM_WEAPON_GUNPOWDER_AUTOCANNON_TWIN      = { barrels=2, targeting="aoe" },

    ---------------------------------------------------------------------------
    -- FLAMETHROWERS
    ---------------------------------------------------------------------------
    ITEM_WEAPON_FLAMETHROWER               = { flame_range=10, targeting="aoe", maneuver_tier="heavy" },
    ITEM_WEAPON_FLAMETHROWER_ASSAULT       = { flame_range=5,  targeting="aoe" },
    ITEM_WEAPON_FLAMETHROWER_SHOCK         = { flame_range=2 },
    ITEM_WEAPON_FLAMETHROWER_SHOCK_SWORD   = { flame_range=2 },
    ITEM_WEAPON_FLAMETHROWER_SHOCK_AXE     = { flame_range=2 },

    ---------------------------------------------------------------------------
    -- SPRAY WEAPONS (SMG / LMG / HMG / Minigun)
    ---------------------------------------------------------------------------
    ITEM_WEAPON_GUNPOWDER_SMG_BAYONET   = { targeting="spray" },
    ITEM_WEAPON_GUNPOWDER_SMG_AXE       = { targeting="spray" },
    ITEM_WEAPON_GUNPOWDER_SMG_FIRELANCE = { targeting="spray" },
    ITEM_WEAPON_GUNPOWDER_SMG_SCOPED    = { targeting="spray" },
    ITEM_WEAPON_GUNPOWDER_SMG_SHOCKPROD = { targeting="spray" },
    ITEM_WEAPON_GUNPOWDER_SMG_SILENCED  = { targeting="spray" },
    ITEM_WEAPON_GUNPOWDER_SMG_SWORD     = { targeting="spray" },
    ITEM_WEAPON_GUNPOWDER_LMG           = { targeting="spray", maneuver_tier="heavy" },
    ITEM_WEAPON_GUNPOWDER_LMG_SCOPED    = { targeting="spray", maneuver_tier="heavy" },
    ITEM_WEAPON_GUNPOWDER_LMG_SHOCKPROD = { targeting="spray", maneuver_tier="heavy" },
    ITEM_WEAPON_GUNPOWDER_HMG           = { targeting="spray", maneuver_tier="heavy" },
    ITEM_WEAPON_GUNPOWDER_MINIGUN       = { targeting="spray" },  -- mobile tier

    ---------------------------------------------------------------------------
    -- AOE WEAPONS (grenade launchers, single-barrel rockets, artillery, autocannon)
    ---------------------------------------------------------------------------
    ITEM_WEAPON_GRENADELAUNCHER       = { targeting="aoe" },
    ITEM_WEAPON_ROCKET1               = { targeting="aoe", maneuver_tier="suppression" },
    ITEM_WEAPON_ROCKET_GUIDED         = { targeting="aoe", maneuver_tier="suppression" },
    ITEM_WEAPON_ROCKET_RACK           = { targeting="aoe", maneuver_tier="suppression" },
    ITEM_WEAPON_GUNPOWDER_INFANTRYGUN = { targeting="aoe", maneuver_tier="direct_support" },
    ITEM_WEAPON_GUNPOWDER_ARTILLERY   = { targeting="aoe" },
    ITEM_WEAPON_GUNPOWDER_AUTOCANNON  = { targeting="aoe" },

    ---------------------------------------------------------------------------
    -- ANTI-MATERIEL RIFLE (AMR targeting)
    ---------------------------------------------------------------------------
    ITEM_WEAPON_GUNPOWDER_RIFLE_MATERIEL        = { targeting="amr", maneuver_tier="anti_armor", cover_pen=1 },
    ITEM_WEAPON_GUNPOWDER_RIFLE_MATERIEL_SCOPED = { targeting="amr", maneuver_tier="anti_armor", cover_pen=1 },

    ---------------------------------------------------------------------------
    -- PRECISE WEAPONS — bullets do NOT receive hits_friends=true
    ---------------------------------------------------------------------------
    -- Sniper rifles: heavy maneuver tier
    ITEM_WEAPON_GUNPOWDER_SNIPERRIFLE_BAYONET = { no_hits_friends=true, maneuver_tier="heavy", cover_pen=1 },
    ITEM_WEAPON_GUNPOWDER_SNIPERRIFLE_SCOPED  = { no_hits_friends=true, maneuver_tier="heavy", cover_pen=1 },
    ITEM_WEAPON_GUNPOWDER_SNIPERRIFLE_LASER   = { no_hits_friends=true, maneuver_tier="heavy", cover_pen=1 },
    -- Pistols: aggressive maneuver tier
    ITEM_WEAPON_GUNPOWDER_PISTOL_BAYONET      = { no_hits_friends=true, maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_PISTOL_SWORD        = { no_hits_friends=true, maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_PISTOL_AXE          = { no_hits_friends=true, maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_PISTOL_CAPTIVEBOLT  = { no_hits_friends=true, maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_PISTOL_FIRELANCE    = { no_hits_friends=true, maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_PISTOL_SCOPED       = { no_hits_friends=true, maneuver_tier="aggressive" },
    -- Handcannons: aggressive maneuver tier
    ITEM_WEAPON_GUNPOWDER_HANDCANNON_BAYONET  = { no_hits_friends=true, maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_HANDCANNON_SCOPED   = { no_hits_friends=true, maneuver_tier="aggressive" },
    -- Revolvers: aggressive maneuver tier
    ITEM_WEAPON_GUNPOWDER_REVOLVER_BAYONET     = { no_hits_friends=true, maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_REVOLVER_SWORD       = { no_hits_friends=true, maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_REVOLVER_AXE         = { no_hits_friends=true, maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_REVOLVER_FIRELANCE   = { no_hits_friends=true, maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_REVOLVER_CAPTIVEBOLT = { no_hits_friends=true, maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_REVOLVER_SCOPED      = { no_hits_friends=true, maneuver_tier="aggressive" },
    -- Magnum revolvers: aggressive maneuver tier
    ITEM_WEAPON_GUNPOWDER_MAGNUM_BAYONET = { no_hits_friends=true, maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_MAGNUM_SCOPED  = { no_hits_friends=true, maneuver_tier="aggressive" },

    ---------------------------------------------------------------------------
    -- SAWNOFFS — aggressive maneuver tier (CQB advance-and-fire behavior)
    -- No targeting or no_hits_friends override; these fire into crowds at close range.
    ---------------------------------------------------------------------------
    ITEM_WEAPON_GUNPOWDER_SAWNOFF_BAYONET     = { maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_SAWNOFF_SWORD       = { maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_SAWNOFF_AXE         = { maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_SAWNOFF_CAPTIVEBOLT = { maneuver_tier="aggressive" },
    ITEM_WEAPON_GUNPOWDER_SAWNOFF_FIRELANCE   = { maneuver_tier="aggressive" },
}

---------------------------------------------------------------------------
-- GAS_EFFECTS TABLE
-- Maps effect-name key → gas cloud properties for explode.lua.
--
--   material  (string) INORGANIC raw ID
--   color     (string) descriptor_color_standard.txt ID
--   syndrome  (string) syndrome syn_name
---------------------------------------------------------------------------

---@class (exact) gas_effects
---@field material string   # INORGANIC raw ID
---@field color string      # descriptor_color_standard.txt ID
---@field syndrome string   # syndrome syn_name

---@type { [string]: gas_effects }
local GAS_EFFECTS = {
    gas_nerve   = { material="GAS_NERVE",   color="WHITE",         syndrome="nerve gas poisoning"           },
    gas_blister = { material="GAS_BLISTER", color="BLACK",  	   syndrome="necrotic gas exposure"       },
    gas_choke   = { material="GAS_CHOKE",   color="GREEN",         syndrome="choking gas poisoning"             },
    gas_blood   = { material="GAS_BLOOD",   color="RED",           syndrome="exsanguinating gas poisoning"  },
    gas_tear    = { material="GAS_TEAR",    color="YELLOW",        syndrome="tear gas irritation"           },
}

---------------------------------------------------------------------------
-- BUILD DERIVED LOOKUP TABLES
-- Engine scripts consume these directly via local aliases.
---------------------------------------------------------------------------

local M = {}
M.AMMO        = AMMO
M.WEAPONS     = WEAPONS
M.GAS_EFFECTS = GAS_EFFECTS

-- ammo.lua tables
-- TODO consider making these read-only tables so other scripts can't clobber them.
---@type { [string]: string }       # matinfo token string. ex: "INORGANIC:LEAD"
M.BULLET_MATERIAL_OVERRIDE = {}  -- bullet ammo ID → matinfo token string
---@type { [string]: integer }      # rounds per container
M.MAGAZINE_CAPACITY        = {}
---@type { [string]: string }       # projectile ammo ID spawned per shot
M.BULLET_FOR_MAGAZINE      = {}
---@type { [string]: integer }      # fortress/arena reload ticks (nil = default 200)
M.RELOAD_PENALTY_TICKS     = {}
---@type { [string]: integer }      # adventure reload ticks (nil = default 50)
M.RELOAD_PENALTY_TICKS_ADV = {}
---@type { [string]: { pellet: string, count: integer, cone_tan: number, } }
M.SHELL_CONFIG             = {}
---@type { [string]: true }         # single-shot shell behavior in ammo.lua
M.SHOTGUN_SHELL_TYPES      = {}
---@type { [string]: true }         # suppress "Reloading!" message on exhaustion
M.SUPPRESS_RELOAD_MESSAGE  = {}
---@type { [string]: true }         # bullets can only hit declared enemies
M.NO_HITS_FRIENDS_WEAPONS  = {}
---@type { [string]: integer }      # multi-barrel count
M.MULTIBARREL_WEAPONS      = {}

-- shotgun.lua tables
---@type { [string]: true }         # skip in shotgun.lua
M.AMMO_LUA_SHELLS  = {}   -- any ammo with capacity → skip in shotgun.lua
---@type { [string]: { pellet: string, count: integer, cone_tan: number, } }
M.SHOTGUN_CONFIG   = {}   -- same data as SHELL_CONFIG
---@type { [string]: true }         # fires one copy per barrel from a multi-barrel weapon
M.MULTIBARREL_SLUG = {}

-- explode.lua table
---@type { [string]: string }       # effect name key into GAS_EFFECTS or a named effect
M.EFFECT_MAP = {}

-- flamethrower.lua table
---@type { [string]: integer }      # flamethrower jet length in tiles
M.WEAPON_RANGES = {}

-- targeting.lua tables
---@type { [string]: true }
M.SPRAY_WEAPONS   = {}
---@type { [string]: true }
M.AOE_WEAPONS     = {}
---@type { [string]: integer }      # blast radius in Chebyshev tiles
M.AOE_AMMO_RADIUS = {}
---@type { [string]: true }         # penetrator round, seek ARMORED targets
M.ANTI_ARMOR_AMMO = {}
---@type { [string]: true }
M.AMR_WEAPONS     = {}

-- maneuver.lua tables (derived from weapon.maneuver_tier; "mobile" is the nil/default)
---@type { [string]: true }
M.AGGRESSIVE_WEAPONS     = {}
---@type { [string]: true }
M.HEAVY_WEAPONS          = {}
---@type { [string]: true }
M.DIRECT_SUPPORT_WEAPONS = {}
---@type { [string]: true }
M.SUPPRESSION_WEAPONS    = {}
-- Note: anti_armor tier is identical to AMR_WEAPONS (targeting="amr"); no separate table needed.

-- cover.lua table
---@type { [string]: integer }      # degrees of cover ignored when this weapon fires
M.COVER_PEN_WEAPONS = {}  -- weapon_id → degrees of cover ignored when this weapon fires

---@type string, ammo_table
for id, a in pairs(AMMO) do
    if a.capacity           then M.MAGAZINE_CAPACITY[id]        = a.capacity        end
    if a.bullet             then M.BULLET_FOR_MAGAZINE[id]      = a.bullet          end
    if a.reload_fort        then M.RELOAD_PENALTY_TICKS[id]     = a.reload_fort     end
    if a.reload_adv         then M.RELOAD_PENALTY_TICKS_ADV[id] = a.reload_adv      end
    if a.spread             then
        M.SHELL_CONFIG[id]   = a.spread
        M.SHOTGUN_CONFIG[id] = a.spread
    end
    if a.is_shotgun         then M.SHOTGUN_SHELL_TYPES[id]      = true              end
    if a.suppress_reload_msg then M.SUPPRESS_RELOAD_MESSAGE[id] = true              end
    if a.capacity           then M.AMMO_LUA_SHELLS[id]          = true              end
    if a.multibarrel_slug   then M.MULTIBARREL_SLUG[id]         = true              end
    if a.explode_effect     then M.EFFECT_MAP[id]               = a.explode_effect  end
    if a.aoe_radius         then M.AOE_AMMO_RADIUS[id]          = a.aoe_radius      end
    if a.anti_armor         then M.ANTI_ARMOR_AMMO[id]          = true              end
    if a.bullet_mat_override then M.BULLET_MATERIAL_OVERRIDE[id] = a.bullet_mat_override end
end

for id, w in pairs(WEAPONS) do
    if w.barrels            then M.MULTIBARREL_WEAPONS[id]      = w.barrels         end
    if w.flame_range        then M.WEAPON_RANGES[id]            = w.flame_range     end
    if w.no_hits_friends    then M.NO_HITS_FRIENDS_WEAPONS[id]  = true              end
    if w.targeting == "spray" then M.SPRAY_WEAPONS[id]          = true              end
    if w.targeting == "aoe"   then M.AOE_WEAPONS[id]            = true              end
    if w.targeting == "amr"   then M.AMR_WEAPONS[id]            = true              end
    if w.maneuver_tier == "aggressive"     then M.AGGRESSIVE_WEAPONS[id]     = true end
    if w.maneuver_tier == "heavy"          then M.HEAVY_WEAPONS[id]           = true end
    if w.maneuver_tier == "direct_support" then M.DIRECT_SUPPORT_WEAPONS[id]  = true end
    if w.maneuver_tier == "suppression"    then M.SUPPRESSION_WEAPONS[id]     = true end
    if w.cover_pen                         then M.COVER_PEN_WEAPONS[id]       = w.cover_pen end
end

M._loaded = true   -- sentinel: guards in engine scripts check this to detect stale cache
_G.__GunConfig = M -- publish globally so engine scripts can read without reqscript

return M
