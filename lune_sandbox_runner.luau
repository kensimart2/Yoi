-- Lune sandbox host: loads the selected engine inside an isolated Luau environment.
-- User input runs through a minimal file proxy with no direct access to @lune, network, or process APIs.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local serde = require("@lune/serde")

local argv = table.clone(process.args)
if argv[1] == "--" then
    table.remove(argv, 1)
end

local enginePath = table.remove(argv, 1)
local inputPath = table.remove(argv, 1)
local outputPath = table.remove(argv, 1)
local scratchPath = "/tmp/lune-runner-home/loaded.lua"
local virtualFiles = {}

if type(enginePath) ~= "string" or type(inputPath) ~= "string" or type(outputPath) ~= "string" then
    error("usage: lune_sandbox_runner.luau -- ENGINE INPUT OUTPUT", 0)
end
local registryPath = enginePath:gsub("[^/]+$", "roblox_api_registry.luau")
if not fs.isFile(registryPath) then
    error("engine registry unavailable", 0)
end

local hostPrint = print
local hostClock = os.clock
local hostTime = os.time
local hostDate = os.date
local hostTraceback = debug.traceback
local hostSetfenv = setfenv
local hostGetfenv = getfenv
local hostDebugInfo = debug.info
local hardenedEnvSet = setmetatable({}, { __mode = "k" })

local function blocked(name)
    return function(...)
        error(name .. ": not available", 0)
    end
end

local function stripHostPaths(value)
    local out = tostring(value or "")
    out = out:gsub("/app/[^%s\"'`%):]*", "[path]")
    out = out:gsub("/home/[^%s\"'`%):]*", "[path]")
    out = out:gsub("/root/[^%s\"'`%):]*", "[path]")
    out = out:gsub("/tmp/[^%s\"'`%):]*", "[path]")
    out = out:gsub("/var/[^%s\"'`%):]*", "[path]")
    out = out:gsub("/etc/[^%s\"'`%):]*", "[path]")
    out = out:gsub("/proc/[^%s\"'`%):]*", "[path]")
    out = out:gsub("/sys/[^%s\"'`%):]*", "[path]")
    out = out:gsub("/nix/[^%s\"'`%):]*", "[path]")
    out = out:gsub("/run/[^%s\"'`%):]*", "[path]")
    out = out:gsub("[A-Za-z]:\\[^%s\"'`%)]+", "[path]")
    out = out:gsub("lune_sandbox_runner%.?l?u?a?u?", "[internal]")
    out = out:gsub("roblox_api_registry%.?l?u?a?u?", "[internal]")
    out = out:gsub("[Dd]umper2?%.lua", "[internal]")
    out = out:gsub("[Bb]ypass%.lua", "[internal]")
    out = out:gsub("[Rr]evea%.lua", "[internal]")
    out = out:gsub("lua_runner%.py", "[internal]")
    out = out:gsub("lune_runner%.py", "[internal]")
    out = out:gsub("source_guard%.py", "[internal]")
    out = out:gsub("deobfuscator%.py", "[internal]")
    out = out:gsub("bot%.py", "[internal]")
    out = out:gsub("main%.py", "[internal]")
    out = out:gsub("keep_alive%.py", "[internal]")
    out = out:gsub("%.engine_integrity%.json", "[internal]")
    out = out:gsub("%.acl%.json", "[internal]")
    out = out:gsub("%.env", "[internal]")
    return out
end

local function conciseFailure(message)
    local text = tostring(message or ""):gsub("\r", "")
    local syntax = text:match("[Ss]yntax error:%s*([^\n]+)")
    if syntax then
        syntax = syntax:gsub("^bypassed:%d+:%s*", "")
        syntax = syntax:gsub("^script[^:]*:%d+:%s*", "")
        syntax = syntax:gsub("^dumper2[^:]*:%d+:%s*", "")
        return stripHostPaths("Syntax error: " .. syntax)
    end
    local attempt = text:match("(attempt to [^\n]+)")
    if attempt then return stripHostPaths("Runtime error: " .. attempt) end
    local loadError = text:match("load error:%s*([^\n]+)")
    if loadError then return stripHostPaths("Load error: " .. loadError) end
    local first = text:match("([^\n]+)") or "Execution failed"
    first = first:gsub("^engine:%d+:%s*", "")
    first = first:gsub("^%[internal%]%s*", "")
    first = first:gsub("^dumper2[^:]*:%d+:%s*", "")
    return stripHostPaths(first)
end

local function joinArgs(separator, ...)
    local values = table.pack(...)
    local parts = table.create(values.n)
    for index = 1, values.n do
        parts[index] = values[index] == nil and "nil" or tostring(values[index])
    end
    return table.concat(parts, separator)
end

local function makeReader(contents)
    local closed = false
    local pos = 1
    local len = #contents
    local function readLine(keepNewline)
        if pos > len then return nil end
        local nl = contents:find("\n", pos, true)
        if not nl then
            local tail = contents:sub(pos)
            pos = len + 1
            return tail
        end
        local finish = keepNewline and nl or (nl - 1)
        local line = contents:sub(pos, finish)
        if not keepNewline and line:sub(-1) == "\r" then
            line = line:sub(1, -2)
        end
        pos = nl + 1
        return line
    end
    return table.freeze({
        read = function(_, mode)
            if closed then return nil end
            if mode == nil or mode == "*l" or mode == "l" then
                return readLine(false)
            end
            if mode == "*L" or mode == "L" then
                return readLine(true)
            end
            if mode == "*a" or mode == "a" or mode == "*all" then
                if pos > len then return "" end
                local rest = contents:sub(pos)
                pos = len + 1
                return rest
            end
            if type(mode) == "number" then
                if mode <= 0 then return pos <= len and "" or nil end
                if pos > len then return nil end
                local stop = math.min(len, pos + math.floor(mode) - 1)
                local chunk = contents:sub(pos, stop)
                pos = stop + 1
                return chunk
            end
            return nil
        end,
        close = function()
            closed = true
            return true
        end,
        lines = function(_, ...)
            local mode = ...
            return function()
                if closed then return nil end
                if mode == "*L" or mode == "L" then return readLine(true) end
                return readLine(false)
            end
        end,
        seek = function(_, whence, offset)
            if closed then return nil, "closed file" end
            local base = pos - 1
            if whence == "set" then base = 0
            elseif whence == "end" then base = len end
            local target = math.max(0, math.min(len, base + (tonumber(offset) or 0)))
            pos = target + 1
            return target
        end,
    })
end

local function makeWriter(path, append)
    local pieces = {}
    if append and fs.isFile(path) then
        pieces[1] = fs.readFile(path)
    end
    local function persist()
        fs.writeFile(path, table.concat(pieces))
    end
    if not append then
        persist()
    end
    local closed = false
    return table.freeze({
        write = function(_, ...)
            if closed then error("io.write: closed file", 0) end
            pieces[#pieces + 1] = joinArgs("", ...)
            return true
        end,
        close = function()
            if not closed then
                persist()
                closed = true
            end
            return true
        end,
        flush = function()
            if closed then return nil, "closed file" end
            persist()
            return true
        end,
        seek = function() return 0 end,
    })
end

local function makeVirtualWriter(path, append)
    local pieces = {}
    if append and virtualFiles[path] ~= nil then
        pieces[1] = virtualFiles[path]
    end
    local closed = false
    return table.freeze({
        write = function(_, ...)
            if closed then error("io.write: closed file", 0) end
            pieces[#pieces + 1] = joinArgs("", ...)
            return true
        end,
        close = function()
            if not closed then
                virtualFiles[path] = table.concat(pieces)
                closed = true
            end
            return true
        end,
        flush = function() return true end,
        seek = function() return 0 end,
    })
end

local function normalizeVirtualPath(path)
    if type(path) ~= "string" or path:find("\0", 1, true) then return nil end
    local cleaned = path:gsub("\\", "/"):gsub("/+", "/")
    local parts = {}
    for seg in cleaned:gmatch("[^/]+") do
        if seg == ".." then
            if #parts == 0 then return nil end
            parts[#parts] = nil
        elseif seg ~= "." and seg ~= "" then
            parts[#parts + 1] = seg
        end
    end
    if parts[1] ~= "workspace" or #parts < 2 then
        return nil
    end
    return table.concat(parts, "/")
end

local function safeOpen(path, mode)
    if type(path) ~= "string" then
        error("io.open: path must be a string", 0)
    end
    if path:find("\0", 1, true) then
        return nil, "No such file or directory"
    end
    mode = mode or "r"
    local vpath = normalizeVirtualPath(path)
    if vpath then
        if mode == "r" or mode == "rb" then
            if virtualFiles[vpath] == nil then return nil, "No such file or directory" end
            return makeReader(virtualFiles[vpath])
        end
        if mode == "w" or mode == "wb" or mode == "a" or mode == "ab" then
            return makeVirtualWriter(vpath, mode == "a" or mode == "ab")
        end
        return nil, "Invalid argument"
    end
    if path == inputPath and (mode == "r" or mode == "rb") then
        return makeReader(fs.readFile(inputPath))
    end
    if path == outputPath and (mode == "r" or mode == "rb") then
        if fs.isFile(outputPath) then
            return makeReader(fs.readFile(outputPath))
        end
        return nil, "No such file or directory"
    end
    if path == outputPath and (mode == "w" or mode == "wb" or mode == "a" or mode == "ab") then
        return makeWriter(outputPath, mode == "a" or mode == "ab")
    end
    if path == "/tmp/loaded.lua" and (mode == "w" or mode == "wb") then
        return makeWriter(scratchPath, false)
    end
    return nil, "No such file or directory"
end

local safeIo = {
    open = safeOpen,
    lines = blocked("io.lines"),
    popen = blocked("io.popen"),
    tmpfile = blocked("io.tmpfile"),
    input = blocked("io.input"),
    output = blocked("io.output"),
    write = function(...) hostPrint(joinArgs("", ...)) end,
    stdout = table.freeze({ write = function(_, ...) hostPrint(joinArgs("", ...)) end }),
    stderr = table.freeze({ write = function(_, ...) hostPrint(joinArgs("", ...)) end }),
}

local safeOs = {
    clock = hostClock,
    time = hostTime,
    date = hostDate,
    difftime = os.difftime,
    getenv = function() return nil end,
    execute = blocked("os.execute"),
    remove = blocked("os.remove"),
    rename = blocked("os.rename"),
    tmpname = blocked("os.tmpname"),
    exit = function(code) error("__LUNE_EXIT__" .. tostring(code or 0), 0) end,
}

local _sanitizeCache = {}
local function sanitizeDebugSource(src)
    if type(src) ~= "string" then return nil end
    local cached = _sanitizeCache[src]
    if cached ~= nil then
        return cached == false and nil or cached
    end
    local low = src:lower()
    if low:find("lune_sandbox_runner", 1, true)
        or low == "@engine"
        or low == "engine"
        or low == "@roblox_api_registry"
        or low:sub(1, 12) == "__scheduler_"
        or low:find("dumper.lua", 1, true)
        or low:find("dumper2.lua", 1, true)
        or low:find("bypass.lua", 1, true)
        or low:find("revea.lua", 1, true)
        or low:find("roblox_api_registry", 1, true)
        or low:find("lua_runner", 1, true)
        or low:find("lune_runner", 1, true)
        or low:find("bot.py", 1, true)
        or low:find("main.py", 1, true)
        or low:find("keep_alive", 1, true)
        or low:find("deobfuscator", 1, true)
        or low:find("source_guard", 1, true)
        or low:find("/app/", 1, true)
        or low:find("/tmp/", 1, true)
        or low:find("/home/", 1, true)
        or low:find("/root/", 1, true)
        or low:find("/nix/", 1, true)
        or low:find("/etc/", 1, true)
        or low:find("/var/", 1, true) then
        _sanitizeCache[src] = false
        return nil
    end
    _sanitizeCache[src] = src
    return src
end

local hostGetupvalue = debug.getupvalue
local hostSetupvalue = debug.setupvalue

local safeDebug
safeDebug = {
    traceback = function(a, b, c)
        local thr = type(a) == "thread" and a or nil
        local msg = thr and b or a
        local rawLvl = thr and c or b
        if msg ~= nil and type(msg) ~= "string" and type(msg) ~= "number" then
            error("invalid argument #" .. (thr and "2" or "1") .. " to 'traceback' (string expected, got " .. type(msg) .. ")", 2)
        end
        local lvl = 1
        if rawLvl ~= nil then
            lvl = tonumber(rawLvl)
            if lvl == nil then
                error("invalid argument #" .. (thr and "3" or "2") .. " to 'traceback' (number expected, got " .. type(rawLvl) .. ")", 2)
            end
        end
        local prefix = msg ~= nil and (stripHostPaths(msg) .. "\n") or ""
        local frames = {}
        if hostDebugInfo then
            local i = math.max(1, math.floor(lvl))
            for _ = 1, 64 do
                local s, l, n
                if thr then
                    s, l, n = hostDebugInfo(thr, i, "sln")
                else
                    s, l, n = hostDebugInfo(i + 1, "sln")
                end
                if s == nil then break end
                local clean = sanitizeDebugSource(s)
                if clean and clean ~= "[C]" and type(l) == "number" and l > 0 then
                    local disp = clean:gsub("^[=@]", "")
                    if type(n) == "string" and n ~= "" then
                        frames[#frames + 1] = disp .. ":" .. tostring(l) .. " function " .. n
                    else
                        frames[#frames + 1] = disp .. ":" .. tostring(l)
                    end
                end
                i = i + 1
            end
        end
        if #frames == 0 then
            return prefix
        end
        return prefix .. table.concat(frames, "\n") .. "\n"
    end,
    info = function(...)
        local argc = select("#", ...)
        local target, what, maybeWhat = ...
        local function checkOpts(opts, argIdx)
            if opts == nil then
                error("missing argument #" .. argIdx .. " to 'info' (string expected)", 2)
            end
            if type(opts) ~= "string" then
                error("invalid argument #" .. argIdx .. " to 'info' (string expected, got " .. type(opts) .. ")", 2)
            end
            for i = 1, #opts do
                local ch = opts:sub(i, i)
                if ch ~= "s" and ch ~= "l" and ch ~= "n" and ch ~= "f" and ch ~= "a" then
                    error("invalid argument #" .. argIdx .. " to 'info' (invalid option)", 2)
                end
            end
            return opts
        end
        local function formatSpoofed(fn, opts, nameHint)
            if type(opts) ~= "string" then opts = "slnaf" end
            local out = {}
            local outLen = 0
            for i = 1, #opts do
                local ch = opts:sub(i, i)
                if ch == "s" then outLen = outLen + 1; out[outLen] = "[C]"
                elseif ch == "l" then outLen = outLen + 1; out[outLen] = -1
                elseif ch == "n" then
                    local fname = nameHint
                    if not fname and hostDebugInfo and type(fn) == "function" then
                        fname = hostDebugInfo(fn, "n")
                    end
                    outLen = outLen + 1
                    out[outLen] = (type(fname) == "string" and fname ~= "") and fname or nil
                elseif ch == "f" then outLen = outLen + 1; out[outLen] = fn
                elseif ch == "a" then
                    outLen = outLen + 1; out[outLen] = 0
                    outLen = outLen + 1; out[outLen] = true
                end
            end
            return table.unpack(out, 1, outLen)
        end
        if argc == 0 then
            error("invalid argument #1 to 'info' (function or level expected)", 2)
        end
        if type(target) == "thread" then
            if type(what) ~= "number" then
                error("invalid argument #2 to 'info' (number expected, got " .. type(what) .. ")", 2)
            end
            if what < 0 then
                error("invalid argument #2 to 'info' (level can't be negative)", 2)
            end
            if what == 0 then
                local opts = checkOpts(maybeWhat, 3)
                if target ~= coroutine.running() then
                    local okS, s0, n0 = pcall(hostDebugInfo, target, 0, "sn")
                    if okS and s0 == "[C]" then
                        return formatSpoofed(coroutine.yield, opts, n0 or "yield")
                    end
                    if okS and s0 ~= nil and sanitizeDebugSource(s0) ~= nil then
                        return hostDebugInfo(target, 0, opts)
                    end
                end
                return formatSpoofed(safeDebug.info, opts, "info")
            end
            local src = hostDebugInfo(target, what, "s")
            if src == nil then return nil end
            local opts = checkOpts(maybeWhat, 3)
            if sanitizeDebugSource(src) == nil then
                local hasUserDeeper = false
                for probe = what + 1, what + 24 do
                    local ps = hostDebugInfo(target, probe, "s")
                    if ps == nil then break end
                    if sanitizeDebugSource(ps) ~= nil and ps ~= "[C]" then
                        hasUserDeeper = true
                        break
                    end
                end
                if not hasUserDeeper then return nil end
                local fn = hostDebugInfo(target, what, "f")
                return formatSpoofed(fn, opts)
            end
            return hostDebugInfo(target, what, opts)
        end
        if type(target) == "number" then
            if target < 0 then
                error("invalid argument #1 to 'info' (level can't be negative)", 2)
            end
            local opts = checkOpts(what, 2)
            if target == 0 then
                return formatSpoofed(safeDebug.info, opts, "info")
            end
            local src = hostDebugInfo(target + 1, "s")
            if src == nil then return nil end
            if sanitizeDebugSource(src) == nil then
                local fn = hostDebugInfo(target + 1, "f")
                return formatSpoofed(fn, opts)
            end
            return hostDebugInfo(target + 1, opts)
        end
        if type(target) == "function" then
            local opts = checkOpts(what, 2)
            local src = hostDebugInfo(target, "s")
            if src ~= nil and sanitizeDebugSource(src) == nil then
                return formatSpoofed(target, opts)
            end
            return hostDebugInfo(target, opts)
        end
        error("invalid argument #1 to 'info' (function or level expected)", 2)
    end,
    getinfo = function() return { source = "[C]", short_src = "[C]", what = "C" } end,
    getmetatable = getmetatable,
    setmetatable = setmetatable,
    getupvalue = function(fn, idx)
        if type(fn) ~= "function" then
            error("invalid argument #1 to 'getupvalue' (function expected)", 2)
        end
        if type(idx) ~= "number" then
            error("invalid argument #2 to 'getupvalue' (number expected)", 2)
        end
        local src = hostDebugInfo(fn, "s")
        if src == nil or src == "[C]" or sanitizeDebugSource(src) == nil then
            error("invalid upvalue index", 2)
        end
        if not hostGetupvalue then return nil end
        return hostGetupvalue(fn, idx)
    end,
    setupvalue = function(fn, idx, val)
        if type(fn) ~= "function" then
            error("invalid argument #1 to 'setupvalue' (function expected)", 2)
        end
        if type(idx) ~= "number" then
            error("invalid argument #2 to 'setupvalue' (number expected)", 2)
        end
        local src = hostDebugInfo(fn, "s")
        if src == nil or src == "[C]" or sanitizeDebugSource(src) == nil then
            error("invalid upvalue index", 2)
        end
        if not hostSetupvalue then return nil end
        return hostSetupvalue(fn, idx, val)
    end,
    getlocal = blocked("debug.getlocal"),
    setlocal = blocked("debug.setlocal"),
    getregistry = blocked("debug.getregistry"),
    upvalueid = blocked("debug.upvalueid"),
    upvaluejoin = blocked("debug.upvaluejoin"),
    gethook = function() return nil, "", 0 end,
    sethook = function() end,
}

local safeString = table.clone(string)
safeString.dump = nil
local safeTable = table.clone(table)
local safeMath = table.clone(math)
local safeCoroutine = table.clone(coroutine)
local safeUtf8 = table.clone(utf8)
local safeBuffer = type(buffer) == "table" and table.clone(buffer) or {}

local nativeRuntimeVersion = "Luau"
local environment = {}
local registryChunk = luau.load(fs.readFile(registryPath), {
    debugName = "@roblox_api_registry",
    environment = {},
})
local apiRegistry = registryChunk()
if type(apiRegistry) ~= "table" then
    error("engine registry invalid", 0)
end
environment._G = environment
environment.arg = { [0] = enginePath, [1] = inputPath, [2] = outputPath }
environment.io = safeIo
environment.os = safeOs
environment.debug = safeDebug
environment.string = safeString
environment.table = safeTable
environment.math = safeMath
environment.coroutine = safeCoroutine
environment.utf8 = safeUtf8
environment.buffer = safeBuffer
environment.Instance = {}
environment.Vector3 = {}
environment.task = {}
environment.require = blocked("require")
environment.dofile = blocked("dofile")
environment.loadfile = blocked("loadfile")
environment.package = nil
environment.socket = nil
environment.ffi = nil
environment.shared = {}
environment._VERSION = "Luau"
environment.gcinfo = gcinfo
environment.ypcall = pcall
environment.__ROBLOX_API_REGISTRY = apiRegistry
environment.__LUNE_SERDE = table.freeze({
    compress = serde.compress,
    decompress = serde.decompress,
})
environment.__LUNE_DEBUG_INFO = hostDebugInfo
environment.print = function(...) hostPrint(joinArgs("\t", ...)) end
environment.warn = environment.print
environment.getfenv = function(target)
    local callerEnv = hostGetfenv(2)
    local isEngineCaller = (callerEnv == environment)
    local function pickSafeEnv(res)
        if type(res) == "table" and res ~= _G then
            if isEngineCaller or res ~= environment then
                return res
            end
        end
        if not isEngineCaller and type(callerEnv) == "table" and callerEnv ~= _G then
            return callerEnv
        end
        return isEngineCaller and environment or {}
    end
    if type(target) == "thread" or target == 0 then
        return pickSafeEnv(callerEnv)
    end
    if target == nil then
        target = 1
    end
    if type(target) == "number" then
        if target < 0 then
            error("invalid argument #1 to 'getfenv' (level must be non-negative)", 2)
        end
        if target ~= target or target == math.huge or target == -math.huge or target > 25000 then
            error("invalid argument #1 to 'getfenv' (invalid level)", 2)
        end
        if hostDebugInfo(target + 1, "s") == nil then
            error("invalid argument #1 to 'getfenv' (invalid level)", 2)
        end
        return pickSafeEnv(hostGetfenv(target + 1))
    end
    if type(target) == "function" then
        return pickSafeEnv(hostGetfenv(target))
    end
    return pickSafeEnv(callerEnv)
end
environment.setfenv = function(target, _requestedEnvironment)
    if type(target) ~= "function" then
        error("setfenv: target must be a function", 0)
    end
    return hostSetfenv(target, environment)
end

local function hardenRequestedEnvironment(requestedEnvironment)
    if type(requestedEnvironment) ~= "table" then return environment end
    if hardenedEnvSet[requestedEnvironment] then return requestedEnvironment end
    local reqString = rawget(requestedEnvironment, "string")
    local reqTable = rawget(requestedEnvironment, "table")
    local reqMath = rawget(requestedEnvironment, "math")
    local reqCoroutine = rawget(requestedEnvironment, "coroutine")
    local reqUtf8 = rawget(requestedEnvironment, "utf8")
    local reqBuffer = rawget(requestedEnvironment, "buffer")
    local reqDebug = rawget(requestedEnvironment, "debug")
    local wrappedDebug = {}
    if type(reqDebug) == "table" then
        for k, v in pairs(reqDebug) do
            wrappedDebug[k] = v
        end
    else
        for k, v in pairs(safeDebug) do
            wrappedDebug[k] = v
        end
    end
    if type(reqDebug) == "table" and type(reqDebug.traceback) == "function" then
        wrappedDebug.traceback = reqDebug.traceback
    else
        wrappedDebug.traceback = safeDebug.traceback
    end
    local reqLoadfile = rawget(requestedEnvironment, "loadfile")
    local hasSafeLoadfile = type(reqLoadfile) == "function" and reqLoadfile ~= environment.loadfile
    local reqCollectgarbage = rawget(requestedEnvironment, "collectgarbage")
    local hasSafeCollectgarbage = type(reqCollectgarbage) == "function" and reqCollectgarbage ~= environment.collectgarbage
    local blockedLookup = {
        arg = true, io = true, require = true, dofile = true, loadfile = not hasSafeLoadfile,
        package = true, socket = true, ffi = true, collectgarbage = not hasSafeCollectgarbage,
        dumperState = true, __ROBLOX_API_REGISTRY = true, __LUNE_SERDE = true, __LUNE_DEBUG_INFO = true,
    }
    local reqOs = rawget(requestedEnvironment, "os")
    local wrappedOs = {
        clock = (type(reqOs) == "table" and type(reqOs.clock) == "function") and reqOs.clock or safeOs.clock,
        time = (type(reqOs) == "table" and type(reqOs.time) == "function") and reqOs.time or safeOs.time,
        date = (type(reqOs) == "table" and type(reqOs.date) == "function") and reqOs.date or safeOs.date,
        difftime = (type(reqOs) == "table" and type(reqOs.difftime) == "function") and reqOs.difftime or safeOs.difftime,
    }
    local hardened = {
        _G = nil,
        os = (type(reqOs) == "table" and table.isfrozen(reqOs)) and table.freeze(wrappedOs) or wrappedOs,
        debug = (type(reqDebug) == "table" and table.isfrozen(reqDebug)) and table.freeze(wrappedDebug) or wrappedDebug,
        string = type(reqString) == "table" and reqString or safeString,
        table = type(reqTable) == "table" and reqTable or safeTable,
        math = type(reqMath) == "table" and reqMath or safeMath,
        coroutine = type(reqCoroutine) == "table" and reqCoroutine or safeCoroutine,
        utf8 = type(reqUtf8) == "table" and reqUtf8 or safeUtf8,
        buffer = type(reqBuffer) == "table" and reqBuffer or safeBuffer,
        _VERSION = rawget(requestedEnvironment, "_VERSION") or "Luau",
    }
    for key, value in pairs(requestedEnvironment) do
        if hardened[key] == nil and not blockedLookup[key] then
            hardened[key] = value
        end
    end
    for _, key in ipairs({
        "game", "workspace", "script", "Instance", "Vector2", "Vector2int16", "Vector3", "Vector3int16", "vector",
        "CFrame", "Color3", "BrickColor", "ColorSequence", "ColorSequenceKeypoint",
        "NumberSequence", "NumberSequenceKeypoint", "NumberRange", "PhysicalProperties",
        "Faces", "Axes", "Region3", "Region3int16", "PathWaypoint", "Rect", "Ray",
        "RaycastParams", "OverlapParams", "RaycastResult", "TweenInfo", "Random",
        "DateTime", "Font", "Content", "Secret", "SharedTable", "Path2DControlPoint",
        "FloatCurveKey", "ValueCurveKey", "RotationCurveKey", "DockWidgetPluginGuiInfo", "CatalogSearchParams",
        "SecurityCapabilities", "Enum", "task", "typeof", "time", "elapsedTime", "ElapsedTime",
        "print", "warn", "error", "assert", "pcall", "xpcall", "ypcall", "tostring", "tonumber",
        "type", "select", "ipairs", "pairs", "next", "rawget", "rawset", "rawequal",
        "rawlen", "setmetatable", "getmetatable", "unpack", "bit32", "utf8", "table",
        "string", "math", "coroutine", "buffer", "os", "debug", "shared", "tick",
        "wait", "Wait", "spawn", "Spawn", "delay", "Delay", "newproxy", "gcinfo", "collectgarbage", "version", "Version", "stats", "Stats",
        "cloneref", "compareinstances", "identifyexecutor", "getexecutorname", "getexecutorversion",
        "getgenv", "getrenv", "getsenv", "getmenv", "getgc", "filtergc", "getreg", "getrbase",
        "getinstances", "getnilinstances", "getscripts", "getrunningscripts", "getloadedmodules",
        "getconnections", "getconnection", "cansignalreplicate", "getsignalargumentsinfo", "getsignalwhitelist", "getbspval",
        "firesignal", "fireclickdetector", "firetouchinterest", "fireproximityprompt",
        "replicatesignal", "hookfunction", "hookmetamethod", "restorefunction", "clonefunction",
        "newcclosure", "iscclosure", "islclosure", "isexecutorclosure", "isourclosure",
        "checkcaller", "getcallingscript", "getnamecallmethod", "setnamecallmethod",
        "getrawmetatable", "setrawmetatable", "setreadonly", "isreadonly", "make_writeable", "make_readonly",
        "gethiddenproperty", "sethiddenproperty", "isscriptable", "setscriptable",
        "getconstants", "getconstant", "setconstant", "getupvalues", "getupvalue", "setupvalue",
        "getprotos", "getproto", "getstack", "setstack", "getinfo",
        "getthreadidentity", "setthreadidentity", "getidentity", "setidentity", "gethwid",
        "getfpscap", "setfpscap", "getfflag", "setfflag", "isnetworkowner",
        "setsimulationradius", "getsimulationradius", "request", "http_request", "http",
        "crypt", "base64", "lz4compress", "lz4decompress", "bit", "Drawing", "DrawingImmediate", "WebSocket",
        "cache", "gethui", "setclipboard", "toclipboard", "getclipboard",
        "queue_on_teleport", "getcustomasset", "isrbxactive", "iswindowactive",
        "decompile", "getscriptbytecode", "getscripthash", "getfunctionhash", "getscriptclosure", "getscriptfunction",
        "readfile", "writefile", "appendfile", "isfile", "isfolder", "makefolder", "delfolder", "delfile", "listfiles",
        "setfenv", "getfenv", "loadstring", "PluginManager",
        "rconsolecreate", "rconsoleprint", "rconsoleinfo", "rconsolewarn", "rconsoleerr",
        "rconsoleclear", "rconsoleinput", "rconsoledestroy", "rconsoletitle",
        "run_on_actor", "getactors", "create_comm_channel", "get_comm_channel",
    }) do
        if hardened[key] == nil and not blockedLookup[key] then
            local ok, value = pcall(function() return requestedEnvironment[key] end)
            if ok and value ~= nil then hardened[key] = value end
        end
    end
    hardenedEnvSet[hardened] = true
    local reqGetfenv = rawget(requestedEnvironment, "getfenv")
    local function findNearestUserEnv(startLvl)
        for probe = startLvl, startLvl + 24 do
            local ps = hostDebugInfo(probe, "s")
            if ps == nil then break end
            if sanitizeDebugSource(ps) ~= nil and ps ~= "[C]" then
                local res = hostGetfenv(probe)
                if type(res) == "table" and res ~= environment and res ~= _G then
                    if res == requestedEnvironment then
                        return hardened
                    end
                    return res
                end
            end
        end
        return hardened
    end
    local function getfenv(target)
        if type(target) == "thread" or target == 0 then
            return findNearestUserEnv(2)
        end
        if target == nil then
            target = 1
        end
        if type(target) == "number" then
            if target < 0 then
                error("invalid argument #1 to 'getfenv' (level must be non-negative)", 2)
            end
            if target ~= target or target == math.huge or target == -math.huge or target > 25000 or hostDebugInfo(target + 1, "s") == nil then
                error("invalid argument #1 to 'getfenv' (invalid level)", 2)
            end
            local lvlFn = hostDebugInfo(target + 1, "f")
            if lvlFn == nil then
                return findNearestUserEnv(target + 2)
            end
            local src = hostDebugInfo(lvlFn, "s")
            if src == nil or src == "[C]" or sanitizeDebugSource(src) == nil then
                return findNearestUserEnv(target + 2)
            end
            local res = hostGetfenv(target + 1)
            if type(res) == "table" and res ~= environment and res ~= _G then
                if res == requestedEnvironment then
                    return hardened
                end
                return res
            end
            return findNearestUserEnv(target + 2)
        end
        if type(target) == "function" then
            local src = hostDebugInfo(target, "s")
            if src ~= nil and src ~= "[C]" and sanitizeDebugSource(src) ~= nil then
                local res = hostGetfenv(target)
                if type(res) == "table" and res ~= environment and res ~= _G then
                    if res == requestedEnvironment then
                        return hardened
                    end
                    return res
                end
                return findNearestUserEnv(2)
            end
            if type(reqGetfenv) == "function" then
                local res = reqGetfenv(target)
                if type(res) == "table" and res ~= environment and res ~= _G then
                    if res == requestedEnvironment then
                        return hardened
                    end
                    return res
                end
            end
            return findNearestUserEnv(2)
        end
        error("invalid argument #1 to 'getfenv' (number expected, got " .. type(target) .. ")", 2)
    end
    hardened.getfenv = getfenv
    local reqGetgenv = rawget(requestedEnvironment, "getgenv")
    if type(reqGetgenv) == "function" then
        local function getgenv()
            local ok, res = pcall(reqGetgenv)
            if ok and type(res) == "table" and res ~= environment and res ~= _G and res ~= requestedEnvironment then
                return res
            end
            return hardened
        end
        hardened.getgenv = getgenv
    end
    local nativeRawequal = rawequal
    local gTable = {}
    hardened._G = gTable
    hardened._ENV = hardened
    local function require(...)
        error("require: not available", 0)
    end
    hardened.require = require
    local nativeRawget, nativeRawset, nativeNext, nativePairs = rawget, rawset, next, pairs
    local reqRawget = nativeRawget(requestedEnvironment, "rawget")
    local reqNext = nativeRawget(requestedEnvironment, "next")
    local reqPairs = nativeRawget(requestedEnvironment, "pairs")
    local function rawget(...)
        local argc = select("#", ...)
        local tableValue, key = ...
        if argc == 0 or tableValue == nil then
            local csrc, cline = "Script", 1
            if hostDebugInfo then
                for lvl = 2, 8 do
                    local s, l = hostDebugInfo(lvl, "sl")
                    if s == nil then break end
                    local clean = sanitizeDebugSource(s)
                    if clean and clean ~= "[C]" and type(l) == "number" and l > 0 then
                        csrc = clean:gsub("^[=@]", "")
                        cline = l
                        break
                    end
                end
            end
            if argc == 0 then
                error(csrc .. ":" .. tostring(cline) .. ": missing argument #1 to 'rawget' (table expected)", 0)
            end
            error(csrc .. ":" .. tostring(cline) .. ": invalid argument #1 to 'rawget' (table expected, got nil)", 0)
        end
        if tableValue == hardened and blockedLookup[key] then return nil end
        if tableValue ~= hardened and type(reqRawget) == "function" and reqRawget ~= nativeRawget then
            return reqRawget(...)
        end
        return nativeRawget(tableValue, key)
    end
    hardened.rawget = rawget
    local function next(iterated, previous)
        if iterated ~= hardened then
            if type(reqNext) == "function" and reqNext ~= nativeNext then
                return reqNext(iterated, previous)
            end
            return nativeNext(iterated, previous)
        end
        local key, value = nativeNext(hardened, previous)
        while key ~= nil and blockedLookup[key] do
            key, value = nativeNext(hardened, key)
        end
        return key, value
    end
    hardened.next = next
    local function pairs(iterated)
        if iterated ~= hardened then
            if type(reqPairs) == "function" and reqPairs ~= nativePairs then
                return reqPairs(iterated)
            end
            return nativePairs(iterated)
        end
        return next, hardened, nil
    end
    hardened.pairs = pairs
    if type(nativeRawget(requestedEnvironment, "getreg")) == "function" then
        local reqTypeof = nativeRawget(requestedEnvironment, "typeof")
        local cachedReg = nil
        local function getreg()
            if cachedReg ~= nil then
                return cachedReg
            end
            local reg = {}
            local mainThr = coroutine.running()
            reg[1] = mainThr
            reg[2] = gTable
            reg[3] = hardened
            for k, v in nativePairs(hardened) do
                if type(k) == "string" and not blockedLookup[k] then
                    local tv = type(v)
                    local rty = (type(reqTypeof) == "function") and reqTypeof(v) or tv
                    if tv == "function" or rty == "table" or rty == "userdata" or rty == "thread" or k == "_VERSION" then
                        reg[k] = v
                    end
                end
            end
            reg._G = gTable
            reg._ENV = hardened
            reg._VERSION = nativeRawget(hardened, "_VERSION")
            reg.mainThread = mainThr
            cachedReg = reg
            return cachedReg
        end
        hardened.getreg = getreg
    end
    if type(nativeRawget(requestedEnvironment, "getgc")) == "function" then
        local reqTypeof = nativeRawget(requestedEnvironment, "typeof")
        local gcKeys = {}
        for k in nativePairs(hardened) do
            if type(k) == "string" and not blockedLookup[k] then
                gcKeys[#gcKeys + 1] = k
            end
        end
        table.sort(gcKeys)
        local gcPool = {}
        for i = 1, 900 do
            local idx = i
            gcPool[i] = function() return idx end
        end
        local function getgc(includeTables)
            local out = {}
            local seen = {}
            local visitedTables = { [hardened] = true, [gTable] = true }
            if includeTables then
                local curThr = coroutine.running()
                seen[curThr] = true
                out[#out + 1] = curThr
            end
            local function scanValue(k, v, depth)
                local tv = type(v)
                local rty = (type(reqTypeof) == "function") and reqTypeof(v) or tv
                if tv == "function" then
                    if not seen[v] then
                        seen[v] = true
                        out[#out + 1] = v
                    end
                else
                    if includeTables and (rty == "table" or rty == "userdata" or rty == "thread") then
                        if not seen[v] then
                            seen[v] = true
                            out[#out + 1] = v
                        end
                    end
                    if tv == "table" and rty == "table" and depth < 3 and not visitedTables[v]
                        and k ~= "_G" and k ~= "_ENV" and k ~= "game" and k ~= "workspace" and k ~= "Workspace" then
                        visitedTables[v] = true
                        local okIter, nextKey, nextVal = pcall(nativeNext, v, nil)
                        while okIter and nextKey ~= nil do
                            if not (depth == 1 and type(nextKey) == "string" and blockedLookup[nextKey]) then
                                scanValue(nextKey, nextVal, depth + 1)
                            end
                            okIter, nextKey, nextVal = pcall(nativeNext, v, nextKey)
                        end
                    end
                end
            end
            for _, k in ipairs(gcKeys) do
                local v = nativeRawget(hardened, k)
                scanValue(k, v, 1)
            end
            for i = 1, #gcPool do
                local fn = gcPool[i]
                if not seen[fn] then
                    seen[fn] = true
                    out[#out + 1] = fn
                end
            end
            return out
        end
        hardened.getgc = getgc
    end
    local _executorGlobals = {
        hookfunction = true, hookmetamethod = true, replaceclosure = true,
        setreadonly = true, make_readonly = true, make_writeable = true, isreadonly = true,
        getreg = true, getregistry = true, getgc = true, filtergc = true,
        getgenv = true, getrenv = true, getsenv = true, getmenv = true,
        getrawmetatable = true, setrawmetatable = true, checkcaller = true,
        isexecutorclosure = true, isourclosure = true, clonefunction = true,
        restorefunction = true, newcclosure = true, iscclosure = true, islclosure = true,
        decompile = true, disassemble = true, dumpstring = true,
        getscripts = true, getrunningscripts = true, getloadedmodules = true,
        getconnections = true, firesignal = true, fireclickdetector = true,
        fireproximityprompt = true, firetouchinterest = true, identifyexecutor = true,
        getexecutorname = true, getexecutorversion = true, getinstances = true,
        getnilinstances = true, gethwid = true, getthreadidentity = true,
        setthreadidentity = true, getidentity = true, setidentity = true,
        getfpscap = true, setfpscap = true, getfflag = true, setfflag = true,
        gethiddenproperty = true, sethiddenproperty = true, isscriptable = true,
        setscriptable = true, getconstants = true, getconstant = true, setconstant = true,
        getupvalues = true, getupvalue = true, setupvalue = true,
        getprotos = true, getproto = true, getstack = true, setstack = true,
        getcallingscript = true, getnamecallmethod = true, setnamecallmethod = true,
        getscriptbytecode = true, getscripthash = true, getfunctionhash = true,
        rconsolecreate = true, rconsoleprint = true, rconsoleinfo = true,
        rconsolewarn = true, rconsoleerr = true, rconsoleclear = true,
        rconsoleinput = true, rconsoledestroy = true, rconsoletitle = true,
        isnetworkowner = true, setsimulationradius = true, getsimulationradius = true,
        request = true, http_request = true, http = true, crypt = true, base64 = true,
        Drawing = true, DrawingImmediate = true, WebSocket = true, cache = true,
        gethui = true, gethiddenui = true, setclipboard = true, toclipboard = true,
        getclipboard = true, queue_on_teleport = true, cloneref = true,
        compareinstances = true, cansignalreplicate = true, getsignalargumentsinfo = true,
        getsignalwhitelist = true, getbspval = true, replicatesignal = true,
    }
    local _hideFromG = {
        getfenv = true, setfenv = true, debug = true, getmetatable = true,
    }
    for k, v in nativePairs(hardened) do
        if not blockedLookup[k] and k ~= "_G" and k ~= "_ENV" and not _executorGlobals[k] and not _hideFromG[k] then
            nativeRawset(gTable, k, v)
        end
    end
    gTable._G = gTable
    gTable._ENV = hardened
    local sharedEnvEq = function(a, b)
        return nativeRawequal(a, b)
            or (nativeRawequal(a, gTable) and nativeRawequal(b, hardened))
            or (nativeRawequal(a, hardened) and nativeRawequal(b, gTable))
    end
    if getmetatable(requestedEnvironment) ~= nil then
        setmetatable(hardened, {
            __index = function(_, key)
                if blockedLookup[key] then return false end
                return requestedEnvironment[key]
            end,
            __eq = sharedEnvEq,
        })
    else
        setmetatable(hardened, {
            __eq = sharedEnvEq,
        })
    end
    local gTableDefaultMt = {
        __eq = sharedEnvEq,
    }
    setmetatable(gTable, gTableDefaultMt)
    local innerGetmetatable = hardened.getmetatable or getmetatable
    local function getmetatable(...)
        if select("#", ...) >= 1 then
            local target = ...
            if nativeRawequal(target, gTable) and innerGetmetatable(target) == gTableDefaultMt then
                return nil
            end
        end
        return innerGetmetatable(...)
    end
    hardened.getmetatable = getmetatable
    return hardened
end

environment.setfenv = function(target, requestedEnvironment)
    if type(requestedEnvironment) ~= "table" then
        error("setfenv: table expected", 0)
    end
    local callerEnv = hostGetfenv(2)
    local isEngineCaller = (callerEnv == environment)
    if not isEngineCaller then
        if type(target) == "function" then
            local src = hostDebugInfo(target, "s")
            if src == nil or src == "[C]" or sanitizeDebugSource(src) == nil then
                error("'setfenv' cannot change environment of given object", 2)
            end
        elseif type(target) == "number" and target >= 1 then
            local src = hostDebugInfo(target + 1, "s")
            if src == nil or src == "[C]" or sanitizeDebugSource(src) == nil then
                error("'setfenv' cannot change environment of given object", 2)
            end
        end
    end
    local safeTargetEnv = requestedEnvironment == environment and (isEngineCaller and environment or {}) or requestedEnvironment
    if type(target) == "function" then
        return hostSetfenv(target, safeTargetEnv)
    end
    if type(target) == "number" and target >= 1 then
        return hostSetfenv(target + 1, safeTargetEnv)
    end
    error("setfenv: target must be a function", 0)
end

local function checkLocalVariableLimit(source, chunkName)
    if type(source) ~= "string" or not source:find("local", 1, true) then
        return nil
    end
    local len = #source
    local i = 1
    local lineNo = 1
    local frames = { { blocks = { 0 }, pendingParams = false } }
    local prevPunct = nil
    local inLocalList = false
    local sawLocalIdent = false
    local inTypeAnnotation = false
    local typeDepth = 0
    local nextIsFuncDecl = false

    local function addLocal(count)
        local frame = frames[#frames]
        local blocks = frame.blocks
        blocks[#blocks] = blocks[#blocks] + count
        local total = 0
        for idx = 1, #blocks do
            total = total + blocks[idx]
        end
        if total > 200 then
            local scopeName = (#frames == 1) and "main function" or "function"
            return string.format('[string "%s"]:%d: %s has more than 200 local variables', tostring(chunkName or "loadstring"), lineNo, scopeName)
        end
        return nil
    end

    local function countNewlines(s, from, to)
        local idx = from
        while idx <= to do
            local nl = s:find("\n", idx, true)
            if not nl or nl > to then break end
            lineNo = lineNo + 1
            idx = nl + 1
        end
    end

    while i <= len do
        local b = source:byte(i)
        if b == 10 then
            lineNo = lineNo + 1
            i = i + 1
        elseif b == 32 or b == 9 or b == 13 or b == 11 or b == 12 then
            i = i + 1
        elseif b == 45 and source:byte(i + 1) == 45 then
            local eqStart, eqEnd, eqs = source:find("^%[(=*)%[", i + 2)
            if eqStart then
                local closePat = "]" .. eqs .. "]"
                local cStart, cEnd = source:find(closePat, eqEnd + 1, true)
                local stopAt = cEnd or len
                countNewlines(source, eqEnd + 1, stopAt)
                i = stopAt + 1
            else
                local nl = source:find("\n", i + 2, true)
                i = nl or (len + 1)
            end
        elseif b == 91 and (source:byte(i + 1) == 91 or source:byte(i + 1) == 61) then
            local lsStart, lsEnd, eqs = source:find("^%[(=*)%[", i)
            if lsStart then
                local closePat = "]" .. eqs .. "]"
                local cStart, cEnd = source:find(closePat, lsEnd + 1, true)
                local stopAt = cEnd or len
                countNewlines(source, lsEnd + 1, stopAt)
                i = stopAt + 1
                prevPunct = nil
                inLocalList = false
                inTypeAnnotation = false
            else
                i = i + 1
                prevPunct = "["
            end
        elseif b == 34 or b == 39 then
            local quote = b
            i = i + 1
            while i <= len do
                local c = source:byte(i)
                if c == 92 then
                    if source:byte(i + 1) == 10 then lineNo = lineNo + 1 end
                    i = i + 2
                elseif c == quote then
                    i = i + 1
                    break
                else
                    if c == 10 then lineNo = lineNo + 1 end
                    i = i + 1
                end
            end
            prevPunct = nil
            inLocalList = false
            inTypeAnnotation = false
        elseif (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 then
            local _, idEnd = source:find("^[A-Za-z_][A-Za-z0-9_]*", i)
            local word = source:sub(i, idEnd)
            i = idEnd + 1
            local isField = (prevPunct == "." or prevPunct == ":")
            prevPunct = nil

            if isField then
                -- table field or method name, ignore as keyword
            elseif frames[#frames].pendingParams then
                if frames[#frames].inParamParen and not inTypeAnnotation then
                    local err = addLocal(1)
                    if err then return err end
                end
            elseif inLocalList then
                if inTypeAnnotation then
                    -- part of type annotation
                elseif word == "function" and not sawLocalIdent then
                    inLocalList = false
                    local err = addLocal(1)
                    if err then return err end
                    frames[#frames + 1] = { blocks = { 0 }, pendingParams = true, inParamParen = false }
                elseif not sawLocalIdent then
                    local err = addLocal(1)
                    if err then return err end
                    sawLocalIdent = true
                else
                    inLocalList = false
                    inTypeAnnotation = false
                    typeDepth = 0
                    -- re-handle this keyword below
                    if word == "local" then
                        inLocalList = true
                        sawLocalIdent = false
                    elseif word == "function" then
                        frames[#frames + 1] = { blocks = { 0 }, pendingParams = true, inParamParen = false }
                    elseif word == "do" or word == "then" or word == "repeat" then
                        local blocks = frames[#frames].blocks
                        blocks[#blocks + 1] = 0
                    elseif word == "elseif" then
                        local blocks = frames[#frames].blocks
                        if #blocks > 1 then blocks[#blocks] = nil end
                    elseif word == "else" then
                        local blocks = frames[#frames].blocks
                        blocks[#blocks] = 0
                    elseif word == "end" or word == "until" then
                        local blocks = frames[#frames].blocks
                        if #blocks > 1 then
                            blocks[#blocks] = nil
                        elseif word == "end" and #frames > 1 then
                            frames[#frames] = nil
                        end
                    end
                end
            else
                if word == "local" then
                    inLocalList = true
                    sawLocalIdent = false
                    inTypeAnnotation = false
                    typeDepth = 0
                elseif word == "function" then
                    frames[#frames + 1] = { blocks = { 0 }, pendingParams = true, inParamParen = false }
                elseif word == "do" or word == "then" or word == "repeat" then
                    local blocks = frames[#frames].blocks
                    blocks[#blocks + 1] = 0
                elseif word == "elseif" then
                    local blocks = frames[#frames].blocks
                    if #blocks > 1 then blocks[#blocks] = nil end
                elseif word == "else" then
                    local blocks = frames[#frames].blocks
                    blocks[#blocks] = 0
                elseif word == "end" or word == "until" then
                    local blocks = frames[#frames].blocks
                    if #blocks > 1 then
                        blocks[#blocks] = nil
                    elseif word == "end" and #frames > 1 then
                        frames[#frames] = nil
                    end
                end
            end
        else
            local ch = string.char(b)
            i = i + 1
            if frames[#frames].pendingParams then
                if ch == "(" then
                    if not frames[#frames].inParamParen then
                        frames[#frames].inParamParen = true
                    else
                        typeDepth = typeDepth + 1
                    end
                elseif ch == ")" then
                    if inTypeAnnotation and typeDepth > 0 then
                        typeDepth = typeDepth - 1
                    elseif frames[#frames].inParamParen then
                        frames[#frames].pendingParams = false
                        frames[#frames].inParamParen = false
                        inTypeAnnotation = false
                        typeDepth = 0
                    end
                elseif ch == ":" and frames[#frames].inParamParen then
                    inTypeAnnotation = true
                elseif ch == "," and inTypeAnnotation and typeDepth == 0 then
                    inTypeAnnotation = false
                elseif (ch == "{" or ch == "<") and inTypeAnnotation then
                    typeDepth = typeDepth + 1
                elseif (ch == "}" or ch == ">") and inTypeAnnotation and typeDepth > 0 then
                    typeDepth = typeDepth - 1
                end
            elseif inLocalList then
                if ch == ":" then
                    inTypeAnnotation = true
                    typeDepth = 0
                elseif inTypeAnnotation and (ch == "(" or ch == "{" or ch == "<") then
                    typeDepth = typeDepth + 1
                elseif inTypeAnnotation and (ch == ")" or ch == "}" or ch == ">") and typeDepth > 0 then
                    typeDepth = typeDepth - 1
                elseif ch == "," and (not inTypeAnnotation or typeDepth == 0) then
                    inTypeAnnotation = false
                    sawLocalIdent = false
                elseif not inTypeAnnotation or typeDepth == 0 then
                    inLocalList = false
                    inTypeAnnotation = false
                    typeDepth = 0
                end
            end
            if ch == "." or ch == ":" then
                prevPunct = ch
            else
                prevPunct = nil
            end
        end
    end
    return nil
end

environment.loadstring = function(source, chunkName, _mode, requestedEnvironment)
    if type(source) ~= "string" then
        error("invalid argument #1 to 'loadstring' (string expected, got " .. typeof(source) .. ")", 2)
    end
    local cleanSrc = source
    if cleanSrc:sub(1, 3) == "\239\187\191" then
        cleanSrc = cleanSrc:sub(4)
    end
    if cleanSrc:sub(1, 4) == "\27Lua" or cleanSrc:sub(1, 3) == "\27LJ" or cleanSrc:sub(1, 1) == "\27" then
        return nil, "Failed to load bytecode"
    end
    if #cleanSrc > 0 then
        local b1 = string.byte(cleanSrc, 1)
        if b1 <= 8 or (b1 >= 14 and b1 <= 31) or b1 == 127 then
            return nil, "Failed to load bytecode"
        end
    end
    local limitErr = checkLocalVariableLimit(cleanSrc, chunkName)
    if limitErr then
        return nil, limitErr
    end
    local targetEnvironment = hardenRequestedEnvironment(requestedEnvironment)
    local ok, compiled = pcall(luau.load, cleanSrc, {
        debugName = chunkName or "Script",
        environment = targetEnvironment,
    })
    if not ok then
        return nil, tostring(compiled)
    end
    return compiled
end
environment.load = environment.loadstring

local engineSource = fs.readFile(enginePath)
local engine = luau.load(engineSource, {
    debugName = "@engine",
    environment = environment,
})

local ok, err = xpcall(engine, function(message)
    return conciseFailure(message)
end)
if not ok then
    local message = tostring(err)
    if not message:find("__LUNE_EXIT__0", 1, true) then
        hostPrint("Error: " .. conciseFailure(message))
        process.exit(1)
    end
end
