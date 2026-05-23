local http = minetest.request_http_api()

if not http then
    minetest.log("error", "[plextoria_core] HTTP API unavailable - check secure.http_mods in minetest.conf")
    return
end

minetest.log("action", "[plextoria_core] Loaded successfully, HTTP API available")

local player_sessions = {}

local GAME_ID = minetest.get_worldpath():match("([^/]+)$")

-- ALL_PRIVS is built dynamically at runtime so it covers every registered privilege
-- including those from mods, without needing a hardcoded list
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
}

local JUNIOR_MOD_PRIVS = {
    kick = true, teleport = true, bring = true, fly = true, fast = true,
}

local GUEST_PRIVS = {
    interact = true,
}

local MOD_PATH = minetest.get_modpath("plextoria_core")
local TEXTURES_PATH = MOD_PATH .. "/textures/"

local function get_skin_texture(username)
    local skin_file = TEXTURES_PATH .. "player_" .. username .. ".png"
    if io.open(skin_file, "r") then
        return "player_" .. username .. ".png"
    end
    minetest.log("warning", "[plextoria_core] Skin file missing for " .. username .. ", using default")
    return "plextoria_default_skin.png"
end

local function get_privs_for_badges(badges)
    local badge_set = {}
    for _, slug in ipairs(badges) do
        badge_set[slug] = true
    end

    if badge_set["administrator"] or badge_set["super-moderator"] then
        return get_all_privs()
    elseif badge_set["moderator"] then
        return MOD_PRIVS
    elseif badge_set["trainee"] then
        return JUNIOR_MOD_PRIVS
    end

    return nil
end

minetest.register_on_joinplayer(function(player)
    local name = player:get_player_name()
    minetest.log("action", "[plextoria_core] Player joined: " .. name)

    -- Guest flow
    if name:sub(1, 6) == "Guest_" then
        minetest.set_player_privs(name, GUEST_PRIVS)
        minetest.log("action", "[plextoria_core] Guest joined: " .. name)

        minetest.after(0.5, function()
            local p = minetest.get_player_by_name(name)
            if p then
                p:set_properties({ textures = { "plextoria_default_skin.png" } })
                minetest.log("action", "[plextoria_core] Applied default skin to guest " .. name)
            end
        end)

        http.fetch({
            url = "https://plextoria.com/api/internal/player/join",
            timeout = 5,
            method = "POST",
            data = minetest.write_json({ username = name, gameId = GAME_ID }),
            extra_headers = {
                "Content-Type: application/json",
                "x-plextoria-secret: plex_int_KJ8mNqR2vX4wZpT6yHsA9bLcDgEuFj3k"
            },
        }, function(result)
            if result.succeeded and result.code == 200 then
                local data = minetest.parse_json(result.data)
                if data and data.sessionId then
                    player_sessions[name] = {
                        sessionId = data.sessionId,
                        isGuest = true,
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
        url = "https://plextoria.com/api/internal/player/join",
        timeout = 5,
        method = "POST",
        data = minetest.write_json({ username = name, gameId = GAME_ID }),
        extra_headers = {
            "Content-Type: application/json",
            "x-plextoria-secret: plex_int_KJ8mNqR2vX4wZpT6yHsA9bLcDgEuFj3k"
        },
    }, function(result)
        if result.succeeded and result.code == 200 then
            local data = minetest.parse_json(result.data)
            if data and data.id then
                player_sessions[name] = {
                    id = data.id,
                    username = data.username,
                    plexstarBalance = data.plexstarBalance,
                    sessionId = data.sessionId,
                    badges = data.badges or {},
                    isGuest = false,
                }
                local sid = data.sessionId or "none"
                minetest.log("action", "[plextoria_core] Identified " .. name .. " as user " .. data.id .. " (session " .. sid .. ")")

                local privs = get_privs_for_badges(data.badges or {})
                if privs then
                    minetest.set_player_privs(name, privs)
                    minetest.log("action", "[plextoria_core] Granted staff privs to " .. name)
                else
                    -- Enforce default_privs from world config on every join so that
                    -- changes made via the creator dashboard take effect for all players,
                    -- not just new ones whose auth.sqlite entry doesn't exist yet.
                    local default_privs_str = minetest.settings:get("default_privs") or "interact, shout"
                    local enforced_privs = {}
                    for priv in default_privs_str:gmatch("[^,]+") do
                        priv = priv:match("^%s*(.-)%s*$")
                        if priv ~= "" then
                            enforced_privs[priv] = true
                        end
                    end
                    minetest.set_player_privs(name, enforced_privs)
                    minetest.log("action", "[plextoria_core] Enforced default_privs for " .. name .. " (" .. default_privs_str .. ")")
                end

                minetest.after(0.5, function()
                    local p = minetest.get_player_by_name(name)
                    if p then
                        local skin_texture = get_skin_texture(name)
                        p:set_properties({ textures = { skin_texture } })
                        minetest.log("action", "[plextoria_core] Applied skin for " .. name .. " (" .. skin_texture .. ")")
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

minetest.register_on_leaveplayer(function(player)
    local name = player:get_player_name()
    local session = player_sessions[name]

    if session and session.sessionId then
        http.fetch({
            url = "https://plextoria.com/api/internal/player/leave",
            timeout = 5,
            method = "POST",
            data = minetest.write_json({ sessionId = session.sessionId }),
            extra_headers = {
                "Content-Type: application/json",
                "x-plextoria-secret: plex_int_KJ8mNqR2vX4wZpT6yHsA9bLcDgEuFj3k"
            },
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

local heartbeat_tick = 0
minetest.register_globalstep(function(dtime)
    heartbeat_tick = heartbeat_tick + dtime
    if heartbeat_tick >= 60 then
        heartbeat_tick = 0
        for name, session in pairs(player_sessions) do
            if session.sessionId then
                http.fetch({
                    url = "https://plextoria.com/api/internal/player/heartbeat",
                    timeout = 5,
                    method = "POST",
                    data = minetest.write_json({ sessionId = session.sessionId }),
                    extra_headers = {
                        "Content-Type: application/json",
                        "x-plextoria-secret: plex_int_KJ8mNqR2vX4wZpT6yHsA9bLcDgEuFj3k"
                    },
                }, function(result)
                    if not (result.succeeded and result.code == 200) then
                        minetest.log("warning", "[plextoria_core] Heartbeat failed for " .. name .. " (code " .. tostring(result.code) .. ")")
                    end
                end)
            end
        end
    end
end)
