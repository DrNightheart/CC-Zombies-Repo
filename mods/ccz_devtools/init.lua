return function(engine, zombies)
    local TOGGLE_KEY = keys.backslash
    local CFG_PATH = (_G._RZ_BASE or "") .. "mods/ccz_devtools/config.json"

    local cfg = {
        startRound = nil,
        startPoints = nil,
        startGodMode = false,
        startAllPerks = false,
        refillAmmoOnStart = false,
    }

    local function loadCfg()
        if not (fs and fs.exists and fs.exists(CFG_PATH)) then return end
        local ok, f = pcall(fs.open, CFG_PATH, "r")
        if not ok or not f then return end
        local raw = f.readAll(); f.close()
        local ok2, data = pcall(textutils.unserializeJSON, raw)
        if ok2 and type(data) == "table" then
            for k,v in pairs(data) do cfg[k] = v end
        end
    end

    local function saveCfg()
        pcall(function()
            local f = fs.open(CFG_PATH, "w")
            if not f then return end
            f.write(textutils.serializeJSON(cfg))
            f.close()
        end)
    end

    loadCfg()

    local function getPlayer()
        if zombies.game and zombies.game.getPlayer then return zombies.game.getPlayer() end
    end
    local function getRoundState()
        if zombies.game and zombies.game.getRoundState then return zombies.game.getRoundState() end
    end

    local function notify(text)
        if engine.hud and engine.hud.announce then pcall(engine.hud.announce, text, 2) end
    end

    local function prompt(label)
        local w, h = term.getSize()
        term.setCursorPos(1, h)
        term.setBackgroundColor(colors.black)
        term.setTextColor(colors.yellow)
        term.clearLine()
        term.write(label)
        term.setTextColor(colors.white)
        local ok, line = pcall(read)
        if not ok then return nil end
        return line
    end

    local function info(msg)
        local w, h = term.getSize()
        term.setCursorPos(1, h)
        term.setBackgroundColor(colors.black)
        term.setTextColor(colors.lightGray)
        term.clearLine()
        term.write(tostring(msg))
        term.setTextColor(colors.white)
        sleep(0.8)
    end

    local function doGivePoints()
        local p = getPlayer(); if not p then return info("No active player (start a run first)") end
        local n = tonumber(prompt("Give points: "))
        if not n then return end
        p.points = (p.points or 0) + n
        info(("Points: %d"):format(p.points or 0))
    end

    local function doHeal()
        local p = getPlayer(); if not p then return info("No active player (start a run first)") end
        p.health = p.maxHealth or 100
        p.isDowned = false
        info("Healed")
    end

    local function doGod()
        local p = getPlayer(); if not p then return info("No active player (start a run first)") end
        p._godMode = not p._godMode
        info("God mode: " .. (p._godMode and "ON" or "OFF"))
    end

    local function doRefillAmmo()
        local p = getPlayer(); if not p then return info("No active player (start a run first)") end
        local wpn = p.currentWeapon
        if not wpn then return info("No weapon") end
        wpn.ammo = wpn.maxAmmo or wpn.ammo
        wpn.reserveAmmo = wpn.maxReserve or wpn.reserveAmmo
        if p.weapons then
            for _, w in ipairs(p.weapons) do
                w.ammo = w.maxAmmo or w.ammo
                w.reserveAmmo = w.maxReserve or w.reserveAmmo
            end
        end
        info("Ammo refilled")
    end

    local function doNuke()
        local zm = zombies.modules and zombies.modules.zombie
        if zm and zm.nukeAll then zm.nukeAll(); info("Nuked all zombies") else info("Nuke unavailable") end
    end

    local function doRound()
        local rs = getRoundState()
        local cur = rs and rs.currentRound or "?"
        local n = tonumber(prompt(("Round (current %s): "):format(tostring(cur))))
        if not n then return end
        local zm = zombies.modules and zombies.modules.zombie
        if zm and zm.setRound then zm.setRound(n); info("Round set to " .. tostring(n)) else info("Round set unavailable") end
    end

    local function doSpawn()
        local t = prompt("Zombie type (blank=normal): ")
        local zType = (t and t ~= "") and t or nil
        local zm = zombies.modules and zombies.modules.zombie
        if not (zm and zm.spawnZombie) then return info("Spawn unavailable") end
        local z = zm.spawnZombie(zType)
        if z then info(("Spawned %s"):format(tostring(z.type or "normal"))) else info("Spawn failed") end
    end

    local function doTeleport()
        local p = getPlayer(); if not p then return info("No active player (start a run first)") end
        local s = prompt("Teleport x y z: ")
        if not s then return end
        local x,y,z = s:match("^(%S+)%s+(%S+)%s+(%S+)$")
        x,y,z = tonumber(x), tonumber(y), tonumber(z)
        if not (x and y and z) then return info("Usage: x y z") end
        p.x, p.y, p.z = x, y, z
        info(("Teleported to %.1f %.1f %.1f"):format(x,y,z))
    end

    local function doGivePerk()
        local ent = zombies.modules and zombies.modules.entity
        if not ent then return info("Entity module unavailable") end
        local s = prompt("Perk id (blank=list): ")
        if not s then return end
        if s == "" then
            if ent.ALL_PERKS then
                for _, id in ipairs(ent.ALL_PERKS) do print("  " .. tostring(id)) end
                prompt("Press Enter...")
            end
            return
        end
        local ok, err = pcall(ent.grantPerk, s)
        if ok then info("Granted " .. s) else info("Perk failed: " .. tostring(err)) end
    end

    local function doPowerup()
        local pu = zombies.modules and zombies.modules.powerups
        if not (pu and pu.spawnAt) then return info("Powerups unavailable") end
        local s = prompt("Powerup id (nuke/double_points/insta_kill/max_ammo/fire_sale/free_perk): ")
        if not s or s == "" then return end
        local p = getPlayer(); if not p then return info("No active player (start a run first)") end
        local ok = pcall(pu.spawnAt, s, p.x, p.y, p.z)
        info(ok and ("Spawned " .. s) or ("Failed: " .. s))
    end

    local function doStatus()
        local p = getPlayer(); local rs = getRoundState()
        if not p then return info("No active player (start a run first)") end
        local msg = ("HP %s/%s Pts %s Round %s Pos %.1f,%.1f,%.1f"):format(
            tostring(p.health), tostring(p.maxHealth), tostring(p.points),
            tostring(rs and rs.currentRound), p.x or 0, p.y or 0, p.z or 0)
        print(msg)
        prompt("Press Enter...")
    end

    local function doScreenshot()
        local w, h = term.getSize()
        local renderWin = engine.render and engine.render.getWindow and engine.render.getWindow()
        if not renderWin then return info("No render window") end
        local rows = {}
        for y = 1, h do
            local _, _, bg = renderWin.getLine(y)
            rows[y] = bg
        end
        local out = {}
        for dy = 0, 7 do
            local sy = math.min(h, math.floor(dy * h / 8) + 1)
            local src = rows[sy] or ""
            local line = {}
            for dx = 0, 25 do
                local sx = math.min(w, math.floor(dx * w / 26) + 1)
                line[#line+1] = src:sub(sx, sx)
            end
            out[#out+1] = table.concat(line)
        end
        local path = (_G._RZ_BASE or "") .. "screenshot.nfp"
        local f = fs.open(path, "w")
        if f then f.write(table.concat(out, "\n")); f.close(); info("Saved " .. path) else info("Save failed") end
    end

    local function cfgSummary()
        local parts = {}
        if cfg.startRound then parts[#parts+1] = "round=" .. tostring(cfg.startRound) end
        if cfg.startPoints then parts[#parts+1] = "points=" .. tostring(cfg.startPoints) end
        if cfg.startGodMode then parts[#parts+1] = "god=on" end
        if cfg.startAllPerks then parts[#parts+1] = "allPerks=on" end
        if cfg.refillAmmoOnStart then parts[#parts+1] = "refillAmmo=on" end
        return (#parts > 0) and table.concat(parts, ", ") or "none"
    end

    local function doSetStartRound()
        local n = tonumber(prompt("Start round for next run (blank=clear): "))
        if not n then cfg.startRound = nil else cfg.startRound = math.floor(n) end
        saveCfg(); info("Next-run start round: " .. tostring(cfg.startRound or "none"))
    end

    local function doSetStartPoints()
        local n = tonumber(prompt("Start points for next run (blank=clear): "))
        if not n then cfg.startPoints = nil else cfg.startPoints = math.floor(n) end
        saveCfg(); info("Next-run points: " .. tostring(cfg.startPoints or "none"))
    end

    local function doToggleStartGod()
        cfg.startGodMode = not cfg.startGodMode
        saveCfg(); info("Next-run god mode: " .. (cfg.startGodMode and "ON" or "OFF"))
    end

    local function doToggleStartPerks()
        cfg.startAllPerks = not cfg.startAllPerks
        saveCfg(); info("Next-run all perks: " .. (cfg.startAllPerks and "ON" or "OFF"))
    end

    local function doToggleStartRefill()
        cfg.refillAmmoOnStart = not cfg.refillAmmoOnStart
        saveCfg(); info("Next-run refill ammo: " .. (cfg.refillAmmoOnStart and "ON" or "OFF"))
    end

    local function doClearNextRun()
        cfg.startRound=nil; cfg.startPoints=nil; cfg.startGodMode=false; cfg.startAllPerks=false; cfg.refillAmmoOnStart=false
        saveCfg(); info("Next-run setup cleared")
    end

    local function applyNextRunSetup()
        local p = getPlayer()
        if not p then return end
        if cfg.startPoints then p.points = (p.points or 0) + cfg.startPoints end
        if cfg.startGodMode then p._godMode = true end
        if cfg.refillAmmoOnStart then
            if p.weapons then for _,w in ipairs(p.weapons) do w.ammo=w.maxAmmo or w.ammo; w.reserveAmmo=w.maxReserve or w.reserveAmmo end end
        end
        if cfg.startAllPerks then
            local ent = zombies.modules and zombies.modules.entity
            if ent and ent.ALL_PERKS and ent.grantPerk then
                for _, id in ipairs(ent.ALL_PERKS) do pcall(ent.grantPerk, id) end
            end
        end
        if cfg.startRound and cfg.startRound > 1 then
            local zm = zombies.modules and zombies.modules.zombie
            if zm and zm.setRound then pcall(zm.setRound, cfg.startRound) end
        end
        if cfgSummary() ~= "none" then notify("Dev Tools setup applied") end
    end

    local function buildSetupMenuItems()
        return {
            { label = "Next-run setup",      sub = "Current: " .. cfgSummary(),      fn = nil, header = true },
            { label = "Set start round",     sub = "Challenge: start on round N",     fn = doSetStartRound },
            { label = "Set start points",    sub = "Extra starting points",           fn = doSetStartPoints },
            { label = "Toggle start god",    sub = "God mode on next run",            fn = doToggleStartGod },
            { label = "Toggle start perks",  sub = "Grant all perks on start",        fn = doToggleStartPerks },
            { label = "Toggle start refill", sub = "Refill ammo on start",            fn = doToggleStartRefill },
            { label = "Clear next-run setup",sub = "Remove all next-run settings",   fn = doClearNextRun },
            { label = "Back",                sub = "",                               fn = nil },
        }
    end

    local function buildLiveMenuItems()
        return {
            { label = "Current-run tools", sub = "Affects the active paused game", fn = nil, header = true },
            { label = "Status",          sub = "Show player/round info",       fn = doStatus },
            { label = "Give points",     sub = "Add points",                  fn = doGivePoints },
            { label = "Heal",            sub = "Restore health",              fn = doHeal },
            { label = "Toggle god mode", sub = "Block damage (if supported)", fn = doGod },
            { label = "Refill ammo",     sub = "Refill current/all weapons",  fn = doRefillAmmo },
            { label = "Nuke zombies",    sub = "Kill all zombies",            fn = doNuke },
            { label = "Set round",       sub = "Jump to round",               fn = doRound },
            { label = "Spawn zombie",    sub = "Spawn a zombie type",         fn = doSpawn },
            { label = "Teleport",        sub = "Set player x y z",            fn = doTeleport },
            { label = "Give perk",       sub = "Grant perk by id",            fn = doGivePerk },
            { label = "Spawn powerup",   sub = "Drop a powerup at player",    fn = doPowerup },
            { label = "Screenshot",      sub = "Save render to screenshot.nfp", fn = doScreenshot },
            { label = "Back",            sub = "",                             fn = nil },
        }
    end

    local function runMenu(buildItems, title)
        while true do
            local menuItems = buildItems()
            local items = {}
            for i, it in ipairs(menuItems) do
                items[i] = { label = (it.header and ("-- " .. it.label .. " --") or it.label), sub = it.sub }
            end
            local choice = zombies.scrollMenu({
                title = title or "DEV TOOLS",
                items = items,
                allowBack = true,
            })
            if not choice then return end
            local it = menuItems[choice]
            if not it or it.header then
                -- headers are informational
            elseif not it.fn then
                return
            else
                local ok, err = pcall(it.fn)
                if not ok then
                    term.setBackgroundColor(colors.black); term.setTextColor(colors.red)
                    term.clear(); term.setCursorPos(1,1)
                    print("Dev Tools error:\n" .. tostring(err))
                    print("\nPress any key...")
                    os.pullEvent("key")
                end
            end
        end
    end

    local function runSetupMenu() runMenu(buildSetupMenuItems, "DEV TOOLS (NEXT RUN)") end
    local function runLiveMenu() runMenu(buildLiveMenuItems, "DEV TOOLS (IN-GAME)") end

    -- In-game quick console (backslash). Blocks game loop while open (dev pause).
    local consoleOpen = false
    local function openConsole()
        if consoleOpen then return end
        consoleOpen = true
        local w, h = term.getSize()
        term.setBackgroundColor(colors.black)
        term.setTextColor(colors.yellow)
        term.setCursorPos(1, h)
        term.clearLine()
        print("")
        print("[DevTools] console (type 'help' or 'menu' or 'exit')")
        while true do
            term.setBackgroundColor(colors.black)
            term.setTextColor(colors.yellow)
            term.write("> ")
            term.setTextColor(colors.white)
            local ok, line = pcall(read)
            if not ok or not line then break end
            line = line:match("^%s*(.-)%s*$")
            if line == "" or line:lower() == "exit" then break end
            if line:lower() == "help" then
                print("commands: help menu status give <n> heal god refill nuke round <n> spawn [type] tp <x> <y> <z> perk <id> perks powerup <id> screenshot exit")
            elseif line:lower() == "menu" then
                runLiveMenu(); break
            elseif line:lower() == "status" then doStatus()
            elseif line:lower() == "heal" then doHeal()
            elseif line:lower() == "god" then doGod()
            elseif line:lower() == "refill" then doRefillAmmo()
            elseif line:lower() == "nuke" then doNuke()
            elseif line:lower() == "perks" then
                local ent = zombies.modules and zombies.modules.entity
                if ent and ent.ALL_PERKS then for _, id in ipairs(ent.ALL_PERKS) do print("  "..tostring(id)) end end
            elseif line:lower() == "screenshot" then doScreenshot()
            else
                local verb, rest = line:match("^(%S+)%s*(.-)$")
                verb = (verb or ""):lower()
                if verb == "give" then local n=tonumber(rest); if n then local p=getPlayer(); if p then p.points=(p.points or 0)+n; print("points="..tostring(p.points)) end else print("Usage: give <n>") end
                elseif verb == "round" then local n=tonumber(rest); if n then local zm=zombies.modules and zombies.modules.zombie; if zm and zm.setRound then zm.setRound(n); print("round="..tostring(n)) end else print("Usage: round <n>") end
                elseif verb == "spawn" then local zm=zombies.modules and zombies.modules.zombie; local z = zm and zm.spawnZombie and zm.spawnZombie((rest~="" and rest) or nil); print(z and ("spawned "..tostring(z.type)) or "spawn failed")
                elseif verb == "tp" then local x,y,z = rest:match("^(%S+)%s+(%S+)%s+(%S+)$"); x,y,z=tonumber(x),tonumber(y),tonumber(z); local p=getPlayer(); if x and y and z and p then p.x,p.y,p.z=x,y,z; print("teleported") else print("Usage: tp <x> <y> <z>") end
                elseif verb == "perk" then local ent=zombies.modules and zombies.modules.entity; if ent and ent.grantPerk and rest~="" then local ok,err=pcall(ent.grantPerk,rest); print(ok and ("granted "..rest) or ("failed "..tostring(err))) else print("Usage: perk <id>") end
                elseif verb == "powerup" then local pu=zombies.modules and zombies.modules.powerups; local p=getPlayer(); if pu and pu.spawnAt and p and rest~="" then pcall(pu.spawnAt,rest,p.x,p.y,p.z); print("spawned "..rest) else print("Usage: powerup <id>") end
                else
                    print("Unknown command: " .. verb .. " (try 'help')")
                end
            end
        end
        consoleOpen = false
        term.setBackgroundColor(colors.black)
        term.setTextColor(colors.white)
        term.clear()
        term.setCursorPos(1,1)
    end

    if engine.events and engine.events.on then
        engine.events.on("input.key", function(data)
            if not data then return end
            if data.code == TOGGLE_KEY and not consoleOpen then
                -- Open Dev Tools safely via pause-menu flow (raw console corrupts live render window).
                _G._RZ_DEVTOOLS_REQUEST = true
            end
        end)
    end

    if engine.menu and engine.menu.register then
        engine.menu.register({
            id     = "ccz_devtools",
            label  = "Dev Tools",
            category = "mod",
            onOpen = runSetupMenu,       -- out-of-game: next-run setup
            onOpenInGame = runLiveMenu,  -- paused in-game: live tools
        })
    end

    if engine.events and engine.events.on then
        local applied = false
        engine.events.on("round.start", function(data)
            if data and data.round == 1 and not applied then
                applied = true
                notify("DEV TOOLS ENABLED")
                pcall(applyNextRunSetup)
            end
        end)
    end

    print("[CCMod] Dev Tools loaded. Press \\ (backslash) in-game to open Dev Tools (pause menu).")
end
