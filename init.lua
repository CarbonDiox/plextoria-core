local http = minetest.request_http_api()

if not http then
    minetest.log("error", "[plextoria_core] HTTP API unavailable - check secure.http_mods in minetest.conf")
    return
end

minetest.log("action", "[plextoria_core] Loaded successfully, HTTP API available")

-- ============================================================
-- Constants
-- ============================================================

local CORE_VERSION = "1.7.0"
minetest.settings:set("motd", "Welcome to Plextoria! Running core v" .. CORE_VERSION)

local API_SECRET  = "plex_int_KJ8mNqR2vX4wZpT6yHsA9bLcDgEuFj3k"
local API_HEADERS = {
    "Content-Type: application/json",
    "x-plextoria-secret: " .. API_SECRET,
}

local GAME_ID       = minetest.get_worldpath():match("([^/]+)$")
local WORLD_CREATOR = minetest.settings:get("world_creator")

local MOD_PATH      = minetest.get_modpath("plextoria_core")
local TEXTURES_PATH = MOD_PATH .. "/textures/"

-- Snapshot of skin files present at world startup. Minetest 5.4.1 freezes its
-- media set at boot (no dynamic_add_media until 5.5), so only skins that existed
-- when the world started can actually render. A skin file written to disk after
-- startup is on disk but invisible to the engine until the next world restart.
-- We snapshot the renderable set here, at mod load, and gate custom skins on it.
local startup_skins = {}
do
    local files = minetest.get_dir_list(TEXTURES_PATH, false)
    if files then
        for _, fname in ipairs(files) do
            if fname:match("^player_.+%.png$") then
                startup_skins[fname] = true
            end
        end
    end
    minetest.log("action", "[plextoria_core] Snapshotted " .. tostring(#(minetest.get_dir_list(TEXTURES_PATH, false) or {})) .. " texture files at startup")
end

-- World settings
local ENABLE_SPRINT      = minetest.settings:get("enable_sprint") ~= "false"
local SPRINT_SPEED       = 1.6
local ENABLE_FALL_DAMAGE = minetest.settings:get("enable_fall_damage") ~= "false"

-- ============================================================
-- Mod storage (persists data per world)
-- ============================================================

local mod_storage = minetest.get_mod_storage()

-- ============================================================
-- Spawn point (loaded from mod_storage on startup)
-- ============================================================

local world_spawn_pos = nil
local spawn_str = mod_storage:get_string("spawn_pos")
if spawn_str and spawn_str ~= "" then
    world_spawn_pos = minetest.parse_json(spawn_str)
    if world_spawn_pos then
        minetest.log("action", "[plextoria_core] Loaded spawn pos: " .. minetest.pos_to_string(world_spawn_pos))
    else
        minetest.log("warning", "[plextoria_core] spawn_pos in mod_storage was invalid JSON, ignoring")
    end
end

-- ============================================================
-- Privilege sets
-- ============================================================

local function get_all_privs()
    local privs = {}
    for priv, _ in pairs(minetest.registered_privileges) do
        privs[priv] = true
    end
    return privs
end

local MOD_PRIVS = {
    kick = true, ban = true, protection_bypass = true,
    teleport = true, bring = true, fly = true, noclip = true, fast = true,
    setspawn = true,
}

local JUNIOR_MOD_PRIVS = {
    kick = true, teleport = true, bring = true, fly = true, fast = true,
    setspawn = true,
}

local GUEST_PRIVS = {}

local CREATOR_EXTRA_PRIVS = {
    fly = true, fast = true, teleport = true, settime = true, setspawn = true,
    worldedit = true,
}

-- ============================================================
-- WorldEdit access control
-- Basic commands: anyone holding the worldedit priv (creator + admin).
-- Advanced commands: admin + any Builders Club tier (flat unlock).
-- RCE commands (/lua, /luatransform): denied to everyone, always.
-- ============================================================

local WORLDEDIT_ADVANCED_BADGES = {
    ["administrator"]            = true,
    ["builders-club"]            = true,
    ["turbo-builders-club"]      = true,
    ["outrageous-builders-club"] = true,
}

-- Commands gated behind WORLDEDIT_ADVANCED_BADGES (names without leading slash).
local WORLDEDIT_ADVANCED_COMMANDS = {
    "copy", "move", "stack", "stack2",
    "stretch", "transpose", "flip", "rotate", "orient", "spiral",
    "save", "allocate", "load", "restore",
    "mtschemcreate", "mtschemplace", "mtschemprob",
    "suppress", "highlight", "hide", "clearobjects",
}

-- Commands denied to absolutely everyone (server-side RCE).
local WORLDEDIT_DENIED_COMMANDS = {
    "lua", "luatransform",
}

-- Max region volume (in nodes) an advanced command may operate on, by tier.
local WORLDEDIT_VOLUME_CAP_BC    = 500000  -- Builders Club tiers + admin
local WORLDEDIT_VOLUME_CAP_BASIC = 100000  -- creator without Builders Club

-- Badges that grant access to /sethome and /home
local HOME_ELIGIBLE_BADGES = {
    ["turbo-builders-club"]      = true,
    ["outrageous-builders-club"] = true,
    ["administrator"]            = true,
    ["super-moderator"]          = true,
    ["moderator"]                = true,
    ["trainee"]                  = true,
}

-- ============================================================
-- Badge priority order (highest first)
-- Colors are now sourced from the API response, not hardcoded.
-- This list is used only for priority resolution.
-- ============================================================

local BADGE_PRIORITY = {
    "administrator",
    "super-moderator",
    "moderator",
    "trainee",
    "tester",
    "designer",
    "outrageous-builders-club",
    "turbo-builders-club",
    "builders-club",
}

local BADGE_LABELS = {
    ["administrator"]            = "[ADMIN]",
    ["super-moderator"]          = "[S.MOD]",
    ["moderator"]                = "[MOD]",
    ["trainee"]                  = "[TRAINEE]",
    ["tester"]                   = "[TESTER]",
    ["designer"]                 = "[DESIGNER]",
    ["outrageous-builders-club"] = "[OBC]",
    ["turbo-builders-club"]      = "[TBC]",
    ["builders-club"]            = "[BC]",
}

-- ============================================================
-- State
-- ============================================================

local player_sessions  = {}
local chat_hud_ids     = {}
local recent_messages  = {}
local player_sprinting = {}
local MAX_CHAT_LINES   = 6

-- ============================================================
-- Helpers
-- ============================================================

local function get_skin_texture(username)
    local fname = "player_" .. username .. ".png"
    -- Only return a custom skin if it was in the engine's startup media set.
    -- The file may exist on disk (orchestrator wrote it) but if it was not
    -- present at world boot, referencing it makes the engine fail the texture
    -- load and broadcast an error to every connected client. Falling back to
    -- the default skin (always in the startup set) avoids that. The real skin
    -- renders after the next world restart, when the snapshot includes it.
    if startup_skins[fname] then
        return fname
    end
    minetest.log("action", "[plextoria_core] Skin for " .. username .. " not in startup media set, using default until restart")
    return "plextoria_default_skin.png"
end

-- badges is now an array of {slug, color} tables.
-- Returns a set keyed by slug for easy lookup, and a color map.
local function parse_badges(badges)
    local slug_set   = {}
    local color_map  = {}
    for _, b in ipairs(badges) do
        slug_set[b.slug]  = true
        color_map[b.slug] = b.color
    end
    return slug_set, color_map
end

-- Convert a hex color string (#RRGGBB) to an integer.
local function hex_to_number(hex)
    hex = hex:gsub("#", "")
    return tonumber(hex, 16) or 0xFFFFFF
end

-- Convert an integer color to r,g,b components.
local function number_to_rgb(n)
    return math.floor(n / 0x10000) % 0x100,
           math.floor(n / 0x100)   % 0x100,
           n % 0x100
end

-- Returns true if the player's badges grant advanced WorldEdit access.
local function player_has_worldedit_advanced(name)
    local session = player_sessions[name]
    if not session then return false end
    local badges = session.badges or {}
    local slug_set, _ = parse_badges(badges)
    for slug, _ in pairs(WORLDEDIT_ADVANCED_BADGES) do
        if slug_set[slug] then return true end
    end
    return false
end

-- Returns the advanced-command volume cap (nodes) for this player.
local function worldedit_volume_cap(name)
    if player_has_worldedit_advanced(name) then
        return WORLDEDIT_VOLUME_CAP_BC
    end
    return WORLDEDIT_VOLUME_CAP_BASIC
end

local function get_privs_for_badges(badges)
    local slug_set, _ = parse_badges(badges)
    if slug_set["administrator"] or slug_set["super-moderator"] then
        return get_all_privs()
    elseif slug_set["moderator"] then
        return MOD_PRIVS
    elseif slug_set["trainee"] then
        return JUNIOR_MOD_PRIVS
    end
    return nil
end

-- Returns the highest-priority badge's label and color number,
-- using the color from the API response.
local function get_top_badge(badges)
    if not badges or #badges == 0 then return nil, nil end
    local slug_set, color_map = parse_badges(badges)
    for _, slug in ipairs(BADGE_PRIORITY) do
        if slug_set[slug] then
            local label  = BADGE_LABELS[slug]
            local number = hex_to_number(color_map[slug] or "#FFFFFF")
            return label, number
        end
    end
    return nil, nil
end

-- Returns colorized label string for native chat (uses escape codes).
local function get_badge_label(badges)
    if not badges or #badges == 0 then return nil end
    local slug_set, color_map = parse_badges(badges)
    for _, slug in ipairs(BADGE_PRIORITY) do
        if slug_set[slug] then
            local label = BADGE_LABELS[slug]
            return minetest.colorize(color_map[slug] or "#FFFFFF", label)
        end
    end
    return nil
end

-- Returns true if the player's badges grant home command access.
local function player_has_home_access(name)
    local session = player_sessions[name]
    if not session or session.isGuest then return false end
    local badges = session.badges or {}
    local slug_set, _ = parse_badges(badges)
    for slug, _ in pairs(HOME_ELIGIBLE_BADGES) do
        if slug_set[slug] then return true end
    end
    return false
end

-- ============================================================
-- HUD chat overlay
-- ============================================================

local function add_chat_hud(player)
    local name = player:get_player_name()
    chat_hud_ids[name] = {}
    player:hud_set_flags({ chat = false, tablist = false })
    for i = 1, MAX_CHAT_LINES do
        local id = player:hud_add({
            hud_elem_type = "text",
            position      = { x = 0, y = 1 },
            offset        = { x = 8, y = -60 - (i - 1) * 22 },
            text          = "",
            number        = 0xFFFFFF,
            size          = { x = 1.3 },
            alignment     = { x = 1, y = 0 },
            z_index       = 100,
        })
        chat_hud_ids[name][i] = id
    end
end

local function remove_chat_hud(player)
    local name = player:get_player_name()
    if not chat_hud_ids[name] then return end
    for _, id in ipairs(chat_hud_ids[name]) do
        player:hud_remove(id)
    end
    chat_hud_ids[name] = nil
end

local function update_chat_hud(player)
    local name = player:get_player_name()
    if not chat_hud_ids[name] then return end
    local count = #recent_messages
    for i = 1, MAX_CHAT_LINES do
        local msg_idx = count - (i - 1)
        if msg_idx >= 1 then
            local msg = recent_messages[msg_idx]
            player:hud_change(chat_hud_ids[name][i], "text",   msg.text)
            player:hud_change(chat_hud_ids[name][i], "number", msg.color)
        else
            player:hud_change(chat_hud_ids[name][i], "text",   "")
            player:hud_change(chat_hud_ids[name][i], "number", 0xFFFFFF)
        end
    end
end

local function update_all_chat_huds()
    for _, player in ipairs(minetest.get_connected_players()) do
        update_chat_hud(player)
    end
end

local function push_chat_message(text, color)
    table.insert(recent_messages, { text = text, color = color or 0xFFFFFF })
    if #recent_messages > MAX_CHAT_LINES then
        table.remove(recent_messages, 1)
    end
    update_all_chat_huds()
end

-- ============================================================
-- Fall damage suppression
-- ============================================================

minetest.register_on_player_hpchange(function(player, hp_change, reason)
    if not ENABLE_FALL_DAMAGE and reason and reason.type == "fall" then
        return 0
    end
    return hp_change
end, true)

-- ============================================================
-- Home/spawn commands
-- ============================================================

minetest.register_on_mods_loaded(function()
    local creative_mode = minetest.settings:get("creative_mode") == "true"
    if creative_mode then
        for name, def in pairs(minetest.registered_nodes) do
            if def.diggable ~= false then
                minetest.override_item(name, { dig_immediate = 3 })
            end
        end
        minetest.log("action", "[plextoria_core] Creative mode: all nodes set to instant dig")
    end
end)

minetest.register_on_mods_loaded(function()
    local function do_sethome(name)
        if not player_has_home_access(name) then
            return false, minetest.colorize("#FF6666", "You need Turbo Builders Club or higher to use /sethome.")
        end
        local player = minetest.get_player_by_name(name)
        if not player then
            return false, "Player not found."
        end
        local pos = player:get_pos()
        local home_data = minetest.write_json({ x = pos.x, y = pos.y, z = pos.z })
        mod_storage:set_string("home_" .. name, home_data)
        minetest.log("action", "[plextoria_core] Home set for " .. name .. " at " .. minetest.pos_to_string(pos))
        return true, minetest.colorize("#AAFFAA", "Home set at " .. minetest.pos_to_string(vector.round(pos)) .. ".")
    end

    local function do_home(name)
        if not player_has_home_access(name) then
            return false, minetest.colorize("#FF6666", "You need Turbo Builders Club or higher to use /home.")
        end
        local player = minetest.get_player_by_name(name)
        if not player then
            return false, "Player not found."
        end
        local home_str = mod_storage:get_string("home_" .. name)
        if not home_str or home_str == "" then
            return false, minetest.colorize("#FFAA66", "No home set. Use /sethome first.")
        end
        local pos = minetest.parse_json(home_str)
        if not pos then
            return false, minetest.colorize("#FF6666", "Home data corrupted. Please /sethome again.")
        end
        player:set_pos(pos)
        minetest.log("action", "[plextoria_core] " .. name .. " teleported home to " .. minetest.pos_to_string(pos))
        return true, minetest.colorize("#AAFFAA", "Teleported home.")
    end

    if minetest.chatcommands["sethome"] then
        minetest.override_chatcommand("sethome", {
            privs = {},
            description = "Set your home position (requires Turbo Builders Club or higher)",
            func = do_sethome,
        })
    else
        minetest.register_chatcommand("sethome", {
            privs = {},
            description = "Set your home position (requires Turbo Builders Club or higher)",
            func = do_sethome,
        })
    end

    if minetest.chatcommands["home"] then
        minetest.override_chatcommand("home", {
            privs = {},
            description = "Teleport to your home position (requires Turbo Builders Club or higher)",
            func = do_home,
        })
    else
        minetest.register_chatcommand("home", {
            privs = {},
            description = "Teleport to your home position (requires Turbo Builders Club or higher)",
            func = do_home,
        })
    end

    minetest.register_privilege("setspawn", {
        description = "Can set the world spawn point",
        give_to_singleplayer = false,
    })

    minetest.register_chatcommand("setspawn", {
        privs = { setspawn = true },
        description = "Set the world spawn point to your current position",
        func = function(name)
            local player = minetest.get_player_by_name(name)
            if not player then
                return false, "Player not found."
            end
            local pos = vector.round(player:get_pos())
            local pos_json = minetest.write_json({ x = pos.x, y = pos.y, z = pos.z })
            mod_storage:set_string("spawn_pos", pos_json)
            world_spawn_pos = pos
            minetest.log("action", "[plextoria_core] Spawn set by " .. name .. " at " .. minetest.pos_to_string(pos))
            return true, minetest.colorize("#AAFFAA", "World spawn set at " .. minetest.pos_to_string(pos) .. ".")
        end,
    })

    minetest.register_chatcommand("spawn", {
        privs = {},
        description = "Teleport to the world spawn point",
        func = function(name)
            if not world_spawn_pos then
                return false, minetest.colorize("#FFAA66", "No spawn point has been set for this world.")
            end
            local player = minetest.get_player_by_name(name)
            if not player then
                return false, "Player not found."
            end
            player:set_pos(world_spawn_pos)
            minetest.log("action", "[plextoria_core] " .. name .. " teleported to spawn")
            return true, minetest.colorize("#AAFFAA", "Teleported to spawn.")
        end,
    })
end)

-- ============================================================
-- Respawn at spawn point
-- ============================================================

minetest.register_on_dieplayer(function(player)
    if not world_spawn_pos then return end
    local name = player:get_player_name()
    minetest.after(2, function()
        local p = minetest.get_player_by_name(name)
        if p then
            p:set_pos(world_spawn_pos)
            minetest.log("action", "[plextoria_core] " .. name .. " teleported to spawn after death")
        end
    end)
end)

-- ============================================================
-- Nametag helpers
-- ============================================================

local chat_bubble_timers = {}

local function apply_base_nametag(name)
    local p = minetest.get_player_by_name(name)
    if not p then return end
    if name:sub(1, 6) == "Guest_" then
        p:set_nametag_attributes({
            text    = name,
            color   = { r = 180, g = 180, b = 180, a = 255 },
            bgcolor = { r = 0,   g = 0,   b = 0,   a = 0   },
        })
        return
    end
    local session = player_sessions[name]
    local badges  = session and session.badges or {}
    local label, badge_number = get_top_badge(badges)
    local nametag_txt = label and (label .. "\n" .. name) or name
    if label and badge_number then
        local r, g, b = number_to_rgb(badge_number)
        p:set_nametag_attributes({
            text    = nametag_txt,
            color   = { r = r, g = g, b = b, a = 255 },
            bgcolor = { r = 0,  g = 0, b = 0, a = 0   },
        })
    else
        p:set_nametag_attributes({
            text    = nametag_txt,
            color   = { r = 255, g = 255, b = 255, a = 255 },
            bgcolor = { r = 0,   g = 0,   b = 0,   a = 0   },
        })
    end
end

-- ============================================================
-- Player join
-- ============================================================

minetest.register_on_mods_loaded(function()
    -- Hard-deny RCE commands for everyone.
    for _, cmd in ipairs(WORLDEDIT_DENIED_COMMANDS) do
        local key = "/" .. cmd
        if minetest.chatcommands[key] then
            minetest.override_chatcommand(key, {
                privs = { server = true },
                description = "Disabled on Plextoria.",
                func = function(name)
                    return false, minetest.colorize("#FF6666", "This command is disabled on Plextoria.")
                end,
            })
        end
    end

    -- Gate advanced commands behind Builders Club / admin, with a tiered volume cap.
    for _, cmd in ipairs(WORLDEDIT_ADVANCED_COMMANDS) do
        local key = "/" .. cmd
        local original = minetest.chatcommands[key]
        if original then
            local original_func = original.func
            minetest.override_chatcommand(key, {
                params      = original.params,
                description = original.description,
                privs       = { worldedit = true },
                func = function(name, param)
                    if not player_has_worldedit_advanced(name) then
                        return false, minetest.colorize("#FF6666",
                            "//" .. cmd .. " is a Builders Club feature. Upgrade to unlock advanced WorldEdit.")
                    end
                    local pos1 = worldedit.pos1 and worldedit.pos1[name]
                    local pos2 = worldedit.pos2 and worldedit.pos2[name]
                    if pos1 and pos2 then
                        local vol = worldedit.volume(pos1, pos2)
                        local cap = worldedit_volume_cap(name)
                        if vol > cap then
                            return false, minetest.colorize("#FF6666",
                                "Region too large: " .. vol .. " nodes (limit " .. cap .. "). Select a smaller area.")
                        end
                    end
                    return original_func(name, param)
                end,
            })
        end
    end

    -- Give the WorldEdit selection wand. Basic tier (worldedit priv = creator + admin).
    minetest.register_chatcommand("wand", {
        description = "Get the WorldEdit selection wand (left-click = pos1, right-click = pos2)",
        privs = { worldedit = true },
        func = function(name)
            local player = minetest.get_player_by_name(name)
            if not player then return false, "Player not found." end
            local inv = player:get_inventory()
            if inv:contains_item("main", "worldedit:wand") then
                return true, minetest.colorize("#AAFFAA", "You already have the WorldEdit wand.")
            end
            if not inv:room_for_item("main", "worldedit:wand") then
                return false, minetest.colorize("#FF6666", "No room in your inventory.")
            end
            inv:add_item("main", "worldedit:wand")
            return true, minetest.colorize("#AAFFAA", "WorldEdit wand added. Left-click sets pos1, right-click sets pos2.")
        end,
    })

    minetest.log("action", "[plextoria_core] WorldEdit access control installed")
end)

minetest.register_on_joinplayer(function(player)
    local name = player:get_player_name()
    minetest.log("action", "[plextoria_core] Player joined: " .. name)
    player:hud_set_flags({ chat = false, tablist = false })
    player_sprinting[name] = false

    minetest.after(0.3, function()
        local p = minetest.get_player_by_name(name)
        if p then
            add_chat_hud(p)
            update_chat_hud(p)
        end
    end)
    push_chat_message("*** " .. name .. " joined the game", 0xAAFFAA)

    -- Guest flow
    if name:sub(1, 6) == "Guest_" then
        minetest.set_player_privs(name, GUEST_PRIVS)
        minetest.log("action", "[plextoria_core] Guest joined: " .. name)

        minetest.after(0.5, function()
            local p = minetest.get_player_by_name(name)
            if p then
                p:set_properties({ textures = { "plextoria_default_skin.png" } })
                p:set_nametag_attributes({
                    text    = name,
                    color   = { r = 180, g = 180, b = 180, a = 255 },
                    bgcolor = { r = 0,   g = 0,   b = 0,   a = 0   },
                })
                minetest.log("action", "[plextoria_core] Applied default skin to guest " .. name)
                if world_spawn_pos then
                    p:set_pos(world_spawn_pos)
                    minetest.log("action", "[plextoria_core] Teleported guest " .. name .. " to spawn")
                end
            end
        end)

        http.fetch({
            url           = "https://plextoria.com/api/internal/player/join",
            timeout       = 5,
            method        = "POST",
            data          = minetest.write_json({ username = name, gameId = GAME_ID }),
            extra_headers = API_HEADERS,
        }, function(result)
            if result.succeeded and result.code == 200 then
                local data = minetest.parse_json(result.data)
                if data and data.sessionId then
                    player_sessions[name] = {
                        sessionId = data.sessionId,
                        isGuest   = true,
                    }
                    minetest.log("action", "[plextoria_core] Guest session created: " .. data.sessionId)
                end
            else
                minetest.log("error", "[plextoria_core] Guest join failed for " .. name .. " (code " .. tostring(result.code) .. ")")
            end
        end)
        return
    end

    -- Registered user flow
    http.fetch({
        url           = "https://plextoria.com/api/internal/player/join",
        timeout       = 5,
        method        = "POST",
        data          = minetest.write_json({ username = name, gameId = GAME_ID }),
        extra_headers = API_HEADERS,
    }, function(result)
        if result.succeeded and result.code == 200 then
            local data = minetest.parse_json(result.data)
            if data and data.id then
                player_sessions[name] = {
                    id              = data.id,
                    username        = data.username,
                    plexstarBalance = data.plexstarBalance,
                    sessionId       = data.sessionId,
                    badges          = data.badges or {},
                    isGuest         = false,
                }
                local sid = data.sessionId or "none"
                minetest.log("action", "[plextoria_core] Identified " .. name .. " as user " .. data.id .. " (session " .. sid .. ")")

                local privs = get_privs_for_badges(data.badges or {})
                if privs then
                    minetest.set_player_privs(name, privs)
                    minetest.log("action", "[plextoria_core] Granted staff privs to " .. name)
                else
                    local default_privs_str = minetest.settings:get("default_privs") or "interact, shout"
                    local enforced_privs    = {}
                    for priv in default_privs_str:gmatch("[^,]+") do
                        priv = priv:match("^%s*(.-)%s*$")
                        if priv ~= "" then
                            enforced_privs[priv] = true
                        end
                    end
                    if WORLD_CREATOR and name:lower() == WORLD_CREATOR:lower() then
                        for priv, _ in pairs(CREATOR_EXTRA_PRIVS) do
                            enforced_privs[priv] = true
                        end
                        minetest.log("action", "[plextoria_core] Granted creator privs to " .. name)
                    end
                    local visitor_interact = minetest.settings:get("visitor_interact")
                    if visitor_interact == "false" then
                        enforced_privs["interact"] = nil
                        minetest.log("action", "[plextoria_core] Stripped interact from " .. name .. " (visitor building disabled)")
                    end
                    minetest.set_player_privs(name, enforced_privs)
                    minetest.log("action", "[plextoria_core] Enforced default_privs for " .. name .. " (" .. default_privs_str .. ")")
                end

                minetest.after(0.6, function()
                    local p = minetest.get_player_by_name(name)
                    if p then
                        local skin_texture = get_skin_texture(name)
                        p:set_properties({ textures = { skin_texture } })
                        apply_base_nametag(name)
                        minetest.log("action", "[plextoria_core] Applied skin + nametag for " .. name .. " (" .. skin_texture .. ")")
                        if world_spawn_pos then
                            p:set_pos(world_spawn_pos)
                            minetest.log("action", "[plextoria_core] Teleported " .. name .. " to spawn")
                        end
                    else
                        minetest.log("warning", "[plextoria_core] Could not apply skin for " .. name .. " - player not found")
                    end
                end)
            else
                minetest.log("error", "[plextoria_core] Invalid response for " .. name .. ": " .. result.data)
            end
        elseif result.code == 404 then
            minetest.log("warning", "[plextoria_core] No account found for " .. name)
        else
            minetest.log("error", "[plextoria_core] Identity fetch failed for " .. name .. " (code " .. tostring(result.code) .. "): " .. result.data)
        end
    end)
end)

-- ============================================================
-- Player leave
-- ============================================================

minetest.register_on_leaveplayer(function(player)
    local name    = player:get_player_name()
    local session = player_sessions[name]

    remove_chat_hud(player)
    push_chat_message("*** " .. name .. " left the game", 0xFFAAAA)

    player_sprinting[name] = nil

    if session and session.sessionId then
        http.fetch({
            url           = "https://plextoria.com/api/internal/player/leave",
            timeout       = 5,
            method        = "POST",
            data          = minetest.write_json({ sessionId = session.sessionId }),
            extra_headers = API_HEADERS,
        }, function(result)
            if result.succeeded and result.code == 200 then
                local data = minetest.parse_json(result.data)
                minetest.log("action", "[plextoria_core] Session closed for " .. name .. " (" .. tostring(data.playtimeSeconds or 0) .. "s)")
            else
                minetest.log("error", "[plextoria_core] Leave failed for " .. name .. " (code " .. tostring(result.code) .. ")")
            end
        end)
    end

    player_sessions[name] = nil
    minetest.log("action", "[plextoria_core] Player left: " .. name)
end)

-- ============================================================
-- Chat formatting
-- ============================================================

minetest.register_on_chat_message(function(name, message)
    if message:sub(1, 1) == "/" then return false end
    if name:sub(1, 6) == "Guest_" then
        minetest.chat_send_player(name, minetest.colorize("#FFAA00", "You must be logged in to chat. Visit plextoria.com to create an account!"))
        return true
    end

    local session  = player_sessions[name]
    local badges   = session and session.badges or {}
    local label    = get_badge_label(badges)

    local name_part = label
        and (label .. " " .. minetest.colorize("#FFFFFF", name))
        or  minetest.colorize("#FFFFFF", name)
    local formatted = minetest.colorize("#AAAAAA", "<") ..
                      name_part ..
                      minetest.colorize("#AAAAAA", "> ") ..
                      minetest.colorize("#EEEEEE", message)

    local plain_label, badge_number = get_top_badge(badges)
    local plain = plain_label
        and (plain_label .. " " .. name .. ": " .. message)
        or  (name .. ": " .. message)

    minetest.chat_send_all(formatted)
    push_chat_message(plain, badge_number or 0xEEEEEE)

    -- Chat bubble above head
    local bp = minetest.get_player_by_name(name)
    if bp then
        local bubble_msg = message
        if #bubble_msg > 100 then bubble_msg = bubble_msg:sub(1, 97) .. "..." end
        local blabel, bbadge_number = get_top_badge(badges)
        local bubble_txt
        if blabel and bbadge_number then
            local r, g, b = number_to_rgb(bbadge_number)
            local badge_hex = string.format("#%02X%02X%02X", r, g, b)
            bubble_txt = bubble_msg .. "\n" .. minetest.colorize(badge_hex, blabel .. "\n" .. name)
        else
            bubble_txt = bubble_msg .. "\n" .. name
        end
        bp:set_nametag_attributes({
            text    = bubble_txt,
            color   = { r = 255, g = 255, b = 255, a = 255 },
            bgcolor = { r = 0,   g = 0,   b = 0,   a = 0   },
        })
        local token = (chat_bubble_timers[name] or 0) + 1
        chat_bubble_timers[name] = token
        minetest.after(10, function()
            if chat_bubble_timers[name] == token then
                chat_bubble_timers[name] = nil
                apply_base_nametag(name)
            end
        end)
    end

    return true
end)

-- ============================================================
-- Death messages
-- ============================================================

minetest.register_on_dieplayer(function(player)
    local name = player:get_player_name()
    push_chat_message("* " .. name .. " died.", 0xFF6666)
end)

-- ============================================================
-- Sprinting
-- ============================================================

minetest.register_globalstep(function()
    if not ENABLE_SPRINT then return end
    for _, player in ipairs(minetest.get_connected_players()) do
        local name = player:get_player_name()
        local privs = minetest.get_player_privs(name)
        -- Sprint requires fast priv. Creators control sprinting by granting/revoking fast.
        if privs.fast then
            local ctrl = player:get_player_control()
            local moving = ctrl.up or ctrl.down or ctrl.left or ctrl.right
            local wants_sprint = ctrl.aux1 and moving
            if wants_sprint and not player_sprinting[name] then
                player:set_physics_override({ speed = SPRINT_SPEED })
                player_sprinting[name] = true
            elseif not wants_sprint and player_sprinting[name] then
                player:set_physics_override({ speed = 1.0 })
                player_sprinting[name] = false
            end
        end
    end
end)

-- ============================================================
-- Heartbeat globalstep
-- ============================================================

local heartbeat_tick = 0
minetest.register_globalstep(function(dtime)
    heartbeat_tick = heartbeat_tick + dtime
    if heartbeat_tick >= 60 then
        heartbeat_tick = 0
        for name, session in pairs(player_sessions) do
            if session.sessionId then
                http.fetch({
                    url           = "https://plextoria.com/api/internal/player/heartbeat",
                    timeout       = 5,
                    method        = "POST",
                    data          = minetest.write_json({ sessionId = session.sessionId }),
                    extra_headers = API_HEADERS,
                }, function(result)
                    if not (result.succeeded and result.code == 200) then
                        minetest.log("warning", "[plextoria_core] Heartbeat failed for " .. name .. " (code " .. tostring(result.code) .. ")")
                    end
                end)
            end
        end
    end
end)


-- ============================================================
-- Ambient mob spawning (Plextoria) -- manual spawner
-- The stock mobs_animal ambient spawner does not fire on this 5.4.1
-- server, so we place animals ourselves on a timer using
-- minetest.add_entity (confirmed working). Gated by the per-world
-- "mobs_enabled" flag (default on) so the creator dashboard can toggle it.
-- No-ops in worlds without the mob mods.
-- ============================================================
minetest.register_on_mods_loaded(function()
    if not minetest.registered_entities["mobs_animal:cow"] then
        minetest.log("action", "[plextoria_core] Mob mods absent, skipping ambient spawner")
        return
    end

    local SPAWN_INTERVAL    = 15
    local WORLD_MOB_CAP     = 12
    local PER_PLAYER_CHANCE = 0.5
    local RING_MIN          = 16
    local RING_MAX          = 28
    local SURFACE_SCAN      = 24
    local DAY_START         = 0.2
    local DAY_END           = 0.8

    local SPAWN_LIST = {
        {name = "mobs_animal:sheep_white", weight = 10},
        {name = "mobs_animal:cow",         weight = 8},
        {name = "mobs_animal:chicken",     weight = 9},
        {name = "mobs_animal:bunny",       weight = 5},
        {name = "mobs_animal:kitten",      weight = 3},
        {name = "mobs_animal:pumba",       weight = 3},
        {name = "mobs_animal:panda",       weight = 2},
        {name = "mobs_animal:rat",         weight = 4},
        {name = "mobs_animal:penguin",     weight = 2},
    }
    local total_weight = 0
    for _, e in ipairs(SPAWN_LIST) do total_weight = total_weight + e.weight end

    local function pick_animal()
        local r = math.random() * total_weight
        local acc = 0
        for _, e in ipairs(SPAWN_LIST) do
            acc = acc + e.weight
            if r <= acc then return e.name end
        end
        return SPAWN_LIST[1].name
    end

    local function count_animals()
        local n = 0
        for _, obj in pairs(minetest.luaentities) do
            if obj.name and obj.name:find("^mobs_animal:") then
                n = n + 1
            end
        end
        return n
    end

    local function find_surface(px, pz, base_y)
        for dy = SURFACE_SCAN, -SURFACE_SCAN, -1 do
            local y = base_y + dy
            local ground = minetest.get_node({x = px, y = y, z = pz})
            local above  = minetest.get_node({x = px, y = y + 1, z = pz})
            if (ground.name == "default:dirt_with_grass"
                or ground.name == "default:dirt"
                or ground.name == "default:dirt_with_dry_grass")
                and above.name == "air" then
                return {x = px, y = y + 1, z = pz}
            end
        end
        return nil
    end

    local function mobs_enabled()
        local v = minetest.settings:get_bool("mobs_enabled")
        if v == nil then return true end
        return v
    end

    local timer = 0
    minetest.register_globalstep(function(dtime)
        timer = timer + dtime
        if timer < SPAWN_INTERVAL then return end
        timer = 0

        if not mobs_enabled() then return end

        local tod = minetest.get_timeofday()
        if tod < DAY_START or tod > DAY_END then return end

        if count_animals() >= WORLD_MOB_CAP then return end

        for _, player in ipairs(minetest.get_connected_players()) do
            if math.random() <= PER_PLAYER_CHANCE then
                local ppos = player:get_pos()
                local angle = math.random() * math.pi * 2
                local dist = math.random(RING_MIN, RING_MAX)
                local px = math.floor(ppos.x + math.cos(angle) * dist)
                local pz = math.floor(ppos.z + math.sin(angle) * dist)
                local spos = find_surface(px, pz, math.floor(ppos.y))
                if spos then
                    minetest.add_entity(spos, pick_animal())
                end
            end
        end
    end)

    minetest.log("action", "[plextoria_core] Manual ambient spawner active")
end)
