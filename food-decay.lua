-- food-decay.lua

local repeatUtil = require("repeat-util")

local CALLBACK_ID = "food-decay"

-- (higher lasts longer).
local CATEGORY_CONFIG = {
    MEAT         = { enabled = true, durability = 1 },  
    FISH         = { enabled = true, durability = 1 },
    FISH_RAW     = { enabled = true, durability = 1 },
    EGG          = { enabled = true, durability = 1 },
    FOOD         = { enabled = true, durability = 2 },  
    PLANT        = { enabled = true, durability = 2 },
    PLANT_GROWTH = { enabled = true, durability = 2 },
    CHEESE       = { enabled = true, durability = 2 },
    VERMIN       = { enabled = true, durability = 1 },
}

local FOOD_SUBTYPE_DURABILITY = {
    ITEM_FOOD_SMALL1  = 4, 
    ITEM_FOOD_SMALL2  = 4,  
    ITEM_FOOD_SMALL3  = 4,  
    ITEM_FOOD_SMALL4  = 4, 
    ITEM_FOOD_SMALL5  = 2, 
    ITEM_FOOD_SMALL6  = 3, 
    ITEM_FOOD_SMALL7  = 2, 
    ITEM_FOOD_MED1 = 4, 
    ITEM_FOOD_MED2 = 4,  
    ITEM_FOOD_MED3 = 4,  
    ITEM_FOOD_MED4 = 4, 
    ITEM_FOOD_MED5 = 3,
    ITEM_FOOD_MED6 = 2,
    ITEM_FOOD_MED7 = 2,
    ITEM_FOOD_LARGE1  = 4, 
    ITEM_FOOD_LARGE2  = 4, 
    ITEM_FOOD_LARGE3  = 4, 
    ITEM_FOOD_LARGE4  = 4,  
    ITEM_FOOD_LARGE5  = 2,  
    ITEM_FOOD_LARGE6  = 2,  
    ITEM_FOOD_LARGE7  = 2,  
    ITEM_FOOD_LARGE8  = 2, 
    ITEM_FOOD_LARGE9  = 2, 
}

-- Fallback durability 
local FOOD_DEFAULT_DURABILITY = 2

local STORAGE_MULTIPLIERS = {
    stockpile = 2,   -- 2x longer 
    container = 4,   -- 4x longer
}

local BASE_THRESHOLD = 7   -- days per wear level at durability=1, no storage bonus
local CHECK_INTERVAL = 1200 -- ticks between checks 

-- Test mode for rapid testing
local TEST_MODE = false
local TEST_THRESHOLD = 2   -- really fast rotting

---------------------------------------------------------------------------
-- CORE LOGIC
---------------------------------------------------------------------------

local enabled = false

-- Returns ID for food types
local function get_food_subtype_id(item)
    local defs = df.global.world.raws.itemdefs.food
    if defs and item.subtype >= 0 and item.subtype < #defs then
        return defs[item.subtype].id
    end
    return nil
end

-- Returns "container", "stockpile", or nil.
-- "container"  = item is inside container in a stockpile.
-- "stockpile"  = item is no container in a stockpile.
-- nil          = item is not in container, vanilla handles
local function get_storage_type(item)
    local container = dfhack.items.getContainer(item)
    if container then
        if dfhack.items.getHolderBuilding(container) then
            return "container"
        end
        return nil
    end
    if dfhack.items.getHolderBuilding(item) then
        return "stockpile"
    end
    return nil
end

local function process_food()
    local removed = 0
    for category_name, cfg in pairs(CATEGORY_CONFIG) do
        if cfg.enabled then
            local item_vector = df.global.world.items.other[category_name]
            if item_vector then
                for i = #item_vector - 1, 0, -1 do
                    local item = item_vector[i]
                    if item and not item.flags.garbage_collect then
                        local storage = get_storage_type(item)
                        if storage then
                            item.wear_timer = item.wear_timer + 1

                            local durability
                            if category_name == "FOOD" then
                                local subtype_id = get_food_subtype_id(item)
                                durability = (subtype_id and FOOD_SUBTYPE_DURABILITY[subtype_id])
                                             or FOOD_DEFAULT_DURABILITY
                            else
                                durability = cfg.durability
                            end

                            local threshold = TEST_MODE and TEST_THRESHOLD
                                or BASE_THRESHOLD * durability * STORAGE_MULTIPLIERS[storage]

                            if item.wear_timer >= threshold then
                                item.wear_timer = 0
                                item.wear = item.wear + 1

                                if item.wear > 3 then
                                    local desc = dfhack.items.getDescription(item, 0)
                                    dfhack.items.remove(item)
                                    removed = removed + 1
                                    print(("[food-decay] %s has rotted away (%s, %s)"):format(
                                        desc, category_name, storage))
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    if removed > 0 then
        print(("[food-decay] %d item(s) rotted away this cycle"):format(removed))
    end
end

---------------------------------------------------------------------------
-- ENABLE / DISABLE / STATUS
---------------------------------------------------------------------------

local function enable()
    if enabled then
        print("[food-decay] Already enabled")
        return
    end
    repeatUtil.scheduleEvery(CALLBACK_ID, CHECK_INTERVAL, "ticks", process_food)
    enabled = true
    if TEST_MODE then
        print("[food-decay] Enabled - *** TEST MODE *** all food decays rapidly")
    else
        print("[food-decay] Enabled - stockpiled food will now decay over time")
    end
end

local function disable()
    if not enabled then
        print("[food-decay] Already disabled")
        return
    end
    repeatUtil.cancel(CALLBACK_ID)
    enabled = false
    print("[food-decay] Disabled")
end

local function status()
    print(("[food-decay] Status: %s"):format(enabled and "ENABLED" or "DISABLED"))
    if TEST_MODE then
        print(("[food-decay] *** TEST MODE ON *** threshold = %d cycles (full rot = %d days)"):format(
            TEST_THRESHOLD, TEST_THRESHOLD * 4))
    end
    print(("[food-decay] BASE_THRESHOLD = %d days per wear level"):format(BASE_THRESHOLD))
    print(("[food-decay] CHECK_INTERVAL = %d ticks"):format(CHECK_INTERVAL))
    print("[food-decay]")
    print("[food-decay] Days to full rot (4 wear levels):")
    print("[food-decay]   Category       Stockpile    Container")
    print("[food-decay]   -------------- ------------ ------------")
    for name, cfg in pairs(CATEGORY_CONFIG) do
        if cfg.enabled then
            if name == "FOOD" then
                -- Print per-subtype rows for FOOD
                local sorted_keys = {}
                for k in pairs(FOOD_SUBTYPE_DURABILITY) do
                    table.insert(sorted_keys, k)
                end
                table.sort(sorted_keys)
                for _, subtype_id in ipairs(sorted_keys) do
                    local dur = FOOD_SUBTYPE_DURABILITY[subtype_id]
                    local sp_days = 4 * BASE_THRESHOLD * dur * STORAGE_MULTIPLIERS.stockpile
                    local ct_days = 4 * BASE_THRESHOLD * dur * STORAGE_MULTIPLIERS.container
                    print(("[food-decay]   %-14s %-12s %-12s"):format(
                        subtype_id,
                        tostring(sp_days) .. " days",
                        tostring(ct_days) .. " days"))
                end
                -- Show the fallback line
                local fb_sp = 4 * BASE_THRESHOLD * FOOD_DEFAULT_DURABILITY * STORAGE_MULTIPLIERS.stockpile
                local fb_ct = 4 * BASE_THRESHOLD * FOOD_DEFAULT_DURABILITY * STORAGE_MULTIPLIERS.container
                print(("[food-decay]   %-14s %-12s %-12s"):format(
                    "FOOD (other)",
                    tostring(fb_sp) .. " days",
                    tostring(fb_ct) .. " days"))
            else
                local sp_days  = 4 * BASE_THRESHOLD * cfg.durability * STORAGE_MULTIPLIERS.stockpile
                local ct_days  = 4 * BASE_THRESHOLD * cfg.durability * STORAGE_MULTIPLIERS.container
                print(("[food-decay]   %-14s %-12s %-12s"):format(
                    name,
                    tostring(sp_days) .. " days",
                    tostring(ct_days) .. " days"))
            end
        end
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
    print("[food-decay] Usage: food-decay [enable|disable|status]")
end
