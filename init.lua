local http = minetest.request_http_api()

if not http then
    minetest.log("error", "[plextoria_core] HTTP API unavailable - check secure.http_mods in minetest.conf")
    return
end

minetest.log("action", "[plextoria_core] Loaded successfully, HTTP API available")

-- Session table: username -> { id, username, plexstarBalance, sessionId }
local player_sessions = {}

local GAME_ID = minetest.get_worldpath():match("([^/]+)$")

minetest.register_on_joinplayer(function(player)
    local name = player:get_player_name()
    minetest.log("action", "[plextoria_core] Player joined: " .. name)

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
                }
                local sid = data.sessionId or "none"
                minetest.log("action", "[plextoria_core] Identified " .. name .. " as user " .. data.id .. " (session " .. sid .. ")")
            else
                minetest.log("error", "[plextoria_core] Invalid response for " .. name .. ": " .. result.data)
            end
        elseif result.code == 404 then
            minetest.log("warning", "[plextoria_core] No account found for " .. name)
        else
            minetest.log("error", "[plextoria_core] Identity fetch failed for " .. name .. " (code " .. result.code .. "): " .. result.data)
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
                minetest.log("action", "[plextoria_core] Session closed for " .. name .. " (" .. (data.playtimeSeconds or 0) .. "s)")
            else
                minetest.log("error", "[plextoria_core] Leave failed for " .. name .. " (code " .. result.code .. ")")
            end
        end)
    end

    player_sessions[name] = nil
    minetest.log("action", "[plextoria_core] Player left: " .. name)
end)

-- Debug: confirm Lua runtime is alive
local tick = 0
minetest.register_globalstep(function(dtime)
    tick = tick + dtime
    if tick >= 5 then
        tick = 0
        minetest.log("action", "[plextoria_core] heartbeat - players: " .. #minetest.get_connected_players())
    end
end)
