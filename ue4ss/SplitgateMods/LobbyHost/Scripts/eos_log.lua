-- ============================================================================
-- LobbyHost EOS-ID Reader: eos_log.lua
-- Incremental O(1) byte-offset reader on %LOCALAPPDATA%/PortalWars2/Saved/Logs/PortalWars2.log
-- Extracts rename-proof EOS IDs (eos:<hex>) + platform without EVER reading FUniqueNetIdRepl!
-- ============================================================================

local EosLog = {
    _v2 = true,
}

local MAX_STARTUP_TAIL_BYTES = 524288
local MAX_POLL_CHUNK_BYTES = 65536
local POLL_THROTTLE_SEC = 1.5
local UNRESOLVED_EOF_TIMEOUT_SEC = 20.0

local State = {
    log_path = "",
    offset = 0,
    by_name = {},
    by_eos = {},
    unresolved_since = {},
    on_discover = nil,
    last_read_at = -100,
    total_lines_parsed = 0,
    total_discoveries = 0,
}

local function ResolveLogPath()
    local localAppData = os.getenv("LOCALAPPDATA")
    if type(localAppData) == "string" and #localAppData > 0 then
        return localAppData:gsub("\\", "/"):gsub("/+$", "") .. "/PortalWars2/Saved/Logs/PortalWars2.log"
    end
    local userProf = os.getenv("USERPROFILE")
    if type(userProf) == "string" and #userProf > 0 then
        return userProf:gsub("\\", "/"):gsub("/+$", "") .. "/AppData/Local/PortalWars2/Saved/Logs/PortalWars2.log"
    end
    return ""
end

local function UrlDecode(s)
    if type(s) ~= "string" then return "" end
    local out = s:gsub("+", " ")
    out = out:gsub("%%(%x%x)", function(hex)
        local n = tonumber(hex, 16)
        return n and string.char(n) or ""
    end)
    return out
end

local function ParseLogLine(Core, line)
    if type(line) ~= "string" or #line < 16 then return nil end

    local hex = line:match("EOS=%[([0-9a-fA-F]+)%]")
        or line:match("EOS:([0-9a-fA-F]+)")
    if not hex or #hex < 16 then
        return nil
    end

    local rawName = line:match("%?Name=([^%?]+)%?")
        or line:match("%?Name=([^%?]+)%s+userId:")
        or line:match("%?Name=([^%?%s&]+)")
        or line:match("Name=([^%?&,]+)")
    if not rawName or #rawName == 0 then
        return nil
    end

    local name = Core.Trim(UrlDecode(rawName))
    if #name == 0 then return nil end

    local plat = line:match("OnlinePlatform=([^%?%s&,]+)")
        or line:match("platform:%s*([%w_%-]+)")
        or ""
    plat = Core.Trim(UrlDecode(plat))

    return {
        name = name,
        raw_eos = hex:lower(),
        eos_id = "eos:" .. hex:lower(),
        platform = plat,
    }
end

local function RecordDiscovery(ctx, parsed)
    if not parsed then return end
    local nameLow = parsed.name:lower()
    local eosId = parsed.eos_id
    local prev = State.by_name[nameLow]
    local isNew = (not prev) or (prev.eos_id ~= eosId) or (#parsed.platform > 0 and prev.platform ~= parsed.platform)

    local rec = {
        name = parsed.name,
        raw_eos = parsed.raw_eos,
        eos_id = eosId,
        platform = (#parsed.platform > 0) and parsed.platform or (prev and prev.platform or ""),
        last_seen = os.time(),
    }
    State.by_name[nameLow] = rec
    State.by_eos[eosId] = rec

    if isNew then
        State.total_discoveries = State.total_discoveries + 1
        ctx.DebugLog(string.format("[EosLog] Bound '%s' -> %s (platform=%s)",
            rec.name, rec.eos_id, #rec.platform > 0 and rec.platform or "?"))
        if type(State.on_discover) == "function" then
            pcall(State.on_discover, ctx, rec)
        end
    end
end

local function ReadChunkAndParse(ctx, f, maxBytes)
    local cur = f:seek()
    local size = f:seek("end")
    if not size then return 0 end
    if size < cur then
        cur = 0
    end
    if size <= cur then
        State.offset = size
        return 0
    end

    local toRead = math.min(maxBytes, size - cur)
    f:seek("set", cur)
    local chunk = f:read(toRead)
    if not chunk or #chunk == 0 then
        return 0
    end

    local lastNl = chunk:match(".*()\n")
    if not lastNl then
        -- Wait for a complete line unless a single line exceeds maxBytes
        if toRead >= maxBytes then
            State.offset = cur + #chunk
        end
        return 0
    end

    local complete = chunk:sub(1, lastNl)
    State.offset = cur + lastNl

    if not complete:find("EOS", 1, true) then
        return 0
    end

    local Core = ctx.Core
    local linesCount = 0
    for line in complete:gmatch("([^\r\n]+)") do
        linesCount = linesCount + 1
        State.total_lines_parsed = State.total_lines_parsed + 1
        local parsed = ParseLogLine(Core, line)
        if parsed then
            RecordDiscovery(ctx, parsed)
        end
    end
    return linesCount
end

local function HasUnresolvedRemoteHuman(ctx, tickCount, hostCtx, unresolvedOut)
    local Core = ctx.Core
    local now = os.clock()
    local anyUnresolved = false

    if hostCtx == "match" and type(ctx.GetTickPlayers) == "function" then
        local tickPlayers = ctx.GetTickPlayers(tickCount)
        local hostPC = ctx.Engine and ctx.Engine:GetHostPlayerController(false) or nil
        local hostPS = Core.IsValidObj(hostPC) and Core.SafeGet(hostPC, "PlayerState") or nil
        local hostPsAddr = Core.IsValidObj(hostPS) and Core.GetAddressKey(hostPS) or ""
        for i = 1, #tickPlayers do
            local entry = tickPlayers[i]
            if not entry.is_bot and entry.addr ~= hostPsAddr then
                local name = Core.GetPlayerNameSafe(entry.ps)
                if type(name) == "string" and #name > 0 and name ~= "<Unknown>" and not EosLog.Lookup(name) then
                    local nLow = name:lower()
                    local since = State.unresolved_since[nLow]
                    if not since or (now - since) < UNRESOLVED_EOF_TIMEOUT_SEC then
                        anyUnresolved = true
                        if unresolvedOut then unresolvedOut[#unresolvedOut + 1] = nLow end
                    end
                end
            end
        end
        return anyUnresolved
    end

    if hostCtx == "lobby" and type(ctx.GetConnectedPlayers) == "function" then
        local players = ctx.GetConnectedPlayers(true, tickCount)
        for i = 1, #players do
            local p = players[i]
            if p and not p.is_bot and not p.is_host and type(p.name) == "string" and #p.name > 0 and not EosLog.Lookup(p.name) then
                local nLow = p.name:lower()
                local since = State.unresolved_since[nLow]
                if not since or (now - since) < UNRESOLVED_EOF_TIMEOUT_SEC then
                    anyUnresolved = true
                    if unresolvedOut then unresolvedOut[#unresolvedOut + 1] = nLow end
                end
            end
        end
    end
    return anyUnresolved
end

function EosLog.Poll(ctx, force)
    if type(State.log_path) ~= "string" or #State.log_path == 0 then
        return 0
    end
    local now = os.clock()
    if not force and (now - State.last_read_at) < POLL_THROTTLE_SEC then
        return 0
    end
    State.last_read_at = now

    local f = io.open(State.log_path, "rb")
    if not f then return 0 end

    local size = f:seek("end") or 0
    if size < State.offset then
        State.offset = 0
    end
    if (size - State.offset) > MAX_STARTUP_TAIL_BYTES then
        State.offset = math.max(0, size - MAX_STARTUP_TAIL_BYTES)
    end
    if size == State.offset then
        f:close()
        return 0
    end

    local parsedTotal = 0
    local steps = 0
    while State.offset < size and steps < 8 do
        steps = steps + 1
        f:seek("set", State.offset)
        local prevOff = State.offset
        parsedTotal = parsedTotal + ReadChunkAndParse(ctx, f, MAX_POLL_CHUNK_BYTES)
        if State.offset <= prevOff then break end
    end
    f:close()
    return parsedTotal
end

function EosLog.PollNow(ctx)
    State.unresolved_since = {}
    return EosLog.Poll(ctx, true)
end

function EosLog.ForEachDiscovered(fn)
    if type(fn) ~= "function" then return end
    for _, rec in pairs(State.by_name) do
        fn(rec)
    end
end

function EosLog.Lookup(name, eosOrUid)
    if type(eosOrUid) == "string" and #eosOrUid > 0 then
        local k = eosOrUid:lower()
        if State.by_eos[k] then return State.by_eos[k] end
        if State.by_eos["eos:" .. k] then return State.by_eos["eos:" .. k] end
    end
    if type(name) == "string" and #name > 0 then
        local n = name:lower():match("^%s*(.-)%s*$")
        if State.by_name[n] then return State.by_name[n] end
    end
    return nil
end

function EosLog.SetDiscoverCallback(fn)
    State.on_discover = fn
end

function EosLog.Reload(ctx, reason)
    if #State.log_path == 0 then
        State.log_path = ResolveLogPath()
    end
    EosLog.Poll(ctx, true)
    local cnt = 0
    for _ in pairs(State.by_name) do cnt = cnt + 1 end
    return string.format("mapped=%d", cnt)
end

function EosLog.Tick(ctx, tickCount, hostCtx)
    local unresolved = {}
    if not HasUnresolvedRemoteHuman(ctx, tickCount, hostCtx, unresolved) then
        return
    end
    EosLog.Poll(ctx, false)
    local now = os.clock()
    for i = 1, #unresolved do
        local nLow = unresolved[i]
        if not State.by_name[nLow] and not State.unresolved_since[nLow] then
            State.unresolved_since[nLow] = now
        end
    end
end

function EosLog.OnTransition(ctx, prevCtx, newCtx)
    State.unresolved_since = {}
    if newCtx == "none" then
        local count = 0
        for _ in pairs(State.by_name) do
            count = count + 1
            if count > 128 then
                State.by_name = {}
                State.by_eos = {}
                break
            end
        end
    end
end

function EosLog.GetInspectData(ctx)
    local mapped = 0
    local entries = {}
    for _, rec in pairs(State.by_name) do
        mapped = mapped + 1
        entries[#entries + 1] = {
            name = rec.name,
            eos_id = rec.eos_id,
            platform = rec.platform,
        }
    end
    table.sort(entries, function(a, b) return a.name:lower() < b.name:lower() end)
    return {
        status = "active",
        log_path = State.log_path,
        offset_bytes = State.offset,
        mapped_count = mapped,
        total_lines_parsed = State.total_lines_parsed,
        discoveries = State.total_discoveries,
        entries = entries,
    }
end

function EosLog.Register(ctx)
    ctx.EosLog = EosLog
    State.log_path = ResolveLogPath()
    State.offset = 0
    State.by_name = {}
    State.by_eos = {}

    if #State.log_path > 0 then
        local f = io.open(State.log_path, "rb")
        if f then
            local size = f:seek("end") or 0
            local startPos = math.max(0, size - MAX_STARTUP_TAIL_BYTES)
            f:seek("set", startPos)
            State.offset = startPos
            -- Drain bounded startup tail in 64 KB steps
            local steps = 0
            while State.offset < size and steps < 10 do
                steps = steps + 1
                f:seek("set", State.offset)
                local prevOff = State.offset
                ReadChunkAndParse(ctx, f, MAX_POLL_CHUNK_BYTES)
                if State.offset <= prevOff then break end
            end
            f:close()
        end
    end

    local mapped = 0
    for _ in pairs(State.by_name) do mapped = mapped + 1 end
    ctx.Log(string.format("EosLog initialized (path='%s', offset=%d, mapped=%d).",
        State.log_path, State.offset, mapped))
end

return EosLog
