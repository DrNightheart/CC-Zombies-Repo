-- Ported to the engine: the entry returns function(engine, zombies).
--   engine  = game-neutral services (events, menu, hud, shims, render ...)
--   zombies = the Zombies pack api this mod targets (game, modules, map, multiplayer ...)
return function(engine, zombies)

-- ============================================================
--  CC:Zombies Multiplayer Mod  (ccz_multiplayer)  v0.7.0
--
--  v0.7.6 — FIX (critical): registerHooks()/patchZombieModule() were
--    being re-invoked every session (their guards were reset on
--    teardown), but engine.events.on(...) has no matching "off" cleanup and the
--    monkeypatched zm.updateZombies/weapon.performHitscan were never
--    unwrapped either. A second match in the same play session (no
--    module reload) stacked a second full copy of every listener and
--    patch on top of the first: round.start/zombie.spawned fired
--    twice each (confirmed in mp_log), and the client's re-wrapped
--    performHitscan meant P2 could see zombies (state sync unaffected)
--    but couldn't damage/kill them (hit-registration path corrupted).
--    Both guards are now permanent for the process lifetime, and
--    patchZombieModule's client/host branches are installed
--    unconditionally with role checked live at call-time inside each
--    wrapper -- needed because a computer can play client in one
--    session and host in a later one within the same process, and the
--    old per-role-at-patch-time gating would've permanently missed
--    the host-side patch for such a computer after its first (client)
--    session.
--
--  Requires: 0.7.0 core (engine.events.on / engine.events.emit / zombies.modules / zombies.scrollMenu)
--
--  v0.7.0 — full rewrite
--  * FIX (critical): game.lua's DLC-not-found fallback probed
--    "CCZombies/mods/ccz_multiplayer/init.lua", but the installer
--    (and paths.mod()) both put the mod at "mods/ccz_multiplayer/init.lua",
--    one level OUTSIDE CCZombies/. Any time the primary paths.mod()
--    resolution didn't line up perfectly, the fallback would also
--    silently miss and show "MULTIPLAYER NOT AVAILABLE" even with
--    a modem attached and the mod correctly installed. This module
--    now also self-registers its own resolved path via
--    zombies.multiplayer.getInitPath() so game.lua never has to guess.
--  * Lobby UI rebuilt on top of zombies.scrollMenu's themed mode, so
--    Host/Join and map select look and feel like the rest of the
--    game (bordered frame, red/orange breathing selection, colored
--    key hints) instead of hand-rolled centered-text screens.
--  * Remote player movement is now interpolated between state
--    packets instead of snapping every 50ms tick, so motion reads
--    smoothly even though network updates are still 20Hz.
--  * Host prunes clients that stop sending "pos" updates; clients
--    detect a host that's gone silent and return to the menu
--    instead of hanging forever on a dead session.
--  * Lightweight ping tracking (client pings host every second,
--    host echoes back) surfaced through getStats() for the HUD.
--  * getStats()/getRemotePlayers() now return interpolated,
--    display-ready data so hud.lua doesn't need any network-aware
--    logic of its own.
--
--  r3 fixes retained (see prior changelog):
--  * Host initial position seeded from player.state at session start.
--  * _lastBroadcastTime reset to 0 at session start.
--  * Shadow zombie z.y nil guard.
--  * Multi-source BFS: nav receives ALL player positions.
-- ============================================================

local PROTOCOL      = "CCZ_MP"
local TICK_DT        = 1 / 20      -- 20 Hz state broadcast
local MAX_PLAYERS    = 4
local PING_INTERVAL  = 1.0         -- client -> host ping cadence
local TIMEOUT_SEC    = 6.0         -- no packets for this long = dropped
local MIGRATION_GRACE = 3.0        -- wait this long for an elected host to take over before re-electing

local CFG_PATH = "mods/ccz_multiplayer/config.json"
local mpConfig = { protocol = PROTOCOL, password = "", lobbyName = "" }

local function loadMpConfig()
    if not (fs and fs.exists and fs.exists(CFG_PATH)) then return end
    local ok, f = pcall(fs.open, CFG_PATH, "r")
    if not ok or not f then return end
    local raw = f.readAll(); f.close()
    local ok2, data = pcall(textutils.unserializeJSON, raw)
    if ok2 and type(data) == "table" then
        if type(data.protocol) == "string" and data.protocol ~= "" then mpConfig.protocol = data.protocol end
        if type(data.password) == "string" then mpConfig.password = data.password end
        if type(data.lobbyName) == "string" then mpConfig.lobbyName = data.lobbyName end
    end
    PROTOCOL = mpConfig.protocol
end

local function saveMpConfig()
    mpConfig.protocol = PROTOCOL
    pcall(function()
        local f = fs.open(CFG_PATH, "w")
        if not f then return end
        f.write(textutils.serializeJSON(mpConfig))
        f.close()
    end)
end

loadMpConfig()

-- --------------------------------------------------------
--  Persistent debug log
--  Writes to mods/ccz_multiplayer/mp_log.txt so join/session
--  failures leave a trail on disk, since some failure paths (map
--  resolution mismatches, denied joins, timeouts) currently bounce
--  the player back to the menu with no on-screen explanation.
--  Kept deliberately dependency-free (no zombies./hud. calls) so it
--  works even if the failure happens before those are safe to use.
--  (Defined further down, after `role` is declared, so it can
--  report the current role in each line.)
-- --------------------------------------------------------
local LOG_PATH = "mods/ccz_multiplayer/mp_log.txt"
local LOG_MAX_BYTES = 65536  -- rotate/truncate once the log gets this big

-- --------------------------------------------------------
--  Module-level state — safe to read/write at any time
-- --------------------------------------------------------
local role          = nil        -- "host" | "client", set in runMultiplayer
local hostId        = nil        -- computer ID of the host
local mySlot        = 1          -- our player slot (1 = host)
local isActive      = false      -- true once the in-game session is live

-- remotePlayers: [computerId:number] = {
--   slot, name,
--   x,y,z,rotY,                 -- latest confirmed packet
--   px,py,pz,protY,             -- previous packet (interp "from")
--   lastPacketT,                -- os.clock() time of latest packet
-- }
local remotePlayers  = {}

-- Host-side: our own position, updated via player.position event.
local hostPlayerPos  = { x = 0, y = 0, z = 0, rotY = 0 }

-- Client-side: shadow zombie table synced from host state packets
local shadowZombies  = {}

-- Set once lobby completes; used by runMultiplayer to kick off the map
local selectedMapIndex = nil
local selectedMapName  = nil

-- Ping tracking (client-side)
local _pingSentAt   = nil
local _lastPingMs   = 0

-- Host-side: last time we heard *anything* from each client
local _lastSeen      = {}

-- Client-side: last time we heard from the host at all
local _lastHostSeen  = nil

-- Host migration (client side). When the host goes silent the surviving
-- clients elect the lowest rednet ID among themselves. The winner
-- promotes itself; everyone else waits for it for MIGRATION_GRACE
-- seconds, then drops that candidate and re-elects.
--   phase  : nil | "wait"
--   failed : [id] = true for elected hosts that never took over
--   oldHost: the original host being replaced (stays excluded across re-elections)
local _migration = { phase = nil, deadline = 0, failed = {}, oldHost = nil }

-- Last host snapshot pieces a promoted client needs but that aren't
-- already kept in remotePlayers/shadowZombies/world.
local _lastHostRound      = nil
local _lastHostTransition = nil

-- Set when the host deliberately ends the session, so clients return to
-- the menu instead of trying to migrate a match that's actually over.
local _sessionEnded = false

-- Disconnect flag consumed by runMultiplayer's game loop wrapper
local _disconnectReason = nil

-- --------------------------------------------------------
--  Pause state (CoD-style: host pausing freezes everyone,
--  a client pausing only freezes that client's own screen).
-- --------------------------------------------------------
-- True on a client once it has received a "pause" packet from the
-- host and hasn't yet received the matching "unpause". Consulted by
-- game.lua to show a blocking "host has paused" screen instead of
-- the client's own resumable pause menu, since the host's simulation
-- has genuinely stopped ticking (and stopped broadcasting state) —
-- there is nothing for the client to keep predicting against.
local hostPaused = false

local MY_ID = os.computerID()

-- --------------------------------------------------------
--  Persistent debug log (see LOG_PATH/LOG_MAX_BYTES near top)
-- --------------------------------------------------------
local function mplog(fmt, ...)
    local ok, msg = pcall(string.format, fmt, ...)
    if not ok then msg = tostring(fmt) end

    local ts = tostring(os.clock())
    pcall(function()
        if os.date then ts = os.date("%H:%M:%S") end
    end)

    local line = ("[%s] [id=%s role=%s] %s")
        :format(ts, tostring(MY_ID), tostring(role or "-"), msg)

    pcall(function()
        -- Rotate if it's grown too large, rather than growing forever.
        if fs.exists(LOG_PATH) then
            local sz = fs.getSize(LOG_PATH)
            if sz and sz > LOG_MAX_BYTES then
                fs.delete(LOG_PATH)
            end
        end
        local f = fs.open(LOG_PATH, "a")
        if f then
            f.writeLine(line)
            f.close()
        end
    end)
end

-- --------------------------------------------------------
--  Separate, dedicated nav/pathfinding debug log.
--
--  Kept entirely apart from mp_log.txt on purpose: diagnosing "who are
--  zombies actually pathing toward" needs one line per flow-field
--  rebuild (which can happen many times a second once players are
--  moving) plus periodic per-zombie samples -- orders of magnitude
--  more volume than mp_log.txt's join/timeout/kill-style events. Mixing
--  the two would make mp_log.txt useless for its normal purpose within
--  seconds of a nav issue happening.
--
--  OFF by default (navDebugEnabled = false) since this is purely a
--  debugging aid, not something that should run/write to disk during
--  normal play. Turn on with zombies.multiplayer.setNavDebug(true) --
--  e.g. from a dev command, or by editing the default below for a
--  debugging session -- and check mods/ccz_multiplayer/nav_log.txt.
-- --------------------------------------------------------
local NAV_LOG_PATH      = "mods/ccz_multiplayer/nav_log.txt"
local NAV_LOG_MAX_BYTES = 131072
local navDebugEnabled   = true  -- ON by default in this debugging build; flip to false once done diagnosing

local function navlog(fmt, ...)
    if not navDebugEnabled then return end
    local ok, msg = pcall(string.format, fmt, ...)
    if not ok then msg = tostring(fmt) end

    local ts = tostring(os.clock())
    pcall(function()
        if os.date then ts = os.date("%H:%M:%S") end
    end)

    local line = ("[%s] [id=%s role=%s] %s")
        :format(ts, tostring(MY_ID), tostring(role or "-"), msg)

    pcall(function()
        if fs.exists(NAV_LOG_PATH) then
            local sz = fs.getSize(NAV_LOG_PATH)
            if sz and sz > NAV_LOG_MAX_BYTES then
                fs.delete(NAV_LOG_PATH)
            end
        end
        local f = fs.open(NAV_LOG_PATH, "a")
        if f then
            f.writeLine(line)
            f.close()
        end
    end)
end

-- --------------------------------------------------------
--  Helpers
-- --------------------------------------------------------
local function now()
    return os.clock()
end

local function sendToHost(msgType, data)
    if not hostId then return end
    rednet.send(hostId, { type = msgType, data = data }, PROTOCOL)
end

local function broadcast(msgType, data, excludeId)
    for id in pairs(remotePlayers) do
        if id ~= excludeId then
            rednet.send(id, { type = msgType, data = data }, PROTOCOL)
        end
    end
end

local REMOTE_PLAYER_MAX_HEALTH = 100 -- matches player.lua's P.state.maxHealth default

-- Host-authoritative ally revive. targetId is the player being revived
-- (host or a client); reviverId is who performed the revive hold, used
-- for the reviver's own +500 points/stat credit (matches
-- entity.revivePlayer's local-revive behavior) and so the target's
-- "you were revived" message can name who saved them.
--
-- This only ever runs on the host: requestRevive() in the public API
-- below calls it directly when we ARE the host, and the "revive_request"
-- message handler calls it when a client asks us to revive someone.
local function applyRevive(targetId, reviverId)
    if role ~= "host" then return end

    if targetId == MY_ID then
        -- Host itself is being revived by a client.
        local ps = zombies.game and zombies.game.getPlayer and zombies.game.getPlayer()
        if not ps or not ps.isDowned then return end
        ps.isDowned = false
        ps.health   = math.floor((ps.maxHealth or REMOTE_PLAYER_MAX_HEALTH) / 2)
        if engine.events.emit then engine.events.emit("player.revived", { player = ps }) end
    else
        local rp = remotePlayers[targetId]
        if not rp or not rp.isDowned then return end
        rp.isDowned = false
        rp.health   = math.floor(REMOTE_PLAYER_MAX_HEALTH / 2)
        -- Tell the revived client directly -- they're filtered out of
        -- their own entry in the normal players state broadcast (see
        -- applyHostState's `id ~= MY_ID` check), so without this they'd
        -- never learn their own isDowned flag changed.
        rednet.send(targetId, { type = "revived", data = { newHealth = rp.health } }, PROTOCOL)
    end

    -- Credit the reviver, same +500 as entity.revivePlayer's local
    -- case. If the reviver is the host itself, award directly;
    -- otherwise tell that client to award it (host has no local
    -- reference to a remote client's player.points).
    if reviverId == MY_ID then
        local ps = zombies.game and zombies.game.getPlayer and zombies.game.getPlayer()
        if ps then
            ps.points = ps.points + 500
            ps.stats.revives = (ps.stats.revives or 0) + 1
        end
        if zombies.game and engine.hud.announce then engine.hud.announce("+500  Revive!", 2) end
    else
        rednet.send(reviverId, { type = "revive_credit", data = { points = 500 } }, PROTOCOL)
    end

    mplog("applyRevive: targetId=%s reviverId=%s", tostring(targetId), tostring(reviverId))
end

local SLOT_COLORS = { colors.red, colors.lime, colors.cyan, colors.magenta }

local function slotColor(slot)
    return SLOT_COLORS[slot] or colors.white
end

-- --------------------------------------------------------
--  State snapshot helpers
-- --------------------------------------------------------

-- Build the player array the host sends every tick.
local function buildPlayerSnap()
    local snap = {}
    local ps = zombies.game and zombies.game.getPlayer and zombies.game.getPlayer()
    snap[#snap + 1] = {
        id       = MY_ID,
        slot     = mySlot,
        x        = hostPlayerPos.x,
        y        = hostPlayerPos.y,
        z        = hostPlayerPos.z,
        rotY     = hostPlayerPos.rotY,
        isDowned = ps and ps.isDowned or false,
        health   = ps and ps.health or nil,
        maxHealth = ps and ps.maxHealth or nil,
    }
    for id, p in pairs(remotePlayers) do
        snap[#snap + 1] = {
            id       = id,
            slot     = p.slot,
            x        = p.x or 0,
            y        = p.y or 0,
            z        = p.z or 0,
            rotY     = p.rotY or 0,
            isDowned = p.isDowned or false,
            health   = p.health,
            maxHealth = p.maxHealth,
        }
    end
    return snap
end

-- Apply a state packet received from the host.
-- Preserves interpolation history (px/py/pz) across updates instead
-- of discarding it, so client-side rendering can lerp smoothly.
local function applyHostState(data)
    if data.players then
        local newRP = {}
        local t = now()
        for _, p in ipairs(data.players) do
            local id = tonumber(p.id)
            if id and id ~= MY_ID then
                local prev = remotePlayers[id]
                newRP[id] = {
                    slot        = p.slot,
                    -- "to" (latest target)
                    x           = p.x or 0,
                    y           = p.y or 0,
                    z           = p.z or 0,
                    rotY        = p.rotY or 0,
                    isDowned    = p.isDowned or false,
                    health      = p.health,
                    maxHealth   = p.maxHealth,
                    -- "from" (where we last rendered them)
                    px          = prev and prev.x or (p.x or 0),
                    py          = prev and prev.y or (p.y or 0),
                    pz          = prev and prev.z or (p.z or 0),
                    protY       = prev and prev.rotY or (p.rotY or 0),
                    lastPacketT = t,
                }
            end
        end
        remotePlayers = newRP
        _lastHostSeen = t
    end

    if data.zombies then
        -- 0.7.6: zombie.getAll() now always returns a dense sequential
        -- array with `id` embedded in each entry (see the fix there),
        -- so this no longer needs to guess between "array" and
        -- "sparse numeric-keyed dict" shapes -- that dual-branch
        -- guessing was itself unreliable, since a sparse numeric-keyed
        -- table can round-trip through rednet inconsistently. One
        -- format in, one format out.
        local newSZ = {}
        for _, z in ipairs(data.zombies) do
            if z.id then
                newSZ[tostring(z.id)] = {
                    id        = z.id,
                    x         = z.x or 0,
                    y         = z.y or 0,
                    z         = z.z or 0,
                    type      = z.type,
                    health    = z.health,
                    maxHealth = z.maxHealth,
                }
            end
        end
        shadowZombies = newSZ
    end

    -- 0.7.5: apply host-authoritative door/power state directly to
    -- this client's own world module every tick. This is what actually
    -- makes doors open on the client -- the forwarded entity.door_opened
    -- event has no listener that touches world.getDoors(), so relying
    -- on the event alone left doors permanently closed on clients even
    -- though world.lua checks door.opened live everywhere (collision,
    -- walkability, mesh render). Applying the flag here needs no new
    -- listener since those checks already read it every frame.
    local wm = zombies and zombies.modules and zombies.modules.world
    if wm then
        if data.doors then
            local byId = {}
            for _, d in ipairs(wm.getDoors and wm.getDoors() or {}) do
                if d.id then byId[d.id] = d end
            end
            for _, d in ipairs(data.doors) do
                local target = byId[d.id]
                if target then target.opened = d.opened end
            end
        end
        if data.power ~= nil then
            wm.powerOn = data.power
        end
    end

    -- Host migration: remember the round/transition the host reported,
    -- and note that we're hearing from the (new) host again.
    if data.round ~= nil then _lastHostRound = data.round end
    _lastHostTransition = data.transition
    if _migration.phase == "wait" then
        _migration.phase  = nil
        _migration.failed = {}
        _migration.oldHost = nil
        mplog("host migration: new host is broadcasting again")
    end
end

-- Returns remotePlayers with x/y/z/rotY replaced by an interpolated
-- position between the last two packets, based on wall-clock time
-- since the most recent one arrived. Falls back to the raw target
-- position once more than one tick interval has elapsed (avoids
-- overshoot/rubber-banding on a stalled connection).
local function getInterpolatedPlayers()
    local out = {}
    local t = now()
    for id, p in pairs(remotePlayers) do
        local dt = t - (p.lastPacketT or t)
        local alpha = TICK_DT > 0 and math.min(1, math.max(0, dt / TICK_DT)) or 1
        out[id] = {
            slot     = p.slot,
            x        = p.px + (p.x - p.px) * alpha,
            y        = p.py + (p.y - p.py) * alpha,
            z        = p.pz + (p.z - p.pz) * alpha,
            rotY     = p.protY + (p.rotY - p.protY) * alpha,
            isDowned = p.isDowned or false,
        }
    end
    return out
end

-- --------------------------------------------------------
--  Host: per-frame network broadcast + timeout sweep
-- --------------------------------------------------------
local _lastBroadcastTime = 0
local _lastTimeoutSweep  = 0

local function hostNetworkTick()
    if not isActive or role ~= "host" then return end
    local t = now()

    -- Prune clients that have gone silent.
    if (t - _lastTimeoutSweep) >= 1.0 then
        _lastTimeoutSweep = t
        for id in pairs(remotePlayers) do
            local seen = _lastSeen[id]
            if seen and (t - seen) > TIMEOUT_SEC then
                remotePlayers[id] = nil
                _lastSeen[id] = nil
                broadcast("player_left", { id = id })
                if zombies and zombies.game and engine.hud.announce then
                    engine.hud.announce("Player " .. id .. " timed out", 3)
                end
            end
        end
    end

    if (t - _lastBroadcastTime) < TICK_DT then return end
    _lastBroadcastTime = t

    local zombieSnap
    local zm = zombies and zombies.modules and zombies.modules.zombie
    if zm and zm.getAll then
        zombieSnap = zm.getAll()
    else
        zombieSnap = {}
    end

    -- 0.7.5: fold doors + power into the same per-tick state snapshot
    -- instead of relying solely on the one-shot entity.door_opened /
    -- entity.power_on events. Those events ARE still forwarded (see
    -- registerHooks) but nothing was actually applying the persistent
    -- open/on flag to the client's own world module -- a client joining
    -- mid-round, or one that missed the single event packet, would see
    -- every door shut forever. Sending current door/power state every
    -- tick (like positions/zombies already are) means the client's
    -- world.getDoors()/world.powerOn are just always correct, no
    -- separate listener required.
    local doorSnap
    local wm = zombies and zombies.modules and zombies.modules.world
    if wm and wm.getDoors then
        doorSnap = {}
        for _, d in ipairs(wm.getDoors()) do
            if d.id and d.id ~= "" then
                doorSnap[#doorSnap + 1] = { id = d.id, opened = d.opened or false }
            end
        end
    end
    local powerOn = wm and wm.powerOn or false

    -- Host migration: include enough of the round state that a promoted
    -- client can keep the same round running (spawn counters included,
    -- so a new host doesn't re-spawn an entire round already in progress).
    local roundSnap, transitionSnap
    local gapi = zombies and zombies.game
    if gapi and gapi.getRoundState then
        local rs = gapi.getRoundState()
        if rs then
            roundSnap = {
                currentRound   = rs.currentRound,
                zombiesTotal   = rs.zombiesTotal,
                zombiesSpawned = rs.zombiesSpawned,
                zombiesKilled  = rs.zombiesKilled,
                spawnDelay     = rs.spawnDelay,
                active         = rs.active,
            }
        end
    end
    if gapi and gapi.getRoundTransition then
        local tr = gapi.getRoundTransition()
        if tr and tr.phase then
            transitionSnap = { phase = tr.phase, round = tr.round, startTime = tr.startTime }
        end
    end

    broadcast("state", {
        players    = buildPlayerSnap(),
        zombies    = zombieSnap,
        doors      = doorSnap,
        power      = powerOn,
        round      = roundSnap,
        transition = transitionSnap,
    })
end

-- --------------------------------------------------------
--  Host migration (client side)
--
--  rednet is peer-to-peer, so when the host goes silent every client
--  still knows the full roster from the last state snapshot. All of
--  them elect the same winner (lowest rednet ID among survivors) with
--  no negotiation. The winner promotes itself and adopts the last
--  snapshot; the rest switch hostId to the winner and wait for it.
-- --------------------------------------------------------
local function lowestId(list)
    local winner
    for _, id in ipairs(list) do
        id = tonumber(id) or id
        if type(id) == "number" and (not winner or id < winner) then
            winner = id
        end
    end
    return winner
end

local function remainingClientList()
    local list = { MY_ID }
    for id in pairs(remotePlayers) do
        if id ~= hostId and id ~= _migration.oldHost and not _migration.failed[id] then
            list[#list + 1] = id
        end
    end
    return list
end

local function electHost()
    return lowestId(remainingClientList())
end

-- We won the election: become the authority. Rebuild the host-side
-- roster from the last snapshot (dropping the departed host and
-- ourselves), adopt the round + live zombies, then broadcast an
-- immediate state packet plus a host_change notice.
local function promoteToHost()
    local departed = _migration.oldHost or hostId
    role   = "host"
    hostId = MY_ID
    mySlot = 1
    _migration.phase  = nil
    _migration.failed = {}
    _migration.oldHost = nil

    local t = now()
    local newRP, newSeen = {}, {}
    for id, p in pairs(remotePlayers) do
        if id ~= departed and id ~= MY_ID then
            local x = p.px or p.x or 0
            local y = p.py or p.y or 0
            local z = p.pz or p.z or 0
            newRP[id] = {
                slot        = p.slot,
                x = x, y = y, z = z,
                rotY        = p.rotY or 0,
                px = x, py = y, pz = z,
                protY       = p.protY or p.rotY or 0,
                isDowned    = p.isDowned or false,
                health      = p.health or REMOTE_PLAYER_MAX_HEALTH,
                maxHealth   = p.maxHealth or REMOTE_PLAYER_MAX_HEALTH,
                lastPacketT = t,
            }
            newSeen[id] = t
        end
    end
    remotePlayers = newRP
    _lastSeen     = newSeen

    local ps = zombies.game and zombies.game.getPlayer and zombies.game.getPlayer()
    if ps then
        hostPlayerPos.x    = ps.x or 0
        hostPlayerPos.y    = ps.y or 0
        hostPlayerPos.z    = ps.z or 0
        hostPlayerPos.rotY = ps.rotY or 0
    end

    -- Adopt the departed host's round + live zombies so the match
    -- continues in place. Both are best-effort: a pcall failure here
    -- must not abort the promotion (the survivors still need a host).
    local gapi = zombies.game
    if gapi and gapi.adoptHostState then
        pcall(gapi.adoptHostState, { round = _lastHostRound, transition = _lastHostTransition })
    end
    local zm = zombies.modules and zombies.modules.zombie
    if zm and zm.adoptSnapshot then
        pcall(zm.adoptSnapshot, shadowZombies)
    end
    shadowZombies = {}

    _lastBroadcastTime = 0
    _lastTimeoutSweep  = 0
    _lastHostSeen      = nil
    hostPaused         = false
    _disconnectReason  = nil

    local survivors, liveZ = 0, 0
    for _ in pairs(remotePlayers) do survivors = survivors + 1 end
    for _ in pairs((zm and zm._zombiesRef) or {}) do liveZ = liveZ + 1 end
    mplog("host migration: promoted to host (old host=%s, survivors=%d, zombies=%d)",
        tostring(departed), survivors, liveZ)
    if engine.hud.announce then engine.hud.announce("Host migrated to you", 4) end

    broadcast("host_change", { hostId = MY_ID })
    hostNetworkTick()
end

-- Start (or continue) a migration. Returns true if we either promoted
-- or are now waiting on an elected host; false if there's nobody left.
local function beginMigration(t)
    if not _migration.oldHost then _migration.oldHost = hostId end
    local winner = electHost()
    if not winner then return false end
    if winner == MY_ID then
        promoteToHost()
        return true
    end
    local prevHost = hostId
    hostId             = winner
    _migration.phase    = "wait"
    _migration.deadline = t + MIGRATION_GRACE
    _lastHostSeen       = t
    mplog("host migration: host %s silent; elected %s (waiting %.1fs)",
        tostring(prevHost), tostring(winner), MIGRATION_GRACE)
    if engine.hud.announce then engine.hud.announce("Host lost - migrating...", 3) end
    return true
end

local function dropToMenu(reason)
    _disconnectReason = reason
    if zombies.game and zombies.game.setState then
        zombies.game.setState("main_menu")
    else
        isActive = false
    end
end

-- Client-side: send a ping periodically and, if the host has been
-- silent for too long, migrate to a surviving client (or drop out if
-- there is genuinely nobody left).
local _lastPingSend = 0

local function clientNetworkTick()
    if not isActive or role ~= "client" then return end
    local t = now()

    -- Already waiting on an elected host.
    if _migration.phase == "wait" then
        if t >= _migration.deadline then
            local failed = hostId
            _migration.failed[failed] = true
            mplog("host migration: elected host %s never took over; re-electing", tostring(failed))
            if not beginMigration(t) then
                mplog("host migration: no survivors left, dropping to menu")
                dropToMenu("Lost connection to host")
                return
            end
            return
        end
        if (t - _lastPingSend) >= PING_INTERVAL then
            _lastPingSend = t
            _pingSentAt   = t
            sendToHost("ping", {})
        end
        return
    end

    if _lastHostSeen and (t - _lastHostSeen) > TIMEOUT_SEC then
        if _sessionEnded then return end   -- deliberate end already handled
        mplog("clientNetworkTick: host timeout - %.1fs since last packet (limit %.1fs); migrating",
            t - _lastHostSeen, TIMEOUT_SEC)
        if beginMigration(t) then return end
        dropToMenu("Lost connection to host")
        return
    end

    if (t - _lastPingSend) >= PING_INTERVAL then
        _lastPingSend = t
        _pingSentAt = t
        sendToHost("ping", {})
    end
end

-- --------------------------------------------------------
--  Rednet handler
-- --------------------------------------------------------
local function handleRednetMessage(senderId, msg, proto)
    if proto ~= PROTOCOL then return end
    if not isActive then return end
    if type(msg) ~= "table" then return end

    if role == "host" then
        _lastSeen[senderId] = now()

        if msg.type == "pos" then
            local p = remotePlayers[senderId]
            if p and msg.data then
                p.x    = msg.data.x    or p.x
                p.y    = msg.data.y    or p.y
                p.z    = msg.data.z    or p.z
                p.rotY = msg.data.rotY or p.rotY
            end

        elseif msg.type == "ping" then
            rednet.send(senderId, { type = "pong", data = {} }, PROTOCOL)

        elseif msg.type == "hit" then
            local d = msg.data
            if d and d.zombieId and d.damage then
                local zombies = zombies and zombies.modules and zombies.modules.zombie
                    and zombies.modules.zombie._zombiesRef
                local applied = false
                if zombies then
                    for _, z in ipairs(zombies) do
                        if tostring(z.id) == tostring(d.zombieId) and z.health > 0 then
                            z.health = z.health - d.damage
                            applied = true
                            if z.health <= 0 then
                                z._killedByPlayer = true
                                z._headshotKill   = d.headshot or false
                                -- Attribute the kill to the client that
                                -- actually landed it, and mark melee so
                                -- zombie.lua's point-value branch (130
                                -- vs headshot/bodyshot) stays correct.
                                -- See zombie.lua's updateZombies reap
                                -- loop and the zombie.killed listener
                                -- below for how this gets turned into
                                -- an actual points award for senderId.
                                z._killerId       = senderId
                                z._killedByMelee   = d.melee or false
                            end
                            break
                        end
                    end
                end
                -- 0.7.6: log every hit packet's outcome, including the
                -- case where it matched nothing -- this is what would
                -- have caught the zombie.getAll() sparse-table bug
                -- immediately (every hit after the first zombie death
                -- would have logged applied=false, zombieId=<stale>).
                mplog("hit packet from id=%s: zombieId=%s damage=%s applied=%s",
                    tostring(senderId), tostring(d.zombieId), tostring(d.damage), tostring(applied))
            end

        elseif msg.type == "door_open" then
            -- Client-initiated door open (see registerHooks' client-side
            -- entity.door_opened hook above). Apply to the host's own
            -- authoritative door so the next per-tick doorSnap broadcast
            -- (hostNetworkTick) carries the correct opened=true state to
            -- every client, including the one that requested it.
            local d = msg.data
            local applied = false
            if d and d.doorId then
                local wm = zombies and zombies.modules and zombies.modules.world
                if wm and wm.getDoors then
                    for _, door in ipairs(wm.getDoors()) do
                        if door.id == d.doorId then
                            door.opened = true
                            applied = true
                            break
                        end
                    end
                end
            end
            mplog("door_open packet from id=%s: doorId=%s applied=%s",
                tostring(senderId), tostring(d and d.doorId), tostring(applied))

        elseif msg.type == "revive_request" then
            -- A client finished a revive hold on a downed ally (see
            -- entity.updateReviveHold's remoteTargetId branch and
            -- zombies.multiplayer.requestRevive). senderId is who performed
            -- the hold; msg.data.targetId is who's being revived.
            local d = msg.data
            if d and d.targetId then
                applyRevive(tonumber(d.targetId) or d.targetId, senderId)
            end

        elseif msg.type == "leave" then
            remotePlayers[senderId] = nil
            _lastSeen[senderId] = nil
            broadcast("player_left", { id = senderId })
        end

    elseif role == "client" then
        if msg.type == "host_change" then
            -- A surviving client promoted itself to host. Trust the
            -- sender as the new authority (election is deterministic,
            -- so this normally agrees with our own choice; this also
            -- corrects a client whose roster was slightly stale).
            if senderId == MY_ID then return end
            mplog("host migration: host_change -> new host id=%s (was %s)",
                tostring(senderId), tostring(hostId))
            hostId             = senderId
            _migration.phase    = nil
            _migration.failed   = {}
            _migration.oldHost  = nil
            _lastHostSeen       = now()
            hostPaused          = false
            if engine.hud.announce then engine.hud.announce("Host migrated", 3) end

        elseif msg.type == "session_end" and senderId == hostId then
            -- The host deliberately ended the match (gameover).
            -- That's not a crash: don't try to migrate a finished game.
            _sessionEnded = true
            mplog("host migration: host ended the session; returning to menu")
            dropToMenu("Host ended the session")

        elseif msg.type == "host_leaving" and senderId == hostId then
            -- The host quit to the menu mid-match (not a finished game).
            -- Start the election now rather than waiting for the silence
            -- timeout; a crash still falls back to that timeout.
            mplog("host migration: host id=%s is leaving; starting election",
                tostring(senderId))
            _lastHostSeen = 0
            if not beginMigration(now()) then
                dropToMenu("Lost connection to host")
            end

        elseif msg.type == "state" and senderId == hostId then
            applyHostState(msg.data)

        elseif msg.type == "pong" and senderId == hostId then
            if _pingSentAt then
                _lastPingMs = math.floor((now() - _pingSentAt) * 1000)
                _pingSentAt = nil
            end
            _lastHostSeen = now()

        elseif msg.type == "event" and senderId == hostId then
            if msg.data and msg.data.name then
                -- 0.7.5: log the wire receipt distinctly from the
                -- "LOCAL emit" log added in registerHooks/forwardEvent,
                -- so a match's log can show, in order: host's local
                -- emit -> client's received-from-wire emit, instead of
                -- one ambiguous line that could be either source.
                if msg.data.name == "round.start" or msg.data.name == "round.end" then
                    local d = msg.data.data
                    mplog("%s RECEIVED from host: round=%s zombiesTotal=%s",
                        msg.data.name, tostring(d and d.round), tostring(d and d.zombiesTotal))
                end
                engine.events.emit(msg.data.name, msg.data.data)
            end
            _lastHostSeen = now()

        elseif msg.type == "player_left" then
            if msg.data then
                remotePlayers[tonumber(msg.data.id) or msg.data.id] = nil
            end

        elseif msg.type == "pause" and senderId == hostId then
            -- Host paused: freeze our view until "unpause" arrives.
            -- We deliberately do NOT open our own pause menu here —
            -- the host's simulation has actually stopped, so there's
            -- nothing left to predict against locally.
            hostPaused = true
            _lastHostSeen = now()

        elseif msg.type == "unpause" and senderId == hostId then
            hostPaused = false
            _lastHostSeen = now()

        elseif msg.type == "damage" and senderId == hostId then
            -- Host determined a zombie hit us (see zombie.lua's
            -- setRemoteAttackTargets / mp module's hit handler) and
            -- is relaying the damage here, since only the host runs
            -- zombie AI and can see zombie positions. Apply it to our
            -- own local player.state the same way a local hit would,
            -- so HUD flash / downed screen behave identically.
            _lastHostSeen = now()
            local ps = zombies.game and zombies.game.getPlayer and zombies.game.getPlayer()
            if ps and msg.data then
                local wasDowned = ps.isDowned
                ps.health = msg.data.newHealth or ps.health
                ps.stats.damageTaken = (ps.stats.damageTaken or 0) + (msg.data.amount or 0)
                if engine.events.emit then
                    engine.events.emit("player.damaged", {
                        amount    = msg.data.amount,
                        newHealth = ps.health,
                        maxHealth = ps.maxHealth,
                    })
                end
                if msg.data.downed and not wasDowned then
                    ps.isDowned   = true
                    -- game.lua's runGame loop (see its bleedout check,
                    -- `local bl = now - (player.downedTime or now)`)
                    -- computes `now` via getCurrentTime(), i.e.
                    -- os.epoch("utc")/1000 -- NOT os.clock(). Stamping
                    -- downedTime with os.clock() here produced a ~1.7
                    -- billion-second "elapsed" bleedout time on the
                    -- very next frame, blowing straight past
                    -- bleedoutTime (30s) and cutting to the main menu
                    -- instantly instead of giving the normal 30s
                    -- downed/revive window. Must match game.lua's
                    -- clock source exactly.
                    ps.downedTime = os.epoch("utc") / 1000
                    if engine.events.emit then
                        engine.events.emit("player.downed", { player = ps })
                    end
                end
            end

        elseif msg.type == "kill_points" and senderId == hostId then
            -- Host determined WE landed the killing blow on a zombie
            -- (see zombie.lua's updateZombies reap loop, which now
            -- skips its own local award and instead tags the kill with
            -- killerId, plus the host-side zombie.killed listener in
            -- registerHooks above that routes it here). Apply the same
            -- kill bonus a host/singleplayer kill would have gotten
            -- locally, and show a marker so it's visually obvious the
            -- kill actually registered.
            local ps = zombies.game and zombies.game.getPlayer and zombies.game.getPlayer()
            if ps and msg.data and msg.data.points then
                ps.points = ps.points + msg.data.points
                if zombies.modules.hud and zombies.modules.hud.addHitMarker then
                    local label = (msg.data.headshot and "HEADSHOT! +" or "+") .. tostring(msg.data.points)
                    zombies.modules.hud.addHitMarker(label)
                end
            end

        elseif msg.type == "revived" and senderId == hostId then
            -- We were downed and a teammate just finished reviving us
            -- (see applyRevive's targetId~=MY_ID branch on the host,
            -- since our own state is filtered out of the normal
            -- players state broadcast -- see applyHostState's
            -- `id ~= MY_ID` check). Clear our own downed state exactly
            -- like a local Who's Who/solo revive would.
            local ps = zombies.game and zombies.game.getPlayer and zombies.game.getPlayer()
            if ps and msg.data then
                ps.isDowned = false
                ps.health   = msg.data.newHealth or ps.health
                if engine.events.emit then engine.events.emit("player.revived", { player = ps }) end
            end

        elseif msg.type == "revive_credit" and senderId == hostId then
            -- We performed a revive on someone else; host has credited
            -- our points/stat since it has no local reference to our
            -- player object (see applyRevive's reviverId~=MY_ID branch).
            local ps = zombies.game and zombies.game.getPlayer and zombies.game.getPlayer()
            if ps and msg.data and msg.data.points then
                ps.points = ps.points + msg.data.points
                ps.stats.revives = (ps.stats.revives or 0) + 1
                if zombies.game and engine.hud.announce then
                    engine.hud.announce("+" .. msg.data.points .. "  Revive!", 2)
                end
            end

        elseif msg.type == "kicked" then
            local kReason = msg.data and msg.data.reason or "?"
            mplog("handleRednetMessage: received 'kicked', reason=%s", tostring(kReason))
            if zombies and zombies.game then
                engine.hud.announce("Kicked: " .. kReason, 4)
            end
            _disconnectReason = "Kicked from session"
            if zombies.game and zombies.game.setState then
                zombies.game.setState("main_menu")
            else
                isActive = false
            end
        end
    end
end

-- --------------------------------------------------------
--  Event hooks — registered at load time, guard on isActive
-- --------------------------------------------------------
local _hooksRegistered = false

local function registerHooks()
    if _hooksRegistered then return end
    _hooksRegistered = true

    engine.events.on("player.position", function(d)
        if not isActive then return end
        if role == "host" then
            hostPlayerPos.x    = d.x
            hostPlayerPos.y    = d.y
            hostPlayerPos.z    = d.z
            hostPlayerPos.rotY = d.rotY
        elseif role == "client" then
            sendToHost("pos", { x = d.x, y = d.y, z = d.z, rotY = d.rotY })
        end
    end)

    -- Root cause: entity.openDoor() runs unconditionally on whichever
    -- computer's local player interacts with a door, and mutates that
    -- computer's own local `door` object (door.opened = true). Every
    -- computer -- host and each client -- has its own independent
    -- doors table from world.lua, built at map load; they are not a
    -- shared reference. entity.door_opened IS forwarded to clients via
    -- forwardEvent below, but only when role == "host" (see
    -- forwardEvent's guard), so a client opening a door never told the
    -- host anything. The host's own copy of that door stayed closed,
    -- and the very next per-tick door-state broadcast (hostNetworkTick)
    -- then overwrote the client's local door.opened flag back to
    -- false, since the host is authoritative for that sync.
    --
    -- Fix: when a client fires entity.door_opened locally, send the
    -- doorId to the host instead of just broadcasting the event (which
    -- only the host-role branch of forwardEvent ever does). The host
    -- applies it to its own authoritative door and its normal per-tick
    -- doorSnap broadcast then naturally propagates the correct state
    -- back to every client, including the one that opened it.
    engine.events.on("entity.door_opened", function(d)
        if not isActive or role ~= "client" then return end
        if not d or not d.doorId then return end
        sendToHost("door_open", { doorId = d.doorId })
    end)

    -- 0.7.5: distinguish an actual host-side zombie spawn from the
    -- round-start bookkeeping that fires zombie.spawned's sibling event
    -- round.start on both sides. zombie.spawned only ever fires from
    -- inside zombie.spawnZombie(), reachable only via updateSpawning()
    -- -> updateZombies(), and updateZombies is patched to a hard no-op
    -- on the client. So this should now ONLY ever log with role=host.
    -- If it logs role=client, that's a real regression (client is
    -- somehow spawning), not a logging ambiguity.
    engine.events.on("zombie.spawned", function(data)
        if not isActive then return end
        mplog("REAL zombie spawn: id=%s type=%s x=%.1f y=%.1f z=%.1f",
            tostring(data.id), tostring(data.type), data.x or 0, data.y or 0, data.z or 0)
    end)

    -- Kill-points routing (host only). zombie.lua's updateZombies reap
    -- loop (see CCZombies/zombie.lua) now skips its own local points
    -- award whenever z._killerId is set to a remote client's id, and
    -- always emits zombie.killed with killerId/points/melee/headshot
    -- attached regardless of who got the kill. This listener is the
    -- other half of that fix: when killerId names a connected remote
    -- client, send that client its kill bonus directly. Host's own
    -- kills (killerId == nil) are a no-op here since zombie.lua already
    -- awarded _player.points for those, same as singleplayer.
    engine.events.on("zombie.killed", function(data)
        if not isActive or role ~= "host" then return end
        if not data.killerId then return end
        if not remotePlayers[data.killerId] then
            mplog("zombie.killed: killerId=%s not a connected client, dropping points=%s",
                tostring(data.killerId), tostring(data.points))
            return
        end
        rednet.send(data.killerId, { type = "kill_points",
            data = { points = data.points, melee = data.melee, headshot = data.headshot } },
            PROTOCOL)
        mplog("kill_points sent to id=%s: points=%s melee=%s headshot=%s",
            tostring(data.killerId), tostring(data.points), tostring(data.melee), tostring(data.headshot))
    end)

    local function forwardEvent(name)
        engine.events.on(name, function(data)
            -- Log every LOCAL firing of this event, tagged with role
            -- (mplog does this automatically), before the role~=host
            -- bail below -- so a client's own local emit is captured
            -- distinctly from the host-forwarded copy of the same
            -- event name, instead of the two being indistinguishable.
            if name == "round.start" or name == "round.end" then
                mplog("%s LOCAL emit: round=%s zombiesTotal=%s",
                    name, tostring(data and data.round), tostring(data and data.zombiesTotal))
            end
            if not isActive or role ~= "host" then return end
            broadcast("event", { name = name, data = data })
        end)
    end
    forwardEvent("round.start")
    forwardEvent("round.end")
    forwardEvent("round.transition")
    forwardEvent("entity.door_opened")
    forwardEvent("entity.perk_purchased")
    forwardEvent("entity.power_on")
    forwardEvent("entity.box_rolled")
    forwardEvent("player.downed")
    forwardEvent("player.revived")
    forwardEvent("player.died")

    engine.events.on("game.state_changed", function(d)
        if d.to == "gameover" or d.to == "main_menu" then
            if isActive or role then
                mplog("teardown hook fired: state %s -> %s (isActive=%s role=%s disconnectReason=%s)",
                    tostring(d.from), tostring(d.to), tostring(isActive), tostring(role),
                    tostring(_disconnectReason))
                if role == "host" then
                    -- Safety net: if the host ends the session while
                    -- paused (quit-to-menu from the pause screen, or
                    -- died), make sure clients don't stay frozen on a
                    -- "host has paused" screen forever.
                    broadcast("unpause", {})
                    -- Only a FINISHED match (gameover) ends clients'
                    -- session. Returning to the main menu -- quit to
                    -- menu, or closing the game -- is a host disconnect:
                    -- leave it to the normal timeout election so the
                    -- surviving clients migrate and keep playing instead
                    -- of being dropped to their own menus immediately.
                    if d.to == "gameover" then
                        broadcast("session_end", {})
                    else
                        -- Quit-to-menu/close: let survivors start the
                        -- election immediately instead of waiting out
                        -- the 6s silence timeout.
                        broadcast("host_leaving", {})
                    end
                end
                if role == "client" and hostId then
                    pcall(rednet.send, hostId,
                        { type = "leave", data = {} }, PROTOCOL)
                end

                local reason = _disconnectReason
                isActive         = false
                role             = nil
                hostId           = nil
                remotePlayers    = {}
                shadowZombies    = {}
                _lastSeen        = {}
                _lastHostSeen    = nil
                _migration.phase  = nil
                _migration.failed = {}
                _migration.oldHost = nil
                _lastHostRound      = nil
                _lastHostTransition = nil
                _sessionEnded    = false
                hostPaused       = false
                selectedMapIndex = nil
                selectedMapName  = nil
                _disconnectReason = nil
                -- 0.7.6: _hooksRegistered and _zombiePatchApplied are
                -- intentionally NOT reset here. Both registerHooks()
                -- and patchZombieModule() install engine.events.on(...) listeners
                -- and monkeypatch functions (zm.updateZombies,
                -- weapon.performHitscan) that are process-lifetime
                -- constructs, not per-session state -- engine.events.on has no
                -- corresponding "off" cleanup here, so resetting these
                -- flags on teardown and letting the next session call
                -- registerHooks()/patchZombieModule() again just stacks
                -- a second, third, Nth copy of every listener and
                -- monkeypatch on top of the previous session's,
                -- WITHOUT removing the old ones. Confirmed via mp_log:
                -- every event (round.start, zombie.spawned) doubled on
                -- a second match in the same play session, and
                -- performHitscan's re-wrap on the client explains why
                -- P2 could see zombies (state sync is unaffected) but
                -- not damage/kill them (the hit-registration path was
                -- wrapped twice, corrupting the "hit" packets sent to
                -- host). These two setup functions now run exactly
                -- once per game process, which is all they ever needed
                -- to -- their behavior doesn't depend on which session
                -- is active, only on `role`, which they already read
                -- fresh via upvalue each time they fire.

                if reason and zombies.game and engine.hud.announce then
                    engine.hud.announce(reason, 4)
                end
            end
        end
    end)
end

-- --------------------------------------------------------
--  Zombie module patches — applied once per session start
-- --------------------------------------------------------
local _zombiePatchApplied = false

local function patchZombieModule()
    if _zombiePatchApplied then return end
    _zombiePatchApplied = true

    local zm = zombies.modules.zombie

    local origInit = zm.init
    zm.init = function(deps)
        origInit(deps)
        zm._zombiesRef = deps.zombies
    end

    -- 0.7.6: this function now installs BOTH the client-side and
    -- host-side patches unconditionally, exactly once per game
    -- process (the one-shot _zombiePatchApplied guard above is no
    -- longer reset on session teardown -- see registerHooks'
    -- teardown handler for why). Previously each branch was gated on
    -- `role == "client"` / `role == "host"` AT PATCH TIME, which only
    -- installed whichever branch matched this computer's role in
    -- whatever session happened to trigger the (formerly per-session)
    -- patch. A computer that played client first and hosted later
    -- would then be missing the host-side zombie-AI/damage patch for
    -- every future session, permanently, in that same process. Each
    -- wrapper below instead checks `role` live, every call, via
    -- upvalue -- correct no matter which role is currently active.

    local origUpdateZombies = zm.updateZombies
    zm.updateZombies = function(dt)
        if role == "client" then
            -- Client never runs its own zombie AI/spawning; it only
            -- renders shadowZombies from the host's state snapshot.
            return
        elseif role == "host" then
            local targets = {}
            for id, p in pairs(remotePlayers) do
                if p.x then
                    targets[#targets + 1] = { id = id, x = p.x, y = p.y or 0, z = p.z }
                end
            end
            zombies.modules.nav.setAdditionalTargets(targets)
            zm.setRemoteAttackTargets(targets)
            origUpdateZombies(dt)
        else
            -- Not in an active MP session (singleplayer): unmodified.
            origUpdateZombies(dt)
        end
    end

    -- Zombies can now hit remote players (see zombie.lua's
    -- setRemoteAttackTargets), but zombie.lua has no way to actually
    -- apply that damage — it lives on the OTHER computer. Track each
    -- remote player's health here (host is authoritative for all
    -- combat, same as it already is for zombies) and relay a
    -- "damage" packet so the owning client updates its own local
    -- player.state and HUD. Installed unconditionally; the handler
    -- itself only ever fires from host-side zombie AI, so no live
    -- role check is needed here.
    -- REMOTE_PLAYER_MAX_HEALTH now defined at module scope (see above,
    -- next to applyRevive, which also needs it).
    zm.setRemotePlayerHitHandler(function(targetId, amount)
        local rp = remotePlayers[targetId]
        if not rp then return end

        rp.health = rp.health or REMOTE_PLAYER_MAX_HEALTH
        if rp.isDowned then return end

        local nowT = now()
        local IFRAMES = 0.4
        if rp.lastHitTime and (nowT - rp.lastHitTime) < IFRAMES then return end
        rp.lastHitTime = nowT

        rp.health = math.max(0, rp.health - amount)
        local downed = rp.health <= 0
        rp.isDowned = downed or rp.isDowned

        rednet.send(targetId, {
            type = "damage",
            data = { amount = amount, newHealth = rp.health, downed = downed },
        }, PROTOCOL)

        if downed and zombies.game and engine.hud.announce then
            engine.hud.announce("P" .. rp.slot .. " is down!", 4)
        end
    end)

    local origHitscan = zombies.modules.weapon.performHitscan
    zombies.modules.weapon.performHitscan = function(origin, yaw, pitch, w, opts)
        if role ~= "client" or not opts or not opts.awardPoints then
            return origHitscan(origin, yaw, pitch, w, opts)
        end

        local RANGE     = 50
        local HIT_R_SQ  = 0.6 * 0.6
        local HEAD_FRAC = 0.7

        local oy_r = math.rad(yaw or 0)
        local op_r = math.rad(pitch or 0)
        local rdx  = math.cos(oy_r) * math.cos(op_r)
        local rdy  = math.sin(op_r)
        local rdz  = math.sin(oy_r) * math.cos(op_r)
        local ox, oy, oz = origin.x, origin.y, origin.z

        local hits = {}
        for zid, z in pairs(shadowZombies) do
            if z.health and z.health > 0 and z.x then
                local h  = 1.8
                local zy = z.y or 0
                local zz = z.z or 0
                local cy = zy + h * 0.5 + 0.4
                local vx = z.x - ox
                local vy = cy  - oy
                local vz = zz  - oz
                local t  = vx * rdx + vy * rdy + vz * rdz
                if t > 0 and t <= RANGE then
                    local hx = ox + rdx * t - z.x
                    local hy = oy + rdy * t - cy
                    local hz = oz + rdz * t - zz
                    if hx * hx + hy * hy + hz * hz <= HIT_R_SQ then
                        hits[#hits + 1] = {
                            id = zid, dist = t, hitY = oy + rdy * t, z = z, h = h,
                        }
                    end
                end
            end
        end

        table.sort(hits, function(a, b) return a.dist < b.dist end)

        local isModern = zombies.modules.weapon._settings
            and zombies.modules.weapon._settings.pointsSystem == "modern"
        local pen     = w.penetration or 0
        local maxHits = (pen == -1) and 999 or (pen + 1)
        local results = {}
        local p_ref   = zombies.game and zombies.game.getPlayer and zombies.game.getPlayer()

        for i = 1, math.min(#hits, maxHits) do
            local h   = hits[i]
            local zy  = h.z.y or 0
            local isH = h.hitY >= (zy + h.h * HEAD_FRAC)
            local dmg = w.damage * (isH and 2 or 1)

            sendToHost("hit", {
                zombieId = h.id,
                damage   = dmg,
                headshot = isH,
                melee    = false,
            })

            if p_ref then
                if not isModern then
                    p_ref.points = p_ref.points + 10
                end
                p_ref.stats.shotsHit    = (p_ref.stats.shotsHit    or 0) + 1
                p_ref.stats.damageDealt = (p_ref.stats.damageDealt or 0) + dmg
                if isH then
                    p_ref.stats.headshots = (p_ref.stats.headshots or 0) + 1
                end
            end

            results[#results + 1] = {
                zombieIndex = 0,
                damage      = dmg,
                remaining   = math.max(0, (h.z.health or 0) - dmg),
                headshot    = isH,
            }
        end
        return results
    end

    -- --------------------------------------------------------
    -- Client-side knife/melee patch.
    --
    -- Root cause: weapon.performMelee() mutates the module-local
    -- _zombies table directly (z.health = z.health - M_DMG). On a
    -- client that table is never the host's authoritative zombie
    -- list -- clients don't run zombie AI/state at all (see
    -- updateZombies' role=="client" branch above, which returns
    -- immediately and only ever renders shadowZombies). So a client's
    -- knife hit was mutating a copy nobody else reads, the zombie
    -- never actually died, and the very next "state" broadcast from
    -- the host overwrote it back to full health anyway.
    --
    -- Fix mirrors performHitscan exactly: on a client, resolve the
    -- swing against shadowZombies (the host-synced copy already used
    -- for bullet hit-detection) instead of _zombies, and send a "hit"
    -- packet to the host for each zombie struck. No new host-side
    -- handler is needed -- the host's existing "hit" branch in
    -- handleRednetMessage (see above) already applies damage by
    -- zombieId and doesn't care whether it came from a bullet or a
    -- knife. Host and singleplayer keep running the original,
    -- unpatched melee against the real _zombies table untouched.
    -- --------------------------------------------------------
    local origPerformMelee = zombies.modules.weapon.performMelee
    zombies.modules.weapon.performMelee = function(...)
        if role ~= "client" then
            return origPerformMelee(...)
        end

        local p_ref = zombies.game and zombies.game.getPlayer and zombies.game.getPlayer()
        if not p_ref then return false end
        if p_ref.isDowned or p_ref.inAfterlife then return false end

        local M_RANGE_SQ = 2.2 * 2.2
        local M_DOT      = 0.4
        local M_COOL     = 0.5
        local M_DMG      = 99999

        local nowT = now()
        if nowT - (p_ref.lastMeleeTime or 0) < M_COOL then return false end
        p_ref.lastMeleeTime = nowT

        local yaw = math.rad(p_ref.rotY or 0)
        local fdx = math.cos(yaw)
        local fdz = math.sin(yaw)

        local hitCount = 0

        for zid, z in pairs(shadowZombies) do
            if z.health and z.health > 0 and z.x then
                local dx  = z.x - p_ref.x
                local dz  = z.z - p_ref.z
                local dSq = dx * dx + dz * dz
                if dSq <= M_RANGE_SQ then
                    local dist = math.sqrt(dSq)
                    if dist > 0 and (dx / dist) * fdx + (dz / dist) * fdz >= M_DOT then
                        sendToHost("hit", {
                            zombieId = z.id,
                            damage   = M_DMG,
                            headshot = false,
                            melee    = true,
                        })

                        -- Do NOT award p_ref.points locally here. Melee
                        -- always one-shot-kills (M_DMG = 99999), so
                        -- every melee "hit" is also a kill -- the host
                        -- now awards the correct 130pt melee kill bonus
                        -- and relays it back via a "kill_points" packet
                        -- (see the zombie.killed listener and its
                        -- handler in handleRednetMessage below).
                        -- Awarding basePts here too would double the
                        -- points on every knife kill.
                        p_ref.stats.damageDealt = (p_ref.stats.damageDealt or 0) + M_DMG

                        hitCount = hitCount + 1
                    end
                end
            end
        end

        return hitCount > 0
    end
end

-- --------------------------------------------------------
--  Lobby UI — built on zombies.scrollMenu's themed mode so it shares
--  the game's bordered/pulsing visual language instead of being
--  a one-off screen.
-- --------------------------------------------------------

-- Small centered-text helper for screens that fall outside
-- scrollMenu's scope (modem check, connecting, errors).
local function fullScreenMessage(title, titleColor, lines)
    term.setBackgroundColor(colors.black); term.clear()
    local w, h = term.getSize()
    local function cw(y, txt, col)
        term.setTextColor(col or colors.white)
        term.setCursorPos(math.max(1, math.floor((w - #txt) / 2) + 1), y)
        term.write(txt)
    end
    term.setBackgroundColor(colors.red)
    for y = 1, 3 do term.setCursorPos(1, y); term.clearLine() end
    cw(2, title, titleColor or colors.white)
    term.setBackgroundColor(colors.black)
    local y = 5
    for _, l in ipairs(lines or {}) do
        cw(y, l[1], l[2]); y = y + 1
    end
end

local function showLobbyMenu()
    local choice = zombies.scrollMenu({
        title     = "CCZ MULTIPLAYER",
        themed    = true,
        allowBack = true,
        footer2   = "ID: " .. MY_ID,
        items = {
            { label = "Host a Session", desc = "Start a lobby other players can join with your computer ID.", color = colors.lime },
            { label = "Join a Session", desc = "Connect to a friend's session using their computer ID.", color = colors.cyan },
            { label = "Cancel", desc = "Return to the play menu.", color = colors.gray },
        },
    })
    if choice == 1 then return "host"
    elseif choice == 2 then return "join"
    else return "cancel" end
end

local function hostMapSelect()
    local maps = (zombies.getMaps and zombies.getMaps()) or {}
    if #maps == 0 then
        fullScreenMessage("NO MAPS FOUND", colors.white, {
            { "Download maps from the main menu first.", colors.yellow },
            { "", colors.white },
            { "Press any key", colors.lightGray },
        })
        os.pullEvent("key")
        return false
    end

    local items = {}
    for _, m in ipairs(maps) do
        items[#items + 1] = {
            label = m.name,
            desc  = (m.description ~= "" and m.description) or m.file,
        }
    end

    local choice = zombies.scrollMenu({
        title     = "HOST — SELECT MAP",
        themed    = true,
        allowBack = true,
        items     = items,
    })
    if not choice then return false end

    selectedMapIndex = choice
    selectedMapName  = maps[choice] and maps[choice].name or nil
    return true
end

-- Live lobby roster screen. Redraws on a timer and on rednet events
-- so joins/leaves show up immediately without waiting for the timer.
local function hostLobby()
    mySlot        = 1
    remotePlayers = {}
    _lastSeen     = {}

    local w, h = term.getSize()

    local function draw()
        term.setBackgroundColor(colors.black); term.clear()

        term.setTextColor(colors.gray)
        for x = 1, w do
            term.setCursorPos(x, 1); term.write(x == 1 and "+" or (x == w and "+" or "-"))
            term.setCursorPos(x, h); term.write(x == 1 and "+" or (x == w and "+" or "-"))
        end
        for y = 2, h - 1 do
            term.setCursorPos(1, y); term.write("|")
            term.setCursorPos(w, y); term.write("|")
        end

        term.setCursorPos(3, 2)
        term.setTextColor(colors.white)
        term.write("HOSTING — ID " .. MY_ID)
        term.setCursorPos(3, 3)
        term.setTextColor(colors.gray)
        term.write(string.rep("-", w - 4))

        term.setCursorPos(3, 5)
        term.setTextColor(colors.lightGray)
        term.write("Share your computer ID so friends can join.")
        term.setCursorPos(3, 6)
        term.setTextColor(colors.gray)
        term.write("Map: " .. (selectedMapName or "?"))

        local count = 1
        for _ in pairs(remotePlayers) do count = count + 1 end
        term.setCursorPos(3, 8)
        term.setTextColor(colors.yellow)
        term.write(("PLAYERS  %d / %d"):format(count, MAX_PLAYERS))

        local row = 10
        term.setCursorPos(3, row)
        term.setTextColor(slotColor(1))
        term.write("[1] " .. MY_ID .. "  (you, host)")
        row = row + 1

        for id, p in pairs(remotePlayers) do
            term.setCursorPos(3, row)
            term.setTextColor(slotColor(p.slot))
            term.write(("[%d] %d"):format(p.slot, id))
            row = row + 1
        end

        term.setTextColor(colors.gray)
        term.setCursorPos(3, h - 2)
        term.write(string.rep("-", w - 4))

        term.setCursorPos(3, h - 1)
        term.setTextColor(colors.red); term.write("ENTER")
        term.setTextColor(colors.lightGray); term.write(" Start   ")
        term.setTextColor(colors.gray); term.write("`")
        term.setTextColor(colors.lightGray); term.write(" Cancel")
    end

    draw()
    local waitT = os.startTimer(0.5)
    while true do
        local ev, p1, p2, p3 = os.pullEvent()
        if ev == "timer" and p1 == waitT then
            draw(); waitT = os.startTimer(0.5)

        elseif ev == "key" then
            if p1 == keys.enter then break end
            if p1 == keys.grave then return false end

        elseif ev == "rednet_message" and p3 == PROTOCOL then
            local sid, msg2 = p1, p2
            if type(msg2) == "table" and msg2.type == "join_request" then
                local reqPw = (msg2.data and msg2.data.password) or ""
                if (mpConfig.password or "") ~= "" and reqPw ~= mpConfig.password then
                    rednet.send(sid, {
                        type = "join_deny",
                        data = { reason = "Wrong password" },
                    }, PROTOCOL)
                else
                local used = {}
                for _, rp in pairs(remotePlayers) do used[rp.slot] = true end
                local slot = nil
                for s = 2, MAX_PLAYERS do
                    if not used[s] then slot = s; break end
                end
                if slot then
                    local t = now()
                    remotePlayers[sid] = { slot = slot, x = 0, y = 0, z = 0, rotY = 0,
                        px = 0, py = 0, pz = 0, protY = 0, lastPacketT = t,
                        health = 100, isDowned = false }
                    _lastSeen[sid] = t
                    rednet.send(sid, {
                        type = "join_accept",
                        data = { slot = slot, hostId = MY_ID },
                    }, PROTOCOL)
                    draw()
                    local count = 1
                    for _ in pairs(remotePlayers) do count = count + 1 end
                    if count >= MAX_PLAYERS then break end
                else
                    rednet.send(sid, {
                        type = "join_deny",
                        data = { reason = "Session full" },
                    }, PROTOCOL)
                end
                end
            elseif type(msg2) == "table" and msg2.type == "lobby_ping" then
                local count = 1
                for _ in pairs(remotePlayers) do count = count + 1 end
                local hostName = (mpConfig.lobbyName and mpConfig.lobbyName ~= "") and mpConfig.lobbyName
                    or ((os.getComputerLabel and os.getComputerLabel()) or ("Computer " .. tostring(MY_ID)))
                rednet.send(sid, {
                    type = "lobby_advertise",
                    data = {
                        hostId = MY_ID,
                        hostName = hostName,
                        mapName = selectedMapName,
                        passworded = (mpConfig.password and mpConfig.password ~= "") and true or false,
                        players = count,
                        maxPlayers = MAX_PLAYERS,
                        protocol = PROTOCOL,
                    },
                }, PROTOCOL)
            end
        end
    end

    broadcast("game_start", {
        hostId   = MY_ID,
        mapIndex = selectedMapIndex,
        mapName  = selectedMapName,
    })

    -- Give clients a moment to verify they have the map.
    local expected = {}
    for id, _ in pairs(remotePlayers) do expected[id] = true end
    local expectedCount = 0
    for _ in pairs(expected) do expectedCount = expectedCount + 1 end
    if expectedCount > 0 then
        local t = os.startTimer(5)
        while true do
            local ev, p1, p2, p3 = os.pullEvent()
            if ev == "rednet_message" and p3 == PROTOCOL and type(p2) == "table" then
                local sid, msg = p1, p2
                if msg.type == "map_missing" and expected[sid] then
                    local missingName = (msg.data and msg.data.mapName) or selectedMapName or "?"
                    mplog("hostLobby: client %s missing map %s", tostring(sid), tostring(missingName))
                    broadcast("start_aborted", { reason = "A player is missing map: " .. tostring(missingName) })
                    term.setBackgroundColor(colors.black); term.clear(); term.setCursorPos(1,2)
                    term.setTextColor(colors.red); print("Start aborted.")
                    term.setTextColor(colors.white); print("A player is missing map: " .. tostring(missingName))
                    term.setTextColor(colors.lightGray); print("Everyone needs the same map installed.")
                    sleep(2)
                    return false
                elseif msg.type == "client_ready" and expected[sid] then
                    expected[sid] = nil
                    local remaining = 0
                    for _ in pairs(expected) do remaining = remaining + 1 end
                    if remaining == 0 then break end
                elseif msg.type == "join_request" then
                    -- ignore late joins during startup window
                end
            elseif ev == "timer" and p1 == t then
                -- timeout: proceed anyway (best effort)
                break
            end
        end
    end

    return true
end

local function clientLobby()
    local w, h = term.getSize()

    local function frame(title)
        term.setBackgroundColor(colors.black); term.clear()
        term.setTextColor(colors.gray)
        for x = 1, w do
            term.setCursorPos(x, 1); term.write(x == 1 and "+" or (x == w and "+" or "-"))
            term.setCursorPos(x, h); term.write(x == 1 and "+" or (x == w and "+" or "-"))
        end
        for y = 2, h - 1 do
            term.setCursorPos(1, y); term.write("|")
            term.setCursorPos(w, y); term.write("|")
        end
        term.setCursorPos(3, 2); term.setTextColor(colors.white); term.write(title)
        term.setCursorPos(3, 3); term.setTextColor(colors.gray); term.write(string.rep("-", w - 4))
    end

    local function line(y, txt, col)
        term.setCursorPos(3, y); term.setTextColor(col or colors.white)
        term.write(string.rep(" ", w - 5))
        term.setCursorPos(3, y); term.write(txt)
    end

    local function scanLobbies()
        local lobbies = {}
        local byId = {}
        rednet.broadcast({ type = "lobby_ping", data = { id = MY_ID } }, PROTOCOL)
        local t = os.startTimer(3)
        while true do
            local ev, p1, p2, p3 = os.pullEvent()
            if ev == "rednet_message" and p3 == PROTOCOL and type(p2) == "table" and p2.type == "lobby_advertise" then
                local d = p2.data or {}
                local hid = d.hostId or p1
                if hid and not byId[hid] then
                    local entry = {
                        hostId = hid,
                        hostName = d.hostName or ("Computer " .. tostring(hid)),
                        mapName = d.mapName or "?",
                        passworded = d.passworded and true or false,
                        players = d.players or 1,
                        maxPlayers = d.maxPlayers or MAX_PLAYERS,
                    }
                    byId[hid] = entry
                    lobbies[#lobbies+1] = entry
                end
            elseif ev == "timer" and p1 == t then
                break
            end
        end
        table.sort(lobbies, function(a,b) return tostring(a.hostName) < tostring(b.hostName) end)
        return lobbies
    end

    local hid = nil
    local browsing = true
    while browsing and not hid do
        frame("LOBBY BROWSER")
        line(5, "Scanning for lobbies on channel: " .. tostring(PROTOCOL), colors.lightGray)
        local lobbies = scanLobbies()
        local items = {
            { label = "Refresh", sub = "Scan again on channel: " .. tostring(PROTOCOL), color = colors.yellow },
            { label = "Direct connect by ID", sub = "Enter a host computer ID manually", color = colors.lightBlue },
        }
        if #lobbies == 0 then
            items[#items+1] = { label = "No lobbies found", sub = "Host must be in lobby on same channel", color = colors.gray }
        end
        for _, lb in ipairs(lobbies) do
            local lock = lb.passworded and "[LOCKED] " or "[OPEN] "
            items[#items+1] = {
                label = lock .. tostring(lb.hostName) .. " (#" .. tostring(lb.hostId) .. ")",
                sub = tostring(lb.mapName) .. "  " .. tostring(lb.players) .. "/" .. tostring(lb.maxPlayers) .. " players",
                color = lb.passworded and colors.orange or colors.lime,
                _lobby = lb,
            }
        end
        local pick = zombies.scrollMenu({
            title = "LOBBY BROWSER [" .. tostring(PROTOCOL) .. "]",
            showLogo = false,
            allowBack = true,
            items = items,
        })
        if not pick then
            browsing = false
        elseif pick == 1 then
            -- refresh
        elseif pick == 2 then
            frame("DIRECT CONNECT")
            line(5, "Enter host computer ID:", colors.yellow)
            term.setCursorPos(3, 7)
            term.setTextColor(colors.white)
            local idStr = read()
            hid = tonumber(idStr)
            if not hid then
                mplog("clientLobby: invalid host id entered: %q", tostring(idStr))
                line(9, "Invalid ID.", colors.red); sleep(1.5)
                hid = nil
            end
        else
            local it = items[pick]
            if it and it._lobby then
                hid = it._lobby.hostId
            end
        end
    end
    if not hid then return false end

    hostId = hid

    frame("JOIN SESSION")
    line(5, "Host: #" .. tostring(hostId), colors.white)
    line(7, "Password (blank for none):", colors.lightGray)
    term.setCursorPos(3, 9)
    term.setTextColor(colors.white)
    local okPw, pw = pcall(read, "*")
    if not okPw or type(pw) ~= "string" then pw = "" end

    rednet.send(hid, { type = "join_request", data = { id = MY_ID, password = pw } }, PROTOCOL)
    mplog("clientLobby: sent join_request to host id=%d", hid)
    line(11, "Connecting...", colors.lightGray)

    local timeout = os.startTimer(10)
    while true do
        local ev, p1, p2, p3 = os.pullEvent()
        if ev == "rednet_message" and p1 == hid and p3 == PROTOCOL then
            local msg = p2
            if type(msg) == "table" then
                if msg.type == "join_accept" then
                    mySlot = msg.data.slot
                    mplog("clientLobby: join_accept received, assigned slot=%s", tostring(mySlot))
                    line(12, "Joined as slot " .. mySlot .. "! Waiting for host...",
                        slotColor(mySlot))
                    break
                elseif msg.type == "join_deny" then
                    local reason = msg.data and msg.data.reason or "?"
                    mplog("clientLobby: join_deny received, reason=%s", tostring(reason))
                    line(12, "Denied: " .. reason, colors.red)
                    sleep(2); return false
                end
            end
        elseif ev == "timer" and p1 == timeout then
            mplog("clientLobby: join_request timed out after 10s waiting on host id=%d", hid)
            line(12, "Timed out.", colors.red); sleep(2); return false
        end
    end

    -- Wait for the host to start the match. Previously unbounded — if
    -- game_start never arrived (host crashed mid-lobby, left the
    -- lobby screen some other way, packet dropped) the client would
    -- sit here forever with zero feedback. Now bounded + logged.
    local gameStartTimeout = os.startTimer(120)
    while true do
        local ev, p1, p2, p3 = os.pullEvent()
        if ev == "rednet_message" and p1 == hostId and p3 == PROTOCOL then
            if type(p2) == "table" and p2.type == "game_start" then
                selectedMapIndex = p2.data and p2.data.mapIndex
                selectedMapName  = p2.data and p2.data.mapName
                mplog("clientLobby: game_start received, mapIndex=%s mapName=%s",
                    tostring(selectedMapIndex), tostring(selectedMapName))
                -- Verify local map availability before committing.
                local maps = (zombies.getMaps and zombies.getMaps()) or {}
                local found = false
                if selectedMapName and selectedMapName ~= "" then
                    for _, m in ipairs(maps) do if m.name == selectedMapName then found = true break end end
                end
                if not found and selectedMapIndex and maps[selectedMapIndex] then
                    -- last-resort index match (older host / name missing)
                    found = true
                end
                if not found then
                    rednet.send(hostId, { type = "map_missing", data = { mapName = selectedMapName, id = MY_ID } }, PROTOCOL)
                    mplog("clientLobby: missing map %s, aborting", tostring(selectedMapName))
                    line(12, "Missing map: " .. tostring(selectedMapName), colors.red)
                    line(13, "Install it, then rejoin.", colors.lightGray)
                    sleep(2)
                    return false
                end
                -- Tell host we're ready (best-effort), then wait briefly for abort.
                rednet.send(hostId, { type = "client_ready", data = { id = MY_ID, mapName = selectedMapName } }, PROTOCOL)
                local abortTimer = os.startTimer(2)
                local aborted = false
                while true do
                    local ev2, a1, a2, a3 = os.pullEvent()
                    if ev2 == "rednet_message" and a1 == hostId and a3 == PROTOCOL and type(a2) == "table" and a2.type == "start_aborted" then
                        local reason = (a2.data and a2.data.reason) or "Host aborted start"
                        line(12, "Start aborted:", colors.red)
                        line(13, tostring(reason), colors.lightGray)
                        sleep(2)
                        aborted = true
                        break
                    elseif ev2 == "timer" and a1 == abortTimer then
                        break
                    end
                end
                if aborted then return false end
                break
            end
        elseif ev == "timer" and p1 == gameStartTimeout then
            mplog("clientLobby: timed out waiting for game_start from host id=%d", hostId)
            line(12, "Host never started the match.", colors.red)
            sleep(2); return false
        end
    end
    return true
end

-- --------------------------------------------------------
--  Main entry point
-- --------------------------------------------------------
local function runMultiplayer()
    local modemName = nil
    for _, pname in ipairs(peripheral.getNames()) do
        local p = peripheral.wrap(pname)
        if p and p.open then modemName = pname; break end
    end

    if not modemName then
        fullScreenMessage("NO MODEM DETECTED", colors.white, {
            { "Attach a wired or wireless modem.", colors.yellow },
        })
        local w, h = term.getSize()
        term.setCursorPos(1, h - 1); term.setTextColor(colors.lightGray)
        term.write(("Press any key"):sub(1, w))
        os.pullEvent("key")
        return
    end
    rednet.open(modemName)

    local choice = showLobbyMenu()
    if choice == "cancel" or not choice then return end

    if choice == "host" then
        role   = "host"
        hostId = MY_ID
        if not hostMapSelect() then mplog("runMultiplayer: hostMapSelect cancelled/failed"); return end
        if not hostLobby() then mplog("runMultiplayer: hostLobby cancelled/failed"); return end
        mplog("runMultiplayer: host lobby complete, starting match")
    else
        role = "client"
        if not clientLobby() then mplog("runMultiplayer: clientLobby returned false, aborting"); return end
        mplog("runMultiplayer: client lobby complete, starting match")
    end

    registerHooks()
    patchZombieModule()

    -- Wire the separate nav/pathfinding debug log (see navlog above).
    -- Installed every session start regardless of navDebugEnabled --
    -- navlog() itself is the gate, so this costs nothing when disabled
    -- and just works immediately if enabled mid-session via
    -- zombies.multiplayer.setNavDebug(true).
    if zombies.modules.nav and zombies.modules.nav.setDebugLogger then
        zombies.modules.nav.setDebugLogger(navlog)
    end
    if zombies.modules.zombie and zombies.modules.zombie.setDebugLogger then
        zombies.modules.zombie.setDebugLogger(navlog)
    end

    -- Host selected from its own local map list, so its index is authoritative.
    -- Clients must resolve by map NAME first: map lists can differ in order/content
    -- between computers, and using the host's index directly can load the wrong map.
    local maps = (zombies.getMaps and zombies.getMaps()) or {}
    local resolvedIndex = nil
    if role == "host" then
        resolvedIndex = selectedMapIndex
        if not resolvedIndex and selectedMapName then
            for i, m in ipairs(maps) do
                if m.name == selectedMapName then resolvedIndex = i; break end
            end
        end
    else
        if selectedMapName and selectedMapName ~= "" then
            for i, m in ipairs(maps) do
                if m.name == selectedMapName then resolvedIndex = i; break end
            end
            if not resolvedIndex then
                mplog("runMultiplayer: client could not resolve map name %q against %d local maps", tostring(selectedMapName), #maps)
            end
        end
        -- last resort: use host index only if name wasn't provided/resolvable
        if not resolvedIndex and selectedMapIndex then
            resolvedIndex = selectedMapIndex
        end
    end
    mplog("runMultiplayer: resolvedIndex=%s selectedMapIndex=%s selectedMapName=%s",
        tostring(resolvedIndex), tostring(selectedMapIndex), tostring(selectedMapName))

    if not resolvedIndex then
        mplog("runMultiplayer: ABORT — could not resolve a map index, showing MAP NOT FOUND")
        fullScreenMessage("MAP NOT FOUND", colors.white, {
            { "Map: " .. tostring(selectedMapName or "?"), colors.yellow },
            { "Download it from the main menu then rejoin.", colors.lightGray },
        })
        local w, h = term.getSize()
        term.setCursorPos(1, h - 1); term.setTextColor(colors.lightGray)
        term.write(("Press any key"):sub(1, w))
        os.pullEvent("key")
        return
    end

    if role == "host" then
        local ps = zombies.game and zombies.game.getPlayer and zombies.game.getPlayer()
        if ps then
            hostPlayerPos.x    = ps.x    or 0
            hostPlayerPos.y    = ps.y    or 0
            hostPlayerPos.z    = ps.z    or 0
            hostPlayerPos.rotY = ps.rotY or 0
        end
    end

    _disconnectReason   = nil
    hostPaused          = false
    _migration.phase    = nil
    _migration.failed   = {}
    _migration.oldHost  = nil
    _lastHostRound      = nil
    _lastHostTransition = nil
    _sessionEnded       = false

    isActive = true
    mplog("runMultiplayer: isActive=true, entering match (mapIndex=%s)", tostring(resolvedIndex))

    local announceMsg = (role == "host")
        and ("Hosting — ID: " .. MY_ID)
        or  ("Joined as P" .. mySlot)

    local _announced = false
    engine.events.on("round.transition", function()
        if not _announced then
            _announced = true
            if zombies.game and engine.hud.announce then
                engine.hud.announce(announceMsg, 5)
            end
        end
    end)

    -- IMPORTANT: zombies.initGame() is non-blocking. It loads the map and
    -- flips gameState to "playing", then returns immediately — the
    -- actual match plays out afterwards via game.lua's own dispatcher
    -- loop (game.run()) calling gameLoop() on its next iteration.
    --
    -- Session teardown must NOT happen here, right after initGame()
    -- returns, because the match hasn't started yet at that point —
    -- doing so used to clear isActive a split second after the map
    -- loaded, before a single multiplayer frame had rendered. All
    -- teardown now happens exclusively in the game.state_changed hook
    -- (see registerHooks above), which fires when the match genuinely
    -- ends, no matter how long that takes or how deep the call stack
    -- has unwound by then.
    if not zombies.initGame then
        mplog("runMultiplayer: ABORT — zombies.initGame is nil, core game API not available")
        isActive = false
        return
    end

    local ok, err = pcall(zombies.initGame, resolvedIndex)

    -- Stamp timers now, AFTER the blocking load, so the timeout window
    -- measures real silence from the host during actual gameplay —
    -- not however long map loading happened to take on this machine.
    local nowT = now()
    _lastBroadcastTime = 0
    _lastTimeoutSweep  = 0
    _lastHostSeen      = nowT
    _lastPingSend      = 0
    for id in pairs(remotePlayers) do _lastSeen[id] = nowT end

    if not ok then
        mplog("runMultiplayer: zombies.initGame(%s) THREW AN ERROR: %s", tostring(resolvedIndex), tostring(err))
        -- initGame errored partway through — state may be inconsistent,
        -- so force a clean return to the menu rather than continuing.
        isActive = false
        if zombies.game and zombies.game.setState then
            pcall(zombies.game.setState, "main_menu")
        end
    else
        mplog("runMultiplayer: zombies.initGame(%s) returned normally", tostring(resolvedIndex))
    end
end

-- --------------------------------------------------------
--  Public API
-- --------------------------------------------------------

local function runMultiplayerSettings()
    while true do
        local name = (mpConfig.lobbyName and mpConfig.lobbyName ~= "") and mpConfig.lobbyName or ("Computer " .. tostring(MY_ID))
        local items = {
            { label = "Lobby name", sub = "Current: " .. tostring(name) },
            { label = "Rednet channel/protocol", sub = "Current: " .. tostring(PROTOCOL) },
            { label = "Host password", sub = (mpConfig.password and mpConfig.password ~= "") and "Set (hidden)" or "None (open lobby)" },
            { label = "Back", sub = "" },
        }
        local choice = zombies.scrollMenu({
            title = "MULTIPLAYER SETTINGS",
            showLogo = false,
            allowBack = true,
            items = items,
        })
        if not choice or choice == 4 then return end
        if choice == 1 then
            term.setBackgroundColor(colors.black)
            term.setTextColor(colors.white)
            term.clear()
            local w, h = term.getSize()
            term.setCursorPos(2, math.max(1, math.floor(h/2)-1))
            term.write("Lobby name (blank = computer name/id):")
            term.setCursorPos(2, math.max(2, math.floor(h/2)+1))
            local v = read()
            if type(v) == "string" then
                v = v:gsub("^%s+","" ):gsub("%s+$","")
                mpConfig.lobbyName = v
                saveMpConfig()
            end
        elseif choice == 2 then
            term.setBackgroundColor(colors.black)
            term.setTextColor(colors.white)
            term.clear()
            local w, h = term.getSize()
            term.setCursorPos(2, math.max(1, math.floor(h/2)-1))
            term.write("Rednet protocol/channel (blank = default CCZ_MP):")
            term.setCursorPos(2, math.max(2, math.floor(h/2)+1))
            local v = read()
            if type(v) == "string" then
                v = v:gsub("^%s+","" ):gsub("%s+$","")
                if v == "" then v = "CCZ_MP" end
                PROTOCOL = v
                mpConfig.protocol = v
                saveMpConfig()
            end
        elseif choice == 3 then
            term.setBackgroundColor(colors.black)
            term.setTextColor(colors.white)
            term.clear()
            local w, h = term.getSize()
            term.setCursorPos(2, math.max(1, math.floor(h/2)-1))
            term.write("Host password (blank = no password):")
            term.setCursorPos(2, math.max(2, math.floor(h/2)+1))
            local okv, v = pcall(read, "*")
            if not okv or type(v) ~= "string" then v = "" end
            mpConfig.password = v
            saveMpConfig()
        end
    end
end

local function runMultiplayerMenu()
    while true do
        local choice = zombies.scrollMenu({
            title = "MULTIPLAYER",
            showLogo = false,
            allowBack = true,
            items = {
                { label = "Play Multiplayer", sub = "Host or join a session" },
                { label = "Settings", sub = "Channel/protocol and password" },
                { label = "Back", sub = "" },
            },
        })
        if not choice or choice == 3 then return end
        if choice == 1 then
            runMultiplayer()
            return
        elseif choice == 2 then
            runMultiplayerSettings()
        end
    end
end

zombies.multiplayer = {
    getRole          = function() return role end,
    isHost           = function() return role == "host" end,
    isClient         = function() return role == "client" end,
    isActive         = function() return isActive end,

    -- Interpolated, display-ready remote player positions.
    getRemotePlayers = getInterpolatedPlayers,
    getShadowZombies = function() return shadowZombies end,

    -- Roster + connection info for the HUD panel.
    getStats = function()
        local list = {}
        local ps = zombies.game and zombies.game.getPlayer and zombies.game.getPlayer()
        list[#list + 1] = { id = MY_ID, slot = mySlot, isSelf = true, ping = 0,
            isDowned = ps and ps.isDowned or false }
        for id, p in pairs(remotePlayers) do
            list[#list + 1] = {
                id       = id,
                slot     = p.slot,
                isSelf   = false,
                ping     = (role == "host") and 0 or nil,
                isDowned = p.isDowned or false,
            }
        end
        table.sort(list, function(a, b) return a.slot < b.slot end)
        return {
            role      = role,
            players   = list,
            count     = #list,
            maxCount  = MAX_PLAYERS,
            ping      = _lastPingMs,
            mapName   = selectedMapName,
        }
    end,

    -- Lets game.lua resolve this file's own path reliably instead
    -- of re-guessing prefixes; avoids the stale-fallback bug this
    -- rewrite fixes.
    getInitPath = function(...)
        local args = { ... }
        return (args[1] or "") .. "mods/ccz_multiplayer/init.lua"
    end,

    -- --------------------------------------------------------
    --  Pause propagation (CoD-style).
    --  game.lua calls notifyLocalPause(true/false) whenever the
    --  LOCAL player opens/closes their own pause menu. Semantics:
    --   * Host pausing:   broadcast to every client so their view
    --                      freezes too (mirrors the host's own
    --                      simulation actually stopping).
    --   * Client pausing: no broadcast at all — the host and every
    --                      other client keep playing in real time,
    --                      exactly like a CoD lobby.
    -- --------------------------------------------------------
    notifyLocalPause = function(paused)
        if not isActive or role ~= "host" then return end
        broadcast(paused and "pause" or "unpause", {})
    end,

    -- Client-side: true while the HOST has paused. game.lua checks
    -- this to show a blocking "host has paused" screen instead of
    -- the client's own resumable pause menu.
    isRemotePaused = function()
        return role == "client" and hostPaused
    end,

    launch           = runMultiplayer,
    _onRednetMessage = handleRednetMessage,
    -- Exposed for tests: deterministic host-election helper (lowest
    -- rednet id among a list of surviving clients).
    _lowestId        = lowestId,
    _onGameTick      = function()
        hostNetworkTick()
        clientNetworkTick()
    end,

    -- Ally revive (see entity.updateReviveHold's remoteTargetId
    -- branch). targetId is another player's rednet id, host or
    -- client. Only the host is authoritative over anyone's
    -- isDowned/health, so a client always relays through sendToHost;
    -- the host applies immediately since it IS the authority.
    requestRevive = function(targetId)
        if not isActive then return end
        if role == "host" then
            applyRevive(targetId, MY_ID)
        elseif role == "client" then
            sendToHost("revive_request", { targetId = targetId })
        end
    end,

    -- Exposed so game.lua can log into the same debug file when
    -- diagnosing multiplayer-specific issues (e.g. round/spawn state
    -- across repeated matches) — always safe to call even outside an
    -- active session, just tags entries with role="-".
    log = mplog,

    -- Separate, dedicated nav/pathfinding debug log (see navlog above).
    -- OFF by default -- this is verbose (every flow-field rebuild, plus
    -- a per-zombie sample once a second) and would drown out mp_log.txt
    -- if merged with it. Turn on with
    -- zombies.multiplayer.setNavDebug(true) then check
    -- mods/ccz_multiplayer/nav_log.txt for rebuild seed lists and
    -- per-zombie flow direction + distance-to-every-target samples.
    setNavDebug = function(enabled)
        navDebugEnabled = enabled and true or false
        navlog("nav debug logging %s", navDebugEnabled and "ENABLED" or "disabled")
    end,
    navLog = navlog,
}

-- --------------------------------------------------------
--  Content > Downloaded Mods registration.
--  Purely additive: Play > Multiplayer (launchMultiplayer() in
--  game.lua) keeps working exactly as before, unchanged. This just
--  gives the mod a second, equivalent front door through the mods
--  list, using the same runMultiplayer entry point so there's only
--  ever one actual launch path to keep in sync.
-- --------------------------------------------------------
if engine.menu and engine.menu.register then
    engine.menu.register({
        id       = "ccz_multiplayer",
        label    = "Multiplayer",
        category = "gamepack",
        onOpen   = runMultiplayerMenu,
    })
end

mplog("module loaded (v0.7.17)")
print("[CCZ_MP] Multiplayer mod loaded (v0.7.17). Select Multiplayer from the Play menu.")
print("[CCZ_MP] Debug log: mods/ccz_multiplayer/mp_log.txt")
print("[CCZ_MP] Nav debug log (off by default, enable via zombies.multiplayer.setNavDebug(true)): mods/ccz_multiplayer/nav_log.txt")

end
