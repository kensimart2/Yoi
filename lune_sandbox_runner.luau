-- Lune sandbox host: loads the selected engine inside an isolated Luau environment.
-- User input runs through a minimal file proxy with no direct access to @lune, network, or process APIs.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")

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

local function conciseFailure(message)
    local text = tostring(message or ""):gsub("\r", "")
    local syntax = text:match("[Ss]yntax error:%s*([^\n]+)")
    if syntax then
        syntax = syntax:gsub("^bypassed:%d+:%s*", "")
        syntax = syntax:gsub("^script[^:]*:%d+:%s*", "")
        syntax = syntax:gsub("^dumper2[^:]*:%d+:%s*", "")
        return "Syntax error: " .. syntax
    end
    local attempt = text:match("(attempt to [^\n]+)")
    if attempt then return "Runtime error: " .. attempt end
    local loadError = text:match("load error:%s*([^\n]+)")
    if loadError then return "Load error: " .. loadError end
    local first = text:match("([^\n]+)") or "Execution failed"
    first = first:gsub("^engine:%d+:%s*", "")
    first = first:gsub("^%[internal%]%s*", "")
    first = first:gsub("^dumper2[^:]*:%d+:%s*", "")
    return first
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

local function isVirtualWorkspacePath(path)
    return path:match("^workspace/[A-Za-z0-9_./%-]+$") ~= nil
        and not path:find("..", 1, true)
        and not path:find("//", 1, true)
end

local function safeOpen(path, mode)
    if type(path) ~= "string" then
        error("io.open: path must be a string", 0)
    end
    mode = mode or "r"
    if isVirtualWorkspacePath(path) then
        if mode:find("r", 1, true) then
            if virtualFiles[path] == nil then return nil, "file not found" end
            return makeReader(virtualFiles[path])
        end
        if mode:find("w", 1, true) or mode:find("a", 1, true) then
            return makeVirtualWriter(path, mode:find("a", 1, true) ~= nil)
        end
        return nil, "unsupported mode"
    end
    if path == inputPath and mode:find("r", 1, true) then
        return makeReader(fs.readFile(inputPath))
    end
    if path == outputPath and mode:find("r", 1, true) then
        if fs.isFile(outputPath) then
            return makeReader(fs.readFile(outputPath))
        end
        return nil, "file not found"
    end
    if path == outputPath and (mode:find("w", 1, true) or mode:find("a", 1, true)) then
        return makeWriter(outputPath, mode:find("a", 1, true) ~= nil)
    end
    if path == "/tmp/loaded.lua" and mode:find("w", 1, true) then
        return makeWriter(scratchPath, false)
    end
    return nil, "permission denied"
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

local function sanitizeDebugSource(src)
    if type(src) ~= "string" then return nil end
    local low = src:lower()
    if low:find("lune_sandbox_runner", 1, true)
        or low == "@engine"
        or low == "engine"
        or low:find("dumper.lua", 1, true)
        or low:find("dumper2.lua", 1, true)
        or low:find("bypass.lua", 1, true)
        or low:find("roblox_api_registry", 1, true) then
        return nil
    end
    return src
end

local safeDebug = {
    traceback = function(a, b)
        local msg = type(a) == "thread" and b or a
        local prefix = msg ~= nil and (tostring(msg) .. "\n") or ""
        return prefix .. "stack traceback:\n\t[C]: in ?"
    end,
    info = function(target, what, maybeWhat)
        local function formatSpoofed(fn, opts)
            if type(opts) ~= "string" then opts = "slnaf" end
            local out = {}
            for i = 1, #opts do
                local ch = opts:sub(i, i)
                if ch == "s" then out[#out + 1] = "[C]"
                elseif ch == "l" then out[#out + 1] = -1
                elseif ch == "n" then
                    local fname = (hostDebugInfo and type(fn) == "function") and hostDebugInfo(fn, "n") or ""
                    out[#out + 1] = type(fname) == "string" and fname or ""
                elseif ch == "f" then out[#out + 1] = fn
                elseif ch == "a" then
                    out[#out + 1] = 0
                    out[#out + 1] = true
                end
            end
            return table.unpack(out)
        end
        if type(target) == "thread" then
            if type(what) ~= "number" or what < 0 then return nil end
            local opts = type(maybeWhat) == "string" and maybeWhat or "slnaf"
            local src = hostDebugInfo(target, what, "s")
            if src == nil then return nil end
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
            if target < 0 then return nil end
            if target == 0 then
                return hostDebugInfo(0, what)
            end
            local src = hostDebugInfo(target + 1, "s")
            if src == nil then return nil end
            if sanitizeDebugSource(src) == nil then
                local fn = hostDebugInfo(target + 1, "f")
                return formatSpoofed(fn, what)
            end
            return hostDebugInfo(target + 1, what)
        end
        if type(target) == "function" then
            local src = hostDebugInfo(target, "s")
            if src ~= nil and sanitizeDebugSource(src) == nil then
                return formatSpoofed(target, what)
            end
            return hostDebugInfo(target, what)
        end
        return nil
    end,
    getinfo = function() return { source = "[C]", short_src = "[C]", what = "C" } end,
    getmetatable = getmetatable,
    setmetatable = setmetatable,
    getupvalue = debug.getupvalue,
    setupvalue = debug.setupvalue,
    getlocal = blocked("debug.getlocal"),
    setlocal = blocked("debug.setlocal"),
    getregistry = blocked("debug.getregistry"),
    upvalueid = blocked("debug.upvalueid"),
    upvaluejoin = blocked("debug.upvaluejoin"),
    sethook = blocked("debug.sethook"),
}

local safeString = table.clone(string)
safeString.dump = blocked("string.dump")
local safeTable = table.clone(table)
local safeMath = table.clone(math)
local safeCoroutine = table.clone(coroutine)
local safeUtf8 = table.clone(utf8)
local safeBuffer = type(buffer) == "table" and table.clone(buffer) or {}

local nativeRuntimeVersion = _VERSION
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
environment._VERSION = nativeRuntimeVersion
environment.__ROBLOX_API_REGISTRY = apiRegistry
environment.print = function(...) hostPrint(joinArgs("\t", ...)) end
environment.warn = environment.print
environment.getfenv = function(target)
    if type(target) == "thread" or target == 0 then
        return environment
    end
    if target == nil then
        target = 1
    end
    if type(target) == "number" then
        local ok, res = pcall(hostGetfenv, target + 1)
        if ok and type(res) == "table" and res ~= _G then
            return res
        end
        return environment
    end
    if type(target) == "function" then
        local ok, res = pcall(hostGetfenv, target)
        if ok and type(res) == "table" and res ~= _G then
            return res
        end
        return environment
    end
    return environment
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
    wrappedDebug.traceback = function(a, b)
        local msg = type(a) == "thread" and b or a
        local prefix = msg ~= nil and (tostring(msg) .. "\n") or ""
        return prefix .. "stack traceback:\n\t[C]: in ?"
    end
    local reqLoadfile = rawget(requestedEnvironment, "loadfile")
    local hasSafeLoadfile = type(reqLoadfile) == "function" and reqLoadfile ~= environment.loadfile
    local blockedLookup = {
        arg = true, io = true, require = true, dofile = true, loadfile = not hasSafeLoadfile,
        package = true, socket = true, ffi = true, collectgarbage = true,
        dumperState = true, __ROBLOX_API_REGISTRY = true,
    }
    local reqOs = rawget(requestedEnvironment, "os")
    local hardened = {
        _G = nil,
        os = type(reqOs) == "table" and reqOs or safeOs,
        debug = wrappedDebug,
        string = type(reqString) == "table" and reqString or safeString,
        table = type(reqTable) == "table" and reqTable or safeTable,
        math = type(reqMath) == "table" and reqMath or safeMath,
        coroutine = type(reqCoroutine) == "table" and reqCoroutine or safeCoroutine,
        utf8 = type(reqUtf8) == "table" and reqUtf8 or safeUtf8,
        buffer = type(reqBuffer) == "table" and reqBuffer or safeBuffer,
        _VERSION = rawget(requestedEnvironment, "_VERSION") or nativeRuntimeVersion,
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
        "FloatCurveKey", "RotationCurveKey", "DockWidgetPluginGuiInfo", "CatalogSearchParams",
        "SecurityCapabilities", "Enum", "task", "typeof", "time", "elapsedTime",
        "print", "warn", "error", "assert", "pcall", "xpcall", "tostring", "tonumber",
        "type", "select", "ipairs", "pairs", "next", "rawget", "rawset", "rawequal",
        "rawlen", "setmetatable", "getmetatable", "unpack", "bit32", "utf8", "table",
        "string", "math", "coroutine", "buffer", "os", "debug", "shared", "tick",
        "wait", "spawn", "delay", "newproxy",
        "cloneref", "compareinstances", "identifyexecutor", "getexecutorname", "getexecutorversion",
        "getgenv", "getrenv", "getsenv", "getmenv", "getgc", "filtergc", "getreg",
        "getinstances", "getnilinstances", "getscripts", "getrunningscripts", "getloadedmodules",
        "getconnections", "firesignal", "fireclickdetector", "firetouchinterest", "fireproximityprompt",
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
        "crypt", "base64", "lz4compress", "lz4decompress", "bit", "Drawing", "WebSocket",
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
    local function getfenv(target)
        if type(reqGetfenv) == "function" then
            local tgt = (target == nil) and 2 or (type(target) == "number" and target >= 1 and (target + 1) or target)
            local ok, res = pcall(reqGetfenv, tgt)
            if ok and type(res) == "table" and res ~= environment and res ~= _G then
                if res == requestedEnvironment then
                    return hardened
                end
                return res
            end
        end
        if type(target) == "thread" or target == 0 then
            return hardened
        end
        if target == nil then
            target = 1
        end
        if type(target) == "number" then
            local ok, res = pcall(hostGetfenv, target + 1)
            if ok and type(res) == "table" and res ~= environment and res ~= _G then
                if res == requestedEnvironment then
                    return hardened
                end
                return res
            end
            return hardened
        end
        if type(target) == "function" then
            local ok, res = pcall(hostGetfenv, target)
            if ok and type(res) == "table" and res ~= environment and res ~= _G then
                if res == requestedEnvironment then
                    return hardened
                end
                return res
            end
            return hardened
        end
        return hardened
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
    hardened._G = hardened
    local blockedRequire = blocked("require")
    hardened.require = blockedRequire
    local nativeRawget, nativeNext, nativePairs = rawget, next, pairs
    local function rawget(tableValue, key)
        if tableValue == hardened and blockedLookup[key] then return nil end
        return nativeRawget(tableValue, key)
    end
    hardened.rawget = rawget
    local function next(iterated, previous)
        if iterated ~= hardened then return nativeNext(iterated, previous) end
        local key, value = nativeNext(hardened, previous)
        while key ~= nil and blockedLookup[key] do
            key, value = nativeNext(hardened, key)
        end
        return key, value
    end
    hardened.next = next
    local function pairs(iterated)
        if iterated ~= hardened then return nativePairs(iterated) end
        return next, hardened, nil
    end
    hardened.pairs = pairs
    if getmetatable(requestedEnvironment) ~= nil then
        setmetatable(hardened, {
            __index = function(_, key)
                if blockedLookup[key] then return false end
                return requestedEnvironment[key]
            end,
        })
    end
    return hardened
end

environment.setfenv = function(target, requestedEnvironment)
    if type(requestedEnvironment) ~= "table" then
        error("setfenv: table expected", 0)
    end
    local safeTargetEnv = requestedEnvironment == environment and environment or requestedEnvironment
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
    if type(source) == "string" and source:match("^%s*$") then
        error("[string \"loadstring\"]:1: syntax error: unexpected symbol near '<eof>'", 2)
    end
    local limitErr = checkLocalVariableLimit(source, chunkName)
    if limitErr then
        return nil, limitErr
    end
    local targetEnvironment = hardenRequestedEnvironment(requestedEnvironment)
    local ok, compiled = pcall(luau.load, source, {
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
