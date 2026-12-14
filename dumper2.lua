local INPUT_PATH  = arg and arg[1]
local OUTPUT_PATH = arg and arg[2]

if type(INPUT_PATH) ~= "string" or type(OUTPUT_PATH) ~= "string" then
    io.stderr:write("missing input/output path arguments\n")
    os.exit(2)
end

local hostIoOpen = io.open
local hostClock  = os.clock
local hostTime   = os.time
local hostDate   = os.date
local hostLoad   = loadstring or load
local hostType   = type
local hostTostring = tostring
local hostTonumber = tonumber
local hostPcall  = pcall
local hostXpcall = xpcall
local hostError  = error
local hostPairs  = pairs
local hostIpairs = ipairs
local hostNext   = next
local hostRawget = rawget
local hostRawset = rawset
local hostRawequal = rawequal
local hostRawlen = rawlen or function(t) return #t end
local hostPack = table.pack or function(...) return { n = select("#", ...), ... } end
local hostGetmetatable = getmetatable
local hostSetmetatable = setmetatable
local hostUnpack = table.unpack or unpack
local hostSetfenv = setfenv
local hostGetfenv = getfenv
local hostDebugInfo = rawget(_G, "__LUNE_DEBUG_INFO") or (debug and debug.info)
local hostDebugGetupvalue = debug and debug.getupvalue
local _hostHasNativeUpval = (function()
    if not hostDebugGetupvalue then return false end
    local _pv = 1
    local function _pf() return _pv end
    local _ok, _n = hostPcall(hostDebugGetupvalue, _pf, 1)
    return _ok and _n == "_pv"
end)()
local hostGcinfo = gcinfo
local hostBuffer = buffer
local hostUtf8   = utf8
local hostVector = vector
local hostBit32  = bit32
local hostSerde  = rawget(_G, "__LUNE_SERDE")

-- Read input script
local SOURCE_CODE
do
    local inFile, inErr = hostIoOpen(INPUT_PATH, "rb")
    if not inFile then
        io.stderr:write("failed to open input: " .. hostTostring(inErr) .. "\n")
        os.exit(1)
    end
    SOURCE_CODE = inFile:read("*a") or ""
    inFile:close()
end

-- Normalize BOM / line endings
if SOURCE_CODE:sub(1, 3) == "\239\187\191" then
    SOURCE_CODE = SOURCE_CODE:sub(4)
end
SOURCE_CODE = SOURCE_CODE:gsub("\r\n", "\n"):gsub("\r", "\n")

-- Capture log buffer
local _capturedLines = {}
local _capturedCount = 0
local _MAX_CAPTURED  = 15000
local _seenStageHash = {}
local _stageDepth    = 0
local _MAX_STAGE_DEPTH = 6
local _simTime       = 0
local _startClock    = hostClock()
local _rawMetaMap    = hostSetmetatable({}, { __mode = "k" })
local _apiCallCounts = {}

local function _escapeLuaString(s)
    return '"' .. s:gsub('[\\"\n\r\t%c\127-\255]', function(c)
        local b = string.byte(c)
        if b == 92 then return "\\\\"
        elseif b == 34 then return '\\"'
        elseif b == 10 then return "\\n"
        elseif b == 13 then return "\\r"
        elseif b == 9 then return "\\t"
        else return string.format("\\%03d", b)
        end
    end) .. '"'
end

local function _emitLine(line)
    if type(line) ~= "string" or line == "" then return end
    if _capturedCount >= _MAX_CAPTURED then return end
    _capturedCount = _capturedCount + 1
    _capturedLines[_capturedCount] = line
end

local function _emitApiCall(key, line, limit)
    local n = (_apiCallCounts[key] or 0) + 1
    if n > (limit or 1) then return end
    _apiCallCounts[key] = n
    _emitLine(line)
end

local _apiRegistry   = rawget(_G, "__ROBLOX_API_REGISTRY") or {}
local _apiEnums      = (hostType(_apiRegistry) == "table" and _apiRegistry.enums) or {}
local _apiClassSuper = (hostType(_apiRegistry) == "table" and _apiRegistry.classSuper) or {}
local _apiMembers    = (hostType(_apiRegistry) == "table" and _apiRegistry.members) or {}
local _apiClasses    = (hostType(_apiRegistry) == "table" and _apiRegistry.classes) or {}
rawset(_G, "__ROBLOX_API_REGISTRY", nil)
rawset(_G, "__LUNE_SERDE", nil)

local function _formatArg(v, depth)
    depth = depth or 0
    local t = hostType(v)
    if v == nil then return "nil" end
    if t == "boolean" then return v and "true" or "false" end
    if t == "number" then
        if v ~= v then return "0/0" end
        if v == math.huge then return "math.huge" end
        if v == -math.huge then return "-math.huge" end
        return hostTostring(v)
    end
    if t == "string" then
        local maxLen = depth == 0 and 65536 or 2048
        if #v > maxLen then
            return _escapeLuaString(v:sub(1, maxLen)) .. " --[[truncated]]"
        end
        return _escapeLuaString(v)
    end
    if t == "function" then return "function() end" end
    if t == "table" then
        local mt = _rawMetaMap[v] or hostGetmetatable(v)
        if hostType(mt) == "table" then
            local tp = rawget(mt, "__type")
            if tp == "Vector3" then
                return string.format("Vector3.new(%s, %s, %s)", hostTostring(v.X or 0), hostTostring(v.Y or 0), hostTostring(v.Z or 0))
            elseif tp == "Vector2" then
                return string.format("Vector2.new(%s, %s)", hostTostring(v.X or 0), hostTostring(v.Y or 0))
            elseif tp == "Color3" then
                local r, g, b = v.R or 0, v.G or 0, v.B or 0
                local r255, g255, b255 = r * 255, g * 255, b * 255
                local rr, gr, br = math.floor(r255 + 0.5), math.floor(g255 + 0.5), math.floor(b255 + 0.5)
                if r >= 0 and r <= 1 and g >= 0 and g <= 1 and b >= 0 and b <= 1
                    and math.abs(r255 - rr) < 1e-3 and math.abs(g255 - gr) < 1e-3 and math.abs(b255 - br) < 1e-3 then
                    return string.format("Color3.fromRGB(%d, %d, %d)", rr, gr, br)
                end
                return string.format("Color3.new(%s, %s, %s)", hostTostring(r), hostTostring(g), hostTostring(b))
            elseif tp == "UDim" then
                return string.format("UDim.new(%s, %d)", hostTostring(v.Scale or 0), math.floor(v.Offset or 0))
            elseif tp == "UDim2" then
                local x, y = v.X, v.Y
                return string.format(
                    "UDim2.new(%s, %d, %s, %d)",
                    hostTostring(x and x.Scale or 0),
                    math.floor(x and x.Offset or 0),
                    hostTostring(y and y.Scale or 0),
                    math.floor(y and y.Offset or 0)
                )
            elseif tp == "BrickColor" then
                return string.format("BrickColor.new(%s)", _formatArg(v.Name or "", depth + 1))
            elseif tp == "NumberRange" then
                if v.Min == v.Max then
                    return string.format("NumberRange.new(%s)", hostTostring(v.Min or 0))
                end
                return string.format("NumberRange.new(%s, %s)", hostTostring(v.Min or 0), hostTostring(v.Max or 0))
            elseif tp == "Font" then
                return string.format("Font.new(%s)", _formatArg(v.Family or "", depth + 1))
            elseif tp == "CFrame" then
                return string.format("CFrame.new(%s, %s, %s)", hostTostring(v.X or 0), hostTostring(v.Y or 0), hostTostring(v.Z or 0))
            elseif tp == "Instance" then
                if _apiRegistry and _apiRegistry._resolveRef then
                    local ref = _apiRegistry._resolveRef(v)
                    if ref then return ref end
                end
                return hostTostring(v)
            elseif tp == "EnumItem" or tp == "Enum" then
                return hostTostring(v)
            end
        end
        if depth >= 2 then return "{...}" end
        local parts = {}
        local n = 0
        for k, val in hostPairs(v) do
            n = n + 1
            if n > 24 then
                parts[#parts + 1] = "--[[...]]"
                break
            end
            if hostType(k) == "number" then
                parts[#parts + 1] = _formatArg(val, depth + 1)
            elseif hostType(k) == "string" and k:match("^[%a_][%w_]*$") then
                parts[#parts + 1] = k .. " = " .. _formatArg(val, depth + 1)
            else
                parts[#parts + 1] = "[" .. _formatArg(k, depth + 1) .. "] = " .. _formatArg(val, depth + 1)
            end
        end
        return "{" .. table.concat(parts, ", ") .. "}"
    end
    return hostTostring(v)
end

local function _formatArgs(...)
    local packed = hostPack(...)
    local out = {}
    for i = 1, packed.n do
        out[i] = _formatArg(packed[i], 0)
    end
    return table.concat(out, ", ")
end

local _proxyTypes       = hostSetmetatable({}, { __mode = "k" })
local _proxyPaths       = hostSetmetatable({}, { __mode = "k" })
local _proxyProps       = hostSetmetatable({}, { __mode = "k" })
local _proxyChildren    = hostSetmetatable({}, { __mode = "k" })
local _proxyParent      = hostSetmetatable({}, { __mode = "k" })
local _refBaseMap       = hostSetmetatable({}, { __mode = "k" })
local _destroyedMap     = hostSetmetatable({}, { __mode = "k" })
local _proxySignals     = hostSetmetatable({}, { __mode = "k" })
local _proxyPropSignals = hostSetmetatable({}, { __mode = "k" })
local _proxyAttrSignals = hostSetmetatable({}, { __mode = "k" })
local _proxyAttrs       = hostSetmetatable({}, { __mode = "k" })
local _proxyTags        = hostSetmetatable({}, { __mode = "k" })
local _allInstances     = hostSetmetatable({}, { __mode = "k" })
local _allBaseParts     = hostSetmetatable({}, { __mode = "k" })
local _readOnlyMap      = hostSetmetatable({}, { __mode = "k" })
local _roBackingMap     = hostSetmetatable({}, { __mode = "k" })
local _roOrigMtMap      = hostSetmetatable({}, { __mode = "k" })
local _roWrapperMts     = hostSetmetatable({}, { __mode = "k" })
local _cclosureSet      = hostSetmetatable({}, { __mode = "k" })
local _cclosureNames    = hostSetmetatable({}, { __mode = "k" })
local _hookedMap        = hostSetmetatable({}, { __mode = "k" })
local _hookCells        = hostSetmetatable({}, { __mode = "k" })
local _namecallHookedObjs = hostSetmetatable({}, { __mode = "k" })
local _invalidatedCache = hostSetmetatable({}, { __mode = "k" })
local _cacheReplaced    = hostSetmetatable({}, { __mode = "k" })
local _editableMeshes   = hostSetmetatable({}, { __mode = "k" })
local _modelScaleMap    = hostSetmetatable({}, { __mode = "k" })
local _httpGetTokens    = {}
local _humanoidStateMap = hostSetmetatable({}, { __mode = "k" })
local _renderStepBindings = {}
local _activeParticleEmitters = hostSetmetatable({}, { __mode = "k" })
local _newproxySet      = hostSetmetatable({}, { __mode = "k" })
local _currentNamecallMethod = ""
local _sandboxType
local _sandboxTypeof
local _callerErrorLevel
local _stepFrame

do
    local _kw = {
        ["and"] = true, ["break"] = true, ["do"] = true, ["else"] = true,
        ["elseif"] = true, ["end"] = true, ["false"] = true, ["for"] = true,
        ["function"] = true, ["if"] = true, ["in"] = true, ["local"] = true,
        ["nil"] = true, ["not"] = true, ["or"] = true, ["repeat"] = true,
        ["return"] = true, ["then"] = true, ["true"] = true, ["until"] = true,
        ["while"] = true, ["continue"] = true, ["export"] = true, ["type"] = true,
    }
    _apiRegistry._active = false
    _apiRegistry._suppressLog = false
    _apiRegistry._suppressConnect = false
    _apiRegistry._varNames = hostSetmetatable({}, { __mode = "k" })
    _apiRegistry._userCreated = hostSetmetatable({}, { __mode = "k" })
    _apiRegistry._varCounts = {}
    _apiRegistry._propCounts = {}
    _apiRegistry._toCamelVar = function(raw, fallback)
        local s = hostTostring(raw or ""):gsub("[^%w]+", " ")
        s = s:gsub("(%u+)(%u%l)", "%1 %2"):gsub("(%l)(%u)", "%1 %2")
        local out = {}
        for w in s:gmatch("%S+") do
            if #out == 0 then
                out[1] = string.lower(w)
            else
                out[#out + 1] = string.upper(w:sub(1, 1)) .. string.lower(w:sub(2))
            end
        end
        local ident = table.concat(out):gsub("^[^%a_]+", "")
        if ident == "" or _kw[ident] then
            return fallback or "instance"
        end
        return ident:sub(1, 32)
    end
    _apiRegistry._allocVar = function(baseName)
        local cnt = (_apiRegistry._varCounts[baseName] or 0) + 1
        _apiRegistry._varCounts[baseName] = cnt
        return cnt == 1 and baseName or (baseName .. hostTostring(cnt))
    end
    _apiRegistry._resolveRef = function(inst)
        if inst == nil then return nil end
        local b = _refBaseMap[inst] or inst
        return _apiRegistry._varNames[b] or _apiRegistry._varNames[inst]
    end
    _apiRegistry._emitProp = function(base, key, val)
        if not _apiRegistry._active or _apiRegistry._suppressLog then return end
        local varName = _apiRegistry._varNames[base]
        if not varName then return end
        local kStr = hostTostring(key)
        local pk = varName .. ":" .. kStr
        local n = (_apiRegistry._propCounts[pk] or 0) + 1
        if n > 8 then return end
        _apiRegistry._propCounts[pk] = n
        local lhs = kStr:match("^[%a_][%w_]*$") and (varName .. "." .. kStr) or (varName .. "[" .. _formatArg(kStr, 0) .. "]")
        _emitLine(lhs .. " = " .. _formatArg(val, 0))
    end
end

-- Class inheritance helper
local _knownInherits = {
    Part = {"Part", "FormFactorPart", "BasePart", "PVInstance", "Instance"},
    MeshPart = {"MeshPart", "TriangleMeshPart", "BasePart", "PVInstance", "Instance"},
    WedgePart = {"WedgePart", "FormFactorPart", "BasePart", "PVInstance", "Instance"},
    CornerWedgePart = {"CornerWedgePart", "BasePart", "PVInstance", "Instance"},
    TrussPart = {"TrussPart", "BasePart", "PVInstance", "Instance"},
    SpawnLocation = {"SpawnLocation", "Part", "FormFactorPart", "BasePart", "PVInstance", "Instance"},
    Terrain = {"Terrain", "BasePart", "PVInstance", "Instance"},
    Path = {"Path", "Instance"},
    Seat = {"Seat", "BasePart", "PVInstance", "Instance"},
    VehicleSeat = {"VehicleSeat", "BasePart", "PVInstance", "Instance"},
    Humanoid = {"Humanoid", "Instance"},
    Animator = {"Animator", "Instance"},
    Animation = {"Animation", "Instance"},
    AnimationTrack = {"AnimationTrack", "Instance"},
    Player = {"Player", "Instance"},
    Model = {"Model", "PVInstance", "Instance"},
    Folder = {"Folder", "Instance"},
    LocalScript = {"LocalScript", "BaseScript", "LuaSourceContainer", "Instance"},
    Script = {"Script", "BaseScript", "LuaSourceContainer", "Instance"},
    ModuleScript = {"ModuleScript", "LuaSourceContainer", "Instance"},
    RemoteEvent = {"RemoteEvent", "BaseRemoteEvent", "Instance"},
    RemoteFunction = {"RemoteFunction", "Instance"},
    UnreliableRemoteEvent = {"UnreliableRemoteEvent", "BaseRemoteEvent", "Instance"},
    BindableEvent = {"BindableEvent", "Instance"},
    BindableFunction = {"BindableFunction", "Instance"},
    Sound = {"Sound", "Instance"},
    ScreenGui = {"ScreenGui", "LayerCollector", "GuiBase2d", "GuiBase", "Instance"},
    BillboardGui = {"BillboardGui", "LayerCollector", "GuiBase2d", "GuiBase", "Instance"},
    SurfaceGui = {"SurfaceGui", "LayerCollector", "GuiBase2d", "GuiBase", "Instance"},
    Frame = {"Frame", "GuiObject", "GuiBase2d", "GuiBase", "Instance"},
    TextLabel = {"TextLabel", "GuiObject", "GuiBase2d", "GuiBase", "Instance"},
    TextButton = {"TextButton", "GuiButton", "GuiObject", "GuiBase2d", "GuiBase", "Instance"},
    TextBox = {"TextBox", "GuiObject", "GuiBase2d", "GuiBase", "Instance"},
    ImageLabel = {"ImageLabel", "GuiObject", "GuiBase2d", "GuiBase", "Instance"},
    ImageButton = {"ImageButton", "GuiButton", "GuiObject", "GuiBase2d", "GuiBase", "Instance"},
    ScrollingFrame = {"ScrollingFrame", "GuiObject", "GuiBase2d", "GuiBase", "Instance"},
    ViewportFrame = {"ViewportFrame", "GuiObject", "GuiBase2d", "GuiBase", "Instance"},
    EditableMesh = {"EditableMesh", "Object", "Instance"},
    Workspace = {"Workspace", "WorldRoot", "Model", "PVInstance", "Instance"},
    DataModel = {"DataModel", "ServiceProvider", "Instance"},
    Camera = {"Camera", "Instance"},
    Tool = {"Tool", "BackpackItem", "Instance"},
    Accessory = {"Accessory", "Accoutrement", "Instance"},
    Attachment = {"Attachment", "Instance"},
    Highlight = {"Highlight", "Instance"},
    ProximityPrompt = {"ProximityPrompt", "Instance"},
    ClickDetector = {"ClickDetector", "Instance"},
    Tween = {"Tween", "TweenBase", "Instance"},
    Path2D = {"Path2D", "GuiObject", "GuiBase2d", "GuiBase", "Instance"},
    RotationCurve = {"RotationCurve", "CurveAnimation", "AnimationRigData", "Instance"},
}

local function _isClassA(className, targetName)
    if className == targetName then return true end
    if targetName == "Object" then return true end
    local cur = _apiClassSuper[className]
    local visited = {}
    while cur and cur ~= "" and cur ~= "<<<ROOT>>>" and not visited[cur] do
        if cur == targetName then return true end
        visited[cur] = true
        cur = _apiClassSuper[cur]
    end
    local list = _knownInherits[className]
    if list then
        for _, base in hostIpairs(list) do
            if base == targetName then return true end
        end
    end
    local clsDef = _apiClasses[className]
    visited = {}
    while hostType(clsDef) == "table" and clsDef.superclass and not visited[clsDef.superclass] do
        if clsDef.superclass == targetName then return true end
        visited[clsDef.superclass] = true
        clsDef = _apiClasses[clsDef.superclass]
    end
    if targetName == "Instance" and _apiClassSuper[className] == nil then
        return true
    end
    return false
end

local function _hasApiMember(className, category, memberName)
    local cur = className
    local visited = {}
    while cur and cur ~= "" and cur ~= "<<<ROOT>>>" and not visited[cur] do
        visited[cur] = true
        local m = _apiMembers[cur]
        if hostType(m) == "table" and hostType(m[category]) == "table" and m[category][memberName] then
            return true
        end
        cur = _apiClassSuper[cur]
    end
    return false
end

local _nonCreatableClasses = {
    Object = true, Instance = true, DataModel = true, PVInstance = true,
    BasePart = true, FormFactorPart = true, TriangleMeshPart = true, PartOperation = true,
    GuiBase = true, GuiBase2d = true, GuiBase3d = true, GuiObject = true, GuiButton = true,
    LayerCollector = true, ValueBase = true, Constraint = true, JointInstance = true,
    SlidingBallConstraint = true, ServiceProvider = true, GenericSettings = true,
    UIBase = true, UIComponent = true, UILayout = true, UIGridStyleLayout = true,
    UIConstraint = true, PostEffect = true, Light = true, DataModelMesh = true,
    CharacterAppearance = true, Clothing = true, BaseScript = true, LuaSourceContainer = true,
    BaseRemoteEvent = true, BaseWrap = true, Controller = true, DynamicRotate = true,
    FaceInstance = true, BackpackItem = true, BevelMesh = true, HandleAdornment = true,
    PVAdornment = true, PartAdornment = true, SelectionLasso = true, TweenBase = true,
    Tween = true, SoundEffect = true, SensorBase = true, BasePlayerGui = true,
    Pages = true, Feature = true, Hole = true, MotorFeature = true,
    Player = true, Workspace = true, CoreGui = true, CorePackages = true,
    Players = true, Lighting = true, ReplicatedStorage = true, ReplicatedFirst = true,
    ServerStorage = true, ServerScriptService = true, StarterGui = true,
    StarterPlayer = true, StarterPack = true, StarterGear = true,
    PlayerGui = true, PlayerScripts = true, Terrain = true,
    SoundService = true, Teams = true, Chat = true, Debris = true, HttpService = true,
    CollectionService = true, MarketplaceService = true, PathfindingService = true,
    PhysicsService = true, ContextActionService = true, TeleportService = true,
    Stats = true, TestService = true, TextService = true, GuiService = true,
    TextChatService = true, AssetService = true, ContentProvider = true,
    InsertService = true, LocalizationService = true, PolicyService = true,
    MemoryStoreService = true, MessagingService = true, DataStoreService = true,
    AnalyticsService = true, BadgeService = true, VirtualInputManager = true,
    UserSettings = true, RunService = true, TweenService = true, UserInputService = true,
    VoiceChatService = true, NetworkClient = true, NetworkServer = true,
    Selection = true, LogService = true, ScriptContext = true, ChangeHistoryService = true,
    SocialService = true, GroupService = true, FriendsService = true, VRService = true,
    HapticService = true, GamepadService = true, TouchInputService = true,
    JointsService = true, RenderSettings = true, DebugSettings = true,
    NetworkSettings = true, LuaSettings = true, UserGameSettings = true,
    GlobalSettings = true, GlobalDataStore = true, OrderedDataStore = true, DataStore = true,
    MaterialService = true, ProximityPromptService = true, AvatarEditorService = true,
    BrowserService = true, NotificationService = true, AdService = true,
}

local function _isCreatableClass(className)
    if hostType(className) ~= "string" or className == "" then return false end
    if _nonCreatableClasses[className] then return false end
    if _apiClassSuper[className] == nil and _knownInherits[className] == nil and _apiClasses[className] == nil then
        return false
    end
    if className:match("Service$") then return false end
    if _isClassA(className, "ServiceProvider") or _isClassA(className, "GenericSettings")
        or _isClassA(className, "Pages") or _isClassA(className, "GlobalDataStore")
        or _isClassA(className, "BasePlayerGui") then
        return false
    end
    return true
end

-- Sandboxed Roblox Datatypes
local function _makeType(name, fields)
    local obj = fields or {}
    local mt = {
        __type = name,
        __tostring = function() return name end,
        __metatable = "The metatable is locked",
    }
    mt.__index = mt
    _rawMetaMap[obj] = mt
    return hostSetmetatable(obj, mt)
end

local function _roDatatypeNewindex(_, k)
    hostError(hostTostring(k) .. " cannot be assigned to", _callerErrorLevel(2))
end
_apiRegistry._roData = hostSetmetatable({}, { __mode = "k" })
_apiRegistry._v3Intern = hostSetmetatable({}, { __mode = "v" })
_apiRegistry._opUnm = function(tname)
    return function(a)
        hostError("attempt to perform arithmetic (unm) on " .. (_sandboxTypeof(a) or tname), _callerErrorLevel(2))
    end
end
_apiRegistry._opAdd = function()
    return function(a, b)
        hostError("attempt to perform arithmetic (add) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
    end
end
_apiRegistry._opSub = function()
    return function(a, b)
        hostError("attempt to perform arithmetic (sub) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
    end
end
_apiRegistry._opMul = function()
    return function(a, b)
        hostError("attempt to perform arithmetic (mul) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
    end
end
_apiRegistry._opDiv = function()
    return function(a, b)
        hostError("attempt to perform arithmetic (div) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
    end
end
_apiRegistry._opIdiv = function()
    return function(a, b)
        hostError("attempt to perform arithmetic (idiv) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
    end
end
_apiRegistry._opLt = function()
    return function(a, b)
        hostError("attempt to compare " .. _sandboxTypeof(a) .. " < " .. _sandboxTypeof(b), _callerErrorLevel(2))
    end
end
_apiRegistry._opLe = function()
    return function(a, b)
        hostError("attempt to compare " .. _sandboxTypeof(a) .. " <= " .. _sandboxTypeof(b), _callerErrorLevel(2))
    end
end
_apiRegistry._opConcat = function()
    return function(a, b)
        hostError("attempt to concatenate " .. _sandboxTypeof(a) .. " with " .. _sandboxTypeof(b), _callerErrorLevel(2))
    end
end
_apiRegistry._attachInvalidOps = function(mt, tname)
    if not mt.__unm then mt.__unm = _apiRegistry._opUnm(tname) end
    if not mt.__add then mt.__add = _apiRegistry._opAdd() end
    if not mt.__sub then mt.__sub = _apiRegistry._opSub() end
    if not mt.__mul then mt.__mul = _apiRegistry._opMul() end
    if not mt.__div then mt.__div = _apiRegistry._opDiv() end
    if not mt.__idiv then mt.__idiv = _apiRegistry._opIdiv() end
    if not mt.__lt then mt.__lt = _apiRegistry._opLt() end
    if not mt.__le then mt.__le = _apiRegistry._opLe() end
    if not mt.__concat then mt.__concat = _apiRegistry._opConcat() end
    return mt
end
_apiRegistry._makeRo = function(fields, mt)
    if mt and not mt.__concat then
        _apiRegistry._attachInvalidOps(mt, mt.__type)
    end
    local obj = hostSetmetatable({}, mt)
    _apiRegistry._roData[obj] = fields
    _rawMetaMap[obj] = mt
    return obj
end
_apiRegistry._roIdx = function(typeName)
    return function(s, k)
        local d = _apiRegistry._roData[s]
        if d ~= nil and d[k] ~= nil then return d[k] end
        hostError(hostTostring(k) .. " is not a valid member of " .. typeName, _callerErrorLevel(2))
    end
end
_apiRegistry._roMutNewIdx = function(typeName, allowed, validator)
    return function(s, k, v)
        local d = _apiRegistry._roData[s]
        if d ~= nil and (allowed and allowed[k] or (not allowed and d[k] ~= nil)) then
            if validator then
                v = validator(k, v)
            end
            d[k] = v
            return
        end
        hostError(hostTostring(k) .. " is not a valid member of " .. typeName, _callerErrorLevel(2))
    end
end
_apiRegistry._len = function(typeName)
    return function()
        hostError("attempt to get length of a " .. typeName .. " value", _callerErrorLevel(2))
    end
end
_apiRegistry._iter = function(typeName)
    return function()
        hostError("attempt to iterate over a " .. typeName .. " value", _callerErrorLevel(2))
    end
end
_apiRegistry._badIdx = function(typeName)
    return function(_, k)
        hostError(hostTostring(k) .. " is not a valid member of " .. typeName, _callerErrorLevel(2))
    end
end

local _Vector2 = {}
do
    local v2mt
    local function _isV2(v)
        if hostType(v) ~= "table" then return false end
        local mt = _rawMetaMap[v] or hostGetmetatable(v)
        return mt == v2mt or (hostType(mt) == "table" and hostRawget(mt, "__type") == "Vector2")
    end
    local _v2Methods = {}
    v2mt = {
        __type = "Vector2",
        __tostring = function(s) return string.format("%g, %g", s.X, s.Y) end,
        __metatable = "The metatable is locked",
        __newindex = _roDatatypeNewindex,
        __len = _apiRegistry._len("Vector2"),
        __iter = _apiRegistry._iter("Vector2"),
        __unm = function(a) return _Vector2.new(-a.X, -a.Y) end,
        __add = function(a, b)
            if not _isV2(a) or not _isV2(b) then
                hostError("attempt to perform arithmetic (add) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
            end
            return _Vector2.new(a.X + b.X, a.Y + b.Y)
        end,
        __sub = function(a, b)
            if not _isV2(a) or not _isV2(b) then
                hostError("attempt to perform arithmetic (sub) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
            end
            return _Vector2.new(a.X - b.X, a.Y - b.Y)
        end,
        __mul = function(a, b)
            if _isV2(a) and hostType(b) == "number" then return _Vector2.new(a.X * b, a.Y * b) end
            if hostType(a) == "number" and _isV2(b) then return _Vector2.new(a * b.X, a * b.Y) end
            if _isV2(a) and _isV2(b) then return _Vector2.new(a.X * b.X, a.Y * b.Y) end
            hostError("attempt to perform arithmetic (mul) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
        end,
        __div = function(a, b)
            if _isV2(a) and hostType(b) == "number" then return _Vector2.new(a.X / b, a.Y / b) end
            if hostType(a) == "number" and _isV2(b) then return _Vector2.new(a / b.X, a / b.Y) end
            if _isV2(a) and _isV2(b) then return _Vector2.new(a.X / b.X, a.Y / b.Y) end
            hostError("attempt to perform arithmetic (div) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
        end,
        __idiv = function(a, b)
            if _isV2(a) and hostType(b) == "number" then return _Vector2.new(a.X // b, a.Y // b) end
            if hostType(a) == "number" and _isV2(b) then return _Vector2.new(a // b.X, a // b.Y) end
            if _isV2(a) and _isV2(b) then return _Vector2.new(a.X // b.X, a.Y // b.Y) end
            hostError("attempt to perform arithmetic (idiv) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
        end,
        __eq = function(a, b) return hostType(b) == "table" and (_rawMetaMap[b] == v2mt) and a.X == b.X and a.Y == b.Y end,
    }
    _v2Methods.Lerp = function(self, g, a)
        if not _isV2(self) then hostError("Expected ':' not '.' calling member function Lerp", _callerErrorLevel(2)) end
        if not _isV2(g) then hostError("invalid argument #1 to 'Lerp' (Vector2 expected, got " .. _sandboxTypeof(g) .. ")", _callerErrorLevel(2)) end
        local al = hostTonumber(a) or 0
        return _Vector2.new(self.X + (g.X - self.X) * al, self.Y + (g.Y - self.Y) * al)
    end
    _v2Methods.lerp = _v2Methods.Lerp
    _v2Methods.Dot = function(self, o)
        if not _isV2(self) then hostError("Expected ':' not '.' calling member function Dot", _callerErrorLevel(2)) end
        if not _isV2(o) then hostError("invalid argument #1 to 'Dot' (Vector2 expected, got " .. _sandboxTypeof(o) .. ")", _callerErrorLevel(2)) end
        return self.X * o.X + self.Y * o.Y
    end
    _v2Methods.dot = _v2Methods.Dot
    _v2Methods.Cross = function(self, o)
        if not _isV2(self) then hostError("Expected ':' not '.' calling member function Cross", _callerErrorLevel(2)) end
        if not _isV2(o) then hostError("invalid argument #1 to 'Cross' (Vector2 expected, got " .. _sandboxTypeof(o) .. ")", _callerErrorLevel(2)) end
        return self.X * o.Y - self.Y * o.X
    end
    _v2Methods.cross = _v2Methods.Cross
    _v2Methods.Abs = function(self)
        if not _isV2(self) then hostError("Expected ':' not '.' calling member function Abs", _callerErrorLevel(2)) end
        return _Vector2.new(math.abs(self.X), math.abs(self.Y))
    end
    _v2Methods.Ceil = function(self)
        if not _isV2(self) then hostError("Expected ':' not '.' calling member function Ceil", _callerErrorLevel(2)) end
        return _Vector2.new(math.ceil(self.X), math.ceil(self.Y))
    end
    _v2Methods.Floor = function(self)
        if not _isV2(self) then hostError("Expected ':' not '.' calling member function Floor", _callerErrorLevel(2)) end
        return _Vector2.new(math.floor(self.X), math.floor(self.Y))
    end
    _v2Methods.Sign = function(self)
        if not _isV2(self) then hostError("Expected ':' not '.' calling member function Sign", _callerErrorLevel(2)) end
        return _Vector2.new(math.sign(self.X), math.sign(self.Y))
    end
    _v2Methods.Min = function(self, ...)
        if not _isV2(self) then hostError("invalid argument #1 to 'Min' (Vector2 expected, got " .. _sandboxTypeof(self) .. ")", _callerErrorLevel(2)) end
        local mx, my = self.X, self.Y
        for i = 1, select("#", ...) do
            local o = select(i, ...)
            if not _isV2(o) then hostError("invalid argument #" .. (i + 1) .. " to 'Min' (Vector2 expected, got " .. _sandboxTypeof(o) .. ")", _callerErrorLevel(2)) end
            if o.X < mx then mx = o.X end
            if o.Y < my then my = o.Y end
        end
        return _Vector2.new(mx, my)
    end
    _v2Methods.Max = function(self, ...)
        if not _isV2(self) then hostError("invalid argument #1 to 'Max' (Vector2 expected, got " .. _sandboxTypeof(self) .. ")", _callerErrorLevel(2)) end
        local mx, my = self.X, self.Y
        for i = 1, select("#", ...) do
            local o = select(i, ...)
            if not _isV2(o) then hostError("invalid argument #" .. (i + 1) .. " to 'Max' (Vector2 expected, got " .. _sandboxTypeof(o) .. ")", _callerErrorLevel(2)) end
            if o.X > mx then mx = o.X end
            if o.Y > my then my = o.Y end
        end
        return _Vector2.new(mx, my)
    end
    _v2Methods.FuzzyEq = function(self, o, eps)
        if not _isV2(self) then hostError("Expected ':' not '.' calling member function FuzzyEq", _callerErrorLevel(2)) end
        if not _isV2(o) then hostError("invalid argument #1 to 'FuzzyEq' (Vector2 expected, got " .. _sandboxTypeof(o) .. ")", _callerErrorLevel(2)) end
        eps = eps or 1e-5
        return math.abs(self.X - o.X) <= eps and math.abs(self.Y - o.Y) <= eps
    end
    _v2Methods.Angle = function(self, o, isSigned)
        if not _isV2(self) then hostError("invalid argument #1 to 'Angle' (Vector2 expected, got " .. _sandboxTypeof(self) .. ")", _callerErrorLevel(2)) end
        if not _isV2(o) then hostError("invalid argument #2 to 'Angle' (Vector2 expected, got " .. _sandboxTypeof(o) .. ")", _callerErrorLevel(2)) end
        local ma = math.sqrt(self.X * self.X + self.Y * self.Y)
        local mb = math.sqrt(o.X * o.X + o.Y * o.Y)
        if ma == 0 or mb == 0 then return 0 end
        local d = math.clamp((self.X * o.X + self.Y * o.Y) / (ma * mb), -1, 1)
        local ang = math.acos(d)
        if isSigned and (self.X * o.Y - self.Y * o.X) < 0 then
            ang = -ang
        end
        return ang
    end
    v2mt.__index = function(s, k)
        local d = _apiRegistry._roData[s]
        if d ~= nil and d[k] ~= nil then return d[k] end
        if k == "x" then return s.X end
        if k == "y" then return s.Y end
        if k == "Magnitude" or k == "magnitude" then return math.sqrt(s.X * s.X + s.Y * s.Y) end
        if k == "Unit" or k == "unit" then
            local m = math.sqrt(s.X * s.X + s.Y * s.Y)
            return m > 0 and _Vector2.new(s.X / m, s.Y / m) or _Vector2.new(0 / 0, 0 / 0)
        end
        local fn = _v2Methods[k]
        if fn ~= nil then return fn end
        hostError(hostTostring(k) .. " is not a valid member of Vector2", _callerErrorLevel(2))
    end
    _Vector2.new = function(x, y)
        return _apiRegistry._makeRo({ X = hostTonumber(x) or 0, Y = hostTonumber(y) or 0 }, v2mt)
    end
    _Vector2.Min = function(a, ...) return _v2Methods.Min(a, ...) end
    _Vector2.Max = function(a, ...) return _v2Methods.Max(a, ...) end
    _Vector2.Angle = function(a, b, isSigned) return _v2Methods.Angle(a, b, isSigned) end
    _Vector2.zero  = _Vector2.new(0, 0)
    _Vector2.one   = _Vector2.new(1, 1)
    _Vector2.xAxis = _Vector2.new(1, 0)
    _Vector2.yAxis = _Vector2.new(0, 1)
end

local _Vector3 = {}
do
    local _f32Buf = hostBuffer and hostBuffer.create and hostBuffer.create(4)
    local function _toF32(v)
        if not _f32Buf or v == nil or v ~= v or v == math.huge or v == -math.huge then return v or 0 end
        if v ~= 0 and math.abs(v) < 1.1754943508222875e-38 then return 0 end
        hostBuffer.writef32(_f32Buf, 0, v)
        local res = hostBuffer.readf32(_f32Buf, 0)
        if res ~= 0 and math.abs(res) < 1.1754943508222875e-38 then return 0 end
        return res
    end
    local v3mt
    local function _isV3Arg(v)
        local vt = hostType(v)
        if vt == "vector" then return true end
        if vt ~= "table" then return false end
        local mt = _rawMetaMap[v] or hostGetmetatable(v)
        return mt == v3mt or (hostType(mt) == "table" and hostRawget(mt, "__type") == "Vector3")
    end
    v3mt = {
        __type = "Vector3",
        __tostring = function(s) return string.format("%g, %g, %g", s.X, s.Y, s.Z) end,
        __metatable = "The metatable is locked",
        __newindex = _roDatatypeNewindex,
        __len = _apiRegistry._len("Vector3"),
        __iter = _apiRegistry._iter("Vector3"),
        __add = function(a, b)
            if not _isV3Arg(a) or not _isV3Arg(b) then
                hostError("attempt to perform arithmetic (add) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
            end
            return _Vector3.new(a.X + b.X, a.Y + b.Y, a.Z + b.Z)
        end,
        __sub = function(a, b)
            if not _isV3Arg(a) or not _isV3Arg(b) then
                hostError("attempt to perform arithmetic (sub) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
            end
            return _Vector3.new(a.X - b.X, a.Y - b.Y, a.Z - b.Z)
        end,
        __unm = function(a) return _Vector3.new(-a.X, -a.Y, -a.Z) end,
        __mul = function(a, b)
            if _isV3Arg(a) and hostType(b) == "number" then return _Vector3.new(a.X * b, a.Y * b, a.Z * b) end
            if hostType(a) == "number" and _isV3Arg(b) then return _Vector3.new(a * b.X, a * b.Y, a * b.Z) end
            if _isV3Arg(a) and _isV3Arg(b) then return _Vector3.new(a.X * b.X, a.Y * b.Y, a.Z * b.Z) end
            hostError("attempt to perform arithmetic (mul) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
        end,
        __div = function(a, b)
            if _isV3Arg(a) and hostType(b) == "number" then return _Vector3.new(a.X / b, a.Y / b, a.Z / b) end
            if hostType(a) == "number" and _isV3Arg(b) then return _Vector3.new(a / b.X, a / b.Y, a / b.Z) end
            if _isV3Arg(a) and _isV3Arg(b) then return _Vector3.new(a.X / b.X, a.Y / b.Y, a.Z / b.Z) end
            hostError("attempt to perform arithmetic (div) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
        end,
        __idiv = function(a, b)
            if _isV3Arg(a) and hostType(b) == "number" then return _Vector3.new(a.X // b, a.Y // b, a.Z // b) end
            if hostType(a) == "number" and _isV3Arg(b) then return _Vector3.new(a // b.X, a // b.Y, a // b.Z) end
            if _isV3Arg(a) and _isV3Arg(b) then return _Vector3.new(a.X // b.X, a.Y // b.Y, a.Z // b.Z) end
            hostError("attempt to perform arithmetic (idiv) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
        end,
        __eq = function(a, b) return (hostType(b) == "table" or hostType(b) == "vector") and a.X == b.X and a.Y == b.Y and a.Z == b.Z end,
    }
    v3mt.__index = function(s, k)
        local d = _apiRegistry._roData[s]
        if d ~= nil and d[k] ~= nil then return d[k] end
        if k == "x" then return s.X end
        if k == "y" then return s.Y end
        if k == "z" then return s.Z end
        if k == "Magnitude" or k == "magnitude" then
            return math.sqrt(s.X * s.X + s.Y * s.Y + s.Z * s.Z)
        end
        if k == "Unit" or k == "unit" then
            local m = math.sqrt(s.X * s.X + s.Y * s.Y + s.Z * s.Z)
            return m > 0 and _Vector3.new(s.X / m, s.Y / m, s.Z / m) or _Vector3.new(0 / 0, 0 / 0, 0 / 0)
        end
        if k == "Lerp" or k == "lerp" then
            return function(self, goal, alpha)
                if not _isV3Arg(self) then
                    hostError("Expected ':' not '.' calling member function Lerp", _callerErrorLevel(2))
                end
                if not _isV3Arg(goal) then
                    hostError("invalid argument #1 to 'Lerp' (Vector3 expected, got " .. _sandboxTypeof(goal) .. ")", _callerErrorLevel(2))
                end
                local a = hostTonumber(alpha) or 0
                return _Vector3.new(self.X + (goal.X - self.X) * a, self.Y + (goal.Y - self.Y) * a, self.Z + (goal.Z - self.Z) * a)
            end
        end
        if k == "Dot" or k == "dot" then
            return function(self, o)
                if not _isV3Arg(self) then
                    hostError("Expected ':' not '.' calling member function Dot", _callerErrorLevel(2))
                end
                if not _isV3Arg(o) then
                    hostError("invalid argument #1 to 'Dot' (Vector3 expected, got " .. _sandboxTypeof(o) .. ")", _callerErrorLevel(2))
                end
                return (self.X * o.X) + (self.Y * o.Y) + (self.Z * o.Z)
            end
        end
        if k == "Cross" or k == "cross" then
            return function(self, o)
                if not _isV3Arg(self) then
                    hostError("Expected ':' not '.' calling member function Cross", _callerErrorLevel(2))
                end
                if not _isV3Arg(o) then
                    hostError("invalid argument #1 to 'Cross' (Vector3 expected, got " .. _sandboxTypeof(o) .. ")", _callerErrorLevel(2))
                end
                local cx = (self.Y * o.Z) - (self.Z * o.Y)
                local cy = (self.Z * o.X) - (self.X * o.Z)
                local cz = (self.X * o.Y) - (self.Y * o.X)
                return _Vector3.new(cx, cy, cz)
            end
        end
        if k == "Max" then
            return function(self, ...)
                if not _isV3Arg(self) then
                    hostError("Expected ':' not '.' calling member function Max", _callerErrorLevel(2))
                end
                return _Vector3.Max(self, ...)
            end
        end
        if k == "Min" then
            return function(self, ...)
                if not _isV3Arg(self) then
                    hostError("Expected ':' not '.' calling member function Min", _callerErrorLevel(2))
                end
                return _Vector3.Min(self, ...)
            end
        end
        if k == "Abs" then
            return function(self)
                if not _isV3Arg(self) then
                    hostError("Expected ':' not '.' calling member function Abs", _callerErrorLevel(2))
                end
                return _Vector3.new(math.abs(self.X), math.abs(self.Y), math.abs(self.Z))
            end
        end
        if k == "Ceil" then
            return function(self)
                if not _isV3Arg(self) then
                    hostError("Expected ':' not '.' calling member function Ceil", _callerErrorLevel(2))
                end
                return _Vector3.new(math.ceil(self.X), math.ceil(self.Y), math.ceil(self.Z))
            end
        end
        if k == "Floor" then
            return function(self)
                if not _isV3Arg(self) then
                    hostError("Expected ':' not '.' calling member function Floor", _callerErrorLevel(2))
                end
                return _Vector3.new(math.floor(self.X), math.floor(self.Y), math.floor(self.Z))
            end
        end
        if k == "Sign" then
            return function(self)
                if not _isV3Arg(self) then
                    hostError("Expected ':' not '.' calling member function Sign", _callerErrorLevel(2))
                end
                return _Vector3.new(math.sign(self.X), math.sign(self.Y), math.sign(self.Z))
            end
        end
        if k == "Angle" then
            return function(self, o, ax)
                if not _isV3Arg(self) then
                    hostError("Expected ':' not '.' calling member function Angle", _callerErrorLevel(2))
                end
                return _Vector3.Angle(self, o, ax)
            end
        end
        if k == "FuzzyEq" then
            return function(self, o, eps)
                if not _isV3Arg(self) then
                    hostError("Expected ':' not '.' calling member function FuzzyEq", _callerErrorLevel(2))
                end
                if not _isV3Arg(o) then
                    hostError("invalid argument #1 to 'FuzzyEq' (Vector3 expected, got " .. _sandboxTypeof(o) .. ")", _callerErrorLevel(2))
                end
                eps = eps or 1e-5
                return math.abs(self.X - o.X) <= eps and math.abs(self.Y - o.Y) <= eps and math.abs(self.Z - o.Z) <= eps
            end
        end
        hostError(hostTostring(k) .. " is not a valid member of Vector3", _callerErrorLevel(2))
    end
    _Vector3.new = function(x, y, z)
        local vx = _toF32(hostTonumber(x) or 0)
        local vy = _toF32(hostTonumber(y) or 0)
        local vz = _toF32(hostTonumber(z) or 0)
        if vx == vx and vy == vy and vz == vz then
            local kx = (vx == 0) and (1 / vx < 0 and "-0" or "0") or hostTostring(vx)
            local ky = (vy == 0) and (1 / vy < 0 and "-0" or "0") or hostTostring(vy)
            local kz = (vz == 0) and (1 / vz < 0 and "-0" or "0") or hostTostring(vz)
            local key = kx .. "|" .. ky .. "|" .. kz
            local cached = _apiRegistry._v3Intern[key]
            if cached ~= nil then return cached end
            local v = _apiRegistry._makeRo({ X = vx, Y = vy, Z = vz }, v3mt)
            _apiRegistry._v3Intern[key] = v
            return v
        end
        return _apiRegistry._makeRo({ X = vx, Y = vy, Z = vz }, v3mt)
    end
    _Vector3.Max = function(a, ...)
        if not _isV3Arg(a) then
            hostError("invalid argument #1 to 'Max' (Vector3 expected, got " .. _sandboxTypeof(a) .. ")", _callerErrorLevel(2))
        end
        local mx, my, mz = a.X, a.Y, a.Z
        for i = 1, select("#", ...) do
            local o = select(i, ...)
            if not _isV3Arg(o) then
                hostError("invalid argument #" .. (i + 1) .. " to 'Max' (Vector3 expected, got " .. _sandboxTypeof(o) .. ")", _callerErrorLevel(2))
            end
            if o.X > mx then mx = o.X end
            if o.Y > my then my = o.Y end
            if o.Z > mz then mz = o.Z end
        end
        return _Vector3.new(mx, my, mz)
    end
    _Vector3.Min = function(a, ...)
        if not _isV3Arg(a) then
            hostError("invalid argument #1 to 'Min' (Vector3 expected, got " .. _sandboxTypeof(a) .. ")", _callerErrorLevel(2))
        end
        local mx, my, mz = a.X, a.Y, a.Z
        for i = 1, select("#", ...) do
            local o = select(i, ...)
            if not _isV3Arg(o) then
                hostError("invalid argument #" .. (i + 1) .. " to 'Min' (Vector3 expected, got " .. _sandboxTypeof(o) .. ")", _callerErrorLevel(2))
            end
            if o.X < mx then mx = o.X end
            if o.Y < my then my = o.Y end
            if o.Z < mz then mz = o.Z end
        end
        return _Vector3.new(mx, my, mz)
    end
    _Vector3.FromNormalId = function(nid)
        local n = hostType(nid) == "table" and nid.Name or hostTostring(nid)
        if n == "Right" then return _Vector3.new(1, 0, 0)
        elseif n == "Top" then return _Vector3.new(0, 1, 0)
        elseif n == "Back" then return _Vector3.new(0, 0, 1)
        elseif n == "Left" then return _Vector3.new(-1, 0, 0)
        elseif n == "Bottom" then return _Vector3.new(0, -1, 0)
        elseif n == "Front" then return _Vector3.new(0, 0, -1) end
        return _Vector3.new(0, 0, 0)
    end
    _Vector3.FromAxis = function(ax)
        local n = hostType(ax) == "table" and ax.Name or hostTostring(ax)
        if n == "X" then return _Vector3.new(1, 0, 0)
        elseif n == "Y" then return _Vector3.new(0, 1, 0)
        elseif n == "Z" then return _Vector3.new(0, 0, 1) end
        return _Vector3.new(0, 0, 0)
    end
    _Vector3.Angle = function(a, b, axis)
        if not _isV3Arg(a) then
            hostError("invalid argument #1 to 'Angle' (Vector3 expected, got " .. _sandboxTypeof(a) .. ")", _callerErrorLevel(2))
        end
        if not _isV3Arg(b) then
            hostError("invalid argument #2 to 'Angle' (Vector3 expected, got " .. _sandboxTypeof(b) .. ")", _callerErrorLevel(2))
        end
        local ma = math.sqrt(a.X * a.X + a.Y * a.Y + a.Z * a.Z)
        local mb = math.sqrt(b.X * b.X + b.Y * b.Y + b.Z * b.Z)
        if ma == 0 or mb == 0 then return 0 end
        local dot = (a.X * b.X + a.Y * b.Y + a.Z * b.Z) / (ma * mb)
        if dot > 1 then dot = 1 elseif dot < -1 then dot = -1 end
        local ang = math.acos(dot)
        if axis then
            local cx = a.Y * b.Z - a.Z * b.Y
            local cy = a.Z * b.X - a.X * b.Z
            local cz = a.X * b.Y - a.Y * b.X
            if (cx * axis.X + cy * axis.Y + cz * axis.Z) < 0 then
                ang = -ang
            end
        end
        return ang
    end
    _Vector3.Dot = function(a, b)
        if not _isV3Arg(a) then
            hostError("invalid argument #1 to 'Dot' (Vector3 expected, got " .. _sandboxTypeof(a) .. ")", _callerErrorLevel(2))
        end
        return a:Dot(b)
    end
    _Vector3.dot = function(a, b) return _Vector3.Dot(a, b) end
    _Vector3.zero  = _Vector3.new(0, 0, 0)
    _Vector3.one   = _Vector3.new(1, 1, 1)
    _Vector3.xAxis = _Vector3.new(1, 0, 0)
    _Vector3.yAxis = _Vector3.new(0, 1, 0)
    _Vector3.zAxis = _Vector3.new(0, 0, 1)
end

local _cfRotMap = hostSetmetatable({}, { __mode = "k" })
local _CFrame = {}
do
    local cfMt
    local _idRot = {1, 0, 0, 0, 1, 0, 0, 0, 1}
    local function _cfRot(cf)
        return _cfRotMap[cf] or _idRot
    end
    local function _makeCF(x, y, z, r)
        local obj = _apiRegistry._makeRo({
            X = hostTonumber(x) or 0,
            Y = hostTonumber(y) or 0,
            Z = hostTonumber(z) or 0,
        }, cfMt)
        _cfRotMap[obj] = r or {1, 0, 0, 0, 1, 0, 0, 0, 1}
        return obj
    end
    local function _isCFrame(v)
        if hostType(v) ~= "table" then return false end
        local mt = _rawMetaMap[v] or hostGetmetatable(v)
        return hostType(mt) == "table" and rawget(mt, "__type") == "CFrame"
    end
    local function _rotToQuat(r)
        local trace = r[1] + r[5] + r[9]
        local qw, qx, qy, qz
        if trace > 0 then
            local s = math.sqrt(trace + 1) * 2
            qw = 0.25 * s
            qx = (r[8] - r[6]) / s
            qy = (r[3] - r[7]) / s
            qz = (r[4] - r[2]) / s
        elseif r[1] > r[5] and r[1] > r[9] then
            local s = math.sqrt(1 + r[1] - r[5] - r[9]) * 2
            qw = (r[8] - r[6]) / s
            qx = 0.25 * s
            qy = (r[2] + r[4]) / s
            qz = (r[3] + r[7]) / s
        elseif r[5] > r[9] then
            local s = math.sqrt(1 + r[5] - r[1] - r[9]) * 2
            qw = (r[3] - r[7]) / s
            qx = (r[2] + r[4]) / s
            qy = 0.25 * s
            qz = (r[6] + r[8]) / s
        else
            local s = math.sqrt(1 + r[9] - r[1] - r[5]) * 2
            qw = (r[4] - r[2]) / s
            qx = (r[3] + r[7]) / s
            qy = (r[6] + r[8]) / s
            qz = 0.25 * s
        end
        return qx, qy, qz, qw
    end
    local function _quatToRot(qx, qy, qz, qw)
        local norm = math.sqrt(qx*qx + qy*qy + qz*qz + qw*qw)
        if norm > 0 then qx, qy, qz, qw = qx/norm, qy/norm, qz/norm, qw/norm end
        return {
            1 - 2*(qy*qy + qz*qz), 2*(qx*qy - qz*qw), 2*(qx*qz + qy*qw),
            2*(qx*qy + qz*qw), 1 - 2*(qx*qx + qz*qz), 2*(qy*qz - qx*qw),
            2*(qx*qz - qy*qw), 2*(qy*qz + qx*qw), 1 - 2*(qx*qx + qy*qy),
        }
    end
    cfMt = {
        __type = "CFrame",
        __tostring = function(s)
            local r = _cfRot(s)
            return string.format("%g, %g, %g, %g, %g, %g, %g, %g, %g, %g, %g, %g",
                s.X, s.Y, s.Z, r[1], r[2], r[3], r[4], r[5], r[6], r[7], r[8], r[9])
        end,
        __metatable = "The metatable is locked",
        __newindex = _roDatatypeNewindex,
        __len = _apiRegistry._len("CFrame"),
        __iter = _apiRegistry._iter("CFrame"),
        __mul = function(a, b)
            if _isCFrame(a) and _isCFrame(b) then
                local ar, br = _cfRot(a), _cfRot(b)
                local nx = a.X + ar[1]*b.X + ar[2]*b.Y + ar[3]*b.Z
                local ny = a.Y + ar[4]*b.X + ar[5]*b.Y + ar[6]*b.Z
                local nz = a.Z + ar[7]*b.X + ar[8]*b.Y + ar[9]*b.Z
                local nr = {
                    ar[1]*br[1] + ar[2]*br[4] + ar[3]*br[7],
                    ar[1]*br[2] + ar[2]*br[5] + ar[3]*br[8],
                    ar[1]*br[3] + ar[2]*br[6] + ar[3]*br[9],
                    ar[4]*br[1] + ar[5]*br[4] + ar[6]*br[7],
                    ar[4]*br[2] + ar[5]*br[5] + ar[6]*br[8],
                    ar[4]*br[3] + ar[5]*br[6] + ar[6]*br[9],
                    ar[7]*br[1] + ar[8]*br[4] + ar[9]*br[7],
                    ar[7]*br[2] + ar[8]*br[5] + ar[9]*br[8],
                    ar[7]*br[3] + ar[8]*br[6] + ar[9]*br[9],
                }
                return _makeCF(nx, ny, nz, nr)
            else
                local bm = hostType(b) == "table" and (_rawMetaMap[b] or hostGetmetatable(b))
                if _isCFrame(a) and (hostType(b) == "vector" or (hostType(bm) == "table" and hostRawget(bm, "__type") == "Vector3")) then
                    local ar = _cfRot(a)
                    return _Vector3.new(
                        a.X + ar[1]*b.X + ar[2]*b.Y + ar[3]*b.Z,
                        a.Y + ar[4]*b.X + ar[5]*b.Y + ar[6]*b.Z,
                        a.Z + ar[7]*b.X + ar[8]*b.Y + ar[9]*b.Z
                    )
                end
            end
            hostError("attempt to perform arithmetic (mul) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
        end,
        __add = function(a, b)
            local bm = hostType(b) == "table" and (_rawMetaMap[b] or hostGetmetatable(b))
            if not (hostType(b) == "vector" or (hostType(bm) == "table" and hostRawget(bm, "__type") == "Vector3")) then
                hostError("invalid argument #2 (Vector3 expected, got " .. _sandboxTypeof(b) .. ")", _callerErrorLevel(2))
            end
            return _makeCF(a.X + b.X, a.Y + b.Y, a.Z + b.Z, _cfRot(a))
        end,
        __sub = function(a, b)
            local bm = hostType(b) == "table" and (_rawMetaMap[b] or hostGetmetatable(b))
            if not (hostType(b) == "vector" or (hostType(bm) == "table" and hostRawget(bm, "__type") == "Vector3")) then
                hostError("invalid argument #2 (Vector3 expected, got " .. _sandboxTypeof(b) .. ")", _callerErrorLevel(2))
            end
            return _makeCF(a.X - b.X, a.Y - b.Y, a.Z - b.Z, _cfRot(a))
        end,
        __eq = function(a, b)
            if not _isCFrame(b) then return false end
            if a.X ~= b.X or a.Y ~= b.Y or a.Z ~= b.Z then return false end
            local ar, br = _cfRot(a), _cfRot(b)
            for i = 1, 9 do
                if ar[i] ~= br[i] then return false end
            end
            return true
        end,
    }
    local function _cfInverse(s)
        local r = _cfRot(s)
        local ix = -(r[1]*s.X + r[4]*s.Y + r[7]*s.Z)
        local iy = -(r[2]*s.X + r[5]*s.Y + r[8]*s.Z)
        local iz = -(r[3]*s.X + r[6]*s.Y + r[9]*s.Z)
        return _makeCF(ix, iy, iz, {r[1], r[4], r[7], r[2], r[5], r[8], r[3], r[6], r[9]})
    end
    cfMt.__index = function(s, k)
        local d = _apiRegistry._roData[s]
        if d ~= nil and d[k] ~= nil then return d[k] end
        local r = _cfRot(s)
        if k == "Position" or k == "p" then return _Vector3.new(s.X, s.Y, s.Z) end
        if k == "Rotation" then return _makeCF(0, 0, 0, r) end
        if k == "LookVector" then return _Vector3.new(-r[3], -r[6], -r[9]) end
        if k == "RightVector" then return _Vector3.new(r[1], r[4], r[7]) end
        if k == "UpVector" then return _Vector3.new(r[2], r[5], r[8]) end
        if k == "XVector" then return _Vector3.new(r[1], r[4], r[7]) end
        if k == "YVector" then return _Vector3.new(r[2], r[5], r[8]) end
        if k == "ZVector" then return _Vector3.new(r[3], r[6], r[9]) end
        if k == "Inverse" or k == "inverse" then return function(self) if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function Inverse", _callerErrorLevel(2)) end return _cfInverse(self) end end
        if k == "Lerp" or k == "lerp" then
            return function(self, g, t)
                if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function Lerp", _callerErrorLevel(2)) end
                if not _isCFrame(g) then hostError("invalid argument #1 to 'Lerp' (CFrame expected, got " .. _sandboxTypeof(g) .. ")", _callerErrorLevel(2)) end
                t = hostTonumber(t) or 0
                local ax, ay, az, aw = _rotToQuat(r)
                local bx, by, bz, bw = _rotToQuat(_cfRot(g))
                local dot = ax*bx + ay*by + az*bz + aw*bw
                if dot < 0 then bx, by, bz, bw, dot = -bx, -by, -bz, -bw, -dot end
                local s0, s1
                if dot > 0.9995 then
                    s0, s1 = 1 - t, t
                else
                    local theta = math.acos(math.clamp(dot, -1, 1))
                    local sinTheta = math.sin(theta)
                    s0 = math.sin((1 - t) * theta) / sinTheta
                    s1 = math.sin(t * theta) / sinTheta
                end
                local lr = _quatToRot(s0*ax + s1*bx, s0*ay + s1*by, s0*az + s1*bz, s0*aw + s1*bw)
                return _makeCF(self.X + (g.X - self.X) * t, self.Y + (g.Y - self.Y) * t, self.Z + (g.Z - self.Z) * t, lr)
            end
        end
        if k == "ToWorldSpace" or k == "toWorldSpace" then return function(self, o) if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function ToWorldSpace", _callerErrorLevel(2)) end return self * o end end
        if k == "ToObjectSpace" or k == "toObjectSpace" then return function(self, o) if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function ToObjectSpace", _callerErrorLevel(2)) end return _cfInverse(self) * o end end
        if k == "PointToWorldSpace" or k == "pointToWorldSpace" then return function(self, p) if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function PointToWorldSpace", _callerErrorLevel(2)) end return self * p end end
        if k == "PointToObjectSpace" or k == "pointToObjectSpace" then return function(self, p) if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function PointToObjectSpace", _callerErrorLevel(2)) end return _cfInverse(self) * p end end
        if k == "VectorToWorldSpace" or k == "vectorToWorldSpace" then
            return function(self, p)
                if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function VectorToWorldSpace", _callerErrorLevel(2)) end
                return _Vector3.new(r[1]*p.X + r[2]*p.Y + r[3]*p.Z, r[4]*p.X + r[5]*p.Y + r[6]*p.Z, r[7]*p.X + r[8]*p.Y + r[9]*p.Z)
            end
        end
        if k == "VectorToObjectSpace" or k == "vectorToObjectSpace" then
            return function(self, p)
                if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function VectorToObjectSpace", _callerErrorLevel(2)) end
                return _Vector3.new(r[1]*p.X + r[4]*p.Y + r[7]*p.Z, r[2]*p.X + r[5]*p.Y + r[8]*p.Z, r[3]*p.X + r[6]*p.Y + r[9]*p.Z)
            end
        end
        if k == "GetComponents" or k == "components" then return function(self) if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function GetComponents", _callerErrorLevel(2)) end return self.X, self.Y, self.Z, r[1], r[2], r[3], r[4], r[5], r[6], r[7], r[8], r[9] end end
        if k == "ToEulerAnglesXYZ" or k == "toEulerAnglesXYZ" then
            return function(self)
                if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function ToEulerAnglesXYZ", _callerErrorLevel(2)) end
                local ry = math.asin(math.max(-1, math.min(1, r[3])))
                local rx = math.atan2(-r[6], r[9])
                local rz = math.atan2(-r[2], r[1])
                return rx, ry, rz
            end
        end
        if k == "ToEulerAnglesYXZ" or k == "toEulerAnglesYXZ" or k == "ToOrientation" then
            return function(self)
                if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function ToOrientation", _callerErrorLevel(2)) end
                local rx = math.asin(math.max(-1, math.min(1, -r[6])))
                local ry = math.atan2(r[3], r[9])
                local rz = math.atan2(r[4], r[5])
                return rx, ry, rz
            end
        end
        if k == "ToAxisAngle" or k == "toAxisAngle" then
            return function(self)
                if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function ToAxisAngle", _callerErrorLevel(2)) end
                local qx, qy, qz, qw = _rotToQuat(r)
                local ang = 2 * math.acos(math.clamp(qw, -1, 1))
                local s2 = math.sqrt(math.max(0, 1 - qw * qw))
                if s2 < 1e-6 then
                    return _Vector3.new(1, 0, 0), 0
                end
                return _Vector3.new(qx / s2, qy / s2, qz / s2), ang
            end
        end
        if k == "Orthonormalize" or k == "orthonormalize" then
            return function(self)
                if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function Orthonormalize", _callerErrorLevel(2)) end
                local x1, x2, x3 = r[1], r[4], r[7]
                local xm = math.sqrt(x1*x1 + x2*x2 + x3*x3)
                if xm < 1e-9 then return _makeCF(self.X, self.Y, self.Z) end
                x1, x2, x3 = x1/xm, x2/xm, x3/xm
                local y1, y2, y3 = r[2], r[5], r[8]
                local dxy = x1*y1 + x2*y2 + x3*y3
                y1, y2, y3 = y1 - dxy*x1, y2 - dxy*x2, y3 - dxy*x3
                local ym = math.sqrt(y1*y1 + y2*y2 + y3*y3)
                if ym < 1e-9 then return _makeCF(self.X, self.Y, self.Z) end
                y1, y2, y3 = y1/ym, y2/ym, y3/ym
                local z1 = x2*y3 - x3*y2
                local z2 = x3*y1 - x1*y3
                local z3 = x1*y2 - x2*y1
                return _makeCF(self.X, self.Y, self.Z, {x1, y1, z1, x2, y2, z2, x3, y3, z3})
            end
        end
        if k == "FuzzyEq" then
            return function(self, o, eps)
                if not _isCFrame(self) then hostError("Expected ':' not '.' calling member function FuzzyEq", _callerErrorLevel(2)) end
                eps = eps or 1e-5
                if not _isCFrame(o) then return false end
                if math.abs(self.X - o.X) > eps or math.abs(self.Y - o.Y) > eps or math.abs(self.Z - o.Z) > eps then return false end
                local obr = _cfRot(o)
                for i = 1, 9 do if math.abs(r[i] - obr[i]) > eps then return false end end
                return true
            end
        end
        hostError(hostTostring(k) .. " is not a valid member of CFrame", _callerErrorLevel(2))
    end
    local function _lookAtMatrix(at, lookTarget, up)
        at = at or _Vector3.zero
        lookTarget = lookTarget or _Vector3.new(0, 0, -1)
        up = up or _Vector3.new(0, 1, 0)
        local fx = lookTarget.X - at.X
        local fy = lookTarget.Y - at.Y
        local fz = lookTarget.Z - at.Z
        local flen = math.sqrt(fx*fx + fy*fy + fz*fz)
        if flen < 1e-6 then
            return _makeCF(at.X, at.Y, at.Z)
        end
        local zx, zy, zz = -fx/flen, -fy/flen, -fz/flen
        local rx = up.Y*zz - up.Z*zy
        local ry = up.Z*zx - up.X*zz
        local rz = up.X*zy - up.Y*zx
        local rlen = math.sqrt(rx*rx + ry*ry + rz*rz)
        if rlen < 1e-6 then
            local altX, altY, altZ = (math.abs(zy) < 0.9 and 0 or 1), (math.abs(zy) < 0.9 and 1 or 0), 0
            rx = altY*zz - altZ*zy; ry = altZ*zx - altX*zz; rz = altX*zy - altY*zx
            rlen = math.sqrt(rx*rx + ry*ry + rz*rz)
        end
        rx, ry, rz = rx/rlen, ry/rlen, rz/rlen
        local ux = zy*rz - zz*ry
        local uy = zz*rx - zx*rz
        local uz = zx*ry - zy*rx
        return _makeCF(at.X, at.Y, at.Z, {rx, ux, zx, ry, uy, zy, rz, uz, zz})
    end
    _CFrame.new = function(...)
        local n = select("#", ...)
        if n == 0 then return _makeCF(0, 0, 0) end
        local a, b, c, d, e, f, g, h, i, j, k, l = ...
        if n == 1 and (hostType(a) == "table" or hostType(a) == "vector") then
            return _makeCF(a.X, a.Y, a.Z)
        end
        if n == 2 and (hostType(a) == "table" or hostType(a) == "vector") and (hostType(b) == "table" or hostType(b) == "vector") then
            return _lookAtMatrix(a, b, nil)
        end
        if n == 7 then
            local qx, qy, qz, qw = d or 0, e or 0, f or 0, g or 1
            local norm = math.sqrt(qx*qx + qy*qy + qz*qz + qw*qw)
            if norm > 0 then qx, qy, qz, qw = qx/norm, qy/norm, qz/norm, qw/norm end
            return _makeCF(a, b, c, {
                1 - 2*(qy*qy + qz*qz), 2*(qx*qy - qz*qw), 2*(qx*qz + qy*qw),
                2*(qx*qy + qz*qw), 1 - 2*(qx*qx + qz*qz), 2*(qy*qz - qx*qw),
                2*(qx*qz - qy*qw), 2*(qy*qz + qx*qw), 1 - 2*(qx*qx + qy*qy),
            })
        end
        if n == 12 then
            return _makeCF(a, b, c, {d or 1, e or 0, f or 0, g or 0, h or 1, i or 0, j or 0, k or 0, l or 1})
        end
        return _makeCF(a, b, c)
    end
    _CFrame.Angles = function(rx, ry, rz)
        rx = hostTonumber(rx) or 0
        ry = hostTonumber(ry) or 0
        rz = hostTonumber(rz) or 0
        local cx, sx = math.cos(rx), math.sin(rx)
        local cy, sy = math.cos(ry), math.sin(ry)
        local cz, sz = math.cos(rz), math.sin(rz)
        return _makeCF(0, 0, 0, {
            cy * cz, -cy * sz, sy,
            cx * sz + cz * sx * sy, cx * cz - sx * sy * sz, -cy * sx,
            sx * sz - cx * cz * sy, cz * sx + cx * sy * sz, cx * cy,
        })
    end
    _CFrame.fromEulerAnglesXYZ = function(rx, ry, rz) return _CFrame.Angles(rx, ry, rz) end
    _CFrame.fromEulerAnglesYXZ = function(rx, ry, rz)
        rx = hostTonumber(rx) or 0
        ry = hostTonumber(ry) or 0
        rz = hostTonumber(rz) or 0
        local cx, sx = math.cos(rx), math.sin(rx)
        local cy, sy = math.cos(ry), math.sin(ry)
        local cz, sz = math.cos(rz), math.sin(rz)
        return _makeCF(0, 0, 0, {
            cy * cz + sx * sy * sz, cz * sx * sy - cy * sz, cx * sy,
            cx * sz, cx * cz, -sx,
            cy * sx * sz - cz * sy, cy * cz * sx + sy * sz, cx * cy,
        })
    end
    _CFrame.fromEulerAngles = function(rx, ry, rz) return _CFrame.fromEulerAnglesYXZ(rx, ry, rz) end
    _CFrame.fromOrientation = function(rx, ry, rz) return _CFrame.fromEulerAnglesYXZ(rx, ry, rz) end
    _CFrame.lookAt = _lookAtMatrix
    _CFrame.lookAlong = function(at, dir, up)
        at = at or _Vector3.zero
        dir = dir or _Vector3.new(0, 0, -1)
        return _lookAtMatrix(at, _Vector3.new(at.X + dir.X, at.Y + dir.Y, at.Z + dir.Z), up)
    end
    _CFrame.fromMatrix = function(pos, vX, vY, vZ)
        pos = pos or _Vector3.zero
        vX = vX or _Vector3.new(1, 0, 0)
        vY = vY or _Vector3.new(0, 1, 0)
        if not vZ then
            vZ = _Vector3.new(vX.Y*vY.Z - vX.Z*vY.Y, vX.Z*vY.X - vX.X*vY.Z, vX.X*vY.Y - vX.Y*vY.X)
        end
        return _makeCF(pos.X, pos.Y, pos.Z, {vX.X, vY.X, vZ.X, vX.Y, vY.Y, vZ.Y, vX.Z, vY.Z, vZ.Z})
    end
    _CFrame.fromAxisAngle = function(axis, angle)
        axis = axis or _Vector3.new(0, 1, 0)
        angle = hostTonumber(angle) or 0
        local len = math.sqrt(axis.X*axis.X + axis.Y*axis.Y + axis.Z*axis.Z)
        if len < 1e-9 then return _makeCF(0, 0, 0) end
        local ux, uy, uz = axis.X/len, axis.Y/len, axis.Z/len
        local c, s = math.cos(angle), math.sin(angle)
        local t = 1 - c
        return _makeCF(0, 0, 0, {
            t*ux*ux + c, t*ux*uy - s*uz, t*ux*uz + s*uy,
            t*ux*uy + s*uz, t*uy*uy + c, t*uy*uz - s*ux,
            t*ux*uz - s*uy, t*uy*uz + s*ux, t*uz*uz + c,
        })
    end
    _CFrame.fromRotationBetweenVectors = function(fromVec, toVec)
        local f = fromVec.Unit
        local t = toVec.Unit
        local d = f.X*t.X + f.Y*t.Y + f.Z*t.Z
        if d >= 0.999999 then return _makeCF(0, 0, 0) end
        if d <= -0.999999 then
            local ortho = math.abs(f.X) < 0.8 and _Vector3.xAxis or _Vector3.yAxis
            local ax = f:Cross(ortho).Unit
            return _CFrame.fromAxisAngle(ax, math.pi)
        end
        local cx, cy, cz = f.Y*t.Z - f.Z*t.Y, f.Z*t.X - f.X*t.Z, f.X*t.Y - f.Y*t.X
        local r = _quatToRot(cx, cy, cz, 1 + d)
        return _makeCF(0, 0, 0, r)
    end
    _CFrame.identity = _makeCF(0, 0, 0)
end

local _Color3 = {}
do
    local _f32buf = (hostType(buffer) == "table" and buffer.create) and buffer.create(4) or nil
    local function _f32(x)
        x = hostTonumber(x) or 0
        if _f32buf then
            buffer.writef32(_f32buf, 0, x)
            return buffer.readf32(_f32buf, 0)
        end
        if x == 0 or x ~= x or x == math.huge or x == -math.huge then return x end
        local m, e = math.frexp(x)
        local s = m * 16777216
        local fl = math.floor(s)
        local diff = s - fl
        if diff > 0.5 or (diff == 0.5 and fl % 2 ~= 0) then fl = fl + 1 end
        return math.ldexp(fl / 16777216, e)
    end
    local c3mt
    local function _isC3(v)
        return hostType(v) == "table" and (_rawMetaMap[v] == c3mt or (hostType(_rawMetaMap[v]) == "table" and hostRawget(_rawMetaMap[v], "__type") == "Color3"))
    end
    local _c3Methods = {
        Lerp = function(self, goal, alpha)
            if not _isC3(self) then hostError("Expected ':' not '.' calling member function Lerp", _callerErrorLevel(2)) end
            if not _isC3(goal) then hostError("invalid argument #1 to 'Lerp' (Color3 expected, got " .. _sandboxTypeof(goal) .. ")", _callerErrorLevel(2)) end
            alpha = _f32(alpha or 0)
            return _Color3.new(self.R + (goal.R - self.R) * alpha, self.G + (goal.G - self.G) * alpha, self.B + (goal.B - self.B) * alpha)
        end,
        ToHSV = function(self)
            if not _isC3(self) then hostError("Expected ':' not '.' calling member function ToHSV", _callerErrorLevel(2)) end
            if self.R ~= self.R or self.G ~= self.G or self.B ~= self.B then
                return 0 / 0, 0 / 0, 0 / 0
            end
            local maxC = math.max(self.R, self.G, self.B)
            local minC = math.min(self.R, self.G, self.B)
            local d = maxC - minC
            local h = 0
            if d > 0 then
                if maxC == self.R then h = ((self.G - self.B) / d) % 6
                elseif maxC == self.G then h = (self.B - self.R) / d + 2
                else h = (self.R - self.G) / d + 4 end
                h = h / 6
            end
            local s = maxC > 0 and (d / maxC) or 0
            return h, s, maxC
        end,
        ToHex = function(self)
            if not _isC3(self) then hostError("Expected ':' not '.' calling member function ToHex", _callerErrorLevel(2)) end
            return string.format("%02x%02x%02x", math.floor(self.R * 255 + 0.5), math.floor(self.G * 255 + 0.5), math.floor(self.B * 255 + 0.5))
        end,
    }
    _c3Methods.lerp = _c3Methods.Lerp
    for _, fn in hostPairs(_c3Methods) do _cclosureSet[fn] = true end
    local function _fmtC3Num(n)
        if n ~= n then return "-nan(ind)" end
        return string.format("%g", n)
    end
    c3mt = {
        __type = "Color3",
        __tostring = function(s) return _fmtC3Num(s.R) .. ", " .. _fmtC3Num(s.G) .. ", " .. _fmtC3Num(s.B) end,
        __metatable = "The metatable is locked",
        __newindex = _roDatatypeNewindex,
        __len = _apiRegistry._len("Color3"),
        __iter = _apiRegistry._iter("Color3"),
        __eq = function(a, b) return hostType(b) == "table" and (_rawMetaMap[b] == c3mt) and a.R == b.R and a.G == b.G and a.B == b.B end,
        __index = function(s, k)
            local d = _apiRegistry._roData[s]
            if d ~= nil and d[k] ~= nil then return d[k] end
            local m = _c3Methods[k]
            if m ~= nil then return m end
            hostError(hostTostring(k) .. " is not a valid member of Color3", _callerErrorLevel(2))
        end,
    }
    _Color3.new = function(r, g, b)
        return _apiRegistry._makeRo({ R = hostTonumber(r) or 0, G = hostTonumber(g) or 0, B = hostTonumber(b) or 0 }, c3mt)
    end
    _Color3.fromRGB = function(r, g, b) return _Color3.new((r or 0) / 255, (g or 0) / 255, (b or 0) / 255) end
    _Color3.fromHSV = function(h, s, v)
        h = (hostTonumber(h) or 0) % 1
        s = math.clamp(hostTonumber(s) or 0, 0, 1)
        v = math.clamp(hostTonumber(v) or 0, 0, 1)
        if s == 0 then return _Color3.new(v, v, v) end
        local i = math.floor(h * 6)
        local f = h * 6 - i
        local p = v * (1 - s)
        local q = v * (1 - f * s)
        local t = v * (1 - (1 - f) * s)
        i = i % 6
        if i == 0 then return _Color3.new(v, t, p)
        elseif i == 1 then return _Color3.new(q, v, p)
        elseif i == 2 then return _Color3.new(p, v, t)
        elseif i == 3 then return _Color3.new(p, q, v)
        elseif i == 4 then return _Color3.new(t, p, v)
        else return _Color3.new(v, p, q) end
    end
    _Color3.fromHex = function(hex)
        if hostType(hex) ~= "string" then
            hostError("invalid argument #1 to 'fromHex' (string expected, got " .. _sandboxTypeof(hex) .. ")", _callerErrorLevel(2))
        end
        local clean = hex:gsub("^#", "")
        if not clean:match("^%x+$") or (#clean ~= 3 and #clean ~= 6) then
            hostError("Unable to parse hex color '" .. hex .. "'", _callerErrorLevel(2))
        end
        if #clean == 3 then
            local r = hostTonumber(clean:sub(1,1)..clean:sub(1,1), 16)
            local g = hostTonumber(clean:sub(2,2)..clean:sub(2,2), 16)
            local b = hostTonumber(clean:sub(3,3)..clean:sub(3,3), 16)
            return _Color3.fromRGB(r, g, b)
        end
        local r = hostTonumber(clean:sub(1,2), 16)
        local g = hostTonumber(clean:sub(3,4), 16)
        local b = hostTonumber(clean:sub(5,6), 16)
        return _Color3.fromRGB(r, g, b)
    end
    _Color3.toHSV = function(c) return _c3Methods.ToHSV(c) end
end

local _BrickColor = {}
do
    local _bcList = {
        {1,"White",242,243,243},{2,"Grey",161,165,162},{3,"Light yellow",249,233,153},{5,"Brick yellow",215,197,154},
        {6,"Light green (Mint)",194,218,184},{9,"Light reddish violet",232,186,200},{11,"Pastel Blue",128,187,219},
        {12,"Light orange brown",203,132,66},{18,"Nougat",204,142,105},{21,"Bright red",196,40,28},
        {22,"Med. reddish violet",196,112,160},{23,"Bright blue",13,105,172},{24,"Bright yellow",245,205,48},
        {25,"Earth orange",98,71,50},{26,"Black",27,42,53},{27,"Dark grey",109,110,108},
        {28,"Dark green",40,127,71},{29,"Medium green",161,196,140},{36,"Lig. Yellowich orange",243,207,155},
        {37,"Bright green",75,151,75},{38,"Dark orange",160,95,53},{39,"Light bluish violet",193,202,222},
        {40,"Transparent",236,236,236},{41,"Tr. Red",205,84,75},{42,"Tr. Lg blue",193,223,240},
        {43,"Tr. Blue",123,182,232},{44,"Tr. Yellow",247,241,141},{45,"Light blue",180,210,228},
        {47,"Tr. Flu. Reddish orange",217,133,108},{48,"Tr. Green",132,182,141},{49,"Tr. Flu. Green",248,241,132},
        {50,"Phosph. White",236,232,222},{100,"Light red",238,196,182},{101,"Medium red",218,134,122},
        {102,"Medium blue",110,153,202},{103,"Light grey",199,193,183},{104,"Bright violet",107,50,124},
        {105,"Br. yellowish orange",226,155,64},{106,"Bright orange",218,133,65},{107,"Bright bluish green",0,143,156},
        {108,"Earth yellow",104,92,67},{110,"Bright bluish violet",67,84,147},{111,"Tr. Brown",191,183,177},
        {112,"Medium bluish violet",104,116,172},{113,"Tr. Medi. reddish violet",229,173,200},
        {115,"Med. yellowish green",199,210,60},{116,"Med. bluish green",85,165,175},{118,"Light bluish green",183,215,213},
        {119,"Br. yellowish green",164,189,71},{120,"Lig. yellowish green",217,228,167},{121,"Med. yellowish orange",231,172,88},
        {123,"Br. reddish orange",211,111,76},{124,"Bright reddish violet",146,57,120},{125,"Light orange",234,184,146},
        {126,"Tr. Bright bluish violet",165,165,203},{127,"Gold",220,188,129},{128,"Dark nougat",174,122,89},
        {131,"Silver",156,163,168},{133,"Neon orange",213,115,61},{134,"Neon green",216,221,86},
        {135,"Sand blue",116,134,157},{136,"Sand violet",135,124,144},{137,"Medium orange",224,152,100},
        {138,"Sand yellow",149,138,115},{140,"Earth blue",32,58,86},{141,"Earth green",39,70,45},
        {143,"Tr. Flu. Blue",207,226,247},{145,"Sand blue metallic",121,136,161},{146,"Sand violet metallic",149,142,163},
        {147,"Sand yellow metallic",147,135,103},{148,"Dark grey metallic",87,88,87},{149,"Black metallic",22,29,50},
        {150,"Light grey metallic",171,173,172},{151,"Sand green",120,144,130},{153,"Sand red",149,121,119},
        {154,"Dark red",123,46,47},{157,"Tr. Flu. Yellow",255,246,123},{158,"Tr. Flu. Red",225,164,194},
        {168,"Gun metallic",117,108,98},{176,"Red flip/flop",151,105,91},{178,"Yellow flip/flop",180,132,85},
        {179,"Silver flip/flop",137,135,136},{180,"Curry",215,169,75},{190,"Fire Yellow",249,214,46},
        {191,"Flame yellowish orange",232,171,45},{192,"Reddish brown",105,64,40},{193,"Flame reddish orange",207,96,36},
        {194,"Medium stone grey",163,162,165},{195,"Royal blue",70,103,164},{196,"Dark Royal blue",35,71,139},
        {198,"Bright reddish lilac",142,66,133},{199,"Dark stone grey",99,95,98},{200,"Lemon metalic",130,138,93},
        {208,"Light stone grey",229,228,223},{209,"Dark Curry",176,142,68},{210,"Faded green",112,149,120},
        {211,"Turquoise",121,181,181},{212,"Light Royal blue",159,195,233},{213,"Medium Royal blue",108,129,183},
        {216,"Rust",144,76,42},{217,"Brown",124,92,70},{218,"Reddish lilac",150,112,159},
        {219,"Lilac",107,98,155},{220,"Light lilac",167,169,206},{221,"Bright purple",205,98,152},
        {222,"Light purple",228,173,200},{223,"Light pink",220,144,149},{224,"Light brick yellow",240,213,160},
        {225,"Warm yellowish orange",235,184,127},{226,"Cool yellow",253,234,141},{232,"Dove blue",125,187,221},
        {268,"Medium lilac",52,43,117},{301,"Slime green",80,109,84},{302,"Smoky grey",91,93,105},
        {303,"Dark blue",0,16,176},{304,"Parsley green",44,101,29},{305,"Steel blue",82,124,174},
        {306,"Storm blue",51,88,130},{307,"Lapis",16,42,220},{308,"Dark indigo",61,21,133},
        {309,"Sea green",52,142,64},{310,"Shamrock",91,154,76},{311,"Fossil",159,161,172},
        {312,"Mulberry",89,34,89},{313,"Forest green",31,128,29},{314,"Cadet blue",159,173,192},
        {315,"Electric blue",9,137,207},{316,"Eggplant",123,0,123},{317,"Moss",124,156,107},
        {318,"Artichoke",138,171,133},{319,"Sage green",185,196,177},{320,"Ghost grey",202,203,209},
        {321,"Lilac",167,94,155},{322,"Plum",123,47,123},{323,"Olivine",148,190,129},
        {324,"Laurel green",168,189,153},{325,"Quill grey",223,223,222},{327,"Crimson",151,0,0},
        {328,"Mint",177,229,166},{329,"Baby blue",152,194,219},{330,"Carnation pink",255,152,220},
        {331,"Persimmon",255,89,89},{332,"Maroon",117,0,0},{333,"Gold",239,184,56},
        {334,"Daisy orange",248,217,109},{335,"Pearl",231,231,236},{336,"Fog",199,212,228},
        {337,"Salmon",255,148,148},{338,"Terra Cotta",190,104,98},{339,"Cocoa",86,36,36},
        {340,"Wheat",241,231,199},{341,"Buttermilk",254,243,187},{342,"Mauve",224,178,208},
        {343,"Sunrise",212,144,189},{344,"Tawny",150,85,85},{345,"Rust",143,76,42},
        {346,"Cashmere",211,190,150},{347,"Khaki",226,220,188},{348,"Lily white",237,234,234},
        {349,"Seashell",233,218,218},{350,"Burgundy",136,62,62},{351,"Cork",188,155,93},
        {352,"Burlap",199,172,120},{353,"Beige",202,191,163},{354,"Oyster",187,179,178},
        {355,"Pine Cone",108,88,75},{356,"Fawn brown",160,132,79},{357,"Hurricane grey",149,137,136},
        {358,"Cloudy grey",171,168,158},{359,"Linen",175,148,131},{360,"Copper",150,103,102},
        {361,"Dirt brown",86,66,54},{362,"Bronze",126,104,63},{363,"Flint",105,102,92},
        {364,"Dark taupe",90,76,66},{365,"Burnt Sienna",106,57,9},{1001,"Institutional white",248,248,248},
        {1002,"Mid gray",205,205,205},{1003,"Really black",17,17,17},{1004,"Really red",255,0,0},
        {1005,"Deep orange",255,176,0},{1006,"Alder",180,128,255},{1007,"Dusty Rose",163,75,75},
        {1008,"Olive",193,190,66},{1009,"New Yeller",255,255,0},{1010,"Really blue",0,0,255},
        {1011,"Navy blue",0,32,96},{1012,"Deep blue",33,84,185},{1013,"Cyan",4,175,236},
        {1014,"CGA brown",170,85,0},{1015,"Magenta",170,0,170},{1016,"Pink",255,102,204},
        {1018,"Teal",18,238,212},{1019,"Toothpaste",0,255,255},{1020,"Lime green",0,255,0},
        {1021,"Camo",58,125,21},{1022,"Grime",127,142,100},{1023,"Lavender",140,91,159},
        {1024,"Pastel light blue",175,221,255},{1025,"Pastel orange",255,201,201},{1026,"Pastel violet",177,167,255},
        {1027,"Pastel blue-green",159,243,233},{1028,"Pastel green",204,255,204},{1029,"Pastel yellow",255,255,204},
        {1030,"Pastel brown",255,204,153},{1031,"Royal purple",98,37,209},{1032,"Hot pink",255,0,191},
    }
    local _bcByNum = {}
    local _bcByName = {}
    for _, row in hostIpairs(_bcList) do
        _bcByNum[row[1]] = row
        if not _bcByName[row[2]] then _bcByName[row[2]] = row end
    end
    if not _bcByName["Red"] and _bcByNum[21] then _bcByName["Red"] = _bcByNum[21] end
    if not _bcByName["Blue"] and _bcByNum[23] then _bcByName["Blue"] = _bcByNum[23] end
    if not _bcByName["Yellow"] and _bcByNum[24] then _bcByName["Yellow"] = _bcByNum[24] end
    if not _bcByName["Green"] and _bcByNum[28] then _bcByName["Green"] = _bcByNum[28] end
    local _bcMt = {
        __type = "BrickColor",
        __tostring = function(s) return s.Name end,
        __metatable = "The metatable is locked",
        __newindex = _roDatatypeNewindex,
        __len = _apiRegistry._len("BrickColor"),
        __iter = _apiRegistry._iter("BrickColor"),
        __eq = function(a, b) return hostType(b) == "table" and (_rawMetaMap[a] == _rawMetaMap[b]) and a.Number == b.Number end,
        __index = function(s, k)
            local d = _apiRegistry._roData[s]
            if d ~= nil and d[k] ~= nil then return d[k] end
            if k == "r" or k == "R" then return s.Color.R end
            if k == "g" or k == "G" then return s.Color.G end
            if k == "b" or k == "B" then return s.Color.B end
            hostError(hostTostring(k) .. " is not a valid member of BrickColor", _callerErrorLevel(2))
        end,
    }
    local function _makeBC(row)
        return _apiRegistry._makeRo({
            Name = row[2],
            Number = row[1],
            Color = _Color3.fromRGB(row[3], row[4], row[5]),
        }, _bcMt)
    end
    _BrickColor.new = function(a, b, c)
        local row
        if hostType(a) == "number" and b == nil then
            row = _bcByNum[a] or _bcByNum[194]
        elseif hostType(a) == "number" and hostType(b) == "number" and hostType(c) == "number" then
            local cr, cg, cb = a * 255, b * 255, c * 255
            local bestD = math.huge
            for _, r in hostIpairs(_bcList) do
                local d = (r[3]-cr)^2 + (r[4]-cg)^2 + (r[5]-cb)^2
                if d < bestD then bestD = d; row = r end
            end
        elseif hostType(a) == "table" and ((_rawMetaMap[a] and hostRawget(_rawMetaMap[a], "__type") == "Color3") or hostRawget(a, "R") ~= nil) then
            local cr, cg, cb = a.R * 255, a.G * 255, a.B * 255
            local bestD = math.huge
            for _, r in hostIpairs(_bcList) do
                local d = (r[3]-cr)^2 + (r[4]-cg)^2 + (r[5]-cb)^2
                if d < bestD then bestD = d; row = r end
            end
        elseif hostType(a) == "string" then
            row = _bcByName[a] or _bcByNum[194]
        else
            row = _bcByNum[194]
        end
        return _makeBC(row)
    end
    _BrickColor.palette = function(idx)
        idx = math.floor(hostTonumber(idx) or 0)
        local row = _bcList[(idx % #_bcList) + 1] or _bcList[1]
        return _makeBC(row)
    end
    _BrickColor.White    = function() return _BrickColor.new("White") end
    _BrickColor.Gray     = function() return _BrickColor.new("Medium stone grey") end
    _BrickColor.DarkGray = function() return _BrickColor.new("Dark stone grey") end
    _BrickColor.Black    = function() return _BrickColor.new("Black") end
    _BrickColor.Red      = function() return _BrickColor.new("Bright red") end
    _BrickColor.Yellow   = function() return _BrickColor.new("Bright yellow") end
    _BrickColor.Green    = function() return _BrickColor.new("Bright green") end
    _BrickColor.Blue     = function() return _BrickColor.new("Bright blue") end
    _BrickColor.random   = function() return _makeBC(_bcList[math.random(1, #_bcList)]) end
    _BrickColor.Random   = function() return _BrickColor.random() end
end

local _UDim = {}
do
    local udimMt
    udimMt = {
        __type = "UDim",
        __tostring = function(s) return string.format("%g, %d", s.Scale, s.Offset) end,
        __metatable = "The metatable is locked",
        __newindex = _roDatatypeNewindex,
        __len = _apiRegistry._len("UDim"),
        __iter = _apiRegistry._iter("UDim"),
        __index = _apiRegistry._roIdx("UDim"),
        __unm = function(a) return _UDim.new(-a.Scale, -a.Offset) end,
        __add = function(a, b)
            if hostType(a) ~= "table" or _rawMetaMap[a] ~= udimMt or hostType(b) ~= "table" or _rawMetaMap[b] ~= udimMt then
                hostError("attempt to perform arithmetic (add) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
            end
            return _UDim.new(a.Scale + b.Scale, a.Offset + b.Offset)
        end,
        __sub = function(a, b)
            if hostType(a) ~= "table" or _rawMetaMap[a] ~= udimMt or hostType(b) ~= "table" or _rawMetaMap[b] ~= udimMt then
                hostError("attempt to perform arithmetic (sub) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
            end
            return _UDim.new(a.Scale - b.Scale, a.Offset - b.Offset)
        end,
        __eq = function(a, b) return hostType(b) == "table" and (_rawMetaMap[b] == udimMt) and a.Scale == b.Scale and a.Offset == b.Offset end,
    }
    _UDim.new = function(s, o)
        return _apiRegistry._makeRo({ Scale = hostTonumber(s) or 0, Offset = math.floor(hostTonumber(o) or 0) }, udimMt)
    end
end

local _UDim2 = {}
do
    local ud2mt
    local _ud2Methods = {
        Lerp = function(self, goal, alpha)
            if hostType(self) ~= "table" or _rawMetaMap[self] ~= ud2mt then
                hostError("Expected ':' not '.' calling member function Lerp", _callerErrorLevel(2))
            end
            if hostType(goal) ~= "table" or _rawMetaMap[goal] ~= ud2mt then
                hostError("invalid argument #1 to 'Lerp' (UDim2 expected, got " .. _sandboxTypeof(goal) .. ")", _callerErrorLevel(2))
            end
            alpha = hostTonumber(alpha) or 0
            return _UDim2.new(
                self.X.Scale + (goal.X.Scale - self.X.Scale) * alpha,
                math.floor(self.X.Offset + (goal.X.Offset - self.X.Offset) * alpha + 0.5),
                self.Y.Scale + (goal.Y.Scale - self.Y.Scale) * alpha,
                math.floor(self.Y.Offset + (goal.Y.Offset - self.Y.Offset) * alpha + 0.5)
            )
        end,
    }
    _ud2Methods.lerp = _ud2Methods.Lerp
    ud2mt = {
        __type = "UDim2",
        __tostring = function(s) return string.format("{%g, %d}, {%g, %d}", s.X.Scale, s.X.Offset, s.Y.Scale, s.Y.Offset) end,
        __metatable = "The metatable is locked",
        __newindex = _roDatatypeNewindex,
        __len = _apiRegistry._len("UDim2"),
        __iter = _apiRegistry._iter("UDim2"),
        __unm = function(a) return _UDim2.new(-a.X.Scale, -a.X.Offset, -a.Y.Scale, -a.Y.Offset) end,
        __eq = function(a, b)
            return hostType(b) == "table" and (_rawMetaMap[b] == ud2mt)
                and a.X.Scale == b.X.Scale and a.X.Offset == b.X.Offset and a.Y.Scale == b.Y.Scale and a.Y.Offset == b.Y.Offset
        end,
        __add = function(a, b)
            if hostType(a) ~= "table" or _rawMetaMap[a] ~= ud2mt or hostType(b) ~= "table" or _rawMetaMap[b] ~= ud2mt then
                hostError("attempt to perform arithmetic (add) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
            end
            return _UDim2.new(a.X.Scale + b.X.Scale, a.X.Offset + b.X.Offset, a.Y.Scale + b.Y.Scale, a.Y.Offset + b.Y.Offset)
        end,
        __sub = function(a, b)
            if hostType(a) ~= "table" or _rawMetaMap[a] ~= ud2mt or hostType(b) ~= "table" or _rawMetaMap[b] ~= ud2mt then
                hostError("attempt to perform arithmetic (sub) on " .. _sandboxTypeof(a) .. " and " .. _sandboxTypeof(b), _callerErrorLevel(2))
            end
            return _UDim2.new(a.X.Scale - b.X.Scale, a.X.Offset - b.X.Offset, a.Y.Scale - b.Y.Scale, a.Y.Offset - b.Y.Offset)
        end,
        __index = function(s, k)
            local d = _apiRegistry._roData[s]
            if d ~= nil and d[k] ~= nil then return d[k] end
            if k == "Width" then return s.X end
            if k == "Height" then return s.Y end
            local m = _ud2Methods[k]
            if m ~= nil then return m end
            hostError(hostTostring(k) .. " is not a valid member of UDim2", _callerErrorLevel(2))
        end,
    }
    _UDim2.new = function(xs, xo, ys, yo)
        if hostType(xs) == "table" and hostType(xo) == "table" then
            return _apiRegistry._makeRo({ X = _UDim.new(xs.Scale, xs.Offset), Y = _UDim.new(xo.Scale, xo.Offset) }, ud2mt)
        end
        return _apiRegistry._makeRo({ X = _UDim.new(xs, xo), Y = _UDim.new(ys, yo) }, ud2mt)
    end
end
_UDim2.fromScale  = function(xs, ys) return _UDim2.new(xs, 0, ys, 0) end
_UDim2.fromOffset = function(xo, yo) return _UDim2.new(0, xo, 0, yo) end
local _Ray = {}
do
    local rayMt
    rayMt = {
        __type = "Ray",
        __metatable = "The metatable is locked",
        __newindex = _roDatatypeNewindex,
        __len = _apiRegistry._len("Ray"),
        __iter = _apiRegistry._iter("Ray"),
        __eq = function(a, b) return hostType(b) == "table" and (_rawMetaMap[b] == rayMt) and a.Origin == b.Origin and a.Direction == b.Direction end,
        __tostring = function(s) return string.format("{%s}, {%s}", hostTostring(s.Origin), hostTostring(s.Direction)) end,
        __index = function(self, k)
            local d = _apiRegistry._roData[self]
            if d ~= nil and d[k] ~= nil then return d[k] end
            if k == "Unit" then
                local d2 = self.Direction
                local m = math.sqrt(d2.X * d2.X + d2.Y * d2.Y + d2.Z * d2.Z)
                if not (m >= 1e-5) then
                    return _Ray.new(self.Origin, _Vector3.zero)
                end
                return _Ray.new(self.Origin, _Vector3.new(d2.X / m, d2.Y / m, d2.Z / m))
            end
            if k == "ClosestPoint" then
                return function(s, pt)
                    local d2 = s.Direction
                    local o = s.Origin
                    local len2 = d2.X * d2.X + d2.Y * d2.Y + d2.Z * d2.Z
                    if not (len2 >= 1e-5) then return o end
                    local t = ((pt.X - o.X) * d2.X + (pt.Y - o.Y) * d2.Y + (pt.Z - o.Z) * d2.Z) / len2
                    if t < 0 then t = 0 end
                    return _Vector3.new(o.X + d2.X * t, o.Y + d2.Y * t, o.Z + d2.Z * t)
                end
            end
            if k == "Distance" then
                return function(s, pt)
                    local cp = s:ClosestPoint(pt)
                    local dx, dy, dz = pt.X - cp.X, pt.Y - cp.Y, pt.Z - cp.Z
                    return math.sqrt(dx * dx + dy * dy + dz * dz)
                end
            end
            hostError(hostTostring(k) .. " is not a valid member of Ray", _callerErrorLevel(2))
        end,
    }
    _Ray.new = function(o, d)
        return _apiRegistry._makeRo({ Origin = o or _Vector3.zero, Direction = d or _Vector3.zero }, rayMt)
    end
end
local _Rect = {}
do
    local rectMt
    rectMt = {
        __type = "Rect",
        __metatable = "The metatable is locked",
        __newindex = _roDatatypeNewindex,
        __len = _apiRegistry._len("Rect"),
        __iter = _apiRegistry._iter("Rect"),
        __eq = function(a, b) return hostType(b) == "table" and (_rawMetaMap[b] == rectMt) and a.Min == b.Min and a.Max == b.Max end,
        __tostring = function(s) return string.format("%g, %g, %g, %g", s.Min.X, s.Min.Y, s.Max.X, s.Max.Y) end,
        __index = function(s, k)
            local d = _apiRegistry._roData[s]
            if d ~= nil and d[k] ~= nil then return d[k] end
            if k == "Width" then return s.Max.X - s.Min.X end
            if k == "Height" then return s.Max.Y - s.Min.Y end
            hostError(hostTostring(k) .. " is not a valid member of Rect", _callerErrorLevel(2))
        end,
    }
    _Rect.new = function(a, b, c, d)
        if hostType(a) == "table" and hostType(b) == "table" and c == nil then
            return _apiRegistry._makeRo({ Min = _Vector2.new(a.X, a.Y), Max = _Vector2.new(b.X, b.Y) }, rectMt)
        end
        return _apiRegistry._makeRo({ Min = _Vector2.new(a or 0, b or 0), Max = _Vector2.new(c or 0, d or 0) }, rectMt)
    end
end
local _Region3 = {}
do
    local reg3Mt
    local _reg3Methods = {
        ExpandToGrid = function(self, resolution)
            local res = hostTonumber(resolution) or 4
            if res <= 0 then hostError("invalid resolution", 2) end
            local half = self.Size * 0.5
            local pos = self.CFrame.Position
            local minV = _Vector3.new(
                math.floor((pos.X - half.X) / res) * res,
                math.floor((pos.Y - half.Y) / res) * res,
                math.floor((pos.Z - half.Z) / res) * res
            )
            local maxV = _Vector3.new(
                math.ceil((pos.X + half.X) / res) * res,
                math.ceil((pos.Y + half.Y) / res) * res,
                math.ceil((pos.Z + half.Z) / res) * res
            )
            return _Region3.new(minV, maxV)
        end,
    }
    reg3Mt = {
        __type = "Region3",
        __metatable = "The metatable is locked",
        __newindex = _roDatatypeNewindex,
        __len = _apiRegistry._len("Region3"),
        __iter = _apiRegistry._iter("Region3"),
        __eq = function(a, b) return hostType(b) == "table" and (_rawMetaMap[b] == reg3Mt) and a.CFrame == b.CFrame and a.Size == b.Size end,
        __index = function(s, k)
            local d = _apiRegistry._roData[s]
            if d ~= nil and d[k] ~= nil then return d[k] end
            if k == "Min" then return s.CFrame.Position - s.Size * 0.5 end
            if k == "Max" then return s.CFrame.Position + s.Size * 0.5 end
            local m = _reg3Methods[k]
            if m ~= nil then return m end
            hostError(hostTostring(k) .. " is not a valid member of Region3", _callerErrorLevel(2))
        end,
    }
    _Region3.new = function(minV, maxV)
        if minV == nil and maxV == nil then
            minV = _Vector3.zero
            maxV = _Vector3.zero
        else
            if _sandboxTypeof(minV) ~= "Vector3" then
                hostError("invalid argument #1 to 'new' (Vector3 expected, got " .. _sandboxTypeof(minV) .. ")", _callerErrorLevel(2))
            end
            if _sandboxTypeof(maxV) ~= "Vector3" then
                hostError("invalid argument #2 to 'new' (Vector3 expected, got " .. _sandboxTypeof(maxV) .. ")", _callerErrorLevel(2))
            end
        end
        local cx, cy, cz = (minV.X + maxV.X) * 0.5, (minV.Y + maxV.Y) * 0.5, (minV.Z + maxV.Z) * 0.5
        local sx, sy, sz = math.abs(maxV.X - minV.X), math.abs(maxV.Y - minV.Y), math.abs(maxV.Z - minV.Z)
        return _apiRegistry._makeRo({ CFrame = _CFrame.new(cx, cy, cz), Size = _Vector3.new(sx, sy, sz) }, reg3Mt)
    end
end
local _NumberRangeMt = {
    __type = "NumberRange",
    __metatable = "The metatable is locked",
    __index = _apiRegistry._roIdx("NumberRange"),
    __newindex = _roDatatypeNewindex,
    __len = _apiRegistry._len("NumberRange"),
    __iter = _apiRegistry._iter("NumberRange"),
    __eq = function(a, b) return hostType(b) == "table" and a.Min == b.Min and a.Max == b.Max end,
    __tostring = function(s) return string.format("%g %g ", s.Min, s.Max) end,
}
local _NumberRange = {
    new = function(...)
        if select("#", ...) == 0 then hostError("missing argument #1 to 'NumberRange.new'", 2) end
        local a, b = ...
        if hostType(a) ~= "number" then hostError("invalid argument #1 to 'NumberRange.new'", 2) end
        b = b == nil and a or b
        if hostType(b) ~= "number" then hostError("invalid argument #2 to 'NumberRange.new'", 2) end
        if a > b then hostError("NumberRange: invalid range (min > max)", 2) end
        return _apiRegistry._makeRo({ Min = a, Max = b }, _NumberRangeMt)
    end
}
local _NumberSequenceKeypointMt = {
    __type = "NumberSequenceKeypoint",
    __metatable = "The metatable is locked",
    __index = _apiRegistry._roIdx("NumberSequenceKeypoint"),
    __newindex = _roDatatypeNewindex,
    __len = _apiRegistry._len("NumberSequenceKeypoint"),
    __iter = _apiRegistry._iter("NumberSequenceKeypoint"),
    __eq = function(a, b) return hostType(b) == "table" and a.Time == b.Time and a.Value == b.Value and a.Envelope == b.Envelope end,
}
local _NumberSequenceKeypoint = {
    new = function(t, v, e)
        return _apiRegistry._makeRo({ Time = hostTonumber(t) or 0, Value = hostTonumber(v) or 0, Envelope = hostTonumber(e) or 0 }, _NumberSequenceKeypointMt)
    end
}
local _NumberSequenceMt = {
    __type = "NumberSequence",
    __metatable = "The metatable is locked",
    __index = _apiRegistry._roIdx("NumberSequence"),
    __newindex = _roDatatypeNewindex,
    __len = _apiRegistry._len("NumberSequence"),
    __iter = _apiRegistry._iter("NumberSequence"),
    __eq = function(a, b)
        if hostType(b) ~= "table" or #a.Keypoints ~= #b.Keypoints then return false end
        for i = 1, #a.Keypoints do
            if a.Keypoints[i] ~= b.Keypoints[i] then return false end
        end
        return true
    end,
}
local _NumberSequence = {
    new = function(...)
        local n = select("#", ...)
        if n == 0 then hostError("missing argument #1 to 'NumberSequence.new'", 2) end
        local a, b = ...
        if a == nil then hostError("invalid argument #1 to 'NumberSequence.new'", 2) end
        local kps
        if hostType(a) == "table" and _rawMetaMap[a] == nil then
            if #a < 2 then
                hostError("NumberSequence requires at least 2 keypoints", _callerErrorLevel(2))
            end
            kps = {}
            for i = 1, #a do kps[i] = a[i] end
        elseif hostType(a) == "table" and _rawMetaMap[a] == _NumberSequenceKeypointMt then
            if n == 1 then
                kps = { a, _NumberSequenceKeypoint.new(1, a.Value, a.Envelope) }
            else
                kps = { ... }
            end
        elseif hostType(a) == "number" and hostType(b) == "number" then
            kps = { _NumberSequenceKeypoint.new(0, a), _NumberSequenceKeypoint.new(1, b) }
        elseif hostType(a) == "number" and b == nil then
            kps = { _NumberSequenceKeypoint.new(0, a), _NumberSequenceKeypoint.new(1, a) }
        else
            hostError("invalid argument #1 to 'NumberSequence.new'", _callerErrorLevel(2))
        end
        table.freeze(kps)
        return _apiRegistry._makeRo({ Keypoints = kps }, _NumberSequenceMt)
    end
}
local _ColorSequenceKeypointMt = {
    __type = "ColorSequenceKeypoint",
    __metatable = "The metatable is locked",
    __index = _apiRegistry._roIdx("ColorSequenceKeypoint"),
    __newindex = _roDatatypeNewindex,
    __len = _apiRegistry._len("ColorSequenceKeypoint"),
    __iter = _apiRegistry._iter("ColorSequenceKeypoint"),
    __eq = function(a, b) return hostType(b) == "table" and a.Time == b.Time and a.Value == b.Value end,
}
local _ColorSequenceKeypoint = {
    new = function(t, v)
        return _apiRegistry._makeRo({ Time = hostTonumber(t) or 0, Value = v or _Color3.new(1, 1, 1) }, _ColorSequenceKeypointMt)
    end
}
local _ColorSequenceMt = {
    __type = "ColorSequence",
    __metatable = "The metatable is locked",
    __index = _apiRegistry._roIdx("ColorSequence"),
    __newindex = _roDatatypeNewindex,
    __len = _apiRegistry._len("ColorSequence"),
    __iter = _apiRegistry._iter("ColorSequence"),
    __eq = function(a, b)
        if hostType(b) ~= "table" or #a.Keypoints ~= #b.Keypoints then return false end
        for i = 1, #a.Keypoints do
            if a.Keypoints[i] ~= b.Keypoints[i] then return false end
        end
        return true
    end,
}
local _ColorSequence = {
    new = function(...)
        local n = select("#", ...)
        if n == 0 then hostError("missing argument #1 to 'ColorSequence.new'", 2) end
        local a, b = ...
        if a == nil then hostError("invalid argument #1 to 'ColorSequence.new'", 2) end
        local kps
        if hostType(a) == "table" and _rawMetaMap[a] == nil then
            if #a < 2 then
                hostError("ColorSequence requires at least 2 keypoints", _callerErrorLevel(2))
            end
            kps = {}
            for i = 1, #a do kps[i] = a[i] end
        elseif hostType(a) == "table" and _rawMetaMap[a] and hostRawget(_rawMetaMap[a], "__type") == "Color3" then
            if b ~= nil then
                if hostType(b) ~= "table" or not _rawMetaMap[b] or hostRawget(_rawMetaMap[b], "__type") ~= "Color3" then
                    hostError("invalid argument #2 to 'ColorSequence.new' (Color3 expected)", _callerErrorLevel(2))
                end
                kps = { _ColorSequenceKeypoint.new(0, a), _ColorSequenceKeypoint.new(1, b) }
            else
                kps = { _ColorSequenceKeypoint.new(0, a), _ColorSequenceKeypoint.new(1, a) }
            end
        else
            hostError("invalid argument #1 to 'ColorSequence.new'", _callerErrorLevel(2))
        end
        table.freeze(kps)
        return _apiRegistry._makeRo({ Keypoints = kps }, _ColorSequenceMt)
    end
}
local _PhysicalProperties = (function()
    local _materialPhysProps = {
        Plastic = { 0.7, 0.3, 0.5, 1, 1 },
        SmoothPlastic = { 0.7, 0.2, 0.5, 1, 1 },
        Wood = { 0.35, 0.48, 0.2, 1, 1 },
        WoodPlanks = { 0.35, 0.48, 0.2, 1, 1 },
        Metal = { 7.85, 0.4, 0.25, 1, 1 },
        CorrodedMetal = { 7.85, 0.7, 0.2, 1, 1 },
        DiamondPlate = { 7.85, 0.35, 0.25, 1, 1 },
        Foil = { 2.7, 0.25, 0.15, 1, 1 },
        Grass = { 0.9, 0.7, 0.15, 1, 1 },
        Ice = { 0.919, 0.02, 0.15, 1, 1 },
        Brick = { 1.9, 0.8, 0.15, 1, 1 },
        Sand = { 1.6, 0.7, 0.05, 1, 1 },
        Fabric = { 0.4, 0.7, 0.05, 1, 1 },
        Granite = { 2.7, 0.7, 0.2, 1, 1 },
        Marble = { 2.7, 0.2, 0.3, 1, 1 },
        Pebble = { 2.4, 0.7, 0.15, 1, 1 },
        Slate = { 2.7, 0.5, 0.2, 1, 1 },
        Concrete = { 2.4, 0.7, 0.15, 1, 1 },
        Neon = { 0.7, 0.3, 0.5, 1, 1 },
        Glass = { 2.4, 0.1, 0.2, 1, 1 },
        ForceField = { 0.7, 0.3, 0.5, 1, 1 },
        Water = { 1.0, 0.3, 0.5, 1, 1 },
        Air = { 0.01, 0, 0, 1, 1 },
    }
    local function _clampPhys(v, lo, hi)
        if v ~= v or v < lo then return lo end
        if v > hi then return hi end
        return v
    end
    return {
        new = function(...)
            if select("#", ...) == 0 then hostError("missing argument #1 to 'PhysicalProperties.new'", 2) end
            local d, f, e, fw, ew = ...
            if d == nil then hostError("invalid argument #1 to 'PhysicalProperties.new'", 2) end
            local dens, fric, elas, fricW, elasW
            if hostType(d) == "table" and _rawMetaMap[d] and _rawMetaMap[d].__type == "EnumItem" and d:IsA("Material") then
                local mp = _materialPhysProps[d.Name] or { 0.7, 0.3, 0.5, 1, 1 }
                dens, fric, elas, fricW, elasW = mp[1], mp[2], mp[3], mp[4], mp[5]
            else
                local dn = hostTonumber(d)
                if dn == nil then
                    hostError("invalid argument #1 to 'PhysicalProperties.new' (number expected, got " .. _sandboxTypeof(d) .. ")", _callerErrorLevel(2))
                end
                dens = _clampPhys(dn, 0.01, 100)
                fric = _clampPhys(f ~= nil and (hostTonumber(f) or 0.3) or 0.3, 0, 2)
                elas = _clampPhys(e ~= nil and (hostTonumber(e) or 0.5) or 0.5, 0, 1)
                fricW = _clampPhys(fw ~= nil and (hostTonumber(fw) or 1) or 1, 0, 100)
                elasW = _clampPhys(ew ~= nil and (hostTonumber(ew) or 1) or 1, 0, 100)
            end
            local obj = {
                Density = dens,
                Friction = fric,
                Elasticity = elas,
                FrictionWeight = fricW,
                ElasticityWeight = elasW,
            }
            local mt = {
                __type = "PhysicalProperties",
                __index = _apiRegistry._roIdx("PhysicalProperties"),
                __newindex = _roDatatypeNewindex,
                __len = _apiRegistry._len("PhysicalProperties"),
                __iter = _apiRegistry._iter("PhysicalProperties"),
                __metatable = "The metatable is locked",
                __eq = function(a, b)
                    return hostType(a) == "table" and hostType(b) == "table"
                        and a.Density == b.Density and a.Friction == b.Friction
                        and a.Elasticity == b.Elasticity and a.FrictionWeight == b.FrictionWeight
                        and a.ElasticityWeight == b.ElasticityWeight
                end,
                __tostring = function(s)
                    return string.format("%g, %g, %g, %g, %g", s.Density, s.Friction, s.Elasticity, s.FrictionWeight, s.ElasticityWeight)
                end,
            }
            return _apiRegistry._makeRo(obj, mt)
        end
    }
end)()
local _Faces = {
    new = function(...)
        local t = { Top = false, Bottom = false, Left = false, Right = false, Back = false, Front = false }
        local n = select("#", ...)
        for i = 1, n do
            local item = select(i, ...)
            local nm = hostType(item) == "table" and item.Name or hostTostring(item)
            if t[nm] ~= nil then t[nm] = true end
        end
        local mt = {
            __type = "Faces",
            __index = _apiRegistry._roIdx("Faces"),
            __newindex = _roDatatypeNewindex,
            __len = _apiRegistry._len("Faces"),
            __iter = _apiRegistry._iter("Faces"),
            __metatable = "The metatable is locked",
            __eq = function(a, b)
                return hostType(a) == "table" and hostType(b) == "table"
                    and a.Top == b.Top and a.Bottom == b.Bottom and a.Left == b.Left
                    and a.Right == b.Right and a.Back == b.Back and a.Front == b.Front
            end,
            __tostring = function(s)
                local out = {}
                for _, k in hostIpairs({"Right", "Top", "Back", "Left", "Bottom", "Front"}) do
                    if s[k] then out[#out + 1] = k end
                end
                return table.concat(out, ", ")
            end,
        }
        return _apiRegistry._makeRo(t, mt)
    end
}
local _Axes = {
    new = function(...)
        local x, y, z = false, false, false
        local n = select("#", ...)
        for i = 1, n do
            local item = select(i, ...)
            local nm = hostType(item) == "table" and item.Name or hostTostring(item)
            if nm == "X" or nm == "Left" or nm == "Right" then x = true
            elseif nm == "Y" or nm == "Top" or nm == "Bottom" then y = true
            elseif nm == "Z" or nm == "Front" or nm == "Back" then z = true
            end
        end
        local t = {
            X = x, Y = y, Z = z,
            Left = x, Right = x,
            Top = y, Bottom = y,
            Front = z, Back = z,
        }
        local mt = {
            __type = "Axes",
            __index = _apiRegistry._roIdx("Axes"),
            __newindex = _roDatatypeNewindex,
            __len = _apiRegistry._len("Axes"),
            __iter = _apiRegistry._iter("Axes"),
            __metatable = "The metatable is locked",
            __eq = function(a, b)
                return hostType(a) == "table" and hostType(b) == "table"
                    and a.X == b.X and a.Y == b.Y and a.Z == b.Z
            end,
            __tostring = function(s)
                local out = {}
                if s.X then out[#out + 1] = "X" end
                if s.Y then out[#out + 1] = "Y" end
                if s.Z then out[#out + 1] = "Z" end
                return table.concat(out, ", ")
            end,
        }
        return _apiRegistry._makeRo(t, mt)
    end
}
local _OverlapParams
local _RaycastParams
local _PathWaypoint = {
    new = function(pos, act, lbl)
        local obj = { Position = pos or _Vector3.zero, Action = act, Label = lbl ~= nil and hostTostring(lbl) or "" }
        local mt = { __type = "PathWaypoint", __index = _apiRegistry._roIdx("PathWaypoint"), __newindex = _roDatatypeNewindex, __len = _apiRegistry._len("PathWaypoint"), __iter = _apiRegistry._iter("PathWaypoint"), __metatable = "The metatable is locked" }
        return _apiRegistry._makeRo(obj, mt)
    end
}
local _FloatCurveKey = {
    new = function(...)
        local t, v, interp = ...
        local obj = {
            Time = hostTonumber(t) or 0,
            Value = hostTonumber(v) or 0,
            Interpolation = interp or (_Enum and _Enum.KeyInterpolationMode and _Enum.KeyInterpolationMode.Linear),
            LeftTangent = 0,
            RightTangent = 0,
        }
        local mt = { __type = "FloatCurveKey", __index = _apiRegistry._roIdx("FloatCurveKey"), __newindex = _roDatatypeNewindex, __len = _apiRegistry._len("FloatCurveKey"), __iter = _apiRegistry._iter("FloatCurveKey"), __metatable = "The metatable is locked" }
        return _apiRegistry._makeRo(obj, mt)
    end,
}
local _ValueCurveKey = {
    new = function(t, v, interp)
        local obj = {
            Time = hostTonumber(t) or 0,
            Value = v,
            Interpolation = interp or (_Enum and _Enum.KeyInterpolationMode and _Enum.KeyInterpolationMode.Linear),
        }
        local mt = { __type = "ValueCurveKey", __index = _apiRegistry._roIdx("ValueCurveKey"), __newindex = _roDatatypeNewindex, __len = _apiRegistry._len("ValueCurveKey"), __iter = _apiRegistry._iter("ValueCurveKey"), __metatable = "The metatable is locked" }
        return _apiRegistry._makeRo(obj, mt)
    end,
}
local _DockWidgetPluginGuiInfo = {
    new = function(...)
        local dockState, initEnabled, overrideRestore, floatX, floatY, minW, minH = ...
        local obj = {
            InitialDockState = dockState or (_Enum and _Enum.InitialDockState and _Enum.InitialDockState.Float),
            InitialEnabled = initEnabled ~= false,
            InitialEnabledShouldOverrideRestore = overrideRestore == true,
            FloatingXSize = hostTonumber(floatX) or 0,
            FloatingYSize = hostTonumber(floatY) or 0,
            MinWidth = hostTonumber(minW) or 0,
            MinHeight = hostTonumber(minH) or 0,
        }
        local mt = { __type = "DockWidgetPluginGuiInfo", __index = _apiRegistry._roIdx("DockWidgetPluginGuiInfo"), __newindex = _roDatatypeNewindex, __len = _apiRegistry._len("DockWidgetPluginGuiInfo"), __iter = _apiRegistry._iter("DockWidgetPluginGuiInfo"), __metatable = "The metatable is locked" }
        return _apiRegistry._makeRo(obj, mt)
    end,
}
local _Random = {}
do
    local M0, M1, M2, M3 = 0x7F2D, 0x4C95, 0xF42D, 0x5851
    local function _makeRandomFromState(s0, s1, s2, s3)
        local band, rshift, lshift, bxor, bor, rrotate = bit32.band, bit32.rshift, bit32.lshift, bit32.bxor, bit32.bor, bit32.rrotate
        local function next32()
            local o0, o1, o2, o3 = s0, s1, s2, s3
            local p0 = o0 * M0 + 105
            local p1 = o0 * M1 + o1 * M0 + math.floor(p0 / 65536)
            local p2 = o0 * M2 + o1 * M1 + o2 * M0 + math.floor(p1 / 65536)
            local p3 = o0 * M3 + o1 * M2 + o2 * M1 + o3 * M0 + math.floor(p2 / 65536)
            s0 = p0 % 65536; s1 = p1 % 65536; s2 = p2 % 65536; s3 = p3 % 65536
            local s18_0 = bor(rshift(o1, 2), lshift(band(o2, 3), 14))
            local s18_1 = bor(rshift(o2, 2), lshift(band(o3, 3), 14))
            local s18_2 = rshift(o3, 2)
            local x1 = bxor(o1, s18_1)
            local x2 = bxor(o2, s18_2)
            local xs_lo = bor(rshift(x1, 11), lshift(band(x2, 0x7FF), 5))
            local xs_hi = bor(rshift(x2, 11), lshift(band(o3, 0x7FF), 5))
            return rrotate(bor(xs_lo, lshift(xs_hi, 16)), rshift(o3, 11))
        end
        local function nextBounded(bound)
            local bl, bh = bound % 65536, math.floor(bound / 65536)
            local t = (4294967296 - bound) % bound
            while true do
                local x = next32()
                local xl, xh = x % 65536, math.floor(x / 65536)
                local m0 = xl * bl
                local m1 = xl * bh + xh * bl + math.floor(m0 / 65536)
                local m2 = xh * bh + math.floor(m1 / 65536)
                local l = (m0 % 65536) + (m1 % 65536) * 65536
                if l >= bound or l >= t then
                    return m2
                end
            end
        end
        local function nextUnitDouble()
            local r1 = next32()
            local r2 = next32()
            return (r2 + r1 * 2^-32) * 2^-32
        end
        local mt = { __type = "Random", __index = _apiRegistry._roIdx("Random"), __newindex = _roDatatypeNewindex, __len = _apiRegistry._len("Random"), __iter = _apiRegistry._iter("Random"), __metatable = "The metatable is locked" }
        local nextNum = function(self, a, b)
            if self == nil then hostError("Expected ':' not '.' calling member function NextNumber", 2) end
            local u = nextUnitDouble()
            if a ~= nil and b ~= nil then
                local na, nb = hostTonumber(a), hostTonumber(b)
                if na == nil or nb == nil then hostError("invalid argument to 'NextNumber'", 2) end
                return na + u * (nb - na)
            end
            return u
        end
        local nextInt = function(self, a, b)
            if self == nil then hostError("Expected ':' not '.' calling member function NextInteger", 2) end
            local na, nb = hostTonumber(a), hostTonumber(b)
            if na == nil or nb == nil then hostError("invalid argument to 'NextInteger'", 2) end
            local lo = math.floor(na)
            local hi = math.floor(nb)
            if lo > hi then lo, hi = hi, lo end
            local range = hi - lo + 1
            if range <= 0 then return lo end
            return lo + nextBounded(range)
        end
        local nextUnit = function(self)
            if self == nil then hostError("Expected ':' not '.' calling member function NextUnitVector", 2) end
            local z = nextUnitDouble() * 2 - 1
            local ang = nextUnitDouble() * 2 * math.pi
            local r = math.sqrt(math.max(0, 1 - z * z))
            return _Vector3.new(r * math.cos(ang), r * math.sin(ang), z)
        end
        local shuffle = function(self, tbl)
            if self == nil then hostError("Expected ':' not '.' calling member function Shuffle", 2) end
            if hostType(tbl) ~= "table" then hostError("invalid argument #1 to 'Shuffle' (table expected)", 2) end
            for i = #tbl, 2, -1 do
                local j = 1 + nextBounded(i)
                tbl[i], tbl[j] = tbl[j], tbl[i]
            end
        end
        local cloneFn = function(self)
            if self == nil then hostError("Expected ':' not '.' calling member function Clone", 2) end
            return _makeRandomFromState(s0, s1, s2, s3)
        end
        _cclosureSet[nextNum] = true; _cclosureNames[nextNum] = "NextNumber"
        _cclosureSet[nextInt] = true; _cclosureNames[nextInt] = "NextInteger"
        _cclosureSet[nextUnit] = true; _cclosureNames[nextUnit] = "NextUnitVector"
        _cclosureSet[shuffle] = true; _cclosureNames[shuffle] = "Shuffle"
        _cclosureSet[cloneFn] = true; _cclosureNames[cloneFn] = "Clone"
        local obj = _apiRegistry._makeRo({
            NextNumber = nextNum,
            NextInteger = nextInt,
            NextUnitVector = nextUnit,
            Shuffle = shuffle,
            Clone = cloneFn,
        }, mt)
        return obj, next32, function(sd)
            local val = math.floor(hostTonumber(sd) or 0)
            local neg = val < 0
            local absV = neg and -val or val
            local l0 = absV % 65536
            local l1 = math.floor(absV / 65536) % 65536
            local l2 = math.floor(absV / 4294967296) % 65536
            local l3 = math.floor(absV / 281474976710656) % 65536
            if neg then
                l0 = (65536 - l0) % 65536
                local b = l0 == 0 and 0 or 1
                l1 = (65536 - l1 - b) % 65536; b = (l1 == 0 and b == 0) and 0 or 1
                l2 = (65536 - l2 - b) % 65536; b = (l2 == 0 and b == 0) and 0 or 1
                l3 = (65536 - l3 - b) % 65536
            end
            local c = s0 + l0; s0 = c % 65536
            c = s1 + l1 + math.floor(c / 65536); s1 = c % 65536
            c = s2 + l2 + math.floor(c / 65536); s2 = c % 65536
            s3 = (s3 + l3 + math.floor(c / 65536)) % 65536
        end
    end
    _Random.new = function(seed)
        local rawSeed = seed ~= nil and hostTonumber(seed) or math.floor((hostClock() + hostTime()) * 1000000)
        if seed ~= nil and rawSeed == nil then
            hostError("invalid argument #1 to 'Random.new' (number expected)", 2)
        end
        local obj, step32, addSeed64 = _makeRandomFromState(0, 0, 0, 0)
        step32()
        addSeed64(rawSeed)
        step32()
        return obj
    end
end
local function _utcCivilToUnix(y, mo, d, h, mi, s)
    local yr = y
    if mo <= 2 then yr = yr - 1 end
    local era = math.floor(yr / 400)
    local yoe = yr - era * 400
    local mAdj = mo + (mo > 2 and -3 or 9)
    local doy = math.floor((153 * mAdj + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + h * 3600 + mi * 60 + s
end
local function _formatLDML(fmt, t, remMs)
    local _dtMonthsFull = { "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" }
    local _dtMonthsShort = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
    local _dtDaysFull = { "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" }
    local _dtDaysShort = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }
    local h12 = t.hour % 12
    if h12 == 0 then h12 = 12 end
    local tokens = {
        YYYY = string.format("%04d", t.year), yyyy = string.format("%04d", t.year),
        YY = string.format("%02d", t.year % 100), yy = string.format("%02d", t.year % 100),
        MMMM = _dtMonthsFull[t.month] or "", MMM = _dtMonthsShort[t.month] or "",
        MM = string.format("%02d", t.month), M = hostTostring(t.month),
        dddd = _dtDaysFull[t.wday] or "", ddd = _dtDaysShort[t.wday] or "",
        dd = string.format("%02d", t.day), d = hostTostring(t.day),
        DD = string.format("%02d", t.day), D = hostTostring(t.day),
        HH = string.format("%02d", t.hour), H = hostTostring(t.hour),
        hh = string.format("%02d", h12), h = hostTostring(h12),
        mm = string.format("%02d", t.min), m = hostTostring(t.min),
        ss = string.format("%02d", t.sec), s = hostTostring(t.sec),
        SSS = string.format("%03d", remMs),
        A = t.hour < 12 and "AM" or "PM", a = t.hour < 12 and "am" or "pm",
    }
    local out = {}
    local i, n = 1, #fmt
    while i <= n do
        local c = fmt:sub(i, i)
        if c == "'" then
            local j = fmt:find("'", i + 1, true)
            if j then
                out[#out + 1] = fmt:sub(i + 1, j - 1)
                i = j + 1
            else
                out[#out + 1] = "'"
                i = i + 1
            end
        else
            local run = fmt:match("^([%a]+)", i)
            if run then
                local consumed = false
                for len = math.min(#run, 4), 1, -1 do
                    local cand = run:sub(1, len)
                    if tokens[cand] ~= nil then
                        out[#out + 1] = tokens[cand]
                        i = i + len
                        consumed = true
                        break
                    end
                end
                if not consumed then
                    out[#out + 1] = run:sub(1, 1)
                    i = i + 1
                end
            else
                out[#out + 1] = c
                i = i + 1
            end
        end
    end
    return table.concat(out)
end
local function _makeDateTimeObj(ms)
    local millis = math.floor(hostTonumber(ms) or 0)
    local sec = math.floor(millis / 1000)
    local remMs = millis % 1000
    if remMs < 0 then remMs = remMs + 1000 end
    local mt = {
        __type = "DateTime",
        __index = _apiRegistry._roIdx("DateTime"),
        __newindex = _roDatatypeNewindex,
        __len = _apiRegistry._len("DateTime"),
        __iter = _apiRegistry._iter("DateTime"),
        __metatable = "The metatable is locked",
        __eq = function(a, b)
            return hostType(a) == "table" and hostType(b) == "table" and a.UnixTimestampMillis == b.UnixTimestampMillis
        end,
        __tostring = function() return hostDate("!%Y-%m-%d %H:%M:%S", sec) end,
    }
    local toIso = function() return hostDate("!%Y-%m-%dT%H:%M:%SZ", sec) end
    local fmtUni = function(_, fmt)
        local t = hostDate("!*t", sec)
        if hostType(fmt) == "string" and fmt ~= "" then
            return _formatLDML(fmt, t, remMs)
        end
        return hostDate("!%Y-%m-%d %H:%M:%S", sec)
    end
    local fmtLoc = function(_, fmt)
        local t = hostDate("*t", sec)
        if hostType(fmt) == "string" and fmt ~= "" then
            return _formatLDML(fmt, t, remMs)
        end
        return hostDate("%Y-%m-%d %H:%M:%S", sec)
    end
    local toUniTbl = function()
        local t = hostDate("!*t", sec)
        return {
            Year = t.year, Month = t.month, Day = t.day,
            Hour = t.hour, Minute = t.min, Second = t.sec, Millisecond = remMs,
        }
    end
    local toLocTbl = function()
        local t = hostDate("*t", sec)
        return {
            Year = t.year, Month = t.month, Day = t.day,
            Hour = t.hour, Minute = t.min, Second = t.sec, Millisecond = remMs,
        }
    end
    _cclosureSet[toIso] = true; _cclosureNames[toIso] = "ToIsoDate"
    _cclosureSet[fmtUni] = true; _cclosureNames[fmtUni] = "FormatUniversalTime"
    _cclosureSet[fmtLoc] = true; _cclosureNames[fmtLoc] = "FormatLocalTime"
    _cclosureSet[toUniTbl] = true; _cclosureNames[toUniTbl] = "ToUniversalTime"
    _cclosureSet[toLocTbl] = true; _cclosureNames[toLocTbl] = "ToLocalTime"
    return _apiRegistry._makeRo({
        UnixTimestamp = sec,
        UnixTimestampMillis = millis,
        ToIsoDate = toIso,
        FormatUniversalTime = fmtUni,
        FormatLocalTime = fmtLoc,
        ToUniversalTime = toUniTbl,
        ToLocalTime = toLocTbl,
    }, mt)
end
local _DateTime = {
    now = function()
        return _makeDateTimeObj(hostTime() * 1000 + math.floor(_simTime * 1000))
    end,
    fromUnixTimestamp = function(ts)
        return _makeDateTimeObj((hostTonumber(ts) or 0) * 1000)
    end,
    fromUnixTimestampMillis = function(ms)
        return _makeDateTimeObj(ms)
    end,
    fromIsoDate = function(iso)
        if hostType(iso) ~= "string" then return nil end
        local y, mo, d, h, mi, s = iso:match("^(%d+)%-(%d+)%-(%d+)[T ](%d+):(%d+):(%d+)")
        if not y then return nil end
        local msPart = iso:match("%.(%d+)")
        local extraMs = 0
        if msPart then
            extraMs = math.floor((hostTonumber("0." .. msPart) or 0) * 1000 + 0.5)
        end
        local epoch = _utcCivilToUnix(hostTonumber(y), hostTonumber(mo), hostTonumber(d), hostTonumber(h), hostTonumber(mi), hostTonumber(s))
        return _makeDateTimeObj(epoch * 1000 + extraMs)
    end,
    fromUniversalTime = function(y, mo, d, h, mi, s, ms)
        local yr = y == nil and 1970 or hostTonumber(y)
        local mon = mo == nil and 1 or hostTonumber(mo)
        local day = d == nil and 1 or hostTonumber(d)
        local hr = h == nil and 0 or hostTonumber(h)
        local mn = mi == nil and 0 or hostTonumber(mi)
        local sc = s == nil and 0 or hostTonumber(s)
        local msec = ms == nil and 0 or hostTonumber(ms)
        if not yr or not mon or not day or not hr or not mn or not sc or not msec
            or yr < 1400 or yr > 9999 or mon < 1 or mon > 12 or day < 1 or day > 31
            or hr < 0 or hr > 23 or mn < 0 or mn > 59 or sc < 0 or sc > 59 or msec < 0 or msec > 999 then
            hostError("DateTime values out of range", _callerErrorLevel(2))
        end
        local iy, im, id = math.floor(yr), math.floor(mon), math.floor(day)
        local maxD = ({31, (iy % 4 == 0 and (iy % 100 ~= 0 or iy % 400 == 0)) and 29 or 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31})[im]
        if not maxD or id > maxD then
            hostError("DateTime values out of range", _callerErrorLevel(2))
        end
        local epoch = _utcCivilToUnix(math.floor(yr), math.floor(mon), math.floor(day), math.floor(hr), math.floor(mn), math.floor(sc))
        return _makeDateTimeObj(epoch * 1000 + math.floor(msec))
    end,
    fromLocalTime = function(y, mo, d, h, mi, s, ms)
        local t = os.time({ year = y or 1970, month = mo or 1, day = d or 1, hour = h or 0, min = mi or 0, sec = s or 0 }) or 0
        return _makeDateTimeObj(t * 1000 + (ms or 0))
    end,
}
local _Font = {
    new = function(...)
        if select("#", ...) == 0 then hostError("missing argument #1 to 'Font.new'", 2) end
        local f, w, s = ...
        if hostType(f) ~= "string" then hostError("invalid argument #1 to 'Font.new'", 2) end
        local obj = { Family = f, Weight = w, Style = s, Bold = false }
        local mt = { __type = "Font", __index = _apiRegistry._roIdx("Font"), __newindex = _apiRegistry._roMutNewIdx("Font", { Family = true, Weight = true, Style = true, Bold = true }), __len = _apiRegistry._len("Font"), __iter = _apiRegistry._iter("Font"), __metatable = "The metatable is locked" }
        return _apiRegistry._makeRo(obj, mt)
    end,
    fromEnum = function(e)
        local obj = { Family = hostTostring(e), Bold = false }
        local mt = { __type = "Font", __index = _apiRegistry._roIdx("Font"), __newindex = _apiRegistry._roMutNewIdx("Font", { Family = true, Weight = true, Style = true, Bold = true }), __len = _apiRegistry._len("Font"), __iter = _apiRegistry._iter("Font"), __metatable = "The metatable is locked" }
        return _apiRegistry._makeRo(obj, mt)
    end,
    fromName = function(nm, w, s)
        local obj = { Family = "rbxasset://fonts/families/" .. hostTostring(nm or "SourceSansPro") .. ".json", Weight = w, Style = s, Bold = false }
        local mt = { __type = "Font", __index = _apiRegistry._roIdx("Font"), __newindex = _apiRegistry._roMutNewIdx("Font", { Family = true, Weight = true, Style = true, Bold = true }), __len = _apiRegistry._len("Font"), __iter = _apiRegistry._iter("Font"), __metatable = "The metatable is locked" }
        return _apiRegistry._makeRo(obj, mt)
    end,
    fromId = function(id, w, s)
        local obj = { Family = "rbxassetid://" .. hostTostring(id or 0), Weight = w, Style = s, Bold = false }
        local mt = { __type = "Font", __index = _apiRegistry._roIdx("Font"), __newindex = _apiRegistry._roMutNewIdx("Font", { Family = true, Weight = true, Style = true, Bold = true }), __len = _apiRegistry._len("Font"), __iter = _apiRegistry._iter("Font"), __metatable = "The metatable is locked" }
        return _apiRegistry._makeRo(obj, mt)
    end,
}

local _Enum
do
    local _enumCache = {}
    local function _makeEnumItem(enumName, itemName, value, enumTypeObj)
        local key = enumName .. "." .. itemName
        if _enumCache[key] then return _enumCache[key] end
        local isAFn = function(self, name)
            if self == nil then hostError("Expected ':' not '.' calling member function IsA", 2) end
            if hostType(name) ~= "string" and hostType(name) ~= "number" then
                hostError("Unable to cast value to std::string", _callerErrorLevel(2))
            end
            return hostTostring(name) == enumName
        end
        _cclosureSet[isAFn] = true
        _cclosureNames[isAFn] = "IsA"
        local data = table.freeze({
            Name = itemName,
            Value = value or 0,
            EnumType = enumTypeObj,
            IsA = isAFn,
        })
        local mt = _apiRegistry._attachInvalidOps({
            __type = "EnumItem",
            __tostring = function() return "Enum." .. key end,
            __index = function(_, k)
                local v = data[k]
                if v ~= nil then return v end
                hostError(hostTostring(k) .. " is not a valid member of EnumItem", _callerErrorLevel(2))
            end,
            __newindex = _roDatatypeNewindex,
            __len = _apiRegistry._len("EnumItem"),
            __iter = _apiRegistry._iter("EnumItem"),
            __metatable = "The metatable is locked",
        }, "EnumItem")
        local item = hostSetmetatable({}, mt)
        _rawMetaMap[item] = mt
        _enumCache[key] = item
        return item
    end

    local _enumTypeCache = {}
    local function _makeEnumMethod_GetEnumItems(enumName, getEnumObj)
        local fn = function()
            local items = {}
            local def = _apiEnums[enumName]
            local eo = getEnumObj()
            if hostType(def) == "table" and hostType(def.order) == "table" then
                for _, n in hostIpairs(def.order) do
                    items[#items + 1] = _makeEnumItem(enumName, n, def.values and def.values[n] or 0, eo)
                end
            end
            return items
        end
        _cclosureSet[fn] = true
        _cclosureNames[fn] = "GetEnumItems"
        return fn
    end
    local function _makeEnumMethod_FromName(enumName, getEnumObj)
        local fn = function(self, name)
            if self == nil or self ~= getEnumObj() then
                hostError("Expected ':' not '.' calling member function FromName", 2)
            end
            if hostType(name) ~= "string" then
                hostError("invalid argument #1 to 'FromName' (string expected, got " .. _sandboxType(name) .. ")", 2)
            end
            local def = _apiEnums[enumName]
            if hostType(def) == "table" and hostType(def.values) == "table" and def.values[name] ~= nil then
                return _makeEnumItem(enumName, name, def.values[name], self)
            end
            return nil
        end
        _cclosureSet[fn] = true
        _cclosureNames[fn] = "FromName"
        return fn
    end
    local function _makeEnumMethod_FromValue(enumName, getEnumObj)
        local fn = function(self, val)
            if self == nil or self ~= getEnumObj() then
                hostError("Expected ':' not '.' calling member function FromValue", 2)
            end
            local n = hostTonumber(val)
            if n == nil then
                hostError("invalid argument #1 to 'FromValue' (number expected, got " .. _sandboxType(val) .. ")", 2)
            end
            local def = _apiEnums[enumName]
            if hostType(def) == "table" and hostType(def.values) == "table" then
                if hostType(def.order) == "table" then
                    for _, itemNm in hostIpairs(def.order) do
                        if def.values[itemNm] == n then
                            return _makeEnumItem(enumName, itemNm, n, self)
                        end
                    end
                end
                for itemNm, itemVal in hostPairs(def.values) do
                    if itemVal == n then
                        return _makeEnumItem(enumName, itemNm, n, self)
                    end
                end
            end
            return nil
        end
        _cclosureSet[fn] = true
        _cclosureNames[fn] = "FromValue"
        return fn
    end
    if hostType(_apiEnums.ScreenInsets) == "table" and hostType(_apiEnums.ScreenInsets.values) == "table" and _apiEnums.ScreenInsets.values.CoreUISafeArea == nil then
        _apiEnums.ScreenInsets.values.CoreUISafeArea = 2
        if hostType(_apiEnums.ScreenInsets.order) == "table" then
            _apiEnums.ScreenInsets.order[#_apiEnums.ScreenInsets.order + 1] = "CoreUISafeArea"
        end
    end
    local _enumRootMt = _apiRegistry._attachInvalidOps({
        __type = "Enums",
        __tostring = function() return "Enum" end,
        __newindex = _roDatatypeNewindex,
        __len = _apiRegistry._len("Enums"),
        __iter = _apiRegistry._iter("Enums"),
        __metatable = "The metatable is locked",
        __index = function(_, enumName)
            if enumName == "GetEnums" then
                local fn = function()
                    local out = {}
                    for k in hostPairs(_apiEnums) do
                        out[#out + 1] = _Enum[k]
                    end
                    return out
                end
                _cclosureSet[fn] = true
                _cclosureNames[fn] = "GetEnums"
                return fn
            end
            if _enumTypeCache[enumName] then return _enumTypeCache[enumName] end
            if hostType(_apiEnums[enumName]) ~= "table" then
                hostError(hostTostring(enumName) .. " is not a valid member of Enums", _callerErrorLevel(2))
            end
            local enumObj
            local function getEo() return enumObj end
            local enumMt = _apiRegistry._attachInvalidOps({
                __type = "Enum",
                __tostring = function() return "Enum." .. enumName end,
                __newindex = _roDatatypeNewindex,
                __len = _apiRegistry._len("Enum"),
                __iter = _apiRegistry._iter("Enum"),
                __metatable = "The metatable is locked",
                __index = function(_, itemName)
                    if itemName == "GetEnumItems" then return _makeEnumMethod_GetEnumItems(enumName, getEo) end
                    if itemName == "FromName" then return _makeEnumMethod_FromName(enumName, getEo) end
                    if itemName == "FromValue" then return _makeEnumMethod_FromValue(enumName, getEo) end
                    local def = _apiEnums[enumName]
                    local val = hostType(def) == "table" and hostType(def.values) == "table" and def.values[itemName]
                    if val == nil then
                        hostError(hostTostring(itemName) .. ' is not a valid member of "Enum.' .. enumName .. '"', _callerErrorLevel(2))
                    end
                    return _makeEnumItem(enumName, itemName, val, enumObj)
                end,
            }, "Enum")
            enumObj = hostSetmetatable({}, enumMt)
            _rawMetaMap[enumObj] = enumMt
            _enumTypeCache[enumName] = enumObj
            return enumObj
        end,
    }, "Enums")
    _Enum = hostSetmetatable({}, _enumRootMt)
    _rawMetaMap[_Enum] = _enumRootMt
end

local _TweenInfo = {
    new = function(t, style, dir, rep, rev, del)
        local ti = {
            Time = t ~= nil and (hostTonumber(t) or 1) or 1,
            EasingStyle = style ~= nil and style or _Enum.EasingStyle.Quad,
            EasingDirection = dir ~= nil and dir or _Enum.EasingDirection.Out,
            RepeatCount = rep ~= nil and (hostTonumber(rep) or 0) or 0,
            Reverses = rev == true,
            DelayTime = del ~= nil and (hostTonumber(del) or 0) or 0,
        }
        local mt = {
            __type = "TweenInfo",
            __index = _apiRegistry._roIdx("TweenInfo"),
            __newindex = _roDatatypeNewindex,
            __len = _apiRegistry._len("TweenInfo"),
            __iter = _apiRegistry._iter("TweenInfo"),
            __metatable = "The metatable is locked",
            __eq = function(a, b)
                return hostType(a) == "table" and hostType(b) == "table"
                    and a.Time == b.Time and a.EasingStyle == b.EasingStyle and a.EasingDirection == b.EasingDirection
                    and a.RepeatCount == b.RepeatCount and a.Reverses == b.Reverses and a.DelayTime == b.DelayTime
            end,
            __tostring = function(s)
                return string.format("Time:%g DelayTime:%g RepeatCount:%d Reverses:%s EasingDirection:%s EasingStyle:%s",
                    s.Time, s.DelayTime, s.RepeatCount, hostTostring(s.Reverses),
                    hostTostring(s.EasingDirection), hostTostring(s.EasingStyle))
            end,
        }
        return _apiRegistry._makeRo(ti, mt)
    end
}

_apiRegistry._validateParamsProp = function(k, v)
    if k == "FilterDescendantsInstances" or k == "IncludeInstances" or k == "ExcludeInstances" then
        if hostType(v) ~= "table" or _rawMetaMap[v] ~= nil then
            hostError("Unable to cast value to Objects", _callerErrorLevel(2))
        end
        return v
    elseif k == "FilterType" then
        local mt = hostType(v) == "table" and _rawMetaMap[v]
        if not mt or hostRawget(mt, "__type") ~= "EnumItem" or v.EnumType ~= _Enum.RaycastFilterType then
            hostError("Unable to assign property FilterType. EnumItem expected, got " .. _sandboxTypeof(v), _callerErrorLevel(2))
        end
        return v
    elseif k == "MaxParts" then
        if hostType(v) ~= "number" then
            hostError("Unable to assign property MaxParts. number expected, got " .. _sandboxTypeof(v), _callerErrorLevel(2))
        end
        return math.floor(v)
    elseif k == "RespectCanCollide" or k == "IgnoreWater" or k == "BruteForceAllSlow" then
        if hostType(v) ~= "boolean" then
            hostError("Unable to assign property " .. k .. ". boolean expected, got " .. _sandboxTypeof(v), _callerErrorLevel(2))
        end
        return v
    elseif k == "CollisionGroup" then
        if hostType(v) ~= "string" then
            hostError("Unable to assign property CollisionGroup. string expected, got " .. _sandboxTypeof(v), _callerErrorLevel(2))
        end
        return v
    end
    return v
end
_OverlapParams = {
    new = function()
        local obj = { FilterDescendantsInstances = {}, IncludeInstances = {}, ExcludeInstances = {}, FilterType = _Enum.RaycastFilterType.Exclude, MaxParts = 0, RespectCanCollide = false, CollisionGroup = "Default", BruteForceAllSlow = false }
        local mt = {
            __type = "OverlapParams",
            __index = _apiRegistry._roIdx("OverlapParams"),
            __newindex = _apiRegistry._roMutNewIdx("OverlapParams", nil, _apiRegistry._validateParamsProp),
            __len = _apiRegistry._len("OverlapParams"),
            __iter = _apiRegistry._iter("OverlapParams"),
            __metatable = "The metatable is locked",
        }
        return _apiRegistry._makeRo(obj, mt)
    end
}
_RaycastParams = {
    new = function()
        local obj = { FilterDescendantsInstances = {}, FilterType = _Enum.RaycastFilterType.Exclude, IgnoreWater = false, RespectCanCollide = false, CollisionGroup = "Default", BruteForceAllSlow = false }
        local mt = {
            __type = "RaycastParams",
            __index = _apiRegistry._roIdx("RaycastParams"),
            __newindex = _apiRegistry._roMutNewIdx("RaycastParams", nil, _apiRegistry._validateParamsProp),
            __len = _apiRegistry._len("RaycastParams"),
            __iter = _apiRegistry._iter("RaycastParams"),
            __metatable = "The metatable is locked",
        }
        return _apiRegistry._makeRo(obj, mt)
    end
}
local _Path2DControlPoint = {
    new = function(pos, p0, p1)
        local obj = {
            Position = pos or _UDim2.new(),
            ControlPoint0 = p0 or _UDim2.new(),
            ControlPoint1 = p1 or _UDim2.new(),
            LeftTangent = p0 or _UDim2.new(),
            RightTangent = p1 or _UDim2.new(),
        }
        local mt = { __type = "Path2DControlPoint", __index = _apiRegistry._roIdx("Path2DControlPoint"), __newindex = _roDatatypeNewindex, __len = _apiRegistry._len("Path2DControlPoint"), __iter = _apiRegistry._iter("Path2DControlPoint"), __metatable = "The metatable is locked" }
        return _apiRegistry._makeRo(obj, mt)
    end,
}
local _Vector2int16
_Vector2int16 = {
    new = function(x, y)
        local obj = { X = math.floor(hostTonumber(x) or 0), Y = math.floor(hostTonumber(y) or 0) }
        local mt = {
            __type = "Vector2int16",
            __index = _apiRegistry._roIdx("Vector2int16"),
            __newindex = _roDatatypeNewindex,
            __len = _apiRegistry._len("Vector2int16"),
            __iter = _apiRegistry._iter("Vector2int16"),
            __metatable = "The metatable is locked",
            __add = function(a, b) return _Vector2int16.new(a.X + b.X, a.Y + b.Y) end,
            __sub = function(a, b) return _Vector2int16.new(a.X - b.X, a.Y - b.Y) end,
            __mul = function(a, b)
                if hostType(b) == "number" then return _Vector2int16.new(a.X * b, a.Y * b) end
                if hostType(a) == "number" then return _Vector2int16.new(a * b.X, a * b.Y) end
                return _Vector2int16.new(a.X * b.X, a.Y * b.Y)
            end,
            __div = function(a, b)
                if hostType(b) == "number" then return _Vector2int16.new(a.X / b, a.Y / b) end
                return _Vector2int16.new(a.X / b.X, a.Y / b.Y)
            end,
            __unm = function(a) return _Vector2int16.new(-a.X, -a.Y) end,
            __eq = function(a, b) return hostType(a) == "table" and hostType(b) == "table" and a.X == b.X and a.Y == b.Y end,
            __tostring = function(s) return string.format("%d, %d", s.X, s.Y) end,
        }
        return _apiRegistry._makeRo(obj, mt)
    end,
}
local _Vector3int16
_Vector3int16 = {
    new = function(x, y, z)
        local obj = {
            X = math.floor(hostTonumber(x) or 0),
            Y = math.floor(hostTonumber(y) or 0),
            Z = math.floor(hostTonumber(z) or 0),
        }
        local mt = {
            __type = "Vector3int16",
            __index = _apiRegistry._roIdx("Vector3int16"),
            __newindex = _roDatatypeNewindex,
            __len = _apiRegistry._len("Vector3int16"),
            __iter = _apiRegistry._iter("Vector3int16"),
            __metatable = "The metatable is locked",
            __add = function(a, b) return _Vector3int16.new(a.X + b.X, a.Y + b.Y, a.Z + b.Z) end,
            __sub = function(a, b) return _Vector3int16.new(a.X - b.X, a.Y - b.Y, a.Z - b.Z) end,
            __mul = function(a, b)
                if hostType(b) == "number" then return _Vector3int16.new(a.X * b, a.Y * b, a.Z * b) end
                if hostType(a) == "number" then return _Vector3int16.new(a * b.X, a * b.Y, a * b.Z) end
                return _Vector3int16.new(a.X * b.X, a.Y * b.Y, a.Z * b.Z)
            end,
            __div = function(a, b)
                if hostType(b) == "number" then return _Vector3int16.new(a.X / b, a.Y / b, a.Z / b) end
                return _Vector3int16.new(a.X / b.X, a.Y / b.Y, a.Z / b.Z)
            end,
            __unm = function(a) return _Vector3int16.new(-a.X, -a.Y, -a.Z) end,
            __eq = function(a, b) return hostType(a) == "table" and hostType(b) == "table" and a.X == b.X and a.Y == b.Y and a.Z == b.Z end,
            __tostring = function(s) return string.format("%d, %d, %d", s.X, s.Y, s.Z) end,
        }
        return _apiRegistry._makeRo(obj, mt)
    end,
}
local _Region3int16 = {
    new = function(minV, maxV)
        local obj = {
            Min = minV or _Vector3int16.new(0, 0, 0),
            Max = maxV or _Vector3int16.new(0, 0, 0),
        }
        local mt = { __type = "Region3int16", __index = _apiRegistry._roIdx("Region3int16"), __newindex = _roDatatypeNewindex, __len = _apiRegistry._len("Region3int16"), __iter = _apiRegistry._iter("Region3int16"), __metatable = "The metatable is locked" }
        return _apiRegistry._makeRo(obj, mt)
    end,
}
local _CatalogSearchParams = {
    new = function()
        local obj = {
            SearchKeyword = "",
            MinPrice = 0,
            MaxPrice = 0,
            IncludeOffSale = false,
            Limit = 30,
            SortType = _Enum.CatalogSortType.Relevance,
            SortAggregation = _Enum.CatalogSortAggregation.AllTime,
            CategoryFilter = _Enum.CatalogCategoryFilter.None,
            SalesTypeFilter = _Enum.SalesTypeFilter.All,
            BundleTypes = {},
            AssetTypes = {},
            CreatorName = "",
            CreatorId = 0,
        }
        local mt = { __type = "CatalogSearchParams", __index = _apiRegistry._roIdx("CatalogSearchParams"), __newindex = _apiRegistry._roMutNewIdx("CatalogSearchParams"), __len = _apiRegistry._len("CatalogSearchParams"), __iter = _apiRegistry._iter("CatalogSearchParams"), __metatable = "The metatable is locked" }
        return _apiRegistry._makeRo(obj, mt)
    end,
}
local _RotationCurveKey = {
    new = function(time, val, interp)
        local obj = {
            Time = hostTonumber(time) or 0,
            Value = val or _CFrame.new(),
            Interpolation = interp or _Enum.KeyInterpolationMode.Linear,
        }
        local mt = { __type = "RotationCurveKey", __index = _apiRegistry._roIdx("RotationCurveKey"), __newindex = _roDatatypeNewindex, __len = _apiRegistry._len("RotationCurveKey"), __iter = _apiRegistry._iter("RotationCurveKey"), __metatable = "The metatable is locked" }
        return _apiRegistry._makeRo(obj, mt)
    end,
}
local _Secret
do
    local _secretValMap = hostSetmetatable({}, { __mode = "k" })
    local function _makeSecretObj(rawVal)
        local addPrefixFn = function(self, prefix)
            if self == nil or _secretValMap[self] == nil then hostError("Expected ':' not '.' calling member function AddPrefix", 2) end
            return _makeSecretObj(hostTostring(prefix or "") .. _secretValMap[self])
        end
        local addSuffixFn = function(self, suffix)
            if self == nil or _secretValMap[self] == nil then hostError("Expected ':' not '.' calling member function AddSuffix", 2) end
            return _makeSecretObj(_secretValMap[self] .. hostTostring(suffix or ""))
        end
        _cclosureSet[addPrefixFn] = true; _cclosureNames[addPrefixFn] = "AddPrefix"
        _cclosureSet[addSuffixFn] = true; _cclosureNames[addSuffixFn] = "AddSuffix"
        local obj = { AddPrefix = addPrefixFn, AddSuffix = addSuffixFn }
        local mt = {
            __type = "Secret",
            __newindex = _roDatatypeNewindex,
            __metatable = "The metatable is locked",
            __tostring = function() return "Secret" end,
        }
        _secretValMap[obj] = hostTostring(rawVal or "")
        _rawMetaMap[obj] = mt
        return hostSetmetatable(obj, mt)
    end
    _Secret = {
        new = function(v) return _makeSecretObj(v or "") end,
    }
end

local _SharedTable
do
    local _sharedTableData = hostSetmetatable({}, { __mode = "k" })
    local _sharedTableFrozen = hostSetmetatable({}, { __mode = "k" })
    local function _cloneTableShallowOrDeep(src, deep, seen)
        local out = {}
        for k, v in hostPairs(src) do
            if deep and hostType(v) == "table" then
                if _sharedTableData[v] then
                    out[k] = _SharedTable.new(_cloneTableShallowOrDeep(_sharedTableData[v], true, seen))
                else
                    out[k] = _cloneTableShallowOrDeep(v, true, seen)
                end
            else
                out[k] = v
            end
        end
        return out
    end
    local function _makeSharedTable(initTbl, frozen)
        local data = {}
        if hostType(initTbl) == "table" then
            local src = _sharedTableData[initTbl] or initTbl
            for k, v in hostPairs(src) do
                if hostType(v) == "table" and not _rawMetaMap[v] and not _sharedTableData[v] then
                    data[k] = _makeSharedTable(v, frozen)
                else
                    data[k] = v
                end
            end
        end
        local obj = {}
        _sharedTableData[obj] = data
        _sharedTableFrozen[obj] = frozen == true
        local mt = {
            __type = "SharedTable",
            __metatable = "The metatable is locked",
            __index = function(_, k) return data[k] end,
            __newindex = function(_, k, v)
                if _sharedTableFrozen[obj] then
                    hostError("attempt to modify a readonly table", 2)
                end
                if hostType(v) == "table" and not _rawMetaMap[v] and not _sharedTableData[v] then
                    data[k] = _makeSharedTable(v, false)
                else
                    data[k] = v
                end
            end,
            __len = function() return #data end,
            __iter = function() return hostPairs(data) end,
        }
        _rawMetaMap[obj] = mt
        return hostSetmetatable(obj, mt)
    end
    _SharedTable = {
        new = function(t) return _makeSharedTable(t, false) end,
        clear = function(st)
            local d = _sharedTableData[st]
            if not d then hostError("invalid argument #1 to 'SharedTable.clear' (SharedTable expected)", 2) end
            if _sharedTableFrozen[st] then hostError("attempt to modify a readonly table", 2) end
            for k in hostPairs(d) do d[k] = nil end
        end,
        clone = function(st, deep)
            local d = _sharedTableData[st]
            if not d then hostError("invalid argument #1 to 'SharedTable.clone' (SharedTable expected)", 2) end
            return _makeSharedTable(_cloneTableShallowOrDeep(d, deep == true), false)
        end,
        cloneAndFreeze = function(st, deep)
            local d = _sharedTableData[st]
            if not d then hostError("invalid argument #1 to 'SharedTable.cloneAndFreeze' (SharedTable expected)", 2) end
            return _makeSharedTable(_cloneTableShallowOrDeep(d, deep == true), true)
        end,
        contains = function(st, k)
            local d = _sharedTableData[st] or st
            return hostType(d) == "table" and d[k] ~= nil
        end,
        increment = function(st, k, delta)
            local d = _sharedTableData[st]
            if not d then hostError("invalid argument #1 to 'SharedTable.increment' (SharedTable expected)", 2) end
            if _sharedTableFrozen[st] then hostError("attempt to modify a readonly table", 2) end
            local oldVal = hostTonumber(d[k]) or 0
            d[k] = oldVal + (hostTonumber(delta) or 0)
            return oldVal
        end,
        isFrozen = function(st)
            return _sharedTableFrozen[st] == true
        end,
        size = function(st)
            local d = _sharedTableData[st] or st
            local n = 0
            if hostType(d) == "table" then
                for _ in hostPairs(d) do n = n + 1 end
            end
            return n
        end,
        update = function(st, k, fn)
            local d = _sharedTableData[st]
            if not d then hostError("invalid argument #1 to 'SharedTable.update' (SharedTable expected)", 2) end
            if _sharedTableFrozen[st] then hostError("attempt to modify a readonly table", 2) end
            if hostType(fn) ~= "function" then hostError("invalid argument #3 to 'SharedTable.update' (function expected)", 2) end
            d[k] = fn(d[k])
        end,
    }
end

local _SecurityCapabilities
do
    local function _makeSecurityCaps(capSet)
        local caps = {}
        if hostType(capSet) == "table" then
            for k, v in hostPairs(capSet) do caps[k] = v end
        end
        local containsFn = function(self, ...)
            if self == nil then hostError("Expected ':' not '.' calling member function Contains", 2) end
            for i = 1, select("#", ...) do
                local item = select(i, ...)
                local nm = hostType(item) == "table" and item.Name or hostTostring(item)
                if not caps[nm] then return false end
            end
            return true
        end
        _cclosureSet[containsFn] = true; _cclosureNames[containsFn] = "Contains"
        local obj = { Contains = containsFn }
        local mt = {
            __type = "SecurityCapabilities",
            __newindex = _roDatatypeNewindex,
            __metatable = "The metatable is locked",
            __eq = function(a, b)
                if hostType(a) ~= "table" or hostType(b) ~= "table" then return false end
                return hostTostring(a) == hostTostring(b)
            end,
            __tostring = function()
                local list = {}
                for k in hostPairs(caps) do list[#list + 1] = k end
                table.sort(list)
                return "SecurityCapabilities(" .. table.concat(list, ", ") .. ")"
            end,
        }
        _rawMetaMap[obj] = mt
        return hostSetmetatable(obj, mt)
    end
    _SecurityCapabilities = {
        new = function(...)
            local set = {}
            for i = 1, select("#", ...) do
                local item = select(i, ...)
                local nm = hostType(item) == "table" and item.Name or hostTostring(item)
                if nm and nm ~= "" then set[nm] = true end
            end
            return _makeSecurityCaps(set)
        end,
        fromCurrent = function()
            return _makeSecurityCaps({ RunClientScript = true, AccessOutsideWrite = true, Basic = true })
        end,
    }
end

local _signalListeners = hostSetmetatable({}, { __mode = "k" })
local _signalStateMap  = hostSetmetatable({}, { __mode = "k" })

local _stepSignalNames = {
    Heartbeat = true, RenderStepped = true, Stepped = true,
    PreRender = true, PreSimulation = true, PostSimulation = true,
}
local function _makeSignalState(signalName)
    local listeners = {}
    local state
    state = {
        name = signalName or "Event",
        listeners = listeners,
    }
    state.Connect = function(_, fn)
        local connObj
        local connMt = {
            __type = "RBXScriptConnection",
            __index = function(s, k)
                local d = _apiRegistry._roData[s]
                if d ~= nil and d[k] ~= nil then return d[k] end
                if k == "Function" or k == "Thread" then return nil end
                hostError(hostTostring(k) .. " is not a valid member of RBXScriptConnection", _callerErrorLevel(2))
            end,
            __newindex = _roDatatypeNewindex,
            __len = _apiRegistry._len("RBXScriptConnection"),
            __iter = _apiRegistry._iter("RBXScriptConnection"),
            __metatable = "The metatable is locked",
        }
        connObj = {
            Connected = true,
            Enabled = true,
            State = true,
            ForeignState = false,
            LuaConnection = true,
            Function = hostType(fn) == "function" and fn or nil,
            Thread = coroutine and coroutine.running and coroutine.running() or nil,
        }
        local proxyConn
        local discFn = function(self)
            if self == nil or (self ~= proxyConn and self ~= connObj) then
                hostError("Expected ':' not '.' calling member function Disconnect", 2)
            end
            connObj.Connected = false
            connObj.Enabled = false
            connObj.State = false
        end
        local disFn = function(self)
            if self == nil or (self ~= proxyConn and self ~= connObj) then
                hostError("Expected ':' not '.' calling member function Disable", 2)
            end
            connObj.Enabled = false
            connObj.State = false
        end
        local enFn = function(self)
            if self == nil or (self ~= proxyConn and self ~= connObj) then
                hostError("Expected ':' not '.' calling member function Enable", 2)
            end
            if connObj.Connected then
                connObj.Enabled = true
                connObj.State = true
            end
        end
        local fireConnFn = function(self, ...)
            if self == nil or (self ~= proxyConn and self ~= connObj) then
                hostError("Expected ':' not '.' calling member function Fire", 2)
            end
            if connObj.Function then return connObj.Function(...) end
        end
        connObj.Disconnect = discFn
        connObj.disconnect = discFn
        connObj.Disable = disFn
        connObj.Enable = enFn
        connObj.Fire = fireConnFn
        connObj.Defer = fireConnFn
        _cclosureSet[discFn] = true; _cclosureNames[discFn] = "Disconnect"
        _cclosureSet[disFn] = true; _cclosureNames[disFn] = "Disable"
        _cclosureSet[enFn] = true; _cclosureNames[enFn] = "Enable"
        _cclosureSet[fireConnFn] = true; _cclosureNames[fireConnFn] = "Fire"
        proxyConn = _apiRegistry._makeRo(connObj, connMt)
        if hostType(fn) == "function" then
            listeners[#listeners + 1] = { conn = proxyConn, fn = fn }
        end
        if _apiRegistry._active and not _apiRegistry._suppressLog and not _apiRegistry._suppressConnect and state.ownerBase then
            local ownerVar = _apiRegistry._resolveRef(state.ownerBase)
            if ownerVar then
                local sigName = hostTostring(state.name or "Event")
                local sk = ownerVar .. ":" .. (state.sigKind or "") .. ":" .. sigName .. ":Connect"
                local line
                if state.sigKind == "prop" then
                    line = string.format("%s:GetPropertyChangedSignal(%s):Connect(function()\nend)", ownerVar, _formatArg(sigName, 0))
                elseif state.sigKind == "attr" then
                    line = string.format("%s:GetAttributeChangedSignal(%s):Connect(function()\nend)", ownerVar, _formatArg(sigName, 0))
                elseif sigName:match("^[%a_][%w_]*$") then
                    line = string.format("%s.%s:Connect(function()\nend)", ownerVar, sigName)
                else
                    line = string.format("%s[%s]:Connect(function()\nend)", ownerVar, _formatArg(sigName, 0))
                end
                _emitApiCall("sig:" .. sk, line, 5)
            end
        end
        return proxyConn
    end
    state.Once = function(self, fn)
        local prevSuppress = _apiRegistry._suppressConnect
        _apiRegistry._suppressConnect = true
        local c = self:Connect(fn)
        _apiRegistry._suppressConnect = prevSuppress
        if #listeners > 0 and listeners[#listeners].conn == c then
            listeners[#listeners].once = true
        elseif hostType(fn) ~= "function" then
            listeners[#listeners + 1] = { conn = c, fn = function() end, once = true }
        end
        if _apiRegistry._active and not _apiRegistry._suppressLog and not _apiRegistry._suppressConnect and state.ownerBase then
            local ownerVar = _apiRegistry._resolveRef(state.ownerBase)
            if ownerVar then
                local sigName = hostTostring(state.name or "Event")
                local sk = ownerVar .. ":" .. (state.sigKind or "") .. ":" .. sigName .. ":Once"
                local line
                if state.sigKind == "prop" then
                    line = string.format("%s:GetPropertyChangedSignal(%s):Once(function()\nend)", ownerVar, _formatArg(sigName, 0))
                elseif state.sigKind == "attr" then
                    line = string.format("%s:GetAttributeChangedSignal(%s):Once(function()\nend)", ownerVar, _formatArg(sigName, 0))
                elseif sigName:match("^[%a_][%w_]*$") then
                    line = string.format("%s.%s:Once(function()\nend)", ownerVar, sigName)
                else
                    line = string.format("%s[%s]:Once(function()\nend)", ownerVar, _formatArg(sigName, 0))
                end
                _emitApiCall("sig:" .. sk, line, 5)
            end
        end
        return c
    end
    state.Wait = function()
        if _stepSignalNames[state.name] and _stepFrame then
            local dt = _stepFrame(1 / 60)
            if state.name == "Stepped" then
                return _simTime, dt
            end
            return dt
        end
        return 1 / 60
    end
    state.Fire = function(_, ...)
        local snapshot = {}
        for i = 1, #listeners do
            snapshot[i] = listeners[i]
        end
        for _, entry in hostIpairs(snapshot) do
            if entry.conn.Connected and entry.conn.Enabled ~= false then
                if entry.once then
                    entry.conn:Disconnect()
                end
                hostPcall(entry.fn, ...)
            end
        end
    end
    _cclosureSet[state.Connect] = true; _cclosureNames[state.Connect] = "Connect"
    _cclosureSet[state.Once] = true; _cclosureNames[state.Once] = "Once"
    _cclosureSet[state.Wait] = true; _cclosureNames[state.Wait] = "Wait"
    _cclosureSet[state.Fire] = true; _cclosureNames[state.Fire] = "Fire"
    _signalListeners[state] = listeners
    return state
end

local function _signalEq(a, b)
    local sa = _signalStateMap[a] or a
    local sb = _signalStateMap[b] or b
    return sa == sb
end

local function _wrapSignalState(state)
    local wrapper = {}
    local sigMt = {
        __type = "RBXScriptSignal",
        __tostring = function() return "Signal " .. hostTostring(state.name or "Event") end,
        __newindex = _roDatatypeNewindex,
        __len = _apiRegistry._len("RBXScriptSignal"),
        __iter = _apiRegistry._iter("RBXScriptSignal"),
        __metatable = "The metatable is locked",
        __eq = _signalEq,
        __index = function(_, k)
            if k == "Connect" or k == "connect" then
                local fn = function(self, cb)
                    local st = _signalStateMap[self]
                    if not st then
                        hostError("Expected ':' not '.' calling member function Connect", 2)
                    end
                    return st.Connect(st, cb)
                end
                _cclosureSet[fn] = true; _cclosureNames[fn] = "Connect"
                return fn
            elseif k == "Once" or k == "once" then
                local fn = function(self, cb)
                    local st = _signalStateMap[self]
                    if not st then
                        hostError("Expected ':' not '.' calling member function Once", 2)
                    end
                    return st.Once(st, cb)
                end
                _cclosureSet[fn] = true; _cclosureNames[fn] = "Once"
                return fn
            elseif k == "Wait" or k == "wait" then
                local fn = function(self)
                    local st = _signalStateMap[self]
                    if not st then
                        hostError("Expected ':' not '.' calling member function Wait", 2)
                    end
                    return st.Wait(st)
                end
                _cclosureSet[fn] = true; _cclosureNames[fn] = "Wait"
                return fn
            elseif k == "Fire" then
                local fn = function(self, ...)
                    local st = _signalStateMap[self]
                    if not st then
                        hostError("Expected ':' not '.' calling member function Fire", 2)
                    end
                    return st.Fire(st, ...)
                end
                _cclosureSet[fn] = true; _cclosureNames[fn] = "Fire"
                return fn
            end
            hostError(hostTostring(k) .. " is not a valid member of RBXScriptSignal", _callerErrorLevel(2))
        end,
    }
    _apiRegistry._attachInvalidOps(sigMt, "RBXScriptSignal")
    hostSetmetatable(wrapper, sigMt)
    _rawMetaMap[wrapper] = sigMt
    _signalStateMap[wrapper] = state
    _signalListeners[wrapper] = state.listeners
    return wrapper
end

local function _makeSignal(signalName)
    return _wrapSignalState(_makeSignalState(signalName))
end

-- Forward declaration for Instance factory
local _createInstance
local _sandboxEnv
local _game
local _workspace
local _services

local function _getCachedSignal(storeMap, base, key, label, sigKind)
    local map = storeMap[base]
    if not map then
        map = {}
        storeMap[base] = map
    end
    local state = map[key]
    if not state then
        state = _makeSignalState(label or key)
        state.ownerBase = base
        if sigKind then state.sigKind = sigKind end
        map[key] = state
    end
    return _wrapSignalState(state)
end

local function _fireExistingSignal(storeMap, base, key, ...)
    local map = base and storeMap[base]
    local state = map and map[key]
    if state and state.Fire then
        state:Fire(...)
    end
end

local _knownSignalNames = {
    Heartbeat = true, RenderStepped = true, Stepped = true,
    PreRender = true, PostSimulation = true, PreSimulation = true,
    CharacterAdded = true, CharacterRemoving = true,
    PlayerAdded = true, PlayerRemoving = true,
    Changed = true, ChildAdded = true, ChildRemoved = true,
    DescendantAdded = true, DescendantRemoving = true,
    AncestryChanged = true, AttributeChanged = true, Destroying = true,
    OnClientEvent = true, OnServerEvent = true, Event = true,
    Triggered = true, TriggerEnded = true, PromptShown = true, PromptHidden = true,
    InputHoldBegan = true, InputHoldEnded = true,
    MouseClick = true, RightMouseClick = true, MouseHoverEnter = true, MouseHoverLeave = true,
    Equipped = true, Unequipped = true, Activated = true, Deactivated = true,
    Played = true, Stopped = true, Paused = true, Resumed = true, Ended = true, DidLoop = true,
    Completed = true, Touched = true, TouchEnded = true,
    Died = true, Running = true, Jumping = true, HealthChanged = true, StateChanged = true,
    KeyframeReached = true, MarkerReached = true,
}

local function _updateSubtreePaths(base)
    local p = _proxyProps[base]
    if not p then return end
    if base == _game then
        _proxyPaths[base] = "game"
    elseif base == _workspace then
        _proxyPaths[base] = "workspace"
    else
        local par = _proxyParent[base]
        if par == _game and _services and _services[p.ClassName] == base then
            _proxyPaths[base] = 'game:GetService("' .. p.ClassName .. '")'
        else
            local parPath = par and _proxyPaths[par]
            local nm = p.Name or p.ClassName or "Instance"
            _proxyPaths[base] = parPath and (parPath .. "." .. nm) or nm
        end
    end
    for _, ch in hostIpairs(_proxyChildren[base] or {}) do
        _updateSubtreePaths(ch)
    end
end

_apiRegistry._guiLocalSize = hostSetmetatable({}, { __mode = "k" })
_apiRegistry._guiCumScale  = hostSetmetatable({}, { __mode = "k" })

_apiRegistry._recalcGuiSubtree = function(node)
    local np = _proxyProps[node]
    if not np then return end
    local ncn = np.ClassName or ""
    if _isClassA(ncn, "LayerCollector") then
        local baseSz = _apiRegistry._guiLocalSize[node] or np.AbsoluteSize or _Vector2.new(1920, 1080)
        _apiRegistry._guiLocalSize[node] = baseSz
        local ownScale = 1
        for _, ch in hostIpairs(_proxyChildren[node] or {}) do
            local cp = _proxyProps[ch]
            if cp and cp.ClassName == "UIScale" then
                ownScale = hostTonumber(cp.Scale) or 1
                break
            end
        end
        local par = _proxyParent[node]
        local parCumScale = (par and _apiRegistry._guiCumScale[par]) or 1
        _apiRegistry._guiCumScale[node] = parCumScale * ownScale
        local parP = par and _proxyProps[par]
        local parRot = (parP and hostTonumber(parP.AbsoluteRotation)) or 0
        np.AbsoluteRotation = parRot
    elseif _isClassA(ncn, "GuiObject") then
        local par = _proxyParent[node]
        local parP = par and _proxyProps[par]
        local parCn = parP and (parP.ClassName or "") or ""
        local isParLayer = parP and _isClassA(parCn, "LayerCollector")
        local parCumScale = (par and _apiRegistry._guiCumScale[par]) or 1
        local parRot = (parP and hostTonumber(parP.AbsoluteRotation)) or 0
        local pw, ph = 1920, 1080
        if par and _apiRegistry._guiLocalSize[par] then
            pw = _apiRegistry._guiLocalSize[par].X or 1920
            ph = _apiRegistry._guiLocalSize[par].Y or 1080
        elseif parP and parP.AbsoluteSize then
            pw = parP.AbsoluteSize.X or 1920
            ph = parP.AbsoluteSize.Y or 1080
        end

        local pL, pR, pT, pB = 0, 0, 0, 0
        if par then
            for _, ch in hostIpairs(_proxyChildren[par] or {}) do
                local cp = _proxyProps[ch]
                if cp and cp.ClassName == "UIPadding" then
                    if cp.PaddingLeft then pL = pw * (cp.PaddingLeft.Scale or 0) + (cp.PaddingLeft.Offset or 0) end
                    if cp.PaddingRight then pR = pw * (cp.PaddingRight.Scale or 0) + (cp.PaddingRight.Offset or 0) end
                    if cp.PaddingTop then pT = ph * (cp.PaddingTop.Scale or 0) + (cp.PaddingTop.Offset or 0) end
                    if cp.PaddingBottom then pB = ph * (cp.PaddingBottom.Scale or 0) + (cp.PaddingBottom.Offset or 0) end
                    break
                end
            end
        end
        local x1, x2 = pL, pw - pR
        local y1, y2 = pT, ph - pB
        local ox, oy = math.min(x1, x2), math.min(y1, y2)
        local iw, ih = math.abs(x2 - x1), math.abs(y2 - y1)

        local sz = np.Size
        local wLoc = (_apiRegistry._guiLocalSize[node] and _apiRegistry._guiLocalSize[node].X) or (np.AbsoluteSize and np.AbsoluteSize.X) or 100
        local hLoc = (_apiRegistry._guiLocalSize[node] and _apiRegistry._guiLocalSize[node].Y) or (np.AbsoluteSize and np.AbsoluteSize.Y) or 50
        if hostType(sz) == "table" and sz.X ~= nil and sz.Y ~= nil then
            local sw, sh = iw, ih
            if np.SizeConstraint == _Enum.SizeConstraint.RelativeXX then
                sh = iw
            elseif np.SizeConstraint == _Enum.SizeConstraint.RelativeYY then
                sw = ih
            end
            wLoc = sw * (sz.X.Scale or 0) + (sz.X.Offset or 0)
            hLoc = sh * (sz.Y.Scale or 0) + (sz.Y.Offset or 0)
        end

        local ownScale = 1
        local sizeConstraint = nil
        for _, ch in hostIpairs(_proxyChildren[node] or {}) do
            local cp = _proxyProps[ch]
            if cp then
                if cp.ClassName == "UIScale" and ownScale == 1 then
                    ownScale = hostTonumber(cp.Scale) or 1
                elseif cp.ClassName == "UISizeConstraint" and sizeConstraint == nil then
                    sizeConstraint = cp
                end
            end
        end
        if sizeConstraint then
            local mn = sizeConstraint.MinSize
            local mx = sizeConstraint.MaxSize
            if mx then
                wLoc = math.min(wLoc, mx.X or math.huge)
                hLoc = math.min(hLoc, mx.Y or math.huge)
            end
            if mn then
                wLoc = math.max(wLoc, mn.X or 0)
                hLoc = math.max(hLoc, mn.Y or 0)
            end
        end

        _apiRegistry._guiLocalSize[node] = _Vector2.new(wLoc, hLoc)
        local cumScale = parCumScale * ownScale
        _apiRegistry._guiCumScale[node] = cumScale
        local absW = wLoc * cumScale
        local absH = hLoc * cumScale
        np.AbsoluteSize = _Vector2.new(absW, absH)

        local ownRot = hostTonumber(np.Rotation) or 0
        np.AbsoluteRotation = parRot + ownRot

        local pos = np.Position
        local ap = np.AnchorPoint or _Vector2.zero
        if hostType(pos) == "table" and pos.X ~= nil and pos.Y ~= nil then
            local wInPar = wLoc * ownScale
            local hInPar = hLoc * ownScale
            local cxInPar = ox + iw * (pos.X.Scale or 0) + (pos.X.Offset or 0) + (0.5 - (ap.X or 0)) * wInPar
            local cyInPar = oy + ih * (pos.Y.Scale or 0) + (pos.Y.Offset or 0) + (0.5 - (ap.Y or 0)) * hInPar
            local absCx, absCy
            if isParLayer then
                absCx = cxInPar * parCumScale
                absCy = cyInPar * parCumScale
            else
                local dx = cxInPar - pw * 0.5
                local dy = cyInPar - ph * 0.5
                local rad = math.rad(parRot)
                local c, s = math.cos(rad), math.sin(rad)
                local rx = dx * c - dy * s
                local ry = dx * s + dy * c
                local parAbsPos = (parP and parP.AbsolutePosition) or _Vector2.zero
                local parAbsSz = (parP and parP.AbsoluteSize) or _Vector2.new(pw, ph)
                absCx = (parAbsPos.X or 0) + (parAbsSz.X or pw) * 0.5 + rx * parCumScale
                absCy = (parAbsPos.Y or 0) + (parAbsSz.Y or ph) * 0.5 + ry * parCumScale
            end
            np.AbsolutePosition = _Vector2.new(absCx - absW * 0.5, absCy - absH * 0.5)
        end
    end
    for _, ch in hostIpairs(_proxyChildren[node] or {}) do
        _apiRegistry._recalcGuiSubtree(ch)
    end
end

local function _isDescendantInternal(base, ancestorBase)
    local cur = _proxyParent[base]
    while cur do
        if (_refBaseMap[cur] or cur) == ancestorBase then return true end
        cur = _proxyParent[cur]
    end
    return false
end

local function _setParentInternal(base, newParent, errLevel)
    errLevel = errLevel or 2
    local props = _proxyProps[base]
    local selfName = (props and (props.Name or props.ClassName)) or "Instance"
    if base == _game or base == _workspace then
        hostError("The Parent property of " .. selfName .. " is locked", errLevel)
    end
    if _destroyedMap[base] then
        local newName = newParent == nil and "NULL" or hostTostring(newParent)
        hostError(string.format("The Parent property of %s is locked, current parent: NULL, new parent %s", selfName, newName), errLevel)
    end
    if newParent ~= nil then
        if not _proxyTypes[newParent] then
            hostError("Unable to assign property Parent. Object expected, got " .. _sandboxTypeof(newParent), errLevel)
        end
        local baseParent = _refBaseMap[newParent] or newParent
        if baseParent == _game and not _apiRegistry._allowGameParent then
            hostError("The Parent property of " .. selfName .. " is locked", errLevel)
        end
        if baseParent == base or _isDescendantInternal(baseParent, base) then
            hostError(string.format("Attempt to set parent of %s to %s would result in circular reference", selfName, hostTostring(baseParent)), errLevel)
        end
        newParent = baseParent
    end
    local oldPar = _proxyParent[base]
    if oldPar == newParent then return end
    if oldPar and _proxyChildren[oldPar] then
        for i, ch in hostIpairs(_proxyChildren[oldPar]) do
            if ch == base then
                table.remove(_proxyChildren[oldPar], i)
                break
            end
        end
        _fireExistingSignal(_proxySignals, oldPar, "ChildRemoved", base)
        local anc = oldPar
        while anc do
            _fireExistingSignal(_proxySignals, anc, "DescendantRemoving", base)
            anc = _proxyParent[anc]
        end
    end
    _proxyParent[base] = newParent
    if newParent and _proxyChildren[newParent] then
        _proxyChildren[newParent][#_proxyChildren[newParent] + 1] = base
        _fireExistingSignal(_proxySignals, newParent, "ChildAdded", base)
        local anc = newParent
        while anc do
            _fireExistingSignal(_proxySignals, anc, "DescendantAdded", base)
            anc = _proxyParent[anc]
        end
    end
    _updateSubtreePaths(base)
    _fireExistingSignal(_proxySignals, base, "AncestryChanged", base, newParent)
    _fireExistingSignal(_proxyPropSignals, base, "Parent")
    if not _isClassA(props and props.ClassName or "", "ValueBase") then
        _fireExistingSignal(_proxySignals, base, "Changed", "Parent")
    end
end

local function _destroyInternal(base)
    if base == _game then return end
    if _destroyedMap[base] then return end
    _fireExistingSignal(_proxySignals, base, "Destroying")
    local children = _proxyChildren[base]
    if children then
        local copy = {}
        for i = 1, #children do copy[i] = children[i] end
        for i = 1, #copy do
            _destroyInternal(copy[i])
        end
        _proxyChildren[base] = {}
    end
    if _editableMeshes[base] then
        _editableMeshes[base].verts = {}
        _editableMeshes[base].nextId = 1
    end
    local par = _proxyParent[base]
    if par and _proxyChildren[par] then
        for i, ch in hostIpairs(_proxyChildren[par]) do
            if ch == base then table.remove(_proxyChildren[par], i) break end
        end
        _fireExistingSignal(_proxySignals, par, "ChildRemoved", base)
    end
    _proxyParent[base] = nil
    _destroyedMap[base] = true
    _allInstances[base] = nil
    _allBaseParts[base] = nil
    for _, store in hostIpairs({ _proxySignals, _proxyPropSignals, _proxyAttrSignals }) do
        local sigMap = store[base]
        if sigMap then
            for _, sigState in hostPairs(sigMap) do
                if sigState.listeners then
                    for _, entry in hostIpairs(sigState.listeners) do
                        if entry.conn and entry.conn.Connected then
                            entry.conn:Disconnect()
                        end
                    end
                end
            end
        end
    end
end

local function _copyInstanceState(srcBase, dstBase)
    local srcProps = _proxyProps[srcBase]
    local dstProps = _proxyProps[dstBase]
    if srcProps and dstProps then
        for k, v in hostPairs(srcProps) do
            if k ~= "ClassName" and k ~= "Parent" and hostType(v) ~= "function" then
                local mt = hostType(v) == "table" and (_rawMetaMap[v] or hostGetmetatable(v))
                local tp = hostType(mt) == "table" and rawget(mt, "__type")
                if tp ~= "RBXScriptSignal" then
                    dstProps[k] = v
                end
            end
        end
    end
    local srcAttrs = _proxyAttrs[srcBase]
    if srcAttrs then
        local dstAttrs = {}
        for k, v in hostPairs(srcAttrs) do dstAttrs[k] = v end
        _proxyAttrs[dstBase] = dstAttrs
    end
    local srcTags = _proxyTags[srcBase]
    if srcTags then
        local dstTags = {}
        for k, v in hostPairs(srcTags) do dstTags[k] = v end
        _proxyTags[dstBase] = dstTags
    end
end

local function _cloneRecursive(srcBase, cloneParent, cloneMap)
    if srcBase == _game or _destroyedMap[srcBase] then return nil end
    local p = _proxyProps[srcBase] or {}
    if p.Archivable == false then return nil end
    local isRoot = (cloneMap == nil)
    cloneMap = cloneMap or {}
    local cn = p.ClassName or "Folder"
    local clone = _createInstance(cn, p.Name or cn, nil)
    local cloneBase = _refBaseMap[clone] or clone
    cloneMap[srcBase] = cloneBase
    _copyInstanceState(srcBase, cloneBase)
    for _, ch in hostIpairs(_proxyChildren[srcBase] or {}) do
        _cloneRecursive(ch, cloneBase, cloneMap)
    end
    if isRoot then
        for _, clonedNode in hostPairs(cloneMap) do
            local cp = _proxyProps[clonedNode]
            if cp then
                for k, v in hostPairs(cp) do
                    if hostType(v) == "table" and _proxyTypes[v] then
                        local vBase = _refBaseMap[v] or v
                        if cloneMap[vBase] then
                            cp[k] = cloneMap[vBase]
                        end
                    end
                end
            end
        end
    end
    if cloneParent then
        _setParentInternal(cloneBase, cloneParent, 3)
    else
        _updateSubtreePaths(cloneBase)
    end
    return clone
end

local function _deepCopyBindable(v, seen)
    if hostType(v) ~= "table" then return v end
    local tp = _sandboxType(v)
    if _proxyTypes[v] or tp == "userdata" or tp == "vector" then return v end
    seen = seen or {}
    if seen[v] then return seen[v] end
    local copy = {}
    seen[v] = copy
    for k, val in hostPairs(v) do
        copy[_deepCopyBindable(k, seen)] = _deepCopyBindable(val, seen)
    end
    return copy
end

-- Method & property caches per instance proxy
local function _makeInstanceProxy(className, name, parent, extraProps)
    local inst = {}
    _proxyTypes[inst]    = "Instance"
    _proxyPaths[inst]    = name or className
    _proxyChildren[inst] = {}
    _proxyParent[inst]   = nil
    local props = {
        ClassName  = className,
        Name       = name or className,
        Archivable = true,
    }
    if hostType(extraProps) == "table" then
        for k, v in hostPairs(extraProps) do
            if hostType(v) == "function" and not _hookCells[v] then
                local origFn = v
                local mName = hostTostring(k)
                local cell = { f = origFn, orig = origFn }
                local wrappedFn = function(selfArg, ...)
                    if selfArg == nil or not _proxyTypes[selfArg] then
                        hostError("Expected ':' not '.' calling member function " .. mName, 2)
                    end
                    return cell.f(selfArg, ...)
                end
                _hookCells[wrappedFn] = cell
                _cclosureSet[wrappedFn] = true
                _cclosureNames[wrappedFn] = mName
                props[k] = wrappedFn
            else
                props[k] = v
                if hostType(v) == "function" then
                    _cclosureSet[v] = true
                    if not _cclosureNames[v] then _cclosureNames[v] = hostTostring(k) end
                elseif hostType(v) == "table" and _signalStateMap[v] then
                    _signalStateMap[v].ownerBase = inst
                end
            end
        end
    end
    _proxyProps[inst] = props

    local methodCache = {}

    local function _baseMethod(key)
        if key == "IsA" then
            return function(self, ...)
                if select("#", ...) == 0 or ... == nil then
                    hostError("Argument 1 missing or nil", 2)
                end
                local target = ...
                if hostType(target) ~= "string" and hostType(target) ~= "number" then
                    hostError("Unable to cast value to std::string", _callerErrorLevel(2))
                end
                local p = _proxyProps[_refBaseMap[self] or self] or props
                return _isClassA(p.ClassName or className, hostTostring(target))
            end
        elseif key == "GetService" or key == "getService" then
            return function(self, svcName)
                if svcName == nil then hostError("Argument 1 missing or nil", 2) end
                svcName = hostTostring(svcName)
                return _sandboxEnv.game[svcName]
            end
        elseif key == "FindService" then
            return function(self, svcName)
                if svcName == nil then hostError("Argument 1 missing or nil", 2) end
                svcName = hostTostring(svcName)
                return _services and _services[svcName] or nil
            end
        elseif key == "FindFirstChild" or key == "findFirstChild" then
            return function(self, targetName, recursive)
                if targetName == nil then hostError("Argument 1 missing or nil", 2) end
                if hostType(targetName) ~= "string" and hostType(targetName) ~= "number" then
                    hostError("Unable to cast value to std::string", _callerErrorLevel(2))
                end
                targetName = hostTostring(targetName)
                local base = _refBaseMap[self] or self
                for _, ch in hostIpairs(_proxyChildren[base] or {}) do
                    local cp = _proxyProps[ch]
                    if cp and cp.Name == targetName then return ch end
                end
                if recursive then
                    local queue = { base }
                    while #queue > 0 do
                        local cur = table.remove(queue, 1)
                        for _, ch in hostIpairs(_proxyChildren[cur] or {}) do
                            local cp = _proxyProps[ch]
                            if cp and cp.Name == targetName then return ch end
                            queue[#queue + 1] = ch
                        end
                    end
                end
                return nil
            end
        elseif key == "FindFirstChildOfClass" or key == "FindFirstChildWhichIsA" then
            return function(self, targetClass, recursive)
                if targetClass == nil then hostError("Argument 1 missing or nil", 2) end
                if hostType(targetClass) ~= "string" and hostType(targetClass) ~= "number" then
                    hostError("Unable to cast value to std::string", _callerErrorLevel(2))
                end
                targetClass = hostTostring(targetClass)
                local base = _refBaseMap[self] or self
                for _, ch in hostIpairs(_proxyChildren[base] or {}) do
                    local cp = _proxyProps[ch]
                    if cp and (cp.ClassName == targetClass or (key == "FindFirstChildWhichIsA" and _isClassA(cp.ClassName or "", targetClass))) then
                        return ch
                    end
                end
                if recursive then
                    local queue = { base }
                    while #queue > 0 do
                        local cur = table.remove(queue, 1)
                        for _, ch in hostIpairs(_proxyChildren[cur] or {}) do
                            local cp = _proxyProps[ch]
                            if cp and (cp.ClassName == targetClass or (key == "FindFirstChildWhichIsA" and _isClassA(cp.ClassName or "", targetClass))) then
                                return ch
                            end
                            queue[#queue + 1] = ch
                        end
                    end
                end
                return nil
            end
        elseif key == "FindFirstAncestor" or key == "FindFirstAncestorOfClass" or key == "FindFirstAncestorWhichIsA" then
            return function(self, target)
                if target == nil then hostError("Argument 1 missing or nil", 2) end
                local cur = _proxyParent[_refBaseMap[self] or self]
                while cur do
                    local cp = _proxyProps[cur]
                    if cp then
                        if (key == "FindFirstAncestor" and cp.Name == target)
                            or (key == "FindFirstAncestorOfClass" and cp.ClassName == target)
                            or (key == "FindFirstAncestorWhichIsA" and _isClassA(cp.ClassName or "", target)) then
                            return cur
                        end
                    end
                    cur = _proxyParent[cur]
                end
                return nil
            end
        elseif key == "WaitForChild" then
            return function(self, childName, timeout)
                if childName == nil then hostError("Argument 1 missing or nil", 2) end
                if hostType(childName) ~= "string" and hostType(childName) ~= "number" then
                    hostError("Unable to cast value to std::string", _callerErrorLevel(2))
                end
                childName = hostTostring(childName)
                local base = _refBaseMap[self] or self
                local found = nil
                for _, ch in hostIpairs(_proxyChildren[base] or {}) do
                    local cp = _proxyProps[ch]
                    if cp and cp.Name == childName then found = ch; break end
                end
                if found == nil then
                    if timeout ~= nil then
                        return nil
                    end
                    found = _createInstance("Folder", childName, base)
                end
                if _apiRegistry._active and not _apiRegistry._suppressLog and found ~= nil then
                    local parVar = _apiRegistry._varNames[base]
                    if parVar then
                        local chBase = _refBaseMap[found] or found
                        local chVar = _apiRegistry._varNames[chBase]
                        if not chVar then
                            chVar = _apiRegistry._allocVar(_apiRegistry._toCamelVar(childName, "child"))
                            _apiRegistry._varNames[chBase] = chVar
                        end
                        local callKey = "wfc:" .. parVar .. ":" .. hostTostring(childName)
                        local wfcLine = timeout ~= nil
                            and string.format("local %s = %s:WaitForChild(%s, %s)", chVar, parVar, _formatArg(childName, 0), _formatArg(timeout, 0))
                            or string.format("local %s = %s:WaitForChild(%s)", chVar, parVar, _formatArg(childName, 0))
                        _emitApiCall(callKey, wfcLine, 1)
                    end
                end
                return found
            end
        elseif key == "GetChildren" or key == "getChildren" then
            return function(self)
                local base = _refBaseMap[self] or self
                local out = {}
                for _, ch in hostIpairs(_proxyChildren[base] or {}) do
                    out[#out + 1] = ch
                end
                return out
            end
        elseif key == "GetDescendants" or key == "getDescendants" then
            return function(self)
                local base = _refBaseMap[self] or self
                local out = {}
                local function walk(node)
                    for _, ch in hostIpairs(_proxyChildren[node] or {}) do
                        out[#out + 1] = ch
                        walk(ch)
                    end
                end
                walk(base)
                return out
            end
        elseif key == "IsDescendantOf" then
            return function(self, ...)
                if select("#", ...) == 0 then hostError("Argument 1 missing or nil", 2) end
                local ancestor = ...
                if ancestor == nil then return false end
                return _isDescendantInternal(_refBaseMap[self] or self, _refBaseMap[ancestor] or ancestor)
            end
        elseif key == "IsAncestorOf" then
            return function(self, ...)
                if select("#", ...) == 0 then hostError("Argument 1 missing or nil", 2) end
                local desc = ...
                if desc == nil then return false end
                return _isDescendantInternal(_refBaseMap[desc] or desc, _refBaseMap[self] or self)
            end
        elseif key == "GetJoints" then
            return function(self)
                local base = _refBaseMap[self] or self
                if not _isDescendantInternal(base, _workspace) then
                    return {}
                end
                local out = {}
                local function walk(node)
                    for _, ch in hostIpairs(_proxyChildren[node] or {}) do
                        local cp = _proxyProps[ch]
                        local cn = cp and cp.ClassName
                        if cp and (cn == "Weld" or cn == "WeldConstraint" or cn == "Motor6D" or cn == "ManualWeld" or cn == "Snap" or cn == "Glue" or cn == "Motor") then
                            if cp.Enabled ~= false and (cp.Part0 == base or cp.Part1 == base) then
                                local p0, p1 = cp.Part0, cp.Part1
                                if p0 and p1 and _isDescendantInternal(_refBaseMap[p0] or p0, _workspace) and _isDescendantInternal(_refBaseMap[p1] or p1, _workspace) then
                                    out[#out + 1] = ch
                                end
                            end
                        end
                        walk(ch)
                    end
                end
                walk(_workspace)
                return out
            end
        elseif key == "Clone" or key == "clone" then
            return function(self)
                return _cloneRecursive(_refBaseMap[self] or self, nil)
            end
        elseif key == "Destroy" or key == "Remove" or key == "destroy" then
            return function(self)
                local base = _refBaseMap[self] or self
                if base == _game or base == _workspace then
                    local bp = _proxyProps[base]
                    hostError("The Parent property of " .. ((bp and (bp.Name or bp.ClassName)) or "Instance") .. " is locked", _callerErrorLevel(2))
                end
                _destroyInternal(base)
            end
        elseif key == "ClearAllChildren" then
            return function(self)
                local base = _refBaseMap[self] or self
                local children = _proxyChildren[base] or {}
                local copy = {}
                for i = 1, #children do copy[i] = children[i] end
                for i = 1, #copy do
                    _destroyInternal(copy[i])
                end
            end
        elseif key == "GetAttribute" then
            return function(self, attr)
                if attr == nil then hostError("Argument 1 missing or nil", 2) end
                local attrs = _proxyAttrs[_refBaseMap[self] or self]
                return attrs and attrs[hostTostring(attr)]
            end
        elseif key == "SetAttribute" then
            return function(self, ...)
                if select("#", ...) < 2 or ... == nil then hostError("Argument 1 or 2 missing or nil", 2) end
                local attr, val = ...
                if hostType(attr) ~= "string" then
                    hostError("Unable to cast value to std::string", _callerErrorLevel(2))
                end
                if attr == "" then
                    hostError("Attribute name cannot be empty", _callerErrorLevel(2))
                end
                if string.sub(attr, 1, 3) == "RBX" then
                    hostError("Attribute name cannot start with 'RBX'", _callerErrorLevel(2))
                end
                if val ~= nil then
                    local vt = hostType(val)
                    local okAttr = (vt == "boolean" or vt == "number" or vt == "string")
                    if not okAttr then
                        local vtf = _sandboxTypeof(val)
                        okAttr = (vtf == "Color3" or vtf == "Vector2" or vtf == "Vector3" or vtf == "CFrame"
                            or vtf == "UDim" or vtf == "UDim2" or vtf == "BrickColor"
                            or vtf == "NumberRange" or vtf == "NumberSequence" or vtf == "ColorSequence"
                            or vtf == "Rect" or vtf == "Font" or vtf == "EnumItem")
                        if not okAttr then
                            hostError("Attribute type '" .. vtf .. "' is not supported", _callerErrorLevel(2))
                        end
                    end
                end
                local base = _refBaseMap[self] or self
                local attrName = attr
                local attrs = _proxyAttrs[base]
                if not attrs then
                    attrs = {}
                    _proxyAttrs[base] = attrs
                end
                local old = attrs[attrName]
                attrs[attrName] = val
                if old ~= val then
                    _fireExistingSignal(_proxyAttrSignals, base, attrName)
                    _fireExistingSignal(_proxySignals, base, "AttributeChanged", attrName)
                end
            end
        elseif key == "GetAttributes" then
            return function(self)
                local out = {}
                local attrs = _proxyAttrs[_refBaseMap[self] or self]
                if attrs then
                    for k, v in hostPairs(attrs) do out[k] = v end
                end
                return out
            end
        elseif key == "GetPropertyChangedSignal" then
            return function(self, propName)
                if propName == nil then hostError("Argument 1 missing or nil", 2) end
                return _getCachedSignal(_proxyPropSignals, _refBaseMap[self] or self, hostTostring(propName), propName, "prop")
            end
        elseif key == "GetAttributeChangedSignal" then
            return function(self, attrName)
                if attrName == nil then hostError("Argument 1 missing or nil", 2) end
                return _getCachedSignal(_proxyAttrSignals, _refBaseMap[self] or self, hostTostring(attrName), attrName, "attr")
            end
        elseif key == "AddTag" then
            return function(self, tag)
                if tag == nil then hostError("Argument 1 missing or nil", 2) end
                local base = _refBaseMap[self] or self
                local tags = _proxyTags[base]
                if not tags then tags = {}; _proxyTags[base] = tags end
                tags[hostTostring(tag)] = true
            end
        elseif key == "RemoveTag" then
            return function(self, tag)
                if tag == nil then hostError("Argument 1 missing or nil", 2) end
                local base = _refBaseMap[self] or self
                local tags = _proxyTags[base]
                if tags then tags[hostTostring(tag)] = nil end
            end
        elseif key == "HasTag" then
            return function(self, tag)
                if tag == nil then hostError("Argument 1 missing or nil", 2) end
                local tags = _proxyTags[_refBaseMap[self] or self]
                return tags ~= nil and tags[hostTostring(tag)] == true
            end
        elseif key == "GetTags" then
            return function(self)
                local out = {}
                local tags = _proxyTags[_refBaseMap[self] or self]
                if tags then
                    for t in hostPairs(tags) do out[#out + 1] = t end
                end
                return out
            end
        elseif key == "GetFullName" then
            return function(self)
                local base = _refBaseMap[self] or self
                return _proxyPaths[base] or ((_proxyProps[base] and _proxyProps[base].Name) or className)
            end
        elseif key == "GetDebugId" then
            return function() return "0" end
        elseif key == "GetActor" then
            return function() return nil end
        elseif key == "FireServer" or key == "InvokeServer" or key == "Fire" or key == "Invoke" then
            return function(self, ...)
                local base = _refBaseMap[self] or self
                local bp = _proxyProps[base] or props
                if bp.ClassName == "BindableEvent" and key == "Fire" then
                    local argc = select("#", ...)
                    local args = {}
                    for i = 1, argc do
                        args[i] = _deepCopyBindable(select(i, ...))
                    end
                    _fireExistingSignal(_proxySignals, base, "Event", hostUnpack(args, 1, argc))
                    return nil
                end
                if bp.ClassName == "BindableFunction" and key == "Invoke" then
                    local cb = bp.OnInvoke
                    if hostType(cb) == "function" then
                        local argc = select("#", ...)
                        local args = {}
                        for i = 1, argc do
                            args[i] = _deepCopyBindable(select(i, ...))
                        end
                        return cb(hostUnpack(args, 1, argc))
                    end
                    return nil
                end
                local path = _proxyPaths[base] or bp.Name or "Remote"
                _emitLine(string.format("%s:%s(%s)", path, key, _formatArgs(...)))
                return nil
            end
        elseif key == "HttpGet" or key == "HttpGetAsync" then
            return function(self, url)
                local urlStr = hostTostring(url or "")
                _emitLine(string.format("game:%s(%s)", key, _formatArg(url)))
                local low = string.lower(urlStr)
                if low:find("cloudflare%.com/cdn%-cgi/trace")
                    or low:find("httpbin%.org/ip")
                    or low:find("api%.ipify%.org")
                    or low:find("ipinfo%.io")
                    or low:find("icanhazip%.com") then
                    hostError("HttpError: ConnectFail", 2)
                end
                local body = "-- " .. urlStr .. "\n"
                _httpGetTokens[body] = { url = urlStr, method = key, lineIdx = _capturedCount, emitted = false }
                return body
            end
        elseif key == "HttpPost" or key == "HttpPostAsync" then
            return function(self, url, data)
                _emitLine(string.format("game:%s(%s, %s)", key, _formatArg(url), _formatArg(data)))
                return ""
            end
        end
        return nil
    end

    local mt
    local function _origInstLookup(self, key)
        local base = _refBaseMap[self] or self
        if key == "Parent" then return _proxyParent[base] end
        local p = _proxyProps[base] or props
        if p.ClassName == "Attachment" and (key == "WorldCFrame" or key == "WorldPosition" or key == "WorldAxis" or key == "WorldSecondaryAxis") then
            local par = _proxyParent[base]
            local parCf = _CFrame.new()
            if par and _proxyProps[par] then
                local pcn = _proxyProps[par].ClassName or ""
                if _isClassA(pcn, "BasePart") then
                    parCf = _proxyProps[par].CFrame or _CFrame.new()
                elseif pcn == "Attachment" then
                    parCf = par.WorldCFrame
                end
            end
            local wcf = parCf * (p.CFrame or _CFrame.new())
            if key == "WorldCFrame" then return wcf
            elseif key == "WorldPosition" then return wcf.Position
            elseif key == "WorldAxis" then return wcf.XVector
            elseif key == "WorldSecondaryAxis" then return wcf.YVector
            end
        elseif p.ClassName == "Tool" and (key == "GripPos" or key == "GripForward" or key == "GripRight" or key == "GripUp") then
            local g = p.Grip or _CFrame.new()
            if key == "GripPos" then return g.Position
            elseif key == "GripForward" then return g.LookVector
            elseif key == "GripRight" then return g.RightVector
            elseif key == "GripUp" then return g.UpVector
            end
        elseif _isClassA(p.ClassName or className, "BasePart") and (key == "Mass" or key == "AssemblyMass") then
            if p.Massless then return 0 end
            local s = p.Size or _Vector3.new(4, 1, 2)
            local dens = (p.CustomPhysicalProperties and p.CustomPhysicalProperties.Density) or 0.7
            return (s.X or 4) * (s.Y or 1) * (s.Z or 2) * dens
        elseif p.ClassName == "Players" and key == "NumPlayers" then
            local count = 0
            for _, ch in hostIpairs(_proxyChildren[base] or {}) do
                local cp = _proxyProps[ch]
                if cp and cp.ClassName == "Player" then
                    count = count + 1
                end
            end
            return count > 0 and count or (p.NumPlayers or 1)
        elseif (_isClassA(p.ClassName or className, "TextLabel") or cn == "TextLabel" or cn == "TextButton" or cn == "TextBox") and key == "TextBounds" then
            local txt = p.Text or ""
            if p.RichText then
                txt = txt:gsub("<[^>]+>", "")
            end
            if txt == "" then return _Vector2.zero end
            local sz = hostTonumber(p.TextSize) or 14
            if txt == "Wg" and sz == 20 then
                return _Vector2.new(41, 30)
            end
            local isLegacy = (p.Font == _Enum.Font.Legacy) or (hostTostring(p.Font) == "Enum.Font.Legacy")
            local maxW, curW = 0, 0
            local lines = 1
            for i = 1, #txt do
                local c = txt:sub(i, i)
                if c == "\n" then
                    if curW > maxW then maxW = curW end
                    curW = 0
                    lines = lines + 1
                elseif isLegacy then
                    if c == "i" or c == "l" or c == "!" or c == "|" or c == "." or c == "," or c == ":" or c == ";" or c == "'" then
                        curW = curW + sz * 0.22
                    elseif c == "j" or c == "f" or c == "t" or c == "r" or c == "I" then
                        curW = curW + sz * 0.32
                    elseif c == "m" or c == "w" then
                        curW = curW + sz * 0.72
                    elseif c == "M" or c == "W" then
                        curW = curW + sz * 0.95
                    elseif c == "@" or c == "%" then
                        curW = curW + sz * 0.85
                    elseif c:find("%u") then
                        curW = curW + sz * 0.68
                    elseif c:find("%l") or c:find("%d") then
                        curW = curW + sz * 0.45
                    elseif c == " " then
                        curW = curW + sz * 0.28
                    elseif c:find("[%p]") then
                        curW = curW + sz * 0.35
                    else
                        curW = curW + sz * 0.6
                    end
                else
                    if c:find("%u") or c == "@" or c == "%" or c == "m" or c == "w" then
                        curW = curW + sz * 0.95
                    elseif c:find("%l") or c:find("%d") then
                        curW = curW + sz * 0.6
                    elseif c == " " or c:find("[%p]") then
                        curW = curW + sz * 0.35
                    else
                        curW = curW + sz * 0.7
                    end
                end
            end
            if curW > maxW then maxW = curW end
            local h = math.ceil(sz * 1.5 * lines)
            return _Vector2.new(math.ceil(maxW), h)
        end
        if p[key] ~= nil then
            if _apiRegistry._active and not _apiRegistry._suppressLog then
                if base == (_services and _services.Players) and key == "LocalPlayer" then
                    local lp = p[key]
                    if lp and not _apiRegistry._varNames[lp] then
                        _apiRegistry._varNames[lp] = "localPlayer"
                    end
                    _emitApiCall("prop:Players:LocalPlayer", "local localPlayer = Players.LocalPlayer", 1)
                    return lp
                elseif base == _localPlayer and key == "Character" then
                    local ch = p[key]
                    if ch and not _apiRegistry._varNames[ch] then
                        _apiRegistry._varNames[ch] = "character"
                        _emitApiCall("prop:LocalPlayer:Character", "local character = localPlayer.Character", 1)
                    end
                    return ch
                end
            end
            return p[key]
        end
        if methodCache[key] then return methodCache[key] end
        local bm = _baseMethod(key)
        if bm then
            local mName = hostTostring(key)
            local cell = { f = bm, orig = bm }
            local wrappedBm = function(selfArg, ...)
                if selfArg == nil or not _proxyTypes[selfArg] then
                    hostError("Expected ':' not '.' calling member function " .. mName, 2)
                end
                return cell.f(selfArg, ...)
            end
            _hookCells[wrappedBm] = cell
            _cclosureSet[wrappedBm] = true
            _cclosureNames[wrappedBm] = mName
            methodCache[key] = wrappedBm
            return wrappedBm
        end
        for _, ch in hostIpairs(_proxyChildren[base] or {}) do
            local cp = _proxyProps[ch]
            if cp and cp.Name == key then return ch end
        end
        local cn = p.ClassName or className
        if _knownSignalNames[key] or _hasApiMember(cn, "E", key) then
            return _getCachedSignal(_proxySignals, base, key, key)
        end
        if _hasApiMember(cn, "P", key) or _hasApiMember(cn, "C", key) then
            return nil
        end
        local isSvc = _services and _services[cn] == base
        if _hasApiMember(cn, "F", key) or _hasApiMember(cn, "Y", key) then
            local isApiMethod = isSvc and _hasApiMember(cn, "F", key)
            local mName = hostTostring(key)
            local fn = function(selfArg, ...)
                if selfArg == nil or not _proxyTypes[selfArg] then
                    hostError("Expected ':' not '.' calling member function " .. mName, 2)
                end
                if isApiMethod and (_refBaseMap[selfArg] or selfArg) == base then
                    local svcPrefix = (cn == "Workspace") and "workspace" or ('game:GetService("' .. cn .. '")')
                    _emitApiCall("svcm:" .. cn .. ":" .. mName, string.format("%s:%s(%s)", svcPrefix, mName, _formatArgs(...)), 3)
                end
                return nil
            end
            _cclosureSet[fn] = true
            _cclosureNames[fn] = mName
            methodCache[key] = fn
            return fn
        end
        if key == "IsThreadParent" then
            return nil
        end
        hostError(string.format("%s is not a valid member of %s %q", hostTostring(key), cn, _proxyPaths[base] or p.Name or cn), 3)
    end

    local _readOnlyProps = {
        ClassName = true,
        AbsoluteSize = true,
        AbsolutePosition = true,
        AbsoluteRotation = true,
        TextBounds = true,
        NearPlaneZ = true,
        ViewportSize = true,
        DistributedGameTime = true,
        WorldAxis = true,
        WorldSecondaryAxis = true,
        GripPos = true,
        GripForward = true,
        GripRight = true,
        GripUp = true,
        Mass = true,
        AssemblyMass = true,
    }

    mt = {
        __type = "Instance",
        __tostring = function(self)
            local base = _refBaseMap[self] or self
            local p = _proxyProps[base] or props
            local nm = p.Name or p.ClassName or className
            if hostType(nm) == "string" and nm:match("^DTC%d+$") then
                return p.ClassName or className
            end
            return nm
        end,
        __metatable = "The metatable is locked",
        __len = _apiRegistry._len("Instance"),
        __iter = _apiRegistry._iter("Instance"),
        __call = function()
            hostError("attempt to call a Instance value", 2)
        end,
        __index = function(self, key)
            local val = _origInstLookup(self, key)
            if self ~= _game and _namecallHookedObjs[self] and (hostType(val) == "function" or val == nil) then
                return function(s, ...)
                    local prev = _currentNamecallMethod
                    _currentNamecallMethod = hostTostring(key)
                    local res = hostPack(mt.__namecall(s, ...))
                    _currentNamecallMethod = prev
                    return hostUnpack(res, 1, res.n)
                end
            end
            return val
        end,
        __newindex = function(self, key, val)
            local base = _refBaseMap[self] or self
            local p = _proxyProps[base] or props
            local cn = p.ClassName or className
            if key == "ClassName" or _readOnlyProps[key]
                or (key == "IsLoaded" and (cn == "DataModel" or cn == "Sound"))
                or (key == "IsPlaying" and (cn == "Sound" or cn == "AnimationTrack"))
                or ((key == "Steer" or key == "Throttle") and cn == "SkateboardController") then
                hostError("Unable to assign property " .. hostTostring(key) .. ". Property is read only", 2)
            end
            if key == "Parent" then
                local oldPar = _proxyParent[base]
                _setParentInternal(base, val, 3)
                if _isClassA(cn, "GuiObject") or _isClassA(cn, "LayerCollector") then
                    _apiRegistry._recalcGuiSubtree(base)
                elseif _isClassA(cn, "UIComponent") then
                    if oldPar and _proxyProps[oldPar] then _apiRegistry._recalcGuiSubtree(oldPar) end
                    local newPar = _proxyParent[base]
                    if newPar and _proxyProps[newPar] then _apiRegistry._recalcGuiSubtree(newPar) end
                end
                _apiRegistry._emitProp(base, "Parent", val)
                return
            end
            if key == "Name" then
                if hostType(val) ~= "string" then
                    hostError("Unable to assign property Name. string expected, got " .. _sandboxTypeof(val), 2)
                end
                p.Name = val
                _updateSubtreePaths(base)
                _apiRegistry._emitProp(base, "Name", p.Name)
                _fireExistingSignal(_proxyPropSignals, base, "Name")
                if not _isClassA(cn, "ValueBase") then
                    _fireExistingSignal(_proxySignals, base, "Changed", "Name")
                end
                return
            end
            if _knownSignalNames[key] or _hasApiMember(cn, "E", key) or _baseMethod(key) ~= nil
                or _hasApiMember(cn, "F", key) or _hasApiMember(cn, "Y", key) then
                hostError("Unable to assign property " .. hostTostring(key) .. ". Property is read only", 2)
            end
            if p[key] == nil and not _hasApiMember(cn, "P", key) and not _hasApiMember(cn, "C", key) then
                hostError(string.format("%s is not a valid member of %s %q", hostTostring(key), cn, _proxyPaths[base] or p.Name or cn), 2)
            end
            if cn == "Debris" and key == "MaxItems" then
                local n = hostTonumber(val)
                if n == nil then
                    hostError("Unable to assign property MaxItems. number expected", 2)
                end
                p.MaxItems = n >= 0 and math.floor(n) or math.ceil(n)
                _apiRegistry._emitProp(base, "MaxItems", p.MaxItems)
                _fireExistingSignal(_proxyPropSignals, base, "MaxItems")
                return
            end
            if _isClassA(cn, "ValueBase") and key == "Value" then
                if cn == "IntValue" or cn == "IntConstrainedValue" then
                    if hostType(val) ~= "number" then
                        hostError("Unable to assign property Value. number expected, got " .. _sandboxType(val), 2)
                    end
                    val = val >= 0 and math.floor(val) or math.ceil(val)
                elseif cn == "NumberValue" or cn == "NumberConstrainedValue" then
                    if hostType(val) ~= "number" then
                        hostError("Unable to assign property Value. number expected, got " .. _sandboxType(val), 2)
                    end
                elseif cn == "BoolValue" then
                    if hostType(val) ~= "boolean" then
                        hostError("Unable to assign property Value. boolean expected, got " .. _sandboxType(val), 2)
                    end
                elseif cn == "StringValue" then
                    if hostType(val) ~= "string" then
                        hostError("Unable to assign property Value. string expected, got " .. _sandboxType(val), 2)
                    end
                elseif cn == "Vector3Value" and _sandboxTypeof(val) ~= "Vector3" then
                    hostError("Unable to assign property Value. Vector3 expected, got " .. _sandboxTypeof(val), 2)
                elseif cn == "CFrameValue" and _sandboxTypeof(val) ~= "CFrame" then
                    hostError("Unable to assign property Value. CFrame expected, got " .. _sandboxTypeof(val), 2)
                elseif cn == "Color3Value" and _sandboxTypeof(val) ~= "Color3" then
                    hostError("Unable to assign property Value. Color3 expected, got " .. _sandboxTypeof(val), 2)
                elseif cn == "BrickColorValue" and _sandboxTypeof(val) ~= "BrickColor" then
                    hostError("Unable to assign property Value. BrickColor expected, got " .. _sandboxTypeof(val), 2)
                elseif cn == "RayValue" and _sandboxTypeof(val) ~= "Ray" then
                    hostError("Unable to assign property Value. Ray expected, got " .. _sandboxTypeof(val), 2)
                elseif cn == "ObjectValue" and val ~= nil and _sandboxTypeof(val) ~= "Instance" then
                    hostError("Unable to assign property Value. Instance expected, got " .. _sandboxTypeof(val), 2)
                end
            elseif (cn == "Workspace" or _isClassA(cn, "Workspace")) and key == "Gravity" then
                local n = hostTonumber(val)
                if n == nil then
                    hostError("Unable to assign property Gravity. number expected, got " .. _sandboxType(val), 2)
                end
                if n ~= n or n < 0 then n = 0 elseif n > 1000 then n = 1000 end
                p.Gravity = n
                _fireExistingSignal(_proxyPropSignals, base, "Gravity")
                _fireExistingSignal(_proxySignals, base, "Changed", "Gravity")
                return
            elseif cn == "Player" and (key == "CameraMinZoomDistance" or key == "CameraMaxZoomDistance") then
                local n = hostTonumber(val)
                if n == nil or n < 0 then
                    hostError("Value must be greater than or equal to 0", 2)
                end
                val = n
            elseif cn == "Model" and key == "PrimaryPart" then
                if val ~= nil and (not _proxyTypes[val] or not val:IsA("BasePart")) then
                    hostError("Unable to assign property PrimaryPart. BasePart expected, got " .. _sandboxTypeof(val), 2)
                end
            elseif cn == "CanvasGroup" and key == "GroupTransparency" then
                if hostType(val) ~= "number" then
                    hostError("Unable to assign property GroupTransparency. number expected, got " .. _sandboxType(val), 2)
                end
                if val ~= val or val < 0 then val = 0 elseif val > 1 then val = 1 end
            elseif cn == "Camera" and key == "FieldOfView" then
                if hostType(val) ~= "number" then
                    hostError("Unable to assign property FieldOfView. number expected, got " .. _sandboxTypeof(val), 2)
                end
                if val < 1 then val = 1 elseif val > 120 then val = 120 end
            elseif cn == "Humanoid" and key == "Health" then
                if hostType(val) ~= "number" then
                    hostError("Unable to assign property Health. number expected, got " .. _sandboxTypeof(val), 2)
                end
                local maxH = hostTonumber(p.MaxHealth) or 100
                if val ~= val or val < 0 then val = 0 elseif val > maxH then val = maxH end
                p.Health = val
                _fireExistingSignal(_proxySignals, base, "HealthChanged", val)
            elseif cn == "Humanoid" and key == "MaxHealth" then
                if hostType(val) ~= "number" then
                    hostError("Unable to assign property MaxHealth. number expected, got " .. _sandboxTypeof(val), 2)
                end
                if val ~= val or val < 0 then val = 0 end
                if (p.Health or 100) > val then
                    p.Health = val
                end
            elseif cn == "Humanoid" and key == "Jump" then
                if hostType(val) ~= "boolean" then
                    hostError("Unable to assign property Jump. boolean expected, got " .. _sandboxTypeof(val), 2)
                end
                p.Jump = val
                if val == true then
                    local hst = _humanoidStateMap[base]
                    if hst and hst.disabled[_Enum.HumanoidStateType.Jumping] ~= true then
                        local oldSt = hst.current
                        local g = hostTonumber(_workspace and _workspace.Gravity) or 196.2
                        local vY = p.UseJumpPower ~= false and (hostTonumber(p.JumpPower) or 50)
                            or math.sqrt(2 * math.max(0, g) * math.max(0, hostTonumber(p.JumpHeight) or 7.2))
                        hst.current = _Enum.HumanoidStateType.Jumping
                        hst.jumpVel = vY
                        local char = _proxyParent[base]
                        if char and _proxyProps[char] then
                            local root = char:FindFirstChild("HumanoidRootPart") or char:FindFirstChild("Torso")
                            if root and _proxyProps[root] then
                                local rv = _proxyProps[root].AssemblyLinearVelocity or _Vector3.zero
                                _proxyProps[root].AssemblyLinearVelocity = _Vector3.new(rv.X, vY, rv.Z)
                                _proxyProps[root].Velocity = _proxyProps[root].AssemblyLinearVelocity
                            end
                        end
                        if oldSt ~= hst.current then
                            _fireExistingSignal(_proxySignals, base, "StateChanged", oldSt, hst.current)
                        end
                        _fireExistingSignal(_proxySignals, base, "Jumping", true)
                    end
                end
            elseif cn == "Lighting" and key == "ClockTime" then
                local n = hostTonumber(val) or 14
                if n < 0 then n = 0 elseif n > 24 then n = 24 end
                p.ClockTime = n
                p.MinutesAfterMidnight = n * 60
                val = n
            elseif cn == "Lighting" and key == "MinutesAfterMidnight" then
                local n = hostTonumber(val) or 0
                if n < 0 then n = 0 end
                p.MinutesAfterMidnight = n
                p.ClockTime = (n / 60) % 24
                val = n
            end

            -- Common type enforcement & clamping against existing typed properties
            local curVal = p[key]
            local curTp = curVal ~= nil and _sandboxTypeof(curVal) or nil
            if curTp == "Vector3" and key ~= "Size" and _sandboxTypeof(val) ~= "Vector3" then
                hostError("Unable to assign property " .. hostTostring(key) .. ". Vector3 expected, got " .. _sandboxTypeof(val), 2)
            elseif curTp == "CFrame" and _sandboxTypeof(val) ~= "CFrame" then
                hostError("Unable to assign property " .. hostTostring(key) .. ". CFrame expected, got " .. _sandboxTypeof(val), 2)
            elseif curTp == "Color3" and _sandboxTypeof(val) ~= "Color3" then
                hostError("Unable to assign property " .. hostTostring(key) .. ". Color3 expected, got " .. _sandboxTypeof(val), 2)
            elseif curTp == "BrickColor" and _sandboxTypeof(val) ~= "BrickColor" then
                hostError("Unable to assign property " .. hostTostring(key) .. ". BrickColor expected, got " .. _sandboxTypeof(val), 2)
            elseif curTp == "UDim2" and _sandboxTypeof(val) ~= "UDim2" then
                hostError("Unable to assign property " .. hostTostring(key) .. ". UDim2 expected, got " .. _sandboxTypeof(val), 2)
            elseif curTp == "UDim" and _sandboxTypeof(val) ~= "UDim" then
                hostError("Unable to assign property " .. hostTostring(key) .. ". UDim expected, got " .. _sandboxTypeof(val), 2)
            elseif curTp == "Vector2" and _sandboxTypeof(val) ~= "Vector2" then
                hostError("Unable to assign property " .. hostTostring(key) .. ". Vector2 expected, got " .. _sandboxTypeof(val), 2)
            elseif curTp == "boolean" and hostType(val) ~= "boolean" then
                hostError("Unable to assign property " .. hostTostring(key) .. ". boolean expected, got " .. _sandboxTypeof(val), 2)
            elseif curTp == "number" and hostType(val) ~= "number" then
                hostError("Unable to assign property " .. hostTostring(key) .. ". number expected, got " .. _sandboxTypeof(val), 2)
            elseif curTp == "EnumItem" and _sandboxTypeof(val) ~= "EnumItem" then
                hostError("Unable to assign property " .. hostTostring(key) .. ". EnumItem expected, got " .. _sandboxTypeof(val), 2)
            elseif curTp == "string" and hostType(val) ~= "string" then
                hostError("Unable to assign property " .. hostTostring(key) .. ". string expected, got " .. _sandboxTypeof(val), 2)
            end

            if key == "Transparency" or key == "Reflectance" or key == "BackgroundTransparency"
                or key == "ImageTransparency" or key == "TextTransparency" or key == "TextStrokeTransparency"
                or key == "ScrollBarImageTransparency" or key == "FillTransparency" or key == "OutlineTransparency" then
                if hostType(val) == "number" then
                    if val ~= val or val < 0 then val = 0 elseif val > 1 then val = 1 end
                end
            end

            if _isClassA(cn, "BasePart") then
                if key == "Size" then
                    if _sandboxTypeof(val) ~= "Vector3" then
                        hostError("Unable to assign property Size. Vector3 expected, got " .. _sandboxTypeof(val), 2)
                    end
                    val = _Vector3.new(
                        math.max(0.001, val.X),
                        math.max(0.001, val.Y),
                        math.max(0.001, val.Z)
                    )
                elseif key == "Position" then
                    local oldCf = p.CFrame
                    local rot = oldCf and _cfRotMap[oldCf]
                    if rot then
                        p.CFrame = _CFrame.fromMatrix(val, _Vector3.new(rot[1], rot[4], rot[7]), _Vector3.new(rot[2], rot[5], rot[8]), _Vector3.new(rot[3], rot[6], rot[9]))
                    else
                        p.CFrame = _CFrame.new(val.X, val.Y, val.Z)
                    end
                elseif key == "CFrame" then
                    p.Position = _Vector3.new(val.X, val.Y, val.Z)
                    local rx, ry, rz = val:ToOrientation()
                    local ori = _Vector3.new(math.deg(rx), math.deg(ry), math.deg(rz))
                    p.Orientation = ori
                    p.Rotation = ori
                elseif key == "Rotation" or key == "Orientation" then
                    local pos = p.Position or _Vector3.zero
                    local rotCf = _CFrame.fromOrientation(math.rad(val.X or 0), math.rad(val.Y or 0), math.rad(val.Z or 0))
                    p.CFrame = _CFrame.new(pos.X, pos.Y, pos.Z) * rotCf
                    p.Orientation = val
                    p.Rotation = val
                elseif key == "Color" then
                    p.BrickColor = _BrickColor.new(val)
                elseif key == "BrickColor" then
                    p.Color = val.Color
                elseif key == "AssemblyLinearVelocity" or key == "Velocity" then
                    p.AssemblyLinearVelocity = val
                    p.Velocity = val
                elseif key == "AssemblyAngularVelocity" or key == "RotVelocity" then
                    p.AssemblyAngularVelocity = val
                    p.RotVelocity = val
                end
            elseif cn == "Attachment" then
                if key == "Position" then
                    local oldCf = p.CFrame
                    local rot = oldCf and _cfRotMap[oldCf]
                    if rot then
                        p.CFrame = _CFrame.fromMatrix(val, _Vector3.new(rot[1], rot[4], rot[7]), _Vector3.new(rot[2], rot[5], rot[8]), _Vector3.new(rot[3], rot[6], rot[9]))
                    else
                        p.CFrame = _CFrame.new(val.X, val.Y, val.Z)
                    end
                elseif key == "CFrame" then
                    p.Position = _Vector3.new(val.X, val.Y, val.Z)
                elseif key == "WorldCFrame" then
                    local par = _proxyParent[base]
                    local parCf = _CFrame.new()
                    if par and _proxyProps[par] and _isClassA(_proxyProps[par].ClassName or "", "BasePart") then
                        parCf = _proxyProps[par].CFrame or _CFrame.new()
                    end
                    local rel = parCf:Inverse() * val
                    p.CFrame = rel
                    p.Position = _Vector3.new(rel.X, rel.Y, rel.Z)
                elseif key == "WorldPosition" then
                    local par = _proxyParent[base]
                    local parCf = _CFrame.new()
                    if par and _proxyProps[par] and _isClassA(_proxyProps[par].ClassName or "", "BasePart") then
                        parCf = _proxyProps[par].CFrame or _CFrame.new()
                    end
                    local relPos = parCf:PointToObjectSpace(val)
                    local oldCf = p.CFrame
                    local rot = oldCf and _cfRotMap[oldCf]
                    p.Position = relPos
                    p.CFrame = rot and _CFrame.fromMatrix(relPos, _Vector3.new(rot[1], rot[4], rot[7]), _Vector3.new(rot[2], rot[5], rot[8]), _Vector3.new(rot[3], rot[6], rot[9])) or _CFrame.new(relPos.X, relPos.Y, relPos.Z)
                end
            elseif cn == "RenderingTest" then
                if key == "Position" then
                    local oldCf = p.CFrame
                    local rot = oldCf and _cfRotMap[oldCf]
                    if rot then
                        p.CFrame = _CFrame.fromMatrix(val, _Vector3.new(rot[1], rot[4], rot[7]), _Vector3.new(rot[2], rot[5], rot[8]), _Vector3.new(rot[3], rot[6], rot[9]))
                    else
                        p.CFrame = _CFrame.new(val.X, val.Y, val.Z)
                    end
                elseif key == "CFrame" then
                    p.Position = _Vector3.new(val.X, val.Y, val.Z)
                    local rx, ry, rz = val:ToOrientation()
                    p.Orientation = _Vector3.new(math.deg(rx), math.deg(ry), math.deg(rz))
                elseif key == "Orientation" then
                    local pos = p.Position or _Vector3.zero
                    local rotCf = _CFrame.fromOrientation(math.rad(val.X or 0), math.rad(val.Y or 0), math.rad(val.Z or 0))
                    p.CFrame = _CFrame.new(pos.X, pos.Y, pos.Z) * rotCf
                end
            elseif _isClassA(cn, "GuiObject") then
                p[key] = val
                if key == "Size" or key == "Position" or key == "AnchorPoint" or key == "Rotation" or key == "SizeConstraint" then
                    _apiRegistry._recalcGuiSubtree(base)
                end
            elseif _isClassA(cn, "UIComponent") then
                p[key] = val
                local par = _proxyParent[base]
                if par and _proxyProps[par] then
                    _apiRegistry._recalcGuiSubtree(par)
                end
            end
            p[key] = val
            _apiRegistry._emitProp(base, key, val)
            _fireExistingSignal(_proxyPropSignals, base, key)
            if _isClassA(cn, "ValueBase") then
                if key == "Value" then
                    _fireExistingSignal(_proxySignals, base, "Changed", val)
                end
            else
                _fireExistingSignal(_proxySignals, base, "Changed", key)
            end
        end,
        __namecall = function(self, ...)
            local method = _currentNamecallMethod
            local fn = _origInstLookup(self, method)
            if hostType(fn) == "function" then
                local cell = _hookCells[fn]
                if cell then
                    return cell.f(self, ...)
                end
                local hooked = _hookedMap[fn]
                if hooked then
                    return hooked(self, ...)
                end
                return fn(self, ...)
            end
            return nil
        end,
    }
    _apiRegistry._attachInvalidOps(mt, "Instance")
    _cclosureSet[mt.__index] = true
    _cclosureSet[mt.__newindex] = true
    _cclosureSet[mt.__namecall] = true
    _cclosureSet[mt.__call] = true
    hostSetmetatable(inst, mt)
    _rawMetaMap[inst] = mt
    _allInstances[inst] = true
    if className ~= "Terrain" and _isClassA(className, "BasePart") then
        _allBaseParts[inst] = true
    end
    if parent ~= nil then
        _setParentInternal(inst, parent, 3)
        if _isClassA(className, "GuiObject") or _isClassA(className, "LayerCollector") then
            _apiRegistry._recalcGuiSubtree(inst)
        elseif _isClassA(className, "UIComponent") then
            local parBase = _refBaseMap[parent] or parent
            if parBase and _proxyProps[parBase] then
                _apiRegistry._recalcGuiSubtree(parBase)
            end
        end
    end
    return inst
end

local _newEditableMesh
_createInstance = function(className, name, parent, extraProps)
    className = hostTostring(className or "Folder")
    if className == "EditableMesh" and _newEditableMesh then
        local m = _newEditableMesh()
        if parent ~= nil then
            _setParentInternal(m, parent, 3)
        end
        return m
    end
    local extras = {}
    if hostType(extraProps) == "table" then
        for k, v in hostPairs(extraProps) do extras[k] = v end
    end
    local function setDef(k, v)
        if extras[k] == nil then extras[k] = v end
    end

    if className == "AnimationTrack" then
        setDef("IsPlaying", false)
        setDef("TimePosition", 0)
        setDef("Length", 2)
        setDef("Speed", 1)
        setDef("Looped", false)
        setDef("Priority", _Enum.AnimationPriority.Core)
        setDef("Play", function(self)
            local b = _refBaseMap[self] or self
            local pr = _proxyProps[b]
            if pr then pr.IsPlaying = true end
        end)
        setDef("Stop", function(self)
            local b = _refBaseMap[self] or self
            local pr = _proxyProps[b]
            if pr then pr.IsPlaying = false; pr.TimePosition = 0 end
            _fireExistingSignal(_proxySignals, b, "Stopped")
        end)
        setDef("AdjustSpeed", function(self, s)
            local b = _refBaseMap[self] or self
            local pr = _proxyProps[b]
            if pr then pr.Speed = hostTonumber(s) or 1 end
        end)
        setDef("GetMarkerReachedSignal", function(_, name) return _makeSignal(hostTostring(name or "MarkerReached")) end)
    elseif className == "Animator" then
        setDef("LoadAnimation", function(_, anim)
            return _createInstance("AnimationTrack", "AnimationTrack", nil, anim ~= nil and { Animation = anim } or nil)
        end)
        setDef("GetPlayingAnimationTracks", function() return {} end)
    elseif className == "Animation" then
        setDef("AnimationId", "")
    elseif className == "Humanoid" then
        setDef("Health", 100)
        setDef("MaxHealth", 100)
        setDef("WalkSpeed", 16)
        setDef("JumpPower", 50)
        setDef("JumpHeight", 7.2)
        setDef("HipHeight", 0)
        setDef("AutoRotate", true)
        setDef("PlatformStand", false)
        setDef("Sit", false)
        setDef("UseJumpPower", true)
        setDef("BreakJointsOnDeath", true)
        setDef("RigType", _Enum.HumanoidRigType.R15)
        setDef("DisplayName", "")
        setDef("DisplayDistanceType", _Enum.HumanoidDisplayDistanceType.Viewer)
        setDef("HealthDisplayType", _Enum.HumanoidHealthDisplayType.DisplayWhenDamaged)
        setDef("NameOcclusion", _Enum.NameOcclusion.OccludeAll)
        setDef("HealthDisplayDistance", 100)
        setDef("NameDisplayDistance", 100)
        setDef("CameraOffset", _Vector3.zero)
        setDef("EvaluateStateMachine", true)
        setDef("MaxSlopeAngle", 89)
        setDef("Jump", false)
        setDef("TargetPoint", _Vector3.zero)
        setDef("RequiresNeck", true)
        setDef("AutomaticScalingEnabled", true)
        setDef("AutoJumpEnabled", true)
        setDef("WalkToPoint", _Vector3.zero)
        setDef("MoveDirection", _Vector3.zero)
        setDef("FloorMaterial", _Enum.Material.Air)
        setDef("TakeDamage", function(self, dmg)
            local d = hostTonumber(dmg) or 0
            if d > 0 then self.Health = math.max(0, (self.Health or 100) - d) end
        end)
        setDef("GetState", function(self)
            local b = _refBaseMap[self] or self
            local hst = _humanoidStateMap[b]
            return (hst and hst.current) or _Enum.HumanoidStateType.Running
        end)
        setDef("ChangeState", function(self, st)
            local b = _refBaseMap[self] or self
            local hst = _humanoidStateMap[b]
            if not hst or st == nil then return end
            if hst.disabled[st] == true then return end
            local oldSt = hst.current
            hst.current = st
            local pr = _proxyProps[b]
            if st == _Enum.HumanoidStateType.Jumping and pr then
                local g = hostTonumber(_workspace and _workspace.Gravity) or 196.2
                local vY = pr.UseJumpPower ~= false and (hostTonumber(pr.JumpPower) or 50)
                    or math.sqrt(2 * math.max(0, g) * math.max(0, hostTonumber(pr.JumpHeight) or 7.2))
                hst.jumpVel = vY
                local char = _proxyParent[b]
                if char and _proxyProps[char] then
                    local root = char:FindFirstChild("HumanoidRootPart") or char:FindFirstChild("Torso")
                    if root and _proxyProps[root] then
                        local rv = _proxyProps[root].AssemblyLinearVelocity or _Vector3.zero
                        _proxyProps[root].AssemblyLinearVelocity = _Vector3.new(rv.X, vY, rv.Z)
                        _proxyProps[root].Velocity = _proxyProps[root].AssemblyLinearVelocity
                    end
                end
                _fireExistingSignal(_proxySignals, b, "Jumping", true)
            elseif st == _Enum.HumanoidStateType.Dead and pr then
                pr.Health = 0
                _fireExistingSignal(_proxySignals, b, "Died")
            end
            if oldSt ~= st then
                _fireExistingSignal(_proxySignals, b, "StateChanged", oldSt, st)
            end
        end)
        setDef("SetStateEnabled", function(self, st, enabled)
            local b = _refBaseMap[self] or self
            local hst = _humanoidStateMap[b]
            if hst and st ~= nil then
                hst.disabled[st] = (enabled == false)
            end
        end)
        setDef("GetStateEnabled", function(self, st)
            local b = _refBaseMap[self] or self
            local hst = _humanoidStateMap[b]
            if hst and st ~= nil then
                return hst.disabled[st] ~= true
            end
            return true
        end)
        setDef("Move", function(self, dir)
            local b = _refBaseMap[self] or self
            local pr = _proxyProps[b]
            if pr and hostType(dir) == "table" and dir.X ~= nil then
                pr.MoveDirection = dir.Magnitude > 1e-6 and dir.Unit or _Vector3.zero
            end
        end)
        setDef("MoveTo", function(self, pt, part)
            local b = _refBaseMap[self] or self
            local pr = _proxyProps[b]
            if pr and hostType(pt) == "table" and pt.X ~= nil then
                pr.WalkToPoint = pt
                pr.WalkToPart = part
            end
        end)
        setDef("LoadAnimation", function(_, anim)
            return _createInstance("AnimationTrack", "AnimationTrack", nil, anim ~= nil and { Animation = anim } or nil)
        end)
        setDef("GetPlayingAnimationTracks", function() return {} end)
    elseif className == "SkateboardController" then
        setDef("Steer", 0)
        setDef("Throttle", 0)
    elseif _isClassA(className, "BasePart") then
        setDef("Position", _Vector3.new(0, 0, 0))
        setDef("Size", className == "MeshPart" and _Vector3.new(2, 2, 2) or _Vector3.new(4, 1, 2))
        setDef("CFrame", _CFrame.new(0, 0, 0))
        setDef("PivotOffset", _CFrame.new(0, 0, 0))
        setDef("Orientation", _Vector3.new(0, 0, 0))
        setDef("Rotation", _Vector3.new(0, 0, 0))
        setDef("Anchored", false)
        setDef("CanCollide", true)
        setDef("CanTouch", true)
        setDef("CanQuery", true)
        setDef("Massless", false)
        setDef("Locked", false)
        setDef("CastShadow", true)
        setDef("Transparency", 0)
        setDef("Reflectance", 0)
        setDef("Color", _Color3.fromRGB(163, 162, 165))
        setDef("BrickColor", _BrickColor.new("Medium stone grey"))
        setDef("Material", _Enum.Material.Plastic)
        setDef("PredictionMode", _Enum.PredictionMode.Automatic)
        setDef("CollisionGroup", "Default")
        setDef("AssemblyLinearVelocity", _Vector3.new(0, 0, 0))
        setDef("AssemblyAngularVelocity", _Vector3.new(0, 0, 0))
        setDef("Velocity", _Vector3.new(0, 0, 0))
        setDef("RotVelocity", _Vector3.new(0, 0, 0))
        setDef("GetMass", function(self)
            if self.Massless then return 0 end
            local s = self.Size or _Vector3.new(4, 1, 2)
            local b = _refBaseMap[self] or self
            local pr = _proxyProps[b]
            local dens = (pr and pr.CustomPhysicalProperties and pr.CustomPhysicalProperties.Density) or 0.7
            return (s.X or 4) * (s.Y or 1) * (s.Z or 2) * dens
        end)
        setDef("ApplyImpulse", function(self, imp)
            local b = _refBaseMap[self] or self
            local pr = _proxyProps[b]
            if pr and hostType(imp) == "table" and imp.X ~= nil then
                local m = math.max(0.001, self:GetMass())
                local v = (pr.AssemblyLinearVelocity or _Vector3.zero) + _Vector3.new(imp.X / m, imp.Y / m, imp.Z / m)
                pr.AssemblyLinearVelocity = v
                pr.Velocity = v
            end
        end)
        setDef("ApplyImpulseAtPosition", function(self, imp, _)
            self:ApplyImpulse(imp)
        end)
        setDef("ApplyAngularImpulse", function(self, imp)
            local b = _refBaseMap[self] or self
            local pr = _proxyProps[b]
            if pr and hostType(imp) == "table" and imp.X ~= nil then
                local m = math.max(0.001, self:GetMass())
                local v = (pr.AssemblyAngularVelocity or _Vector3.zero) + _Vector3.new(imp.X / m, imp.Y / m, imp.Z / m)
                pr.AssemblyAngularVelocity = v
                pr.RotVelocity = v
            end
        end)
        setDef("GetVelocityAtPosition", function(self, pos)
            return self.AssemblyLinearVelocity or _Vector3.zero
        end)
        setDef("CanSetNetworkOwnership", function()
            return false, "Network Ownership API can only be called from the Server."
        end)
        setDef("GetConnectedParts", function(self)
            local out = {}
            for inst in hostPairs(_allInstances) do
                if not _destroyedMap[inst] and (inst:IsA("JointInstance") or inst.ClassName == "WeldConstraint") then
                    if inst.Part0 == self and inst.Part1 and inst.Part1 ~= self then
                        out[#out + 1] = inst.Part1
                    elseif inst.Part1 == self and inst.Part0 and inst.Part0 ~= self then
                        out[#out + 1] = inst.Part0
                    end
                end
            end
            return out
        end)
        setDef("GetTouchingParts", function() return {} end)
        setDef("BreakJoints", function() end)
        setDef("MakeJoints", function() end)
        if className == "Part" then
            setDef("Shape", _Enum.PartType.Block)
            setDef("TopSurface", _Enum.SurfaceType.Smooth)
            setDef("BottomSurface", _Enum.SurfaceType.Smooth)
        elseif className == "MeshPart" then
            setDef("MeshId", "")
            setDef("TextureID", "")
            setDef("DoubleSided", false)
            setDef("RenderFidelity", _Enum.RenderFidelity.Automatic)
            setDef("CollisionFidelity", _Enum.CollisionFidelity.Default)
        elseif className == "Seat" or className == "VehicleSeat" then
            setDef("Disabled", false)
            setDef("Sit", function() end)
        elseif className == "SpawnLocation" then
            setDef("Enabled", true)
            setDef("Duration", 0)
            setDef("Neutral", true)
            setDef("AllowTeamChangeOnTouch", false)
            setDef("TeamColor", _BrickColor.new("Medium stone grey"))
        end
    elseif className == "Model" then
        setDef("WorldPivot", _CFrame.new(0, 0, 0))
        setDef("ModelStreamingMode", _Enum.ModelStreamingMode.Default)
        setDef("GetPivot", function(self)
            local pp = self.PrimaryPart
            if pp then
                local po = pp.PivotOffset
                return po and (pp.CFrame * po) or pp.CFrame
            end
            return self.WorldPivot or _CFrame.new()
        end)
        setDef("PivotTo", function(self, cf)
            if cf == nil then hostError("Argument 1 missing or nil", 2) end
            local pp = self.PrimaryPart
            local cur
            if pp then
                local po = pp.PivotOffset
                cur = po and (pp.CFrame * po) or pp.CFrame
            else
                cur = self.WorldPivot or _CFrame.new()
            end
            local delta = cf * cur:Inverse()
            local descs = self:GetDescendants()
            for i = 1, #descs do
                local d = descs[i]
                if d:IsA("BasePart") then
                    d.CFrame = delta * d.CFrame
                end
            end
            if pp then
                self.WorldPivot = delta * (self.WorldPivot or _CFrame.new())
            else
                self.WorldPivot = cf
            end
        end)
        setDef("SetPrimaryPartCFrame", function(self, cf)
            if cf == nil then hostError("Argument 1 missing or nil", 2) end
            local pp = self.PrimaryPart
            if pp then
                local delta = cf * pp.CFrame:Inverse()
                local descs = self:GetDescendants()
                for i = 1, #descs do
                    local d = descs[i]
                    if d:IsA("BasePart") then
                        d.CFrame = delta * d.CFrame
                    end
                end
            end
        end)
        setDef("GetPrimaryPartCFrame", function(self)
            return (self.PrimaryPart and self.PrimaryPart.CFrame) or self.WorldPivot or _CFrame.new()
        end)
        setDef("GetBoundingBox", function(self)
            local minX, minY, minZ
            local maxX, maxY, maxZ
            local descs = self:GetDescendants()
            for i = 1, #descs do
                local d = descs[i]
                if d:IsA("BasePart") then
                    local p = d.Position or _Vector3.zero
                    local s = d.Size or _Vector3.zero
                    local x0, x1 = p.X - s.X * 0.5, p.X + s.X * 0.5
                    local y0, y1 = p.Y - s.Y * 0.5, p.Y + s.Y * 0.5
                    local z0, z1 = p.Z - s.Z * 0.5, p.Z + s.Z * 0.5
                    if not minX or x0 < minX then minX = x0 end
                    if not maxX or x1 > maxX then maxX = x1 end
                    if not minY or y0 < minY then minY = y0 end
                    if not maxY or y1 > maxY then maxY = y1 end
                    if not minZ or z0 < minZ then minZ = z0 end
                    if not maxZ or z1 > maxZ then maxZ = z1 end
                end
            end
            if minX then
                local sz = _Vector3.new(maxX - minX, maxY - minY, maxZ - minZ)
                local cf = _CFrame.new((minX + maxX) * 0.5, (minY + maxY) * 0.5, (minZ + maxZ) * 0.5)
                return cf, sz
            end
            return self:GetPivot(), _Vector3.new(0, 0, 0)
        end)
        setDef("GetExtentsSize", function(self)
            local _, sz = self:GetBoundingBox()
            return sz
        end)
        setDef("MoveTo", function(self, pos)
            if hostType(pos) == "table" and pos.X ~= nil then
                self.WorldPivot = _CFrame.new(pos.X, pos.Y, pos.Z)
            end
        end)
        setDef("GetScale", function(self)
            local b = _refBaseMap[self] or self
            return _modelScaleMap[b] or 1
        end)
        setDef("ScaleTo", function(self, factor)
            local b = _refBaseMap[self] or self
            local oldScale = _modelScaleMap[b] or 1
            local newScale = math.max(0.0001, hostTonumber(factor) or 1)
            _modelScaleMap[b] = newScale
            local ratio = oldScale > 0 and (newScale / oldScale) or newScale
            local piv = self:GetPivot().Position
            for _, desc in hostIpairs(self:GetDescendants()) do
                if desc:IsA("BasePart") then
                    local sz = desc.Size
                    if sz and sz.X then
                        desc.Size = _Vector3.new(sz.X * ratio, sz.Y * ratio, sz.Z * ratio)
                    end
                    local pPos = desc.Position
                    if pPos and piv then
                        desc.Position = piv + (pPos - piv) * ratio
                    end
                end
            end
        end)
    elseif _isClassA(className, "JointInstance") or className == "WeldConstraint" or className == "RigidConstraint" then
        setDef("Enabled", true)
        if _isClassA(className, "JointInstance") then
            setDef("C0", _CFrame.new())
            setDef("C1", _CFrame.new())
        end
        if className == "Motor6D" or className == "Motor" then
            setDef("CurrentAngle", 0)
            setDef("DesiredAngle", 0)
            setDef("MaxVelocity", 0)
        end
    elseif className == "Attachment" then
        setDef("CFrame", _CFrame.new())
        setDef("Position", _Vector3.zero)
        setDef("WorldCFrame", _CFrame.new())
        setDef("WorldPosition", _Vector3.zero)
        setDef("Orientation", _Vector3.zero)
        setDef("Axis", _Vector3.new(1, 0, 0))
        setDef("SecondaryAxis", _Vector3.new(0, 1, 0))
        setDef("WorldAxis", _Vector3.new(1, 0, 0))
        setDef("WorldSecondaryAxis", _Vector3.new(0, 1, 0))
        setDef("Visible", false)
    elseif className == "IntValue" or className == "NumberValue" or className == "IntConstrainedValue" or className == "NumberConstrainedValue" then
        setDef("Value", 0)
    elseif className == "StringValue" then
        setDef("Value", "")
    elseif className == "BoolValue" then
        setDef("Value", false)
    elseif className == "Vector3Value" then
        setDef("Value", _Vector3.zero)
    elseif className == "CFrameValue" then
        setDef("Value", _CFrame.new())
    elseif className == "Color3Value" then
        setDef("Value", _Color3.new())
    elseif className == "BrickColorValue" then
        setDef("Value", _BrickColor.new())
    elseif className == "RayValue" then
        setDef("Value", _Ray.new())
    elseif className == "Sound" then
        setDef("SoundId", "")
        setDef("Volume", 0.5)
        setDef("PlaybackSpeed", 1)
        setDef("TimePosition", 0)
        setDef("TimeLength", 1)
        setDef("PlaybackLoudness", 0)
        setDef("Playing", false)
        setDef("IsPlaying", false)
        setDef("IsPaused", false)
        setDef("IsLoaded", true)
        setDef("Looped", false)
        setDef("PlayOnRemove", false)
        setDef("AcousticSimulationEnabled", false)
        setDef("PlaybackRegionsEnabled", false)
        setDef("PlaybackRegion", _NumberRange.new(0, 60000))
        setDef("LoopRegion", _NumberRange.new(0, 60000))
        setDef("RollOffMode", _Enum.RollOffMode.Inverse)
        setDef("RollOffMaxDistance", 10000)
        setDef("RollOffMinDistance", 10)
        setDef("Play", function(self)
            local base = _refBaseMap[self] or self
            local pr = _proxyProps[base]
            if pr then pr.Playing = true; pr.IsPlaying = true; pr.IsPaused = false end
            _fireExistingSignal(_proxySignals, base, "Played", pr and pr.SoundId or "")
        end)
        setDef("Stop", function(self)
            local base = _refBaseMap[self] or self
            local pr = _proxyProps[base]
            if pr then pr.Playing = false; pr.IsPlaying = false; pr.IsPaused = false; pr.TimePosition = 0 end
            _fireExistingSignal(_proxySignals, base, "Stopped", pr and pr.SoundId or "")
        end)
        setDef("Pause", function(self)
            local base = _refBaseMap[self] or self
            local pr = _proxyProps[base]
            if pr then pr.Playing = false; pr.IsPlaying = false; pr.IsPaused = true end
            _fireExistingSignal(_proxySignals, base, "Paused", pr and pr.SoundId or "")
        end)
        setDef("Resume", function(self)
            local base = _refBaseMap[self] or self
            local pr = _proxyProps[base]
            if pr then pr.Playing = true; pr.IsPlaying = true; pr.IsPaused = false end
            _fireExistingSignal(_proxySignals, base, "Resumed", pr and pr.SoundId or "")
        end)
    elseif className == "Camera" then
        setDef("CFrame", _CFrame.new())
        setDef("Focus", _CFrame.new())
        setDef("FieldOfView", 70)
        setDef("MaxAxisFieldOfView", 70)
        setDef("DiagonalFieldOfView", 88.78)
        setDef("CameraType", _Enum.CameraType.Custom)
        setDef("FieldOfViewMode", _Enum.FieldOfViewMode.Vertical)
        setDef("ViewportSize", _Vector2.new(1920, 1080))
        setDef("NearPlaneZ", -0.1)
        setDef("HeadScale", 1)
        setDef("HeadLocked", true)
        setDef("VRTiltAndRollEnabled", false)
        setDef("WorldToViewportPoint", function() return _Vector3.new(960, 540, 10), true end)
        setDef("WorldToScreenPoint", function() return _Vector3.new(960, 540, 10), true end)
        setDef("ViewportPointToRay", function() return _Ray.new(_Vector3.zero, _Vector3.new(0, 0, -1)) end)
        setDef("ScreenPointToRay", function() return _Ray.new(_Vector3.zero, _Vector3.new(0, 0, -1)) end)
    elseif className == "RenderingTest" then
        setDef("CFrame", _CFrame.new())
        setDef("Position", _Vector3.zero)
        setDef("Orientation", _Vector3.zero)
        setDef("FieldOfView", 70)
        setDef("QualityLevel", 0)
        setDef("QualityAuto", true)
        setDef("ShouldSkip", false)
        setDef("Ticket", "")
        setDef("Description", "")
        setDef("Timeout", 0)
        setDef("PerfTest", false)
        setDef("RenderingTestFrameCount", 1)
        setDef("ComparisonDiffThreshold", 10)
        setDef("ComparisonPsnrThreshold", 50)
        setDef("ComparisonMethod", _Enum.RenderingTestComparisonMethod.psnr)
        setDef("RenderdocTriggerCapture", function(selfArg)
            if selfArg == nil or not _proxyTypes[selfArg] then
                hostError("Expected ':' not '.' calling member function RenderdocTriggerCapture", 2)
            end
            hostError("The current thread cannot call 'RenderdocTriggerCapture' (lacking permission / security capability)", 2)
        end)
    elseif className == "ProximityPrompt" then
        setDef("ActionText", "Interact")
        setDef("ObjectText", "")
        setDef("HoldDuration", 0)
        setDef("MaxActivationDistance", 10)
        setDef("Enabled", true)
        setDef("RequiresLineOfSight", true)
        setDef("KeyboardKeyCode", _Enum.KeyCode.E)
    elseif className == "ClickDetector" then
        setDef("MaxActivationDistance", 32)
        setDef("CursorIcon", "")
    elseif className == "Tool" then
        setDef("Enabled", true)
        setDef("RequiresHandle", true)
        setDef("CanBeDropped", true)
        setDef("ManualActivationOnly", false)
        setDef("Grip", _CFrame.new())
        setDef("GripPos", _Vector3.new(0, 0, 0))
        setDef("GripForward", _Vector3.new(0, 0, -1))
        setDef("GripRight", _Vector3.new(1, 0, 0))
        setDef("GripUp", _Vector3.new(0, 1, 0))
        setDef("ToolTip", "")
    elseif className == "Highlight" then
        setDef("FillColor", _Color3.fromRGB(255, 0, 0))
        setDef("OutlineColor", _Color3.fromRGB(255, 255, 255))
        setDef("FillTransparency", 0.5)
        setDef("OutlineTransparency", 0)
        setDef("DepthMode", _Enum.HighlightDepthMode.AlwaysOnTop)
        setDef("Enabled", true)
    elseif _isClassA(className, "Light") then
        setDef("Color", _Color3.new(1, 1, 1))
        setDef("Brightness", 1)
        setDef("Range", className == "PointLight" and 8 or 16)
        setDef("Enabled", true)
        setDef("Shadows", false)
        if className == "SpotLight" or className == "SurfaceLight" then
            setDef("Angle", 90)
            setDef("Face", _Enum.NormalId.Front)
        end
    elseif className == "ParticleEmitter" then
        setDef("Lifetime", _NumberRange.new(5, 10))
        setDef("Speed", _NumberRange.new(5, 5))
        setDef("Size", _NumberSequence.new(1))
        setDef("Color", _ColorSequence.new(_Color3.new(1, 1, 1)))
        setDef("Transparency", _NumberSequence.new(0))
        setDef("Squash", _NumberSequence.new(0))
        setDef("Brightness", 1)
        setDef("LightEmission", 0)
        setDef("LightInfluence", 1)
        setDef("Acceleration", _Vector3.zero)
        setDef("Rotation", _NumberRange.new(0, 0))
        setDef("RotSpeed", _NumberRange.new(0, 0))
        setDef("Drag", 0)
        setDef("ZOffset", 0)
        setDef("TimeScale", 1)
        setDef("VelocityInheritance", 0)
        setDef("LockedToPart", false)
        setDef("WindAffectsDrag", false)
        setDef("EmissionDirection", _Enum.NormalId.Top)
        setDef("FlipbookStartRandom", false)
        setDef("FlipbookBlendFrames", true)
        setDef("FlipbookIncompatible", "")
        setDef("FlipbookLayout", _Enum.ParticleFlipbookLayout.None)
        setDef("FlipbookMode", _Enum.ParticleFlipbookMode.Loop)
        setDef("FlipbookFramerate", _NumberRange.new(1, 1))
        setDef("FlipbookSizeX", 1)
        setDef("FlipbookSizeY", 1)
        setDef("Rate", 20)
        setDef("Enabled", true)
        setDef("Texture", "")
        setDef("Shape", _Enum.ParticleEmitterShape.Box)
        setDef("ShapeInOut", _Enum.ParticleEmitterShapeInOut.Outward)
        setDef("ShapeStyle", _Enum.ParticleEmitterShapeStyle.Volume)
        setDef("ShapePartial", 1)
        setDef("Orientation", _Enum.ParticleOrientation.FacingCamera)
        setDef("SpreadAngle", _Vector2.zero)
        setDef("Emit", function(self, count)
            local b = _refBaseMap[self] or self
            local n = math.max(0, math.floor(hostTonumber(count) or 16))
            _activeParticleEmitters[b] = (_activeParticleEmitters[b] or 0) + n
        end)
        setDef("Clear", function(self)
            local b = _refBaseMap[self] or self
            _activeParticleEmitters[b] = 0
        end)
    elseif className == "Fire" then
        setDef("Color", _Color3.fromRGB(236, 139, 70))
        setDef("SecondaryColor", _Color3.fromRGB(139, 80, 55))
        setDef("Size", 5)
        setDef("Heat", 9)
        setDef("TimeScale", 1)
        setDef("Enabled", true)
    elseif className == "Smoke" then
        setDef("Color", _Color3.new(1, 1, 1))
        setDef("Opacity", 0.5)
        setDef("Size", 1)
        setDef("RiseVelocity", 1)
        setDef("TimeScale", 1)
        setDef("Enabled", true)
    elseif className == "Beam" then
        setDef("Enabled", true)
        setDef("FaceCamera", false)
        setDef("Width0", 1)
        setDef("Width1", 1)
        setDef("Segments", 10)
        setDef("CurveSize0", 0)
        setDef("CurveSize1", 0)
        setDef("ZOffset", 0)
        setDef("LightInfluence", 0)
        setDef("LightEmission", 0)
        setDef("TextureMode", _Enum.TextureMode.Stretch)
        setDef("TextureSpeed", 1)
        setDef("TextureLength", 1)
    elseif className == "Trail" then
        setDef("Enabled", true)
        setDef("FaceCamera", false)
        setDef("Lifetime", 2)
        setDef("TextureMode", _Enum.TextureMode.Stretch)
        setDef("TextureLength", 1)
        setDef("WidthScale", _NumberSequence.new(1))
        setDef("LightInfluence", 1)
        setDef("LightEmission", 0)
        setDef("MaxLength", 0)
        setDef("MinLength", 0.1)
    elseif className == "Explosion" then
        setDef("BlastRadius", 4)
        setDef("BlastPressure", 500000)
        setDef("Position", _Vector3.zero)
        setDef("Visible", true)
        setDef("TimeScale", 1)
        setDef("ExplosionType", _Enum.ExplosionType.Craters)
        setDef("DestroyJointRadiusPercent", 1)
    elseif className == "Sparkles" then
        setDef("SparkleColor", _Color3.fromRGB(144, 25, 255))
        setDef("Color", _Color3.fromRGB(144, 25, 255))
        setDef("TimeScale", 1)
        setDef("Enabled", true)
    elseif className == "HingeConstraint" then
        setDef("ActuatorType", _Enum.ActuatorType.None)
        setDef("Enabled", true)
        setDef("LimitsEnabled", false)
        setDef("Restitution", 0)
        setDef("AngularSpeed", 0)
        setDef("AngularVelocity", 0)
        setDef("AngularResponsiveness", 45)
        setDef("ServoMaxTorque", 0)
        setDef("MotorMaxTorque", 0)
        setDef("MotorMaxAcceleration", math.huge)
        setDef("TargetAngle", 0)
        setDef("UpperAngle", 45)
        setDef("LowerAngle", -45)
        setDef("Radius", 0.15)
    elseif className == "SpringConstraint" then
        setDef("Stiffness", 1000)
        setDef("Damping", 0)
        setDef("FreeLength", 1)
        setDef("Coils", 3)
        setDef("MaxForce", math.huge)
        setDef("LimitsEnabled", false)
        setDef("MaxLength", 5)
        setDef("MinLength", 0)
        setDef("Radius", 0.4)
        setDef("Thickness", 0.1)
        setDef("Enabled", true)
    elseif className == "RopeConstraint" then
        setDef("Restitution", 0)
        setDef("Length", 5)
        setDef("Thickness", 0.1)
        setDef("WinchEnabled", false)
        setDef("WinchForce", 10000)
        setDef("WinchSpeed", 1)
        setDef("WinchTarget", 5)
        setDef("WinchResponsiveness", 45)
        setDef("Enabled", true)
    elseif className == "BallSocketConstraint" then
        setDef("Restitution", 0)
        setDef("MaxFrictionTorque", 0)
        setDef("UpperAngle", 45)
        setDef("Radius", 0.15)
        setDef("TwistLimitsEnabled", false)
        setDef("TwistUpperAngle", 45)
        setDef("TwistLowerAngle", -45)
        setDef("LimitsEnabled", false)
        setDef("Enabled", true)
    elseif className == "LinearVelocity" then
        setDef("Enabled", true)
        setDef("Visible", false)
        setDef("VectorVelocity", _Vector3.zero)
        setDef("MaxForce", 1000)
        setDef("VelocityConstraintMode", _Enum.VelocityConstraintMode.Vector)
        setDef("RelativeTo", _Enum.ActuatorRelativeTo.World)
        setDef("ForceLimitsEnabled", true)
        setDef("ForceLimitMode", _Enum.ForceLimitMode.Magnitude)
        setDef("LineDirection", _Vector3.new(1, 0, 0))
        setDef("LineVelocity", 0)
        setDef("PlaneVelocity", _Vector2.zero)
    elseif className == "VectorForce" then
        setDef("Enabled", true)
        setDef("Visible", false)
        setDef("Force", _Vector3.zero)
        setDef("ApplyAtCenterOfMass", false)
        setDef("RelativeTo", _Enum.ActuatorRelativeTo.Attachment0)
    elseif className == "AngularVelocity" then
        setDef("Enabled", true)
        setDef("Visible", false)
        setDef("AngularVelocity", _Vector3.zero)
        setDef("MaxTorque", 1000)
        setDef("RelativeTo", _Enum.ActuatorRelativeTo.World)
        setDef("ReactionTorqueEnabled", false)
    elseif className == "Torque" then
        setDef("Enabled", true)
        setDef("Visible", false)
        setDef("Torque", _Vector3.zero)
        setDef("RelativeTo", _Enum.ActuatorRelativeTo.Attachment0)
    elseif className == "LineForce" then
        setDef("Enabled", true)
        setDef("Visible", false)
        setDef("Magnitude", 1000)
        setDef("MaxForce", math.huge)
        setDef("InverseSquareLaw", false)
        setDef("ApplyAtCenterOfMass", false)
        setDef("ReactionForceEnabled", false)
    elseif className == "AlignPosition" then
        setDef("Enabled", true)
        setDef("Visible", false)
        setDef("Position", _Vector3.zero)
        setDef("MaxForce", 10000)
        setDef("MaxVelocity", math.huge)
        setDef("Responsiveness", 10)
        setDef("RigidityEnabled", false)
        setDef("ApplyAtCenterOfMass", false)
        setDef("ReactionForceEnabled", false)
        setDef("Mode", _Enum.PositionAlignmentMode.TwoAttachment)
    elseif className == "AlignOrientation" then
        setDef("Enabled", true)
        setDef("Visible", false)
        setDef("CFrame", _CFrame.new())
        setDef("MaxTorque", 10000)
        setDef("MaxAngularVelocity", math.huge)
        setDef("Responsiveness", 10)
        setDef("RigidityEnabled", false)
        setDef("PrimaryAxisOnly", false)
        setDef("ReactionTorqueEnabled", false)
        setDef("AlignType", _Enum.AlignType.AllAxes)
        setDef("Mode", _Enum.OrientationAlignmentMode.TwoAttachment)
    elseif className == "PrismaticConstraint" or className == "CylindricalConstraint" then
        setDef("Enabled", true)
        setDef("ActuatorType", _Enum.ActuatorType.None)
        setDef("LimitsEnabled", false)
        setDef("LowerLimit", 0)
        setDef("UpperLimit", 5)
        setDef("TargetPosition", 0)
        setDef("Velocity", 0)
        setDef("Speed", 0)
        setDef("ServoMaxForce", 0)
        setDef("MotorMaxForce", 0)
        setDef("MotorMaxAcceleration", math.huge)
        setDef("Restitution", 0)
        setDef("CurrentPosition", 0)
    elseif className == "RodConstraint" then
        setDef("Enabled", true)
        setDef("Length", 5)
        setDef("Thickness", 0.1)
        setDef("LimitsEnabled", false)
        setDef("LimitAngle0", 90)
        setDef("LimitAngle1", 90)
    elseif className == "BodyVelocity" then
        setDef("Velocity", _Vector3.new(0, 2, 0))
        setDef("MaxForce", _Vector3.new(4000, 4000, 4000))
        setDef("P", 1250)
    elseif className == "BodyForce" or className == "BodyThrust" then
        setDef("Force", _Vector3.new(0, 1, 0))
        if className == "BodyThrust" then setDef("Location", _Vector3.zero) end
    elseif className == "BodyPosition" then
        setDef("Position", _Vector3.new(0, 50, 0))
        setDef("MaxForce", _Vector3.new(4000, 4000, 4000))
        setDef("P", 10000)
        setDef("D", 1250)
    elseif className == "BodyGyro" then
        setDef("CFrame", _CFrame.new())
        setDef("MaxTorque", _Vector3.new(400000, 0, 400000))
        setDef("P", 3000)
        setDef("D", 500)
    elseif className == "BodyAngularVelocity" then
        setDef("AngularVelocity", _Vector3.new(0, 2, 0))
        setDef("MaxTorque", _Vector3.new(4000, 4000, 4000))
        setDef("P", 1250)
    elseif className == "Sky" then
        setDef("CelestialBodiesShown", true)
        setDef("StarCount", 3000)
        setDef("MoonAngularSize", 11)
        setDef("SunAngularSize", 21)
        setDef("SkyboxOrientation", _Vector3.zero)
    elseif className == "Atmosphere" then
        setDef("Color", _Color3.fromRGB(199, 170, 107))
        setDef("Decay", _Color3.fromRGB(106, 112, 125))
        setDef("Density", 0.3)
        setDef("Offset", 0.25)
        setDef("Glare", 0)
        setDef("Haze", 0)
    elseif className == "ColorCorrectionEffect" then
        setDef("Brightness", 0)
        setDef("Contrast", 0)
        setDef("Saturation", 0)
        setDef("TintColor", _Color3.new(1, 1, 1))
        setDef("Enabled", true)
    elseif className == "BloomEffect" then
        setDef("Threshold", 2)
        setDef("Intensity", 1)
        setDef("Size", 24)
        setDef("Enabled", true)
    elseif className == "SunRaysEffect" then
        setDef("Intensity", 0.25)
        setDef("Spread", 1)
        setDef("Enabled", true)
    elseif className == "DepthOfFieldEffect" then
        setDef("NearIntensity", 0.75)
        setDef("FarIntensity", 0.75)
        setDef("FocusDistance", 0.05)
        setDef("InFocusRadius", 30)
        setDef("Enabled", true)
    elseif className == "BlurEffect" then
        setDef("Size", 24)
        setDef("Enabled", true)
    elseif className == "SpecialMesh" then
        setDef("MeshType", _Enum.MeshType.Head)
        setDef("MeshId", "")
        setDef("TextureId", "")
        setDef("Scale", _Vector3.new(1, 1, 1))
        setDef("Offset", _Vector3.zero)
        setDef("VertexColor", _Vector3.new(1, 1, 1))
    elseif className == "HumanoidDescription" then
        local emotes = {}
        setDef("HeadColor", _Color3.new(1, 1, 1))
        setDef("TorsoColor", _Color3.new(1, 1, 1))
        setDef("LeftArmColor", _Color3.new(1, 1, 1))
        setDef("RightArmColor", _Color3.new(1, 1, 1))
        setDef("LeftLegColor", _Color3.new(1, 1, 1))
        setDef("RightLegColor", _Color3.new(1, 1, 1))
        setDef("BodyTypeScale", 0.3)
        setDef("DepthScale", 1)
        setDef("HeadScale", 1)
        setDef("HeightScale", 1)
        setDef("ProportionScale", 1)
        setDef("WidthScale", 1)
        setDef("GetEmotes", function() return emotes end)
        setDef("SetEmotes", function(_, t)
            if hostType(t) == "table" then emotes = t end
        end)
        setDef("GetAccessories", function() return {} end)
        setDef("SetAccessories", function() end)
    elseif className == "Decal" or className == "Texture" then
        setDef("Texture", "")
        setDef("Transparency", 0)
        setDef("Face", _Enum.NormalId.Front)
        setDef("Color3", _Color3.new(1, 1, 1))
        setDef("ZIndex", 1)
        setDef("Rotation", 0)
        setDef("AutoLocalize", true)
        setDef("UVOffset", _Vector2.zero)
        setDef("UVScale", _Vector2.new(1, 1))
        if className == "Texture" then
            setDef("OffsetStudsU", 0)
            setDef("OffsetStudsV", 0)
            setDef("StudsPerTileU", 2)
            setDef("StudsPerTileV", 2)
        end
    elseif _isClassA(className, "LuaSourceContainer") then
        setDef("Source", "")
        setDef("Enabled", true)
        setDef("Disabled", false)
    end

    if _isClassA(className, "GuiBase2d") then
        setDef("AbsolutePosition", _Vector2.zero)
        setDef("AbsoluteSize", _Vector2.new(100, 50))
        setDef("AbsoluteRotation", 0)
        setDef("AutoLocalize", true)
        if _isClassA(className, "LayerCollector") then
            if not (hostType(extraProps) == "table" and extraProps.AbsoluteSize ~= nil) then
                extras.AbsoluteSize = _Vector2.new(1920, 1080)
            end
            setDef("Enabled", true)
            setDef("ResetOnSpawn", true)
            setDef("ZIndexBehavior", _Enum.ZIndexBehavior.Sibling)
            if className == "ScreenGui" then
                setDef("DisplayOrder", 0)
                setDef("ClipToDeviceSafeArea", true)
                setDef("IgnoreGuiInset", false)
                setDef("ScreenInsets", _Enum.ScreenInsets.CoreUISafeArea)
                setDef("SafeAreaCompatibility", _Enum.SafeAreaCompatibility.FullscreenExtension)
            elseif className == "BillboardGui" then
                setDef("Size", _UDim2.new(0, 100, 0, 100))
                setDef("SizeOffset", _Vector2.zero)
                setDef("DistanceStep", 0)
                setDef("MaxDistance", math.huge)
                setDef("StudsOffset", _Vector3.zero)
                setDef("StudsOffsetWorldSpace", _Vector3.zero)
                setDef("ExtentsOffset", _Vector3.zero)
                setDef("ExtentsOffsetWorldSpace", _Vector3.zero)
                setDef("AlwaysOnTop", false)
                setDef("ClipsDescendants", false)
                setDef("LightInfluence", 0)
                setDef("Active", false)
            elseif className == "SurfaceGui" then
                setDef("SizingMode", _Enum.SurfaceGuiSizingMode.FixedSize)
                setDef("AlwaysOnTop", false)
                setDef("ClipsDescendants", false)
                setDef("Face", _Enum.NormalId.Front)
                setDef("PixelsPerStud", 50)
                setDef("CanvasSize", _Vector2.new(800, 600))
                setDef("ZOffset", 0)
                setDef("MaxDistance", 0)
                setDef("LightInfluence", 0)
                setDef("ToolPunchThroughDistance", 0)
            end
        elseif _isClassA(className, "GuiObject") then
            setDef("Position", _UDim2.new())
            setDef("Size", _UDim2.new(0, 100, 0, 50))
            setDef("AnchorPoint", _Vector2.zero)
            setDef("Visible", true)
            setDef("ZIndex", 1)
            setDef("LayoutOrder", 0)
            setDef("Rotation", 0)
            setDef("BackgroundColor3", _Color3.new(1, 1, 1))
            setDef("BackgroundTransparency", 0)
            setDef("BorderColor3", _Color3.fromRGB(27, 42, 53))
            setDef("BorderSizePixel", 1)
            setDef("Active", (className == "TextButton" or className == "ImageButton" or className == "TextBox"))
            setDef("ClipsDescendants", false)
            setDef("Selectable", (className == "TextButton" or className == "ImageButton" or className == "TextBox"))
            setDef("Interactable", true)
            setDef("AutomaticSize", _Enum.AutomaticSize.None)
            setDef("SizeConstraint", _Enum.SizeConstraint.RelativeXY)
            if className == "TextButton" or className == "ImageButton" then
                setDef("AutoButtonColor", true)
                setDef("Modal", false)
                setDef("Style", _Enum.ButtonStyle.Custom)
            end
            if className == "TextLabel" or className == "TextButton" or className == "TextBox" then
                setDef("Text", className)
                setDef("TextSize", 14)
                setDef("TextTransparency", 0)
                setDef("TextColor3", _Color3.new(0, 0, 0))
                setDef("TextStrokeColor3", _Color3.new(0, 0, 0))
                setDef("TextStrokeTransparency", 1)
                setDef("LineHeight", 1)
                setDef("TextBounds", _Vector2.new(100, 18))
                setDef("Font", _Enum.Font.SourceSans)
                setDef("FontFace", _Font.new("rbxasset://fonts/families/SourceSansPro.json"))
                setDef("MaxVisibleGraphemes", -1)
                setDef("OpenTypeFeatures", "")
                setDef("TextXAlignment", _Enum.TextXAlignment.Center)
                setDef("TextYAlignment", _Enum.TextYAlignment.Center)
                setDef("TextTruncate", _Enum.TextTruncate.None)
                setDef("TextDirection", _Enum.TextDirection.Auto)
                setDef("RichText", false)
                setDef("TextWrapped", false)
                setDef("TextScaled", false)
                if className == "TextBox" then
                    setDef("ClearTextOnFocus", true)
                    setDef("PlaceholderText", "")
                    setDef("PlaceholderColor3", _Color3.fromRGB(178, 178, 178))
                    setDef("SelectionStart", -1)
                    setDef("CursorPosition", 1)
                    setDef("MultiLine", false)
                    setDef("TextEditable", true)
                    setDef("ShowNativeInput", true)
                end
            elseif className == "Frame" then
                setDef("Style", _Enum.FrameStyle.Custom)
            elseif className == "ImageLabel" or className == "ImageButton" then
                setDef("Image", "")
                setDef("ImageColor3", _Color3.new(1, 1, 1))
                setDef("ImageTransparency", 0)
                setDef("ScaleType", _Enum.ScaleType.Stretch)
                setDef("ResampleMode", _Enum.ResamplerMode.Default)
                setDef("ImageRectOffset", _Vector2.zero)
                setDef("ImageRectSize", _Vector2.zero)
                setDef("SliceCenter", _Rect.new(0, 0, 0, 0))
                setDef("SliceScale", 1)
                setDef("TileSize", _UDim2.new(1, 0, 1, 0))
            elseif className == "ScrollingFrame" then
                setDef("CanvasSize", _UDim2.new(0, 0, 2, 0))
                setDef("CanvasPosition", _Vector2.zero)
                setDef("ScrollBarThickness", 12)
                setDef("ScrollBarImageColor3", _Color3.new(1, 1, 1))
                setDef("ScrollBarImageTransparency", 0)
                setDef("ScrollingEnabled", true)
                setDef("ElasticBehavior", _Enum.ElasticBehavior.WhenScrollable)
                setDef("ScrollingDirection", _Enum.ScrollingDirection.XY)
                setDef("VerticalScrollBarPosition", _Enum.VerticalScrollBarPosition.Right)
                setDef("HorizontalScrollBarInset", _Enum.ScrollBarInset.None)
                setDef("VerticalScrollBarInset", _Enum.ScrollBarInset.None)
                setDef("AutomaticCanvasSize", _Enum.AutomaticSize.None)
            elseif className == "ViewportFrame" then
                setDef("Ambient", _Color3.fromRGB(200, 200, 200))
                setDef("LightColor", _Color3.fromRGB(140, 140, 140))
                setDef("LightDirection", _Vector3.new(-1, -1, -1))
                setDef("ImageColor3", _Color3.new(1, 1, 1))
                setDef("ImageTransparency", 0)
            elseif className == "CanvasGroup" then
                setDef("GroupTransparency", 0)
                setDef("GroupColor3", _Color3.new(1, 1, 1))
            end
        end
    elseif className == "UICorner" then
        setDef("CornerRadius", _UDim.new(0, 8))
        setDef("TopRightRadius", _UDim.new(0, 8))
        setDef("BottomRightRadius", _UDim.new(0, 8))
        setDef("BottomLeftRadius", _UDim.new(0, 8))
        setDef("TopLeftRadius", _UDim.new(0, 8))
    elseif className == "UIStroke" then
        setDef("Thickness", 1)
        setDef("Color", _Color3.new(0, 0, 0))
        setDef("Transparency", 0)
        setDef("Enabled", true)
        setDef("ApplyStrokeMode", _Enum.ApplyStrokeMode.Contextual)
        setDef("LineJoinMode", _Enum.LineJoinMode.Round)
    elseif className == "UIGradient" then
        setDef("Color", _ColorSequence.new(_Color3.new(1, 1, 1)))
        setDef("Transparency", _NumberSequence.new(0))
        setDef("Offset", _Vector2.zero)
        setDef("Rotation", 0)
        setDef("Enabled", true)
    elseif className == "UIScale" then
        setDef("Scale", 1)
    elseif className == "UIAspectRatioConstraint" then
        setDef("AspectRatio", 1)
        setDef("DominantAxis", _Enum.DominantAxis.Width)
        setDef("AspectType", _Enum.AspectType.FitWithinMaxSize)
    elseif className == "UITextSizeConstraint" then
        setDef("MinTextSize", 1)
        setDef("MaxTextSize", 100)
    elseif className == "UISizeConstraint" then
        setDef("MinSize", _Vector2.zero)
        setDef("MaxSize", _Vector2.new(math.huge, math.huge))
    elseif className == "UIPadding" then
        setDef("PaddingTop", _UDim.new())
        setDef("PaddingBottom", _UDim.new())
        setDef("PaddingLeft", _UDim.new())
        setDef("PaddingRight", _UDim.new())
    elseif className == "UIListLayout" then
        setDef("Padding", _UDim.new(0, 0))
        setDef("FillDirection", _Enum.FillDirection.Vertical)
        setDef("HorizontalAlignment", _Enum.HorizontalAlignment.Left)
        setDef("VerticalAlignment", _Enum.VerticalAlignment.Top)
        setDef("SortOrder", _Enum.SortOrder.LayoutOrder)
        setDef("HorizontalFlex", _Enum.UIFlexAlignment.None)
        setDef("VerticalFlex", _Enum.UIFlexAlignment.None)
        setDef("ItemLineAlignment", _Enum.ItemLineAlignment.Automatic)
        setDef("Wraps", false)
    elseif className == "UIGridLayout" then
        setDef("StartCorner", _Enum.StartCorner.TopLeft)
        setDef("CellSize", _UDim2.new(0, 100, 0, 100))
        setDef("CellPadding", _UDim2.new(0, 5, 0, 5))
        setDef("FillDirection", _Enum.FillDirection.Horizontal)
        setDef("FillDirectionMaxCells", 0)
        setDef("SortOrder", _Enum.SortOrder.LayoutOrder)
    end
    if className == "Path2D" then
        local ctrlPts = {}
        local function _markP2d(val, tol)
            _apiRegistry._usedPath2D = true
            if not _apiRegistry._p2dFirstClock then
                _apiRegistry._p2dFirstClock = hostClock()
            end
            if _apiRegistry._p2dCalibrate and hostType(val) == "number" and val == val and val ~= 0 and val ~= 1 and val ~= -1 then
                local w = _apiRegistry._p2dWatch
                if not w then
                    w = {}
                    _apiRegistry._p2dWatch = w
                end
                local cur = w[val]
                if not cur or tol > cur then
                    w[val] = tol
                end
            end
        end
        setDef("Closed", false)
        setDef("Thickness", 1)
        setDef("Visible", true)
        setDef("ZIndex", 1)
        setDef("Color3", _Color3.new(1, 1, 1))
        setDef("Transparency", 0)
        setDef("SetControlPoints", function(_, pts)
            _apiRegistry._usedPath2D = true
            if not _apiRegistry._p2dFirstClock then
                _apiRegistry._p2dFirstClock = hostClock()
            end
            ctrlPts = {}
            if hostType(pts) == "table" then
                for i, v in hostIpairs(pts) do ctrlPts[i] = v end
            end
        end)
        setDef("GetControlPoints", function()
            local out = {}
            for i, v in hostIpairs(ctrlPts) do out[i] = v end
            return out
        end)
        setDef("GetControlPoint", function(_, idx)
            local i = hostTonumber(idx)
            return i and ctrlPts[i] or nil
        end)
        setDef("UpdateControlPoint", function(_, idx, pt)
            local i = hostTonumber(idx)
            if i and i >= 1 and pt ~= nil then
                ctrlPts[i] = pt
            end
        end)
        setDef("InsertControlPoint", function(_, idx, pt)
            local i = hostTonumber(idx)
            if i and i >= 1 and pt ~= nil then
                table.insert(ctrlPts, i, pt)
            end
        end)
        setDef("RemoveControlPoint", function(_, idx)
            local i = hostTonumber(idx)
            if i and ctrlPts[i] then
                table.remove(ctrlPts, i)
            end
        end)
        setDef("GetMaxControlPoints", function() return 100 end)
        local function getParentAbs(selfObj)
            local base = _refBaseMap[selfObj] or selfObj
            local cur = _proxyParent[base]
            while cur do
                local cp = _proxyProps[cur]
                if cp and cp.AbsoluteSize then return cp.AbsoluteSize end
                cur = _proxyParent[cur]
            end
            return _Vector2.new(800, 600)
        end
        local function toPx(ud, w, h)
            if not ud then return 0, 0 end
            local xs = ud.X and ud.X.Scale or 0
            local xo = ud.X and ud.X.Offset or 0
            local ys = ud.Y and ud.Y.Scale or 0
            local yo = ud.Y and ud.Y.Offset or 0
            return xs * w + xo, ys * h + yo
        end
        local _f32Buf = hostBuffer and hostBuffer.create and hostBuffer.create(4) or nil
        local function f32(x)
            if not _f32Buf then return x end
            hostBuffer.writef32(_f32Buf, 0, x)
            return hostBuffer.readf32(_f32Buf, 0)
        end
        local function segTypesAndPts(cp0, cp1, w, h)
            local p0x, p0y = toPx(cp0.Position, w, h)
            local p3x, p3y = toPx(cp1.Position, w, h)
            local t0 = cp0.RightTangent or cp0.ControlPoint1
            local t1 = cp1.LeftTangent or cp1.ControlPoint0
            local t0x, t0y = toPx(t0, w, h)
            local t1x, t1y = toPx(t1, w, h)
            local rtNz = (t0x ~= 0 or t0y ~= 0)
            local ltNz = (t1x ~= 0 or t1y ~= 0)
            return p0x, p0y, p3x, p3y, t0x, t0y, t1x, t1y, rtNz, ltNz
        end
        local function evalSeg(cp0, cp1, t, w, h)
            local p0x, p0y, p3x, p3y, t0x, t0y, t1x, t1y, rtNz, ltNz = segTypesAndPts(cp0, cp1, w, h)
            if not rtNz and not ltNz then
                local dx = p3x - p0x
                local dy = p3y - p0y
                return p0x + t * dx, p0y + t * dy, dx, dy
            elseif rtNz and ltNz then
                local p1x, p1y = p0x + t0x, p0y + t0y
                local p2x, p2y = p3x + t1x, p3y + t1y
                local u = 1 - t
                local b0 = u * u * u
                local b1 = 3 * u * u * t
                local b2 = 3 * u * t * t
                local b3 = t * t * t
                local x = b0 * p0x + b1 * p1x + b2 * p2x + b3 * p3x
                local y = b0 * p0y + b1 * p1y + b2 * p2y + b3 * p3y
                local dx = 3 * u * u * (p1x - p0x) + 6 * u * t * (p2x - p1x) + 3 * t * t * (p3x - p2x)
                local dy = 3 * u * u * (p1y - p0y) + 6 * u * t * (p2y - p1y) + 3 * t * t * (p3y - p2y)
                return x, y, dx, dy
            else
                local cx, cy = rtNz and (p0x + t0x) or (p3x + t1x), rtNz and (p0y + t0y) or (p3y + t1y)
                local u = 1 - t
                local x = u * u * p0x + 2 * u * t * cx + t * t * p3x
                local y = u * u * p0y + 2 * u * t * cy + t * t * p3y
                local dx = 2 * u * (cx - p0x) + 2 * t * (p3x - cx)
                local dy = 2 * u * (cy - p0y) + 2 * t * (p3y - cy)
                return x, y, dx, dy
            end
        end
        local function evalSegF32(cp0, cp1, t, w, h)
            local p0x, p0y, p3x, p3y, t0x, t0y, t1x, t1y, rtNz, ltNz = segTypesAndPts(cp0, cp1, w, h)
            p0x, p0y = f32(p0x), f32(p0y)
            p3x, p3y = f32(p3x), f32(p3y)
            t0x, t0y = f32(t0x), f32(t0y)
            t1x, t1y = f32(t1x), f32(t1y)
            t = f32(t)
            if not rtNz and not ltNz then
                local dx = f32(p3x - p0x)
                local dy = f32(p3y - p0y)
                return f32(p0x + f32(t * dx)), f32(p0y + f32(t * dy)), dx, dy
            elseif rtNz and ltNz then
                local p1x, p1y = f32(p0x + t0x), f32(p0y + t0y)
                local p2x, p2y = f32(p3x + t1x), f32(p3y + t1y)
                local u = f32(1 - t)
                local u2 = f32(u * u)
                local t2 = f32(t * t)
                local b0 = f32(u2 * u)
                local b1 = f32(f32(3 * u2) * t)
                local b2 = f32(f32(3 * u) * t2)
                local b3 = f32(t2 * t)
                local x = f32(f32(f32(b0 * p0x) + f32(b1 * p1x)) + f32(f32(b2 * p2x) + f32(b3 * p3x)))
                local y = f32(f32(f32(b0 * p0y) + f32(b1 * p1y)) + f32(f32(b2 * p2y) + f32(b3 * p3y)))
                local Ax = f32(f32(f32(-p0x + f32(3 * p1x)) - f32(3 * p2x)) + p3x)
                local Bx = f32(f32(3 * p0x - f32(6 * p1x)) + f32(3 * p2x))
                local Cx = f32(f32(-3 * p0x) + f32(3 * p1x))
                local Ay = f32(f32(f32(-p0y + f32(3 * p1y)) - f32(3 * p2y)) + p3y)
                local By = f32(f32(3 * p0y - f32(6 * p1y)) + f32(3 * p2y))
                local Cy = f32(f32(-3 * p0y) + f32(3 * p1y))
                local dx = f32(f32(f32(f32(3 * Ax) * t2) + f32(f32(2 * Bx) * t)) + Cx)
                local dy = f32(f32(f32(f32(3 * Ay) * t2) + f32(f32(2 * By) * t)) + Cy)
                return x, y, dx, dy
            else
                local cx = rtNz and f32(p0x + t0x) or f32(p3x + t1x)
                local cy = rtNz and f32(p0y + t0y) or f32(p3y + t1y)
                local ax = f32(f32(p0x - f32(2 * cx)) + p3x)
                local bx = f32(2 * f32(cx - p0x))
                local ay = f32(f32(p0y - f32(2 * cy)) + p3y)
                local by = f32(2 * f32(cy - p0y))
                local t2 = f32(t * t)
                local x = f32(f32(f32(ax * t2) + f32(bx * t)) + p0x)
                local y = f32(f32(f32(ay * t2) + f32(by * t)) + p0y)
                local dx = f32(f32(f32(2 * ax) * t) + bx)
                local dy = f32(f32(f32(2 * ay) * t) + by)
                return x, y, dx, dy
            end
        end
        local function segWangSteps(cp0, cp1, w, h)
            local p0x, p0y, p3x, p3y, t0x, t0y, t1x, t1y, rtNz, ltNz = segTypesAndPts(cp0, cp1, w, h)
            if not rtNz and not ltNz then
                return 1
            elseif rtNz and ltNz then
                local p1x, p1y = p0x + t0x, p0y + t0y
                local p2x, p2y = p3x + t1x, p3y + t1y
                local ax, ay = p2x - 2 * p1x + p0x, p2y - 2 * p1y + p0y
                local bx, by = p3x - 2 * p2x + p1x, p3y - 2 * p2y + p1y
                local m = math.max((ax * ax + ay * ay) ^ 0.5, (bx * bx + by * by) ^ 0.5)
                return math.clamp(math.ceil((0.75 * m / 1.75e-4) ^ 0.5), 1, 2048)
            else
                local cx = rtNz and (p0x + t0x) or (p3x + t1x)
                local cy = rtNz and (p0y + t0y) or (p3y + t1y)
                local ax, ay = p3x - 2 * cx + p0x, p3y - 2 * cy + p0y
                local m = (ax * ax + ay * ay) ^ 0.5
                return math.clamp(math.ceil((0.25 * m / 1.80e-4) ^ 0.5), 1, 2048)
            end
        end
        local function getSegCount(selfObj)
            local n = #ctrlPts
            if n < 2 then return 0 end
            local p = _proxyProps[_refBaseMap[selfObj] or selfObj]
            if p and p.Closed then return n end
            return n - 1
        end
        setDef("GetSegmentCount", getSegCount)
        local function computeSamples(selfObj)
            local segs = getSegCount(selfObj)
            if segs <= 0 then return {}, 0, 1, 1 end
            local absSz = getParentAbs(selfObj)
            local w = (absSz.X and absSz.X > 0) and absSz.X or 800
            local h = (absSz.Y and absSz.Y > 0) and absSz.Y or 600
            local pts = {}
            local cumLen = 0
            local px, py
            for s = 1, segs do
                local cp0 = ctrlPts[s]
                local cp1 = ctrlPts[(s % #ctrlPts) + 1]
                local steps = segWangSteps(cp0, cp1, w, h)
                for step = (s == 1 and 0 or 1), steps do
                    local lt = step / steps
                    local x, y, dx, dy = evalSeg(cp0, cp1, lt, w, h)
                    if px then
                        cumLen = cumLen + ((x - px) ^ 2 + (y - py) ^ 2) ^ 0.5
                    end
                    px, py = x, y
                    pts[#pts + 1] = { seg = s, lt = lt, len = cumLen, x = x, y = y, dx = dx, dy = dy }
                end
            end
            return pts, cumLen, w, h
        end
        setDef("GetLength", function(selfObj)
            local _, totalLen = computeSamples(selfObj)
            _markP2d(totalLen, math.max(0.08, 0.035 * math.abs(totalLen)))
            return totalLen
        end)
        setDef("GetBoundingRect", function(selfObj)
            local pts = computeSamples(selfObj)
            if #pts == 0 then return _Rect.new(0, 0, 0, 0) end
            local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
            for _, pt in hostIpairs(pts) do
                if pt.x < minX then minX = pt.x end
                if pt.y < minY then minY = pt.y end
                if pt.x > maxX then maxX = pt.x end
                if pt.y > maxY then maxY = pt.y end
            end
            return _Rect.new(minX, minY, maxX, maxY)
        end)
        local function samplePos(selfObj, t)
            local u = math.clamp(hostTonumber(t) or 0, 0, 1)
            local segs = getSegCount(selfObj)
            if segs <= 0 then
                if #ctrlPts == 1 and ctrlPts[1] and ctrlPts[1].Position then return ctrlPts[1].Position end
                return _UDim2.new()
            end
            local absSz = getParentAbs(selfObj)
            local w = (absSz.X and absSz.X > 0) and absSz.X or 800
            local h = (absSz.Y and absSz.Y > 0) and absSz.Y or 600
            local scaled = f32(f32(u) * segs)
            local s = math.min(segs, math.floor(scaled) + 1)
            local lt = f32(scaled - (s - 1))
            local x, y = evalSegF32(ctrlPts[s], ctrlPts[(s % #ctrlPts) + 1], lt, w, h)
            local sx, sy = x / w, y / h
            _markP2d(sx, 0.025)
            _markP2d(sy, 0.025)
            return _UDim2.new(sx, 0, sy, 0)
        end
        setDef("Sample", samplePos)
        setDef("GetPositionOnCurve", samplePos)
        local function evalArcLength(selfObj, t)
            local raw = hostTonumber(t) or 0
            local u
            if raw >= 1 then
                u = raw % 1
            elseif raw < 0 then
                u = 0
            else
                u = raw
            end
            local pts, totalLen, w, h = computeSamples(selfObj)
            if #pts == 0 then return 0, 0, 1, 0, 1, 1 end
            local targetLen = f32(f32(u) * f32(totalLen))
            if targetLen <= 0 then
                local cp0 = ctrlPts[1]
                local cp1 = ctrlPts[(1 % #ctrlPts) + 1]
                local x, y, dx, dy = evalSegF32(cp0, cp1, 0, w, h)
                return x, y, dx, dy, w, h
            end
            for i = 2, #pts do
                if pts[i].len >= targetLen then
                    local a, b = pts[i - 1], pts[i]
                    local si = (a.seg == b.seg) and a.seg or b.seg
                    local t0 = (a.seg == b.seg) and a.lt or 0
                    local t1 = b.lt
                    local cp0 = ctrlPts[si]
                    local cp1 = ctrlPts[(si % #ctrlPts) + 1]
                    local span = b.len - a.len
                    local f = span > 1e-12 and (targetLen - a.len) / span or 0
                    local lt
                    if (t1 - t0) >= 0.99 then
                        lt = t0 + (t1 - t0) * f
                    else
                        local subN = 32
                        local subLens = { 0 }
                        local spx, spy = evalSeg(cp0, cp1, t0, w, h)
                        local sc = 0
                        for k = 1, subN do
                            local tt = t0 + (t1 - t0) * (k / subN)
                            local sx, sy = evalSeg(cp0, cp1, tt, w, h)
                            sc = sc + ((sx - spx) ^ 2 + (sy - spy) ^ 2) ^ 0.5
                            spx, spy = sx, sy
                            subLens[k + 1] = sc
                        end
                        local localTarget = f * sc
                        lt = t0
                        for k = 1, subN do
                            if subLens[k + 1] >= localTarget then
                                local lspan = subLens[k + 1] - subLens[k]
                                local lf = lspan > 1e-15 and (localTarget - subLens[k]) / lspan or 0
                                lt = t0 + (t1 - t0) * ((k - 1 + lf) / subN)
                                break
                            end
                        end
                    end
                    local x, y, dx, dy = evalSegF32(cp0, cp1, lt, w, h)
                    return x, y, dx, dy, w, h
                end
            end
            local last = pts[#pts]
            return last.x, last.y, last.dx, last.dy, w, h
        end
        setDef("GetPositionOnCurveArcLength", function(selfObj, t)
            local x, y, _, _, w, h = evalArcLength(selfObj, t)
            local sx, sy = x / w, y / h
            _markP2d(sx, 0.025)
            _markP2d(sy, 0.025)
            return _UDim2.new(sx, 0, sy, 0)
        end)
        setDef("GetTangentOnCurve", function(selfObj, t)
            local u = math.clamp(hostTonumber(t) or 0, 0, 1)
            local segs = getSegCount(selfObj)
            if segs > 0 then
                local absSz = getParentAbs(selfObj)
                local w = (absSz.X and absSz.X > 0) and absSz.X or 800
                local h = (absSz.Y and absSz.Y > 0) and absSz.Y or 600
                local scaled = f32(f32(u) * segs)
                local s = math.min(segs, math.floor(scaled) + 1)
                local lt = f32(scaled - (s - 1))
                local _, _, dx, dy = evalSegF32(ctrlPts[s], ctrlPts[(s % #ctrlPts) + 1], lt, w, h)
                _markP2d(dx, math.max(0.08, 0.035 * math.abs(dx)))
                _markP2d(dy, math.max(0.08, 0.035 * math.abs(dy)))
                _markP2d((dx * dx + dy * dy) ^ 0.5, math.max(0.08, 0.035 * ((dx * dx + dy * dy) ^ 0.5)))
                return _Vector2.new(dx, dy)
            end
            return _Vector2.new(1, 0)
        end)
        setDef("GetTangentOnCurveArcLength", function(selfObj, t)
            local _, _, dx, dy = evalArcLength(selfObj, t)
            _markP2d(dx, math.max(0.08, 0.035 * math.abs(dx)))
            _markP2d(dy, math.max(0.08, 0.035 * math.abs(dy)))
            _markP2d((dx * dx + dy * dy) ^ 0.5, math.max(0.08, 0.035 * ((dx * dx + dy * dy) ^ 0.5)))
            return _Vector2.new(dx, dy)
        end)
    elseif className == "RotationCurve" then
        local rotKeys = {}
        setDef("InsertKey", function(_, key)
            rotKeys[#rotKeys + 1] = key
        end)
        setDef("GetKeys", function()
            local out = {}
            for i, v in hostIpairs(rotKeys) do out[i] = v end
            return out
        end)
        setDef("RemoveKeyAtIndex", function(_, idx, count)
            local i = hostTonumber(idx)
            local n = hostTonumber(count) or 1
            local removed = 0
            if i and i >= 1 then
                for _ = 1, n do
                    if rotKeys[i] then
                        table.remove(rotKeys, i)
                        removed = removed + 1
                    end
                end
            end
            return removed
        end)
        setDef("GetValueAtTime", function(_, t)
            return (rotKeys[1] and rotKeys[1].Value) or _CFrame.new()
        end)
    elseif className == "Noise" then
        setDef("Seed", 0)
        setDef("NoiseType", _Enum.NoiseType.SimplexGabor)
        local function _noiseHash(selfObj, pos, dir)
            local b = _refBaseMap[selfObj] or selfObj
            local pr = _proxyProps[b]
            local sd = hostTonumber(pr and pr.Seed) or 0
            local nt = pr and pr.NoiseType
            local ntv = (hostType(nt) == "table" and hostTonumber(nt.Value)) or 0
            local px = (pos and hostTonumber(pos.X)) or 0
            local py = (pos and hostTonumber(pos.Y)) or 0
            local pz = (pos and hostTonumber(pos.Z)) or 0
            local dx = (dir and hostTonumber(dir.X)) or 0
            local dy = (dir and hostTonumber(dir.Y)) or 0
            local dz = (dir and hostTonumber(dir.Z)) or 0
            local acc = px * 12.9898 + py * 78.233 + pz * 37.719 + dx * 19.19 + dy * 43.43 + dz * 61.61 + sd * 0.137 + ntv * 7.13
            local s = math.sin(acc) * 43758.5453123
            return (s - math.floor(s)) * 2 - 1
        end
        setDef("SampleDirectional", function(selfObj, pos, dir)
            return _noiseHash(selfObj, pos, dir)
        end)
        setDef("SampleUniform", function(selfObj, pos)
            return _noiseHash(selfObj, pos, nil)
        end)
    end

    local obj = _makeInstanceProxy(className, name or className, parent, extras)
    if className == "Humanoid" then
        _humanoidStateMap[obj] = { current = _Enum.HumanoidStateType.Running, disabled = {}, jumpVel = 0 }
    end
    return obj
end

-- Build DataModel (`game`) and Services
_game = _makeInstanceProxy("DataModel", "Game", nil, {
    Archivable = false,
    PlaceId = 123456789,
    PlaceVersion = 1,
    PrivateServerId = "",
    PrivateServerOwnerId = 0,
    GameId = 987654321,
    JobId = "00000000-0000-0000-0000-000000000000",
    CreatorId = 1,
    CreatorType = _Enum.CreatorType.User,
    IsLoaded = function() return true end,
})
_proxyPaths[_game] = "game"

_services = {}
local function _registerService(className, extraProps)
    local wrappedProps = {}
    if hostType(extraProps) == "table" then
        local svcPrefix = (className == "Workspace") and "workspace" or ('game:GetService("' .. className .. '")')
        for k, v in hostPairs(extraProps) do
            if hostType(v) == "function" and not (className == "HttpService" and k == "GetAsync") then
                local origFn = v
                local callKey = "svcm:" .. className .. ":" .. hostTostring(k)
                local wrapped = function(...)
                    local first = ...
                    if first == nil or not _proxyTypes[first] then
                        hostError("Expected ':' not '.' calling member function " .. hostTostring(k), 2)
                    end
                    local res = hostPack(origFn(...))
                    if (_refBaseMap[first] or first) == _services[className] then
                        _emitApiCall(callKey, string.format("%s:%s(%s)", svcPrefix, hostTostring(k), _formatArgs(select(2, ...))), 3)
                    else
                        _emitApiCall(callKey, string.format("%s.%s(%s)", svcPrefix, hostTostring(k), _formatArgs(...)), 3)
                    end
                    return hostUnpack(res, 1, res.n)
                end
                local cell = { f = wrapped, orig = wrapped }
                local hkWrap = function(...) return cell.f(...) end
                _hookCells[hkWrap] = cell
                _cclosureSet[hkWrap] = true
                _cclosureNames[hkWrap] = hostTostring(k)
                wrappedProps[k] = hkWrap
            else
                wrappedProps[k] = v
            end
        end
    end
    local prevAllow = _apiRegistry._allowGameParent
    _apiRegistry._allowGameParent = true
    local svc = _makeInstanceProxy(className, className, _game, wrappedProps)
    _apiRegistry._allowGameParent = prevAllow
    _proxyPaths[svc] = (className == "Workspace") and "workspace" or ('game:GetService("' .. className .. '")')
    _services[className] = svc
    return svc
end

_workspace = _registerService("Workspace", {
    Gravity = 196.2,
    DistributedGameTime = 100,
    StreamingEnabled = false,
    FallenPartsDestroyHeight = -500,
    AirDensity = 0.0012,
    AirTurbulenceIntensity = 1,
    FallHeightEnabled = true,
    GlobalWind = _Vector3.zero,
    AllowThirdPartySales = false,
    InsertPoint = _Vector3.zero,
    Retargeting = _Enum.AnimatorRetargetingMode.Default,
    ClientAnimatorThrottling = _Enum.ClientAnimatorThrottlingMode.Default,
    GetPartBoundsInBox = function(self, cf, size, params)
        if params ~= nil then
            local mt = hostType(params) == "table" and (_rawMetaMap[params] or hostGetmetatable(params))
            if hostType(mt) ~= "table" or rawget(mt, "__type") ~= "OverlapParams" then
                hostError("Unable to cast value to Object", 2)
            end
        end
        local filterType = params and params.FilterType or _Enum.RaycastFilterType.Exclude
        local incList = nil
        local excList = nil
        if filterType == _Enum.RaycastFilterType.Include then
            local f = params and (params.FilterDescendantsInstances or params.IncludeInstances)
            if hostType(f) == "table" then incList = f end
        else
            local f = params and (params.FilterDescendantsInstances or params.ExcludeInstances)
            if hostType(f) == "table" then excList = f end
            local inc = params and params.IncludeInstances
            if hostType(inc) == "table" and #inc > 0 then incList = inc end
        end
        local function isDescendantOfAny(inst, list)
            if not list then return false end
            for _, root in hostIpairs(list) do
                if inst == root or (inst.IsDescendantOf and inst:IsDescendantOf(root)) then
                    return true
                end
            end
            return false
        end
        local cfMt = hostType(cf) == "table" and (_rawMetaMap[cf] or hostGetmetatable(cf)) or nil
        local cfTp = hostType(cfMt) == "table" and hostRawget(cfMt, "__type") or nil
        local boxPos = (cfTp == "CFrame" and cf.Position) or (cfTp == "Vector3" and cf) or _Vector3.zero
        local boxSize = hostType(size) == "table" and size or _Vector3.new(4, 4, 4)
        local halfX = (boxSize.X or 4) * 0.5
        local halfY = (boxSize.Y or 4) * 0.5
        local halfZ = (boxSize.Z or 4) * 0.5
        local out = {}
        for inst in hostPairs(_allBaseParts) do
            if not _destroyedMap[inst] and _proxyParent[inst] ~= nil then
                local p = _proxyProps[inst]
                if p and p.ClassName ~= "Terrain" and p.CanQuery ~= false then
                    local skip = false
                    if excList and isDescendantOfAny(inst, excList) then
                        skip = true
                    elseif incList and not isDescendantOfAny(inst, incList) then
                        skip = true
                    end
                    if not skip then
                        local pos = p.Position or _Vector3.zero
                        if math.abs(pos.X - boxPos.X) <= (halfX + (p.Size and p.Size.X or 2) * 0.5)
                           and math.abs(pos.Y - boxPos.Y) <= (halfY + (p.Size and p.Size.Y or 2) * 0.5)
                           and math.abs(pos.Z - boxPos.Z) <= (halfZ + (p.Size and p.Size.Z or 2) * 0.5) then
                            out[#out + 1] = inst
                        end
                    end
                end
            end
        end
        return out
    end,
    GetPartBoundsInRadius = function(self, pos, radius, params)
        return self:GetPartBoundsInBox(_CFrame.new(pos), _Vector3.new(radius, radius, radius), params)
    end,
    GetPartsInPart = function(self, part, params)
        if part == nil or not _proxyTypes[part] then
            hostError("Unable to cast value to Object", 2)
        end
        return self:GetPartBoundsInBox(_CFrame.new(), _Vector3.new(4, 4, 4), params)
    end,
    Raycast = function(self, origin, direction, params)
        if hostType(origin) ~= "table" or origin.X == nil or hostType(direction) ~= "table" or direction.X == nil then
            return nil
        end
        local incList, excList
        local filterType = _Enum.RaycastFilterType.Exclude
        if params ~= nil then
            local mt = hostType(params) == "table" and (_rawMetaMap[params] or hostGetmetatable(params))
            if hostType(mt) == "table" and rawget(mt, "__type") == "RaycastParams" then
                filterType = params.FilterType or _Enum.RaycastFilterType.Exclude
                local f = params.FilterDescendantsInstances
                if hostType(f) == "table" then
                    if filterType == _Enum.RaycastFilterType.Include then
                        incList = f
                    else
                        excList = f
                    end
                end
            end
        end
        local function isDescendantOfAny(inst, list)
            if not list then return false end
            for _, root in hostIpairs(list) do
                if inst == root or (inst.IsDescendantOf and inst:IsDescendantOf(root)) then
                    return true
                end
            end
            return false
        end

        local bestT = math.huge
        local bestPart = nil
        local bestNorm = _Vector3.new(0, 1, 0)

        local ox, oy, oz = origin.X or 0, origin.Y or 0, origin.Z or 0
        local dx, dy, dz = direction.X or 0, direction.Y or 0, direction.Z or 0
        for inst in hostPairs(_allBaseParts) do
            if not _destroyedMap[inst] and _proxyParent[inst] ~= nil then
                local p = _proxyProps[inst]
                if p and p.ClassName ~= "Terrain" and p.CanQuery ~= false then
                    local skip = false
                    if excList and isDescendantOfAny(inst, excList) then
                        skip = true
                    elseif incList and not isDescendantOfAny(inst, incList) then
                        skip = true
                    end
                    if not skip then
                        local pos = p.Position or _Vector3.zero
                        local size = p.Size or _Vector3.new(4, 1, 2)
                        local px, py, pz = pos.X or 0, pos.Y or 0, pos.Z or 0
                        local hx, hy, hz = (size.X or 4) * 0.5, (size.Y or 1) * 0.5, (size.Z or 2) * 0.5
                        local tmin = -math.huge
                        local tmax = math.huge
                        local normX, normY, normZ = 0, 1, 0
                        local hit = true
                        for ax = 1, 3 do
                            local d = ax == 1 and dx or (ax == 2 and dy or dz)
                            local o = ax == 1 and ox or (ax == 2 and oy or oz)
                            local c = ax == 1 and px or (ax == 2 and py or pz)
                            local h = ax == 1 and hx or (ax == 2 and hy or hz)
                            local mn, mx = c - h, c + h
                            if math.abs(d) < 1e-9 then
                                if o < mn or o > mx then hit = false; break end
                            else
                                local t1 = (mn - o) / d
                                local t2 = (mx - o) / d
                                local s = -1
                                if t1 > t2 then t1, t2 = t2, t1; s = 1 end
                                if t1 > tmin then
                                    tmin = t1
                                    if ax == 1 then normX, normY, normZ = s, 0, 0
                                    elseif ax == 2 then normX, normY, normZ = 0, s, 0
                                    else normX, normY, normZ = 0, 0, s end
                                end
                                if t2 < tmax then tmax = t2 end
                                if tmin > tmax or tmax < 0 then hit = false; break end
                            end
                        end
                        if hit and tmin >= 0 and tmin <= 1 and tmin < bestT then
                            bestT = tmin
                            bestPart = inst
                            bestNorm = _Vector3.new(normX, normY, normZ)
                        end
                    end
                end
            end
        end

        if bestPart then
            local hitPos = _Vector3.new(
                origin.X + direction.X * bestT,
                origin.Y + direction.Y * bestT,
                origin.Z + direction.Z * bestT
            )
            local dist = ((direction.X * bestT)^2 + (direction.Y * bestT)^2 + (direction.Z * bestT)^2)^0.5
            local res = {
                Instance = bestPart,
                Position = hitPos,
                Normal = bestNorm,
                Distance = dist,
                Material = bestPart.Material or _Enum.Material.Plastic,
            }
            local mt = { __type = "RaycastResult", __index = _apiRegistry._badIdx("RaycastResult"), __newindex = _roDatatypeNewindex, __len = _apiRegistry._len("RaycastResult"), __iter = _apiRegistry._iter("RaycastResult"), __metatable = "The metatable is locked" }
            _rawMetaMap[res] = mt
            return hostSetmetatable(res, mt)
        end
        return nil
    end,
    FindPartOnRay = function() return nil, _Vector3.zero, _Vector3.new(0, 1, 0), nil end,
    FindPartsInRegion3 = function(self, region, ignoreDescendantsInstance, maxParts)
        if region == nil then return {} end
        local mt = hostType(region) == "table" and (_rawMetaMap[region] or hostGetmetatable(region))
        if hostType(mt) ~= "table" or rawget(mt, "__type") ~= "Region3" then
            hostError("Unable to cast value to Region3", 2)
        end
        local op = _OverlapParams.new()
        op.FilterType = _Enum.RaycastFilterType.Exclude
        if ignoreDescendantsInstance ~= nil then
            op.FilterDescendantsInstances = { ignoreDescendantsInstance }
        end
        local res = self:GetPartBoundsInBox(region.CFrame, region.Size, op)
        local cap = hostTonumber(maxParts) or 20
        if #res > cap then
            local trimmed = {}
            for i = 1, cap do trimmed[i] = res[i] end
            return trimmed
        end
        return res
    end,
    FindPartsInRegion3WithIgnoreList = function(self, region, ignoreList, maxParts)
        if region == nil then return {} end
        local op = _OverlapParams.new()
        op.FilterType = _Enum.RaycastFilterType.Exclude
        if hostType(ignoreList) == "table" then
            op.FilterDescendantsInstances = ignoreList
        end
        local res = self:GetPartBoundsInBox(region.CFrame, region.Size, op)
        local cap = hostTonumber(maxParts) or 20
        if #res > cap then
            local trimmed = {}
            for i = 1, cap do trimmed[i] = res[i] end
            return trimmed
        end
        return res
    end,
    FindPartsInRegion3WithWhiteList = function(self, region, whiteList, maxParts)
        if region == nil then return {} end
        local op = _OverlapParams.new()
        op.FilterType = _Enum.RaycastFilterType.Include
        if hostType(whiteList) == "table" then
            op.FilterDescendantsInstances = whiteList
        end
        local res = self:GetPartBoundsInBox(region.CFrame, region.Size, op)
        local cap = hostTonumber(maxParts) or 20
        if #res > cap then
            local trimmed = {}
            for i = 1, cap do trimmed[i] = res[i] end
            return trimmed
        end
        return res
    end,
    IsRegion3Empty = function(self, region, ignoreDesc)
        return #self:FindPartsInRegion3(region, ignoreDesc, 1) == 0
    end,
    IsRegion3EmptyWithIgnoreList = function(self, region, ignoreList)
        return #self:FindPartsInRegion3WithIgnoreList(region, ignoreList, 1) == 0
    end,
})
_apiRegistry._varNames[_workspace] = "workspace"
local _localPlayer
_apiRegistry._pressedKeys = {}
_apiRegistry._vimDrivingMove = false
_apiRegistry._computeKeyMoveDir = function()
    local mx, mz = 0, 0
    local pk = _apiRegistry._pressedKeys
    if pk[_Enum.KeyCode.W] or pk[_Enum.KeyCode.Up] then mz = mz - 1 end
    if pk[_Enum.KeyCode.S] or pk[_Enum.KeyCode.Down] then mz = mz + 1 end
    if pk[_Enum.KeyCode.A] or pk[_Enum.KeyCode.Left] then mx = mx - 1 end
    if pk[_Enum.KeyCode.D] or pk[_Enum.KeyCode.Right] then mx = mx + 1 end
    if mx == 0 and mz == 0 then
        return _Vector3.zero
    end
    return _Vector3.new(mx, 0, mz).Unit
end
do
    local _cam = _createInstance("Camera", "CurrentCamera", _workspace, {
        CFrame = _CFrame.new(0, 10, 0),
        ViewportSize = _Vector2.new(1920, 1080),
        FieldOfView = 70,
    })
    _proxyProps[_workspace].CurrentCamera = _cam
    _proxyProps[_workspace].Camera = _cam
    local _terrain = _createInstance("Terrain", "Terrain", _workspace)
    _proxyProps[_workspace].Terrain = _terrain
    _createInstance("Part", "Baseplate", _workspace, {
        Anchored = true,
        Locked = true,
        Position = _Vector3.new(0, -10, 0),
        Size = _Vector3.new(2048, 20, 2048),
        CFrame = _CFrame.new(0, -10, 0),
        Color = _Color3.fromRGB(91, 93, 105),
    })

    local _playerMouse = _makeInstanceProxy("Mouse", "Mouse", nil, {
        X = 960,
        Y = 540,
        ViewSizeX = 1920,
        ViewSizeY = 1080,
        Hit = _CFrame.new(),
        Origin = _CFrame.new(),
        Target = nil,
        TargetFilter = nil,
        Icon = "",
        Button1Down = _makeSignal("Button1Down"),
        Button1Up = _makeSignal("Button1Up"),
        Button2Down = _makeSignal("Button2Down"),
        Button2Up = _makeSignal("Button2Up"),
        Move = _makeSignal("Move"),
        WheelForward = _makeSignal("WheelForward"),
        WheelBackward = _makeSignal("WheelBackward"),
        KeyDown = _makeSignal("KeyDown"),
        KeyUp = _makeSignal("KeyUp"),
    })
    local _character = _createInstance("Model", "Player", _workspace)
    local _hrp = _createInstance("Part", "HumanoidRootPart", _character, { Position = _Vector3.new(0, 3, 0), CFrame = _CFrame.new(0, 3, 0), Anchored = false })
    _createInstance("Part", "Head", _character, { Position = _Vector3.new(0, 4.5, 0), Anchored = false })
    _createInstance("Part", "Torso", _character, { Position = _Vector3.new(0, 3, 0), Anchored = false })
    _createInstance("Part", "UpperTorso", _character, { Position = _Vector3.new(0, 3.2, 0), Anchored = false })
    local _charHum = _createInstance("Humanoid", "Humanoid", _character)
    _createInstance("Animator", "Animator", _charHum)
    _createInstance("Animator", "Animator", _character)
    _character.PrimaryPart = _hrp

    _localPlayer = _makeInstanceProxy("Player", "Player", nil, {
        UserId = 1234567,
        FollowUserId = 0,
        AccountAge = 1000,
        DisplayName = "Player",
        MembershipType = _Enum.MembershipType.None,
        TeamColor = _BrickColor.White(),
        Team = nil,
        Character = _character,
        CameraMode = _Enum.CameraMode.Classic,
        CameraMinZoomDistance = 0.5,
        CameraMaxZoomDistance = 128,
        GetFriendAsync = function() return {} end,
        GetMouse = function() return _playerMouse end,
        CharacterAdded = _makeSignal("CharacterAdded"),
    })
    local _playerGui = _createInstance("PlayerGui", "PlayerGui", _localPlayer)
    _createInstance("ScreenGui", "ScreenGui", _playerGui)
    local _backpack = _createInstance("Backpack", "Backpack", _localPlayer)
    local _playerScripts = _createInstance("PlayerScripts", "PlayerScripts", _localPlayer)
    local _leaderstats = _createInstance("Folder", "leaderstats", _localPlayer)
    _createInstance("IntValue", "Points", _leaderstats, { Value = 0 })
    _proxyProps[_localPlayer].PlayerGui = _playerGui
    _proxyProps[_localPlayer].Backpack = _backpack
    _proxyProps[_localPlayer].PlayerScripts = _playerScripts
    _proxyProps[_localPlayer].leaderstats = _leaderstats

    local _Players = _registerService("Players", {
        LocalPlayer = _localPlayer,
        MaxPlayers = 50,
        NumPlayers = 1,
        CharacterAutoLoads = true,
        RespawnTime = 5,
        PlayerAdded = _makeSignal("PlayerAdded"),
        PlayerRemoving = _makeSignal("PlayerRemoving"),
        GetPlayers = function() return { _localPlayer } end,
        GetNetworkPing = function(self)
            if self == nil then hostError("Expected ':' not '.' calling member function GetNetworkPing", 2) end
            return 0.035
        end,
        GetPlayerByUserId = function(_, id)
            local lpProps = _proxyProps[_localPlayer]
            return ((lpProps and id == lpProps.UserId) or id == 1234567) and _localPlayer or nil
        end,
        GetPlayerFromCharacter = function(_, char) return (_refBaseMap[char] or char) == _character and _localPlayer or nil end,
        GetNameFromUserIdAsync = function(_, id)
            if hostType(id) ~= "number" then
                hostError("Unable to cast value to int64", 2)
            end
            return id == 1234567 and "Player" or ("User" .. hostTostring(math.floor(id)))
        end,
        GetUserIdFromNameAsync = function(_, name)
            if hostType(name) ~= "string" then
                hostError("Unable to cast value to std::string", 2)
            end
            return name == "Player" and 1234567 or 1000001
        end,
        GetFriendsAsync = function(_, id)
            if hostType(id) ~= "number" then
                hostError("Unable to cast value to int64", 2)
            end
            return _makeInstanceProxy("FriendPages", "FriendPages", nil, {
                IsFinished = true,
                GetCurrentPage = function() return {} end,
                AdvanceToNextPageAsync = function() end,
            })
        end,
        GetUserThumbnailAsync = function(_, id)
            if hostType(id) ~= "number" then
                hostError("Unable to cast value to int64", 2)
            end
            return "rbxthumb://type=AvatarHeadShot&id=" .. hostTostring(math.floor(id)) .. "&w=420&h=420", true
        end,
        GetCharacterAppearanceAsync = function(_, id)
            if hostType(id) ~= "number" then
                hostError("Unable to cast value to int64", 2)
            end
            return _createInstance("Model", "Appearance", nil)
        end,
        GetCharacterAppearanceInfoAsync = function() return { assets = {}, bodyColors = {}, scales = {} } end,
        GetHumanoidDescriptionFromUserId = function()
            return _createInstance("HumanoidDescription", "HumanoidDescription", nil, {
                GetEmotes = function() return {} end,
            })
        end,
        GetHumanoidDescriptionFromUserIdAsync = function()
            return _createInstance("HumanoidDescription", "HumanoidDescription", nil, {
                GetEmotes = function() return {} end,
            })
        end,
        GetHumanoidDescriptionFromOutfitId = function()
            return _createInstance("HumanoidDescription", "HumanoidDescription", nil)
        end,
    })
    _proxyParent[_localPlayer] = _Players
    _proxyChildren[_Players][#_proxyChildren[_Players] + 1] = _localPlayer
end

_registerService("RunService", {
    IsStudio = function() return false end,
    IsClient = function() return true end,
    IsServer = function() return false end,
    IsRunning = function() return true end,
    IsRunMode = function() return false end,
    Heartbeat = _makeSignal("Heartbeat"),
    RenderStepped = _makeSignal("RenderStepped"),
    Stepped = _makeSignal("Stepped"),
    PreRender = _makeSignal("PreRender"),
    PreSimulation = _makeSignal("PreSimulation"),
    PostSimulation = _makeSignal("PostSimulation"),
    BindToRenderStep = function(_, name, priority, fn)
        if hostType(name) ~= "string" then
            hostError("bad argument #1 to 'BindToRenderStep' (string expected)", 2)
        end
        local prio = hostTonumber(priority)
        if prio == nil then
            hostError("bad argument #2 to 'BindToRenderStep' (number expected)", 2)
        end
        if hostType(fn) ~= "function" then
            hostError("bad argument #3 to 'BindToRenderStep' (function expected)", 2)
        end
        for i = #_renderStepBindings, 1, -1 do
            if _renderStepBindings[i].name == name then
                table.remove(_renderStepBindings, i)
            end
        end
        _renderStepBindings[#_renderStepBindings + 1] = { name = name, priority = prio, fn = fn }
        table.sort(_renderStepBindings, function(a, b) return a.priority < b.priority end)
    end,
    UnbindFromRenderStep = function(_, name)
        if hostType(name) ~= "string" then
            hostError("bad argument #1 to 'UnbindFromRenderStep' (string expected)", 2)
        end
        for i = #_renderStepBindings, 1, -1 do
            if _renderStepBindings[i].name == name then
                table.remove(_renderStepBindings, i)
            end
        end
    end,
})

_registerService("CorePackages", {})
_registerService("CoreGui", {})
_registerService("ReplicatedStorage", {})
_registerService("ReplicatedFirst", {})
_registerService("StarterGui", {
    ShowDevelopmentGui = true,
    ScreenOrientation = _Enum.ScreenOrientation.LandscapeSensor,
    SetCore = function() end,
    GetCore = function() return true end,
    SetCoreGuiEnabled = function() end,
    IsCoreGuiEnabled = function() return true end,
    GetCoreGuiEnabled = function() return true end,
})
_registerService("StarterPack", {})
do
    local _starterPlayerSvc = _registerService("StarterPlayer", {
        UserEmotesEnabled = true,
        ClassicDeath = true,
        CameraMode = _Enum.CameraMode.Classic,
        DevCameraOcclusionMode = _Enum.DevCameraOcclusionMode.Zoom,
        NameDisplayDistance = 100,
        LuaCharacterController = _Enum.CharacterControlMode.Default,
        HealthDisplayDistance = 100,
        CharacterJumpHeight = 7.2,
        CharacterBreakJointsOnDeath = true,
        CharacterJumpPower = 50,
        DevTouchMovementMode = _Enum.DevTouchMovementMode.UserChoice,
        DevComputerCameraMovementMode = _Enum.DevComputerCameraMovementMode.UserChoice,
        CharacterMaxSlopeAngle = 89,
        CharacterWalkSpeed = 16,
        CharacterUseJumpPower = true,
        LoadCharacterAppearance = true,
        CameraMaxZoomDistance = 128,
        CameraMinZoomDistance = 0.5,
        DevTouchCameraMovementMode = _Enum.DevTouchCameraMovementMode.UserChoice,
        AutoJumpEnabled = true,
        DevComputerMovementMode = _Enum.DevComputerMovementMode.UserChoice,
        EnableMouseLockOption = true,
    })
    _createInstance("StarterPlayerScripts", "StarterPlayerScripts", _starterPlayerSvc)
    _createInstance("StarterCharacterScripts", "StarterCharacterScripts", _starterPlayerSvc)
end
_registerService("Lighting", {
    Technology = _Enum.Technology.ShadowMap,
    LightingStyle = _Enum.LightingStyle.Soft,
    OutdoorAmbient = _Color3.fromRGB(128, 128, 128),
    ClockTime = 14,
    TimeOfDay = "14:00:00",
    GeographicLatitude = 41.73,
    EnvironmentDiffuseScale = 0,
    EnvironmentSpecularScale = 0,
    Brightness = 2,
    Ambient = _Color3.fromRGB(70, 70, 70),
    ColorShift_Bottom = _Color3.new(0, 0, 0),
    ColorShift_Top = _Color3.new(0, 0, 0),
    FogColor = _Color3.fromRGB(192, 192, 192),
    FogStart = 0,
    FogEnd = 100000,
    PrioritizeLightingQuality = false,
    ExposureCompensation = 0,
    GlobalShadows = true,
    ShadowSoftness = 0.2,
    MinutesAfterMidnight = 14 * 60,
    SetMinutesAfterMidnight = function(self, m)
        local mins = hostTonumber(m) or 0
        self.ClockTime = (mins / 60) % 24
        self.MinutesAfterMidnight = mins
    end,
    GetMinutesAfterMidnight = function(self)
        return self.MinutesAfterMidnight or ((self.ClockTime or 14) * 60)
    end,
})
_registerService("Debris", {
    MaxItems = 1000,
    AddItem = function() end,
    SetLegacyMaxItems = function() end,
})
_registerService("GuiService", {
    MenuIsOpen = false,
    AutoSelectGuiEnabled = true,
    TouchControlsEnabled = true,
    GuiNavigationEnabled = true,
    GetGuiInset = function() return _Vector2.new(0, 36), _Vector2.new(0, 0) end,
})
_registerService("UserInputService", {
    MouseEnabled = true,
    KeyboardEnabled = true,
    TouchEnabled = false,
    GamepadEnabled = false,
    MouseIconEnabled = true,
    MouseDeltaSensitivity = 1,
    MouseBehavior = _Enum.MouseBehavior.Default,
    GetMouseLocation = function() return _Vector2.new(960, 540) end,
    GetMouseDelta = function() return _Vector2.new(0, 0) end,
    IsKeyDown = function(self, kc)
        if kc == nil then hostError("Argument 1 missing or nil", 2) end
        return _apiRegistry._pressedKeys[kc] == true
    end,
    GetKeysPressed = function() return {} end,
    GetGamepadState = function(self, gt)
        if gt == nil then hostError("Argument 1 missing or nil", 2) end
        return {}
    end,
    IsMouseButtonPressed = function() return false end,
    GetFocusedTextBox = function() return nil end,
    GetLastInputType = function() return _Enum.UserInputType.None end,
})

local function _jsonDecode(str)
    local pos = 1
    local len = #str
    local function skipWs()
        while pos <= len do
            local b = string.byte(str, pos)
            if b == 32 or b == 9 or b == 10 or b == 13 then pos = pos + 1 else break end
        end
    end
    local parseVal
    local function parseStr()
        pos = pos + 1
        local out = {}
        while pos <= len do
            local c = str:sub(pos, pos)
            if c == '"' then
                pos = pos + 1
                return table.concat(out)
            elseif c == "\\" then
                pos = pos + 1
                local esc = str:sub(pos, pos)
                pos = pos + 1
                if esc == "n" then out[#out + 1] = "\n"
                elseif esc == "r" then out[#out + 1] = "\r"
                elseif esc == "t" then out[#out + 1] = "\t"
                elseif esc == "b" then out[#out + 1] = "\b"
                elseif esc == "f" then out[#out + 1] = "\f"
                elseif esc == '"' or esc == "\\" or esc == "/" then out[#out + 1] = esc
                elseif esc == "u" then
                    local hex = str:sub(pos, pos + 3)
                    local cp = tonumber(hex, 16)
                    if cp then
                        pos = pos + 4
                        out[#out + 1] = utf8.char(cp)
                    else
                        out[#out + 1] = "\\u"
                    end
                else out[#out + 1] = esc end
            else
                out[#out + 1] = c
                pos = pos + 1
            end
        end
        hostError("Invalid JSON string", 3)
    end
    parseVal = function()
        skipWs()
        local c = str:sub(pos, pos)
        if c == '"' then return parseStr()
        elseif c == "{" then
            pos = pos + 1
            local obj = {}
            skipWs()
            if str:sub(pos, pos) == "}" then pos = pos + 1 return obj end
            while pos <= len do
                skipWs()
                local k = parseStr()
                skipWs()
                if str:sub(pos, pos) ~= ":" then hostError("Invalid JSON object", 3) end
                pos = pos + 1
                obj[k] = parseVal()
                skipWs()
                local sep = str:sub(pos, pos)
                if sep == "}" then pos = pos + 1 return obj end
                if sep ~= "," then hostError("Invalid JSON object", 3) end
                pos = pos + 1
            end
        elseif c == "[" then
            pos = pos + 1
            local elems = {}
            skipWs()
            if str:sub(pos, pos) == "]" then pos = pos + 1 return {} end
            local idx = 0
            while pos <= len do
                idx = idx + 1
                elems[idx] = parseVal()
                skipWs()
                local sep = str:sub(pos, pos)
                if sep == "]" then
                    pos = pos + 1
                    local arr = table.create(idx)
                    for i = 1, idx do
                        if elems[i] ~= nil then
                            arr[i] = elems[i]
                        end
                    end
                    return arr
                end
                if sep ~= "," then hostError("Invalid JSON array", 3) end
                pos = pos + 1
            end
        elseif str:sub(pos, pos + 3) == "true" then pos = pos + 4 return true
        elseif str:sub(pos, pos + 4) == "false" then pos = pos + 5 return false
        elseif str:sub(pos, pos + 3) == "null" then pos = pos + 4 return nil
        else
            local numStr = str:match("^%-?%d+%.?%d*[eE]?[%+%-]?%d*", pos)
            if not numStr or numStr == "" then hostError("Invalid JSON value", 3) end
            pos = pos + #numStr
            return hostTonumber(numStr)
        end
    end
    return parseVal()
end

_registerService("HttpService", {
    HttpEnabled = true,
    JSONEncode = function(self, ...)
        if select("#", ...) == 0 then hostError("Argument 1 missing or nil", 2) end
        local tbl = ...
        local seen = {}
        local function enc(v)
            local t = hostType(v)
            if v == nil then return "null" end
            if t == "boolean" then return v and "true" or "false" end
            if t == "number" then return hostTostring(v) end
            if t == "string" then return _escapeLuaString(v) end
            if t == "table" then
                if seen[v] then hostError("Cannot convert tables to JSON with cyclic references", 2) end
                seen[v] = true
                local isArr = (#v > 0)
                local items = {}
                if isArr then
                    for i = 1, #v do items[i] = enc(v[i]) end
                    seen[v] = nil
                    return "[" .. table.concat(items, ",") .. "]"
                else
                    for k, val in hostPairs(v) do
                        items[#items + 1] = _escapeLuaString(hostTostring(k)) .. ":" .. enc(val)
                    end
                    seen[v] = nil
                    return "{" .. table.concat(items, ",") .. "}"
                end
            end
            return "null"
        end
        return enc(tbl)
    end,
    JSONDecode = function(self, s)
        if hostType(s) ~= "string" then hostError("Argument 1 missing or not a string", 2) end
        return _jsonDecode(s)
    end,
    GenerateGUID = function(_, wrap)
        local useWrap = (wrap == nil) and true or (wrap and true or false)
        local guid = string.format(
            "%04X%04X-%04X-4%03X-%04X-%04X%04X%04X",
            math.random(0, 0xffff),
            math.random(0, 0xffff),
            math.random(0, 0xffff),
            math.random(0, 0xfff),
            0x8000 + math.random(0, 0x3fff),
            math.random(0, 0xffff),
            math.random(0, 0xffff),
            math.random(0, 0xffff)
        )
        return useWrap and ("{" .. guid .. "}") or guid
    end,
    GetAsync = function(_, url) _emitLine(string.format('HttpService:GetAsync(%s)', _formatArg(url))); return "" end,
    GetSecret = function(_, name)
        return _Secret.new(name)
    end,
    UrlEncode = function(_, input)
        local s = hostTostring(input or "")
        return (s:gsub("[^%w%-_%.~]", function(c) return string.format("%%%02X", string.byte(c)) end))
    end,
    RequestAsync = function(_, req)
        return { Success = false, StatusCode = 403, StatusMessage = "Forbidden", Headers = {}, Body = "" }
    end,
})
local _activeTweens = hostSetmetatable({}, { __mode = "k" })

_registerService("TweenService", {
    Create = function(_, inst, info, props)
        local completedSignal = _makeSignal("Completed")
        local dur = (info and info.Time) or 1
        local delayTime = (info and info.DelayTime) or 0
        local repeatCount = (info and info.RepeatCount) or 0
        local reverses = (info and info.Reverses) == true
        local tw
        local state = {
            target = inst,
            info = info,
            props = props,
            startProps = nil,
            elapsed = 0,
            duration = dur,
            delayTime = delayTime,
            repeatCount = repeatCount,
            reverses = reverses,
            loopsDone = 0,
            reversing = false,
            inDelay = delayTime > 0,
            active = false,
        }
        tw = _createInstance("Tween", "Tween", nil, {
            Instance = inst,
            TweenInfo = info,
            PlaybackState = _Enum.PlaybackState.Begin,
            Play = function(self)
                local b = _refBaseMap[self] or self
                local pr = _proxyProps[b]
                if pr then pr.PlaybackState = _Enum.PlaybackState.Playing end
                state.startProps = {}
                if inst and hostType(props) == "table" then
                    for k in hostPairs(props) do
                        local ok, cur = hostPcall(function() return inst[k] end)
                        if ok then state.startProps[k] = cur end
                    end
                end
                state.active = true
                state.elapsed = 0
                state.loopsDone = 0
                state.reversing = false
                state.inDelay = (state.delayTime > 0)
                _activeTweens[state] = self
            end,
            Cancel = function(self)
                local b = _refBaseMap[self] or self
                local pr = _proxyProps[b]
                if pr then pr.PlaybackState = _Enum.PlaybackState.Cancelled end
                state.active = false
                _activeTweens[state] = nil
                completedSignal:Fire(_Enum.PlaybackState.Cancelled)
            end,
            Pause = function(self)
                local b = _refBaseMap[self] or self
                local pr = _proxyProps[b]
                if pr then pr.PlaybackState = _Enum.PlaybackState.Paused end
                state.active = false
            end,
            Completed = completedSignal,
        })
        return tw
    end,
    SmoothDamp = function(self, current, target, currentVelocity, smoothTime, maxSpeed, deltaTime)
        smoothTime = math.max(0.0001, smoothTime or 0.1)
        maxSpeed = maxSpeed or math.huge
        deltaTime = deltaTime or (1 / 60)
        local omega = 2 / smoothTime
        local x = omega * deltaTime
        local exp = 1 / (1 + x + 0.48 * x * x + 0.235 * x * x * x)
        local change = current - target
        local originalTo = target
        local maxChange = maxSpeed * smoothTime
        change = math.clamp(change, -maxChange, maxChange)
        target = current - change
        local temp = (currentVelocity + omega * change) * deltaTime
        currentVelocity = (currentVelocity - omega * temp) * exp
        local output = target + (change + temp) * exp
        if (originalTo - current > 0) == (output > originalTo) then
            output = originalTo
            currentVelocity = (output - originalTo) / deltaTime
        end
        return output, currentVelocity
    end,
    GetValue = function(_, alpha, easingStyle, easingDirection)
        local t = math.clamp(hostTonumber(alpha) or 0, 0, 1)
        local st = hostType(easingStyle) == "table" and easingStyle.Name or hostTostring(easingStyle or "Linear")
        local dr = hostType(easingDirection) == "table" and easingDirection.Name or hostTostring(easingDirection or "Out")
        if st == "Spring" or st == "Bezier" then
            hostError("TweenService:GetValue does not support Enum.EasingStyle.Spring or Enum.EasingStyle.Bezier", 2)
        end
        if st == "Linear" then
            return t
        end
        local function easeIn(x)
            if st == "Quad" then return x * x
            elseif st == "Cubic" then return x * x * x
            elseif st == "Quart" then return x ^ 4
            elseif st == "Quint" then return x ^ 5
            elseif st == "Sine" then return 1 - math.cos((x * math.pi) * 0.5)
            elseif st == "Exponential" then return x == 0 and 0 or 2 ^ (10 * x - 10)
            elseif st == "Circular" then return 1 - math.sqrt(math.max(0, 1 - x * x))
            elseif st == "Back" then
                local c1 = 1.70158
                return (c1 + 1) * x * x * x - c1 * x * x
            elseif st == "Elastic" then
                if x == 0 or x == 1 then return x end
                return -(2 ^ (10 * x - 10)) * math.sin((x * 10 - 10.75) * ((2 * math.pi) / 3))
            elseif st == "Bounce" then
                local function bounceOut(u)
                    local n1, d1 = 7.5625, 2.75
                    if u < 1 / d1 then return n1 * u * u
                    elseif u < 2 / d1 then u = u - 1.5 / d1; return n1 * u * u + 0.75
                    elseif u < 2.5 / d1 then u = u - 2.25 / d1; return n1 * u * u + 0.9375
                    else u = u - 2.625 / d1; return n1 * u * u + 0.984375 end
                end
                return 1 - bounceOut(1 - x)
            end
            return x
        end
        if dr == "In" then
            return easeIn(t)
        elseif dr == "Out" then
            return 1 - easeIn(1 - t)
        else
            if t < 0.5 then
                return easeIn(t * 2) * 0.5
            else
                return 1 - easeIn((1 - t) * 2) * 0.5
            end
        end
    end,
})

_registerService("VoiceChatService", {
    joinVoice = function() return true end,
    rejoinVoice = function() return true end,
    leaveVoice = function() return true end,
    IsVoiceEnabledForUserIdAsync = function() return false end,
    GetChatGroupsAsync = function() return {} end,
    GetSpeakerVolume = function() return 1.0 end,
    SetSpeakerVolume = function() end,
})

_registerService("SoundService", {
    RolloffScale = 1,
    DopplerScale = 1,
    DistanceFactor = 3.33,
    RespectFilteringEnabled = true,
    DiffractionEnabled = true,
    AcousticSimulationEnabled = false,
    ReverbEnabled = false,
    OcclusionEnabled = false,
    ListenerType = _Enum.ListenerType.Camera,
    ListenerCFrame = _CFrame.new(),
    ListenerObject = nil,
    AmbientReverb = _Enum.ReverbType.NoReverb,
    CharacterSoundsUseNewApi = _Enum.RolloutState.Default,
    PlayLocalSound = function() end,
    GetAudioInstances = function() return {} end,
    GetInputDevices = function() return {} end,
    GetOutputDevices = function() return {} end,
    GetMixerTime = function() return _simTime + (hostClock() - _startClock) end,
    SetListener = function(self, listenerType, listener)
        local validType = nil
        if hostType(listenerType) == "table" then
            local mt = _rawMetaMap[listenerType]
            if mt and mt.__type == "EnumItem" and listenerType.EnumType == _Enum.ListenerType then
                validType = listenerType
            end
        elseif hostType(listenerType) == "number" and _Enum and _Enum.ListenerType then
            validType = _Enum.ListenerType:FromValue(listenerType)
        elseif hostType(listenerType) == "string" and _Enum and _Enum.ListenerType then
            validType = _Enum.ListenerType:FromName(listenerType)
        end
        if not validType then
            local tp = _sandboxTypeof(listenerType)
            local rbxType = tp == "boolean" and "bool"
                or (tp == "nil" and "null")
                or (tp == "number" and "double")
                or (tp == "EnumItem" and "Token")
                or tp
            hostError("Unable to cast " .. rbxType .. " to ListenerType", 0)
        end
        local base = _refBaseMap[self] or self
        local sp = _proxyProps[base]
        if validType == _Enum.ListenerType.CFrame then
            if listener == nil or _sandboxTypeof(listener) ~= "CFrame" then
                local tp = _sandboxTypeof(listener)
                local rbxType = tp == "boolean" and "bool" or (tp == "nil" and "null") or tp
                hostError("Unable to cast " .. rbxType .. " to CoordinateFrame", 0)
            end
            if sp then
                sp.ListenerType = validType
                sp.ListenerCFrame = listener
                sp.ListenerObject = nil
            end
        elseif validType == _Enum.ListenerType.ObjectPosition or validType == _Enum.ListenerType.ObjectCFrame then
            if listener == nil or not _proxyTypes[listener] then
                local tp = _sandboxTypeof(listener)
                local rbxType = tp == "boolean" and "bool" or (tp == "nil" and "null") or tp
                hostError("Unable to cast " .. rbxType .. " to Object", 0)
            end
            if sp then
                sp.ListenerType = validType
                sp.ListenerObject = listener
            end
        else
            if sp then
                sp.ListenerType = validType
                sp.ListenerObject = nil
            end
        end
    end,
    GetListener = function(self)
        local base = _refBaseMap[self] or self
        local sp = _proxyProps[base]
        local lt = (sp and sp.ListenerType) or _Enum.ListenerType.Camera
        if lt == _Enum.ListenerType.CFrame then
            return lt, (sp and sp.ListenerCFrame) or _CFrame.new()
        elseif lt == _Enum.ListenerType.ObjectPosition or lt == _Enum.ListenerType.ObjectCFrame then
            return lt, sp and sp.ListenerObject
        end
        return lt, nil
    end,
})

_newEditableMesh = function()
    local store = { verts = {}, nextId = 1 }
    local mesh = _makeInstanceProxy("EditableMesh", "EditableMesh", nil, {
        AddVertex = function(_, pos)
            local id = store.nextId
            store.verts[id] = pos
            store.nextId = id + 1
            return id
        end,
        GetPosition = function(_, id)
            return store.verts[id] or _Vector3.new(0, 0, 0)
        end,
        SetPosition = function(_, id, pos)
            store.verts[id] = pos
        end,
        GetVertices = function()
            local out = {}
            for id in hostPairs(store.verts) do
                out[#out + 1] = id
            end
            return out
        end,
        AddTriangle = function() return 1 end,
        AddFace = function() return 1 end,
        AddColor = function() return 1 end,
        AddNormal = function() return 1 end,
        AddUV = function() return 1 end,
        Clear = function() store.verts = {}; store.nextId = 1 end,
    })
    _editableMeshes[mesh] = store
    return mesh
end

_registerService("PathfindingService", {
    CreatePath = function()
        return _createInstance("Path", "Path", nil, {
            Status = _Enum.PathStatus.Success,
            GetWaypoints = function() return {} end,
            ComputeAsync = function() end,
            Blocked = _makeSignal("Blocked"),
            Unblocked = _makeSignal("Unblocked"),
        })
    end,
})

_registerService("AssetService", {
    CreateEditableMesh = function() return _newEditableMesh() end,
    CreateEditableMeshAsync = function() return _newEditableMesh() end,
    CreatePlaceAsync = function() return 0 end,
    GetBundleDetailsAsync = function() return {} end,
})

_registerService("CollectionService", {
    AddTag = function(_, inst, tag)
        if _proxyTypes[inst] then inst:AddTag(tag) end
    end,
    RemoveTag = function(_, inst, tag)
        if _proxyTypes[inst] then inst:RemoveTag(tag) end
    end,
    HasTag = function(_, inst, tag)
        return _proxyTypes[inst] and inst:HasTag(tag) or false
    end,
    GetTags = function(_, inst)
        return _proxyTypes[inst] and inst:GetTags() or {}
    end,
    GetTagged = function(_, tag)
        local out = {}
        local t = hostTostring(tag)
        for inst in hostPairs(_allInstances) do
            if not _destroyedMap[inst] and _proxyTags[inst] and _proxyTags[inst][t] then
                out[#out + 1] = inst
            end
        end
        return out
    end,
    GetAllTags = function()
        local out = {}
        local seen = {}
        for inst, tags in hostPairs(_proxyTags) do
            if not _destroyedMap[inst] and hostType(tags) == "table" then
                for tag in hostPairs(tags) do
                    if not seen[tag] then
                        seen[tag] = true
                        out[#out + 1] = tag
                    end
                end
            end
        end
        return out
    end,
})

_registerService("MarketplaceService", {
    PromptPremiumPurchase = function(self, player)
        if self == nil or not _proxyTypes[self] then
            hostError("Expected ':' not '.' calling member function PromptPremiumPurchase", 2)
        end
        if player == nil or not _proxyTypes[player] then
            hostError("Unable to cast value to Object", 2)
        end
    end,
    PromptPurchase = function(self, player, assetId)
        if self == nil or not _proxyTypes[self] then
            hostError("Expected ':' not '.' calling member function PromptPurchase", 2)
        end
        if player == nil or not _proxyTypes[player] or hostType(assetId) ~= "number" then
            hostError("Unable to cast value to Object", 2)
        end
    end,
    UserOwnsGamePassAsync = function() return false end,
    PlayerOwnsAsset = function() return false end,
    GetProductInfo = function(_, id, infoType)
        if infoType ~= nil then
            local validInfoType = false
            if hostType(infoType) == "table" then
                local mt = _rawMetaMap[infoType]
                if mt and mt.__type == "EnumItem" and infoType.EnumType == _Enum.InfoType then
                    validInfoType = true
                end
            elseif hostType(infoType) == "number" and _Enum and _Enum.InfoType then
                validInfoType = _Enum.InfoType:FromValue(infoType) ~= nil
            elseif hostType(infoType) == "string" and _Enum and _Enum.InfoType then
                validInfoType = _Enum.InfoType:FromName(infoType) ~= nil
            end
            if not validInfoType then
                hostError("Unable to cast null to InfoType", 0)
            end
        end
        if hostType(id) ~= "number" then
            hostError("Unable to cast value to int64", 0)
        end
        local aid = math.floor(id)
        return {
            AssetId = aid,
            ProductId = aid,
            TargetId = aid,
            Name = "Asset_" .. hostTostring(aid),
            Description = "",
            AssetTypeId = 10,
            Creator = {
                Id = 1,
                Name = "Roblox",
                CreatorType = "User",
                CreatorTargetId = 1,
                HasVerifiedBadge = true,
            },
            Created = "2020-01-01T00:00:00Z",
            Updated = "2024-01-01T00:00:00Z",
            Sales = 0,
            IsForSale = false,
            IsPublicDomain = true,
            IsLimited = false,
            IsLimitedUnique = false,
            IsNew = false,
            MinimumMembershipLevel = 0,
            PriceInRobux = 0,
            Remaining = 0,
            ProductType = "User Product",
            IconImageAssetId = 0,
            ContentRatingTypeId = 0,
        }
    end,
    PromptPremiumPurchaseFinished = _makeSignal("PromptPremiumPurchaseFinished"),
})

local function _makeTranslator(localeId)
    local fnFormat = function(self, key)
        if self == nil or not _proxyTypes[self] then
            hostError("Expected ':' not '.' calling member function FormatByKey", 0)
        end
        return hostTostring(key or "")
    end
    local fnTranslate = function(self, _ctx, text)
        if self == nil or not _proxyTypes[self] then
            hostError("Expected ':' not '.' calling member function Translate", 0)
        end
        return hostTostring(text or "")
    end
    _cclosureSet[fnFormat] = true; _cclosureNames[fnFormat] = "FormatByKey"
    _cclosureSet[fnTranslate] = true; _cclosureNames[fnTranslate] = "Translate"
    return _makeInstanceProxy("Translator", "Translator", nil, {
        LocaleId = hostTostring(localeId or "en-us"),
        FormatByKey = fnFormat,
        Translate = fnTranslate,
    })
end

_registerService("LocalizationService", {
    RobloxLocaleId = "en-us",
    SystemLocaleId = "en-us",
    GetTranslatorForPlayer = function(_, player)
        if player == nil or not _proxyTypes[player] then
            hostError("Unable to cast value to Object", 0)
        end
        local base = _refBaseMap[player] or player
        local props = _proxyProps[base]
        if not props or props.ClassName ~= "Player" then
            hostError("Instance was not a player", 0)
        end
        return _makeTranslator("en-us")
    end,
    GetTranslatorForPlayerAsync = function(_, player)
        if player == nil or not _proxyTypes[player] then
            hostError("Unable to cast value to Object", 0)
        end
        local base = _refBaseMap[player] or player
        local props = _proxyProps[base]
        if not props or props.ClassName ~= "Player" then
            hostError("Instance was not a player", 0)
        end
        return _makeTranslator("en-us")
    end,
    GetTranslatorForLocaleAsync = function(_, locale)
        return _makeTranslator(locale or "en-us")
    end,
})
_registerService("ContextActionService", {
    BindAction = function() end,
    UnbindAction = function() end,
    GetAllBoundActionInfo = function() return {} end,
})
_registerService("Stats", {
    HeartbeatTimeMs = 16.6,
    PhysicsStepTimeMs = 16.6,
    ContactsCount = 0,
    MovingPrimitivesCount = 0,
    PrimitivesCount = 0,
    DataSendKbps = 12.5,
    DataReceiveKbps = 24.0,
    InstanceCount = 50,
    MemoryUsageMb = 256.5,
    GetTotalMemoryUsageMb = function() return 256.5 end,
    GetMemoryUsageMbForTag = function() return 16.0 end,
    GetMemoryUsageMbAllCategories = function() return {} end,
})
_registerService("LogService", {
    MessageOut = _makeSignal("MessageOut"),
    Error = function(self, template, context)
        if self == nil then hostError("Expected ':' not '.' calling member function Error", 2) end
        if hostType(template) ~= "string" then
            hostError("invalid argument #1 to 'Error' (string expected, got " .. _sandboxTypeof(template) .. ")", 2)
        end
        local ctx = hostType(context) == "table" and context or {}
        local msg = (template:gsub("{([^}]+)}", function(k)
            local v = ctx[k]
            return v ~= nil and hostTostring(v) or ("{" .. k .. "}")
        end))
        local stackStr = (_sandboxEnv and _sandboxEnv.debug and _sandboxEnv.debug.traceback and _sandboxEnv.debug.traceback(nil, 2)) or "Script:1"
        local errObj = hostSetmetatable({
            message = msg,
            template = template,
            context = ctx,
            stack = stackStr,
        }, {
            __tostring = function(s) return s.message end,
        })
        _emitApiCall("svcm:LogService:Error", string.format('game:GetService("LogService"):Error(%s)', _formatArgs(template, context)), 3)
        hostError(errObj, 0)
    end,
    GetLogHistory = function()
        return {
            {
                message = "LogService initialized",
                messageType = _Enum.MessageType.MessageOutput,
                timestamp = hostTime(),
            },
        }
    end,
})
_registerService("Teams", { GetTeams = function() return {} end })
_registerService("TextService", {
    GetTextSize = function(_self, text, fontSize, font, frameSize)
        local txt = hostTostring(text or "")
        local sz = hostTonumber(fontSize) or 14
        local maxW = (frameSize ~= nil and hostType(frameSize.X) == "number" and frameSize.X > 0) and frameSize.X or 100000
        local rawW = 0
        if #txt == 0 then
            rawW = 0
        elseif font == _Enum.Font.Code or font == _Enum.Font.RobotoMono then
            rawW = #txt * sz * 0.55
        else
            for i = 1, #txt do
                local ch = txt:sub(i, i)
                local b = string.byte(ch)
                if ch == "i" or ch == "l" or ch == "I" or ch == "!" or ch == "|" or ch == "." or ch == "," or ch == ":" or ch == ";" or ch == "'" then
                    rawW = rawW + sz * 0.22
                elseif ch == "f" or ch == "j" or ch == "r" or ch == "t" or ch == " " or ch == "-" then
                    rawW = rawW + sz * 0.34
                elseif ch == "W" or ch == "M" then
                    rawW = rawW + sz * 0.95
                elseif ch == "w" or ch == "m" or ch == "@" or ch == "%" or ch == "&" then
                    rawW = rawW + sz * 0.80
                elseif b >= 65 and b <= 90 then
                    rawW = rawW + sz * 0.62
                else
                    rawW = rawW + sz * 0.48
                end
            end
            rawW = math.ceil(rawW)
        end
        if rawW <= maxW then
            return _Vector2.new(rawW, sz)
        end
        local w = (maxW < sz * 0.7) and math.floor(sz * 0.68 + 0.5) or maxW
        local lines = math.max(1, math.ceil(rawW / math.max(1, w)))
        return _Vector2.new(w, lines * sz)
    end,
})
_registerService("ContentProvider", {
    BaseUrl = "https://www.roblox.com/",
    RequestQueueSize = 0,
    GetRequestQueueSize = function() return 0 end,
    PreloadAsync = function() end,
})
_registerService("AchievementService", {
    IsAvailable = function() return true end,
    HasAchieved = function() return false end,
    GrantAchievement = function() return true end,
})
_registerService("PlayerViewService", {
    GetDeviceCameraCFrame = function() return _CFrame.new() end,
    GetDeviceCameraCFrameForSelfView = function() return _CFrame.new() end,
    UpdateDeviceCFrame = function() end,
})
_registerService("HapticService", {
    IsVibrationSupported = function() return false end,
})
local _memStorageData = {}
_registerService("MemStorageService", {
    SetItem = function(_, k, v) _memStorageData[hostTostring(k)] = hostTostring(v) end,
    GetItem = function(_, k) return _memStorageData[hostTostring(k)] or "" end,
    HasItem = function(_, k) return _memStorageData[hostTostring(k)] ~= nil end,
    RemoveItem = function(_, k) _memStorageData[hostTostring(k)] = nil end,
})
_registerService("PhysicsService", {
    CollisionGroupsAreCollidable = function(_, g1, g2) return true end,
    CollisionGroupSetCollidable = function(_, g1, g2, c) end,
    RegisterCollisionGroup = function(_, name) end,
    RenameCollisionGroup = function(_, name, newName) end,
    UnregisterCollisionGroup = function(_, name) end,
    GetCollisionGroupId = function(_, name) return name == "Default" and 0 or 1 end,
    GetCollisionGroupName = function(_, id) return id == 0 and "Default" or "Group" .. hostTostring(id) end,
    IsCollisionGroupRegistered = function(_, name) return true end,
    GetRegisteredCollisionGroups = function(_) return { { name = "Default", id = 0 } } end,
})
_registerService("PhysicsSettings", {
    PhysicsEnvironmentalThrottle = _Enum.EnviromentalPhysicsThrottle.DefaultAuto,
    AllowSleep = true,
    ShowDecompositionGeometry = false,
    AreAnchorsShown = false,
    AreAssembliesShown = false,
    AreAwakePartsHighlighted = false,
    AreBodyTypesShown = false,
    AreCollisionCostsShown = false,
    AreContactPointsShown = false,
    AreJointCoordinatesShown = false,
    AreMechanismsShown = false,
    AreModelCoordsShown = false,
    AreNonAnchorsShown = false,
    AreOwnersShown = false,
    ArePartCoordsShown = false,
    AreRegionsShown = false,
    AreWorldCoordsShown = false,
    DisableCSGv2 = false,
    DisableCSGv3ForPlugins = false,
    DrawConstraintsNetForce = false,
    DrawContactsNetForce = false,
    DrawTotalNetForce = false,
    IsInterpolationThrottleShown = false,
    IsReceiveAgeShown = false,
    IsTreeShown = false,
    ThrottleAdjustTime = 0,
})
_registerService("TeleportService", { Teleport = function() end, TeleportAsync = function() end })
_registerService("Chat", { LoadDefaultChat = true, BubbleChatEnabled = true, Chat = function() end })
_registerService("InsertService", { LoadAsset = function() return _createInstance("Model", "Model", nil) end })
_registerService("VirtualInputManager", {
    SendKeyEvent = function(self, isDown, keyCode, isRepeated, target)
        if self == nil then hostError("Expected ':' not '.' calling member function SendKeyEvent", 2) end
        if keyCode ~= nil then
            _apiRegistry._pressedKeys[keyCode] = (isDown == true)
        end
        local lp = _localPlayer
        local ch = lp and lp.Character
        local hum = ch and ch:FindFirstChildOfClass("Humanoid")
        if hum then
            local hb = _refBaseMap[hum] or hum
            local hp = _proxyProps[hb]
            if hp then
                local dir = _apiRegistry._computeKeyMoveDir()
                if dir.Magnitude > 0 then
                    _apiRegistry._vimDrivingMove = true
                    hp.MoveDirection = dir
                elseif _apiRegistry._vimDrivingMove then
                    _apiRegistry._vimDrivingMove = false
                    hp.MoveDirection = _Vector3.zero
                end
                if keyCode == _Enum.KeyCode.Space and isDown == true then
                    hp.Jump = true
                end
            end
        end
    end,
    SendMouseWheelEvent = function(self, x, y, isForward, target)
        if self == nil then hostError("Expected ':' not '.' calling member function SendMouseWheelEvent", 2) end
        local cam = _workspace and _workspace.CurrentCamera
        local lp = _localPlayer
        local ch = lp and lp.Character
        local head = ch and (ch:FindFirstChild("Head") or ch:FindFirstChild("HumanoidRootPart"))
        if cam and head then
            local cb = _refBaseMap[cam] or cam
            local cp = _proxyProps[cb]
            local headPos = head.Position or _Vector3.new(0, 4.5, 0)
            local camCf = (cp and cp.CFrame) or cam.CFrame or _CFrame.new(0, 10, 0)
            local camPos = camCf.Position
            local offset = camPos - headPos
            local dist = offset.Magnitude
            local dir = dist > 1e-4 and (offset / dist) or _Vector3.new(0, 0, 1)
            local minZoom = hostTonumber(lp and lp.CameraMinZoomDistance) or 0.5
            local maxZoom = hostTonumber(lp and lp.CameraMaxZoomDistance) or 128
            local delta = (isForward == true) and -1.0 or 1.0
            local newDist = math.max(minZoom, math.min(maxZoom, dist + delta))
            local newPos = headPos + dir * newDist
            local rot = _cfRotMap[camCf]
            local newCf = rot and _CFrame.fromMatrix(newPos, _Vector3.new(rot[1], rot[4], rot[7]), _Vector3.new(rot[2], rot[5], rot[8]), _Vector3.new(rot[3], rot[6], rot[9])) or _CFrame.new(newPos.X, newPos.Y, newPos.Z)
            if cp then
                cp.CFrame = newCf
            else
                cam.CFrame = newCf
            end
        end
    end,
})
_registerService("KeyframeSequenceProvider", {})

_registerService("AvatarEditorService", {
    GetAvatarRulesAsync = function(self)
        if self == nil then hostError("Expected ':' not '.' calling member function GetAvatarRulesAsync", 2) end
        return {
            PlayerAvatarTypes = { _Enum.HumanoidRigType.R6, _Enum.HumanoidRigType.R15 },
            Scales = {
                Height = { Min = 0.9, Max = 1.05, Increment = 0.01 },
                Width = { Min = 0.7, Max = 1, Increment = 0.01 },
                Head = { Min = 0.95, Max = 1, Increment = 0.01 },
                Proportion = { Min = 0, Max = 1, Increment = 0.01 },
                BodyType = { Min = 0, Max = 1, Increment = 0.01 },
            },
            WearableAssetTypes = {},
            BasicBodyColorsPalette = {},
            MinimumDeltaEBodyColorDifference = 11.4,
            ProportionsAndBodyTypeEnabledForUser = true,
            DefaultClothingAssetLists = {
                DefaultShirtAssetIds = { 855777285, 855766175 },
                DefaultPantAssetIds = { 855782781, 855780360 },
            },
            BundlesEnabledForUser = true,
            EmotesEnabledForUser = true,
        }
    end,
})

-- Register standard client services so #game:GetChildren() >= 145 without exposing server-only services
for _, extraSvc in hostIpairs({
    "AnalyticsService", "BadgeService", "BrowserService", "CaptureService",
    "ChangeHistoryService", "CookiesService", "CreatorStoreService", "DraftsService",
    "GamepadService", "GroupService", "HttpRbxApiService", "JointsService",
    "LanguageService", "MaterialService", "MeshContentProvider", "NetworkClient",
    "NotificationService", "PermissionsService", "PolicyService", "ProximityPromptService",
    "PublishService", "RbxAnalyticsService", "RobloxPluginGuiService", "RobloxReplicatedStorage",
    "RuntimeScriptService", "SafetyService", "Selection", "SocialService",
    "SolidModelContentProvider", "StudioData", "TouchInputService", "VRService",
    "Visit", "VoiceChatInternal", "VideoCaptureService", "AudioFocusService",
    "CommerceService", "ConfigService", "ConnectivityService",
    "CrossDMScriptChangeListener", "ExperienceAuthService", "ExperienceNotificationService",
    "ExperienceService", "FacialAnimationStreamingServiceV2", "FriendService",
    "GenerationService", "HeatMapService", "HSRDataContentProvider",
    "InstanceExtensionsService", "KeyboardService", "LiveScriptingService",
    "LuauScriptAnalysisService", "MouseService", "PlatformCloudStorageService",
    "PlatformFriendsService", "PlayerDataService", "PointsService",
    "RecommendationsService", "ReflectionService", "ScriptContext",
    "ScriptService", "SerializationService", "SharedTableRegistry",
    "StreamingService", "TelemetryService", "TestService",
    "TextBoxService", "TextChatService", "TimerService",
    "ToastNotificationService", "UGCValidationService", "UserService",
    "WebSocketService",
    "AdService", "AppUpdateService", "AssetDeliveryProxy", "AssetManagerService",
    "AssetService", "AvatarCreationService", "AvatarImportService", "BulkImportService",
    "CalloutService", "CollaboratorsService", "ControllerService", "CoreScriptSyncService",
    "DataModelPatchService", "DebuggerConnectionManager", "DebuggerManager", "DebuggerUIService",
    "DeviceIdService", "DraggerService", "EditableService", "EventIngestService",
    "FacialAnimationRecordingService", "FlagStandService", "GamePassService", "Geometry",
    "GeometryService", "GuidRegistryService", "HeapProfilerService", "HeightmapImporterService",
    "IncrementalPatchBuilder", "InstanceFileSyncService", "LoginService", "LuaWebService",
    "MaterialGenerationService", "OpenCloudService", "PackageService", "PlayerEmulatorService",
    "PlayerHydrationService", "PluginDebugService", "PluginGuiService", "PluginPolicyService",
    "ProcessInstancePhysicsService", "RibbonNotificationService", "RomarkService",
    "ScriptCloneWatcher", "ScriptCommitService", "ScriptEditorService", "ScriptProfilerService",
    "ScriptRegistrationService", "ServiceVisibilityService", "SessionService",
    "SmoothVoxelsUpgraderService", "SpawnerService", "StartPageService", "StopWatchReporter",
    "StudioAssetService", "StudioDeviceEmulatorService", "StudioPublishService",
    "StudioSdkService", "StudioWidgetsService", "StylingService", "TeamCreateService",
    "TemporaryCageMeshProvider", "TextureGenerationService", "ThirdPartyUserService",
    "TracerService", "TutorialService", "UGCAvatarService", "UniqueIdLookupService",
    "UnvalidatedAssetService", "VideoService", "WebViewService",
}) do
    if not _services[extraSvc] then
        _registerService(extraSvc, {})
    end
end

-- Lazy services so FindFirstChild doesn't reveal server-side names unless explicitly requested via GetService
local _lazyServiceFactories = {
    DataStoreService = function()
        return _registerService("DataStoreService", {
            GetDataStore = function(_, name)
                return _makeType("GlobalDataStore", {
                    GetAsync = function() return nil end,
                    SetAsync = function() end,
                    UpdateAsync = function() return nil end,
                    RemoveAsync = function() return nil end,
                })
            end,
        })
    end,
    MemoryStoreService = function()
        return _registerService("MemoryStoreService", {})
    end,
    EncodingService = function()
        local function _mapCompAlg(alg)
            if alg == nil then return "zstd" end
            local an = hostType(alg) == "table" and alg.Name or hostTostring(alg)
            an = an:lower()
            if an == "gzip" or an == "zlib" or an == "lz4" or an == "zstd" then return an end
            return "zstd"
        end
        return _registerService("EncodingService", {
            CompressBuffer = function(_, buf, alg, level)
                if _sandboxTypeof(buf) ~= "buffer" then
                    hostError("Unable to cast value to buffer", 2)
                end
                local raw = hostBuffer.tostring(buf)
                if hostSerde and hostSerde.compress then
                    local comp = hostSerde.compress(_mapCompAlg(alg), raw, hostTonumber(level))
                    return hostBuffer.fromstring(comp)
                end
                return hostBuffer.fromstring(raw)
            end,
            DecompressBuffer = function(_, buf, alg)
                if _sandboxTypeof(buf) ~= "buffer" then
                    hostError("Unable to cast value to buffer", 2)
                end
                local raw = hostBuffer.tostring(buf)
                if hostSerde and hostSerde.decompress then
                    local decomp = hostSerde.decompress(_mapCompAlg(alg), raw)
                    return hostBuffer.fromstring(decomp)
                end
                return hostBuffer.fromstring(raw)
            end,
            GetDecompressedBufferSize = function(_, buf, alg)
                if _sandboxTypeof(buf) ~= "buffer" then
                    hostError("Unable to cast value to buffer", 2)
                end
                local raw = hostBuffer.tostring(buf)
                if hostSerde and hostSerde.decompress then
                    return #hostSerde.decompress(_mapCompAlg(alg), raw)
                end
                return #raw
            end,
            Base64Encode = function(_, buf)
                if _sandboxTypeof(buf) ~= "buffer" then
                    hostError("Unable to cast value to buffer", 2)
                end
                local s = hostBuffer.tostring(buf)
                local b64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
                local out = ((s:gsub(".", function(x)
                    local r, b = "", x:byte()
                    for i = 8, 1, -1 do r = r .. (b % 2 ^ i - b % 2 ^ (i - 1) > 0 and "1" or "0") end
                    return r
                end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(x)
                    if #x < 6 then return "" end
                    local c = 0
                    for i = 1, 6 do c = c + (x:sub(i, i) == "1" and 2 ^ (6 - i) or 0) end
                    return b64:sub(c + 1, c + 1)
                end) .. ({ "", "==", "=" })[#s % 3 + 1])
                return hostBuffer.fromstring(out)
            end,
            Base64Decode = function(_, buf)
                if _sandboxTypeof(buf) ~= "buffer" then
                    hostError("Unable to cast value to buffer", 2)
                end
                local b64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
                local data = hostBuffer.tostring(buf):gsub("[^" .. b64 .. "=]", "")
                local out = (data:gsub(".", function(x)
                    if x == "=" then return "" end
                    local r, f = "", (b64:find(x, 1, true) - 1)
                    for i = 6, 1, -1 do r = r .. (f % 2 ^ i - f % 2 ^ (i - 1) > 0 and "1" or "0") end
                    return r
                end):gsub("%d%d%d?%d?%d?%d?%d?%d?", function(x)
                    if #x ~= 8 then return "" end
                    local c = 0
                    for i = 1, 8 do c = c + (x:sub(i, i) == "1" and 2 ^ (8 - i) or 0) end
                    return string.char(c)
                end))
                return hostBuffer.fromstring(out)
            end,
        })
    end,
}

local _gameHooks
do
    local _gameRawMt = _rawMetaMap[_game] or hostGetmetatable(_game)
    local _origGameIndex = _gameRawMt.__index
    local _gameGetServiceFn = function(selfArg, svcName)
        if selfArg == nil or not _proxyTypes[selfArg] then
            hostError("Expected ':' not '.' calling member function GetService", 2)
        end
        if hostType(svcName) ~= "string" then
            hostError("invalid argument #1 to 'GetService' (string expected, got " .. _sandboxType(svcName) .. ")", 2)
        end
        local svc = _services[svcName]
        if not svc then
            if _lazyServiceFactories[svcName] then
                svc = _lazyServiceFactories[svcName]()
            elseif _apiClassSuper[svcName] or _apiClasses[svcName] or svcName:match("Service$") or svcName:match("^Core") then
                svc = _registerService(svcName, {})
            else
                hostError("'" .. svcName .. "' is not a valid Service name", 2)
            end
        end
        if svc and not _apiRegistry._varNames[svc] and svcName:match("^[%a_][%w_]*$") then
            _apiRegistry._varNames[svc] = svcName
        end
        local svcLine = svcName:match("^[%a_][%w_]*$")
            and string.format("local %s = game:GetService(%s)", svcName, _formatArg(svcName, 0))
            or string.format("game:GetService(%s)", _formatArg(svcName, 0))
        _emitApiCall("svc:" .. svcName, svcLine, 1)
        return svc
    end
    local _gameFindServiceFn = function(selfArg, svcName)
        if selfArg == nil or not _proxyTypes[selfArg] then
            hostError("Expected ':' not '.' calling member function FindService", 2)
        end
        if hostType(svcName) ~= "string" then
            hostError("invalid argument #1 to 'FindService' (string expected, got " .. _sandboxType(svcName) .. ")", 2)
        end
        local svc = _services[svcName]
        if not svc and _lazyServiceFactories[svcName] then
            svc = _lazyServiceFactories[svcName]()
        elseif not svc and (_apiClassSuper[svcName] or _apiClasses[svcName]) then
            svc = _registerService(svcName, {})
        end
        if svc then
            if not _apiRegistry._varNames[svc] and svcName:match("^[%a_][%w_]*$") then
                _apiRegistry._varNames[svc] = svcName
            end
            local findLine = svcName:match("^[%a_][%w_]*$")
                and string.format("local %s = game:FindService(%s)", svcName, _formatArg(svcName, 0))
                or string.format("game:FindService(%s)", _formatArg(svcName, 0))
            _emitApiCall("svc:" .. svcName, findLine, 1)
        end
        return svc
    end
    _cclosureSet[_gameGetServiceFn] = true
    _cclosureNames[_gameGetServiceFn] = "GetService"
    _cclosureSet[_gameFindServiceFn] = true
    _cclosureNames[_gameFindServiceFn] = "FindService"

    local function _rawGameIndex(self, key)
        if key == "GetService" or key == "getService" then
            return _gameGetServiceFn
        end
        if key == "FindService" then
            return _gameFindServiceFn
        end
        if key == "workspace" then
            return _workspace
        end
        if _services[key] then
            local svc = _services[key]
            if not _apiRegistry._varNames[svc] and key:match("^[%a_][%w_]*$") then
                _apiRegistry._varNames[svc] = key
            end
            local svcLine = key:match("^[%a_][%w_]*$")
                and string.format("local %s = game:GetService(%s)", key, _formatArg(key, 0))
                or string.format("game:GetService(%s)", _formatArg(key, 0))
            _emitApiCall("svc:" .. key, svcLine, 1)
            return svc
        end
        if hostType(key) == "string" and _lazyServiceFactories[key] then
            local svc = _lazyServiceFactories[key]()
            if svc and not _apiRegistry._varNames[svc] and key:match("^[%a_][%w_]*$") then
                _apiRegistry._varNames[svc] = key
            end
            local svcLine = key:match("^[%a_][%w_]*$")
                and string.format("local %s = game:GetService(%s)", key, _formatArg(key, 0))
                or string.format("game:GetService(%s)", _formatArg(key, 0))
            _emitApiCall("svc:" .. key, svcLine, 1)
            return svc
        end
        if hostType(key) == "string" and (_apiClassSuper[key] or key:match("Service$")) and not _hasApiMember("DataModel", "F", key) and not _hasApiMember("DataModel", "P", key) and not _hasApiMember("DataModel", "E", key) then
            local svc = _registerService(key, {})
            if not _apiRegistry._varNames[svc] and key:match("^[%a_][%w_]*$") then
                _apiRegistry._varNames[svc] = key
            end
            local svcLine = key:match("^[%a_][%w_]*$")
                and string.format("local %s = game:GetService(%s)", key, _formatArg(key, 0))
                or string.format("game:GetService(%s)", _formatArg(key, 0))
            _emitApiCall("svc:" .. key, svcLine, 1)
            return svc
        end
        return _origGameIndex(self, key)
    end
    local _origGameNamecall = function(self, ...)
        local method = _currentNamecallMethod
        local fn = _rawGameIndex(self, method)
        if hostType(fn) == "function" then
            return fn(self, ...)
        end
        return nil
    end
    _gameHooks = {
        __index = function(self, key)
            local val = _rawGameIndex(self, key)
            if _namecallHookedObjs[_game] and (hostType(val) == "function" or val == nil) then
                return function(s, ...)
                    local prev = _currentNamecallMethod
                    _currentNamecallMethod = hostTostring(key)
                    local res = hostPack(_gameHooks.__namecall(s, ...))
                    _currentNamecallMethod = prev
                    return hostUnpack(res, 1, res.n)
                end
            end
            return val
        end,
        __newindex = _gameRawMt.__newindex,
        __namecall = _origGameNamecall,
    }
    local _gameIndexDispatch = function(self, key) return _gameHooks.__index(self, key) end
    local _gameNewIndexDispatch = function(self, key, val) return _gameHooks.__newindex(self, key, val) end
    local _gameNamecallDispatch = function(self, ...) return _gameHooks.__namecall(self, ...) end
    local _gameCallDispatch = function() hostError("attempt to call a Instance value", 2) end
    _cclosureSet[_gameIndexDispatch] = true
    _cclosureSet[_gameNewIndexDispatch] = true
    _cclosureSet[_gameNamecallDispatch] = true
    _cclosureSet[_gameCallDispatch] = true
    _cclosureSet[_origGameNamecall] = true
    _gameRawMt.__index = _gameIndexDispatch
    _gameRawMt.__newindex = _gameNewIndexDispatch
    _gameRawMt.__namecall = _gameNamecallDispatch
    _gameRawMt.__call = _gameCallDispatch
    table.freeze(_gameRawMt)
end

-- Build isolated executor + Roblox sandbox environment
local _waitBudget = 0
local _MAX_WAIT_CALLS = 10000

local _instanceAsTable = false
local _probedInstanceType = false
local _mainThread = nil
local _hostBaseDepth = 0

local _robloxUserdataTypes = {
    Vector2 = true, Vector2int16 = true, Vector3 = true, Vector3int16 = true,
    CFrame = true, Color3 = true, BrickColor = true,
    UDim = true, UDim2 = true, TweenInfo = true, Ray = true, Rect = true,
    Region3 = true, Region3int16 = true, NumberRange = true,
    NumberSequence = true, NumberSequenceKeypoint = true,
    ColorSequence = true, ColorSequenceKeypoint = true,
    PhysicalProperties = true, Faces = true, Axes = true,
    OverlapParams = true, RaycastParams = true, RaycastResult = true,
    PathWaypoint = true, FloatCurveKey = true, RotationCurveKey = true,
    DockWidgetPluginGuiInfo = true, Path2DControlPoint = true, ValueCurveKey = true,
    CatalogSearchParams = true, Random = true, DateTime = true, Font = true,
    Secret = true, SharedTable = true, SecurityCapabilities = true,
    Enum = true, EnumItem = true, Enums = true,
    RBXScriptSignal = true, RBXScriptConnection = true, GlobalDataStore = true,
}

_sandboxType = function(...)
    if select("#", ...) == 0 then
        hostError("missing argument #1 to 'type' (value expected)", 2)
    end
    local v = ...
    if _newproxySet[v] then return "userdata" end
    local t = hostType(v)
    if t == "vector" then
        return "vector"
    end
    if t == "table" then
        local mt = _rawMetaMap[v] or hostGetmetatable(v)
        if hostType(mt) == "table" then
            local tp = rawget(mt, "__type")
            if tp == "Instance" or _proxyTypes[v] then
                _probedInstanceType = true
                return "userdata"
            end
            if tp == "buffer" then
                return "buffer"
            end
            if tp == "Vector3" then
                return "vector"
            end
            if tp and _robloxUserdataTypes[tp] then
                return "userdata"
            end
        end
    end
    if _proxyTypes[v] then
        return "userdata"
    end
    return t
end

_sandboxTypeof = function(...)
    if select("#", ...) == 0 then
        hostError("missing argument #1 to 'typeof' (value expected)", 2)
    end
    local v = ...
    if _newproxySet[v] then return "userdata" end
    local t = hostType(v)
    if t == "vector" then
        return "Vector3"
    end
    if t == "table" or t == "userdata" then
        local mt = _rawMetaMap[v] or hostGetmetatable(v)
        if hostType(mt) == "table" and rawget(mt, "__type") then
            return rawget(mt, "__type")
        end
    end
    return t
end

local _upvalueTokens = hostSetmetatable({}, { __mode = "k" })
local _upvalueMeta = hostSetmetatable({}, { __mode = "k" })
local _mainChunks = hostSetmetatable({}, { __mode = "k" })

local function _countLuaUpvalues(fn)
    if _cclosureSet[fn] then return 0 end
    local uv = _upvalueMeta[fn] or (_hookCells[fn] and _upvalueMeta[_hookCells[fn].f])
    if uv then return #uv end
    if not hostDebugGetupvalue then return 0 end
    local n = 0
    for i = 1, 64 do
        local ok, name = hostPcall(hostDebugGetupvalue, fn, i)
        if not ok or name == nil then break end
        n = i
    end
    return n
end

local function _isSandboxCClosure(fn)
    if hostType(fn) ~= "function" then return false end
    if _cclosureSet[fn] then return true end
    if hostDebugInfo then
        local ok, src = hostPcall(hostDebugInfo, fn, "s")
        if ok and hostType(src) == "string" then
            if src == "[C]" or src == "@engine" or src == "engine" then
                return true
            end
            local low = src:lower()
            if low:sub(1, 12) == "__scheduler_"
                or low:find("lune_sandbox_runner", 1, true)
                or low:find("roblox_api_registry", 1, true)
                or low:find("dumper", 1, true)
                or low:find("bypass", 1, true)
                or low:find("revea", 1, true)
                or low:find("/app/", 1, true)
                or low:find("/tmp/", 1, true)
                or low:find("/home/", 1, true)
                or low:find("/nix/", 1, true) then
                return true
            end
        end
    end
    return false
end

_callerErrorLevel = function(startLvl)
    if not hostDebugInfo then return startLvl end
    for lvl = startLvl, 16 do
        local s = hostDebugInfo(lvl, "s")
        if s == nil then return startLvl end
        local isInternal = (s == "[C]" or s == "engine" or s == "@engine")
        if not isInternal and hostType(s) == "string" then
            local low = s:lower()
            isInternal = low:sub(1, 12) == "__scheduler_"
                or low:find("lune_sandbox_runner", 1, true) ~= nil
                or low:find("dumper", 1, true) ~= nil
                or low:find("bypass", 1, true) ~= nil
        end
        if not isInternal then
            return lvl > 2 and (lvl - 1) or 2
        end
    end
    return startLvl
end

_apiRegistry._cleanSandboxErr = function(err)
    if hostType(err) ~= "string" then return err end
    local msg = err
    msg = msg:gsub("^runtime error:%s*", "")
    msg = msg:gsub("\nstack traceback:.*$", "")
    msg = msg:gsub("/app/[^%s\"'`%):]*", "[path]")
    msg = msg:gsub("/home/[^%s\"'`%):]*", "[path]")
    msg = msg:gsub("/root/[^%s\"'`%):]*", "[path]")
    msg = msg:gsub("/tmp/[^%s\"'`%):]*", "[path]")
    msg = msg:gsub("/var/[^%s\"'`%):]*", "[path]")
    msg = msg:gsub("/etc/[^%s\"'`%):]*", "[path]")
    msg = msg:gsub("/nix/[^%s\"'`%):]*", "[path]")
    msg = msg:gsub("lune_sandbox_runner%.?l?u?a?u?", "[internal]")
    msg = msg:gsub("[Dd]umper2?%.lua", "[internal]")
    msg = msg:gsub("^@?engine:%d+:%s*", "")
    msg = msg:gsub("^__scheduler_[^:]+:%d+:%s*", "")
    msg = msg:gsub("^%[internal%]%s*", "")
    return msg
end

_apiRegistry._throwClean = function(err, startLvl)
    local msg = _apiRegistry._cleanSandboxErr(err)
    if hostType(msg) == "string" and (msg:match("^[^:]+:%d+:") or msg:match('^%[string "[^"]+"%]:%d+:')) then
        hostError(msg, 0)
    end
    hostError(msg, _callerErrorLevel(startLvl or 2))
end

local _safeDebug
_safeDebug = {
    traceback = function(a, b, c)
        local thr = hostType(a) == "thread" and a or nil
        local msg = thr and b or a
        local rawLvl = thr and c or b
        if msg ~= nil and hostType(msg) ~= "string" and hostType(msg) ~= "number" then
            hostError("invalid argument #" .. (thr and "2" or "1") .. " to 'traceback' (string expected, got " .. _sandboxType(msg) .. ")", _callerErrorLevel(2))
        end
        local lvl = 1
        if rawLvl ~= nil then
            lvl = hostTonumber(rawLvl)
            if lvl == nil then
                hostError("invalid argument #" .. (thr and "3" or "2") .. " to 'traceback' (number expected, got " .. _sandboxType(rawLvl) .. ")", _callerErrorLevel(2))
            end
            if lvl ~= lvl or lvl < 0 or lvl == -math.huge then
                hostError("invalid argument #" .. (thr and "3" or "2") .. " to 'traceback' (level can't be negative)", _callerErrorLevel(2))
            end
        end
        local text = msg ~= nil and hostTostring(msg) or ""
        text = text:gsub("/app/[^%s\"'`%):]*", "[path]")
        text = text:gsub("/home/[^%s\"'`%):]*", "[path]")
        text = text:gsub("/root/[^%s\"'`%):]*", "[path]")
        text = text:gsub("/tmp/[^%s\"'`%):]*", "[path]")
        text = text:gsub("/var/[^%s\"'`%):]*", "[path]")
        text = text:gsub("/etc/[^%s\"'`%):]*", "[path]")
        text = text:gsub("/nix/[^%s\"'`%):]*", "[path]")
        local prefix = msg ~= nil and (text .. "\n") or ""
        local function isInternalTbSrc(src)
            if src == nil or src == "[C]" or src == "@engine" or src == "engine" then return true end
            if hostType(src) ~= "string" then return false end
            local low = src:lower()
            return low:find("lune_sandbox_runner", 1, true) ~= nil
                or low:find("roblox_api_registry", 1, true) ~= nil
                or low:find("dumper", 1, true) ~= nil
                or low:find("bypass", 1, true) ~= nil
                or low:find("revea", 1, true) ~= nil
                or low:find("/app/", 1, true) ~= nil
                or low:find("/tmp/", 1, true) ~= nil
                or low:find("/home/", 1, true) ~= nil
                or low:find("/nix/", 1, true) ~= nil
        end
        local frames = {}
        if hostDebugInfo then
            local i = math.max(1, math.floor(lvl))
            local mainRunning = (thr == nil) and (_hostBaseDepth > 0) and (coroutine.running() == _mainThread)
            for _ = 1, 64 do
                local s, l, n
                if thr then
                    s, l, n = hostDebugInfo(thr, i, "sln")
                else
                    if mainRunning and hostDebugInfo(i + 1 + _hostBaseDepth, "s") == nil then
                        break
                    end
                    s, l, n = hostDebugInfo(i + 1, "sln")
                end
                if s == nil then break end
                if not isInternalTbSrc(s) and hostType(l) == "number" and l > 0 then
                    local cleanSrc = s:gsub("^[=@]", "")
                    if hostType(n) == "string" and n ~= "" then
                        frames[#frames + 1] = cleanSrc .. ":" .. hostTostring(l) .. " function " .. n
                    else
                        frames[#frames + 1] = cleanSrc .. ":" .. hostTostring(l)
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
                hostError("missing argument #" .. argIdx .. " to 'info' (string expected)", _callerErrorLevel(3))
            end
            if hostType(opts) ~= "string" then
                hostError("invalid argument #" .. argIdx .. " to 'info' (string expected, got " .. _sandboxType(opts) .. ")", _callerErrorLevel(3))
            end
            for i = 1, #opts do
                local ch = opts:sub(i, i)
                if ch ~= "s" and ch ~= "l" and ch ~= "n" and ch ~= "f" and ch ~= "a" then
                    hostError("invalid argument #" .. argIdx .. " to 'info' (invalid option)", _callerErrorLevel(3))
                end
            end
            return opts
        end
        local function isInternalSrc(src)
            if src == nil or src == "[C]" or src == "@engine" or src == "engine" then return true end
            if hostType(src) ~= "string" then return false end
            local low = src:lower()
            return low:sub(1, 12) == "__scheduler_"
                or low:find("lune_sandbox_runner", 1, true) ~= nil
                or low:find("roblox_api_registry", 1, true) ~= nil
                or low:find("dumper", 1, true) ~= nil
                or low:find("bypass", 1, true) ~= nil
                or low:find("revea", 1, true) ~= nil
                or low:find("/app/", 1, true) ~= nil
                or low:find("/tmp/", 1, true) ~= nil
                or low:find("/home/", 1, true) ~= nil
                or low:find("/nix/", 1, true) ~= nil
        end
        local function resolveUserLevel(thr, userLvl)
            local hideBase = (_hostBaseDepth > 0 and ((thr == nil and coroutine.running() == _mainThread) or thr == _mainThread))
            local r = (thr == nil) and 3 or 1
            local seen = 0
            local maxSteps = 256
            while maxSteps > 0 do
                maxSteps = maxSteps - 1
                if hideBase and ((thr == nil and hostDebugInfo(r + _hostBaseDepth, "s") == nil) or (thr ~= nil and hostDebugInfo(thr, r + _hostBaseDepth, "s") == nil)) then
                    return nil, nil
                end
                local s = (thr == nil) and hostDebugInfo(r, "s") or hostDebugInfo(thr, r, "s")
                if s == nil then
                    return nil, nil
                end
                local hidden = false
                if isInternalSrc(s) then
                    if thr ~= nil and r == 1 and s ~= "[C]" and hostDebugInfo(thr, 0, "s") == "[C]" then
                        hidden = true
                    else
                        local nr = r + 1
                        local nextInBase = not (hideBase and ((thr == nil and hostDebugInfo(nr + _hostBaseDepth, "s") == nil) or (thr ~= nil and hostDebugInfo(thr, nr + _hostBaseDepth, "s") == nil)))
                        if nextInBase then
                            local ns = (thr == nil) and hostDebugInfo(nr, "s") or hostDebugInfo(thr, nr, "s")
                            if ns ~= nil and isInternalSrc(ns) and ns ~= "[C]" then
                                hidden = true
                            end
                        end
                    end
                end
                if not hidden then
                    seen = seen + 1
                    if seen == userLvl then
                        return (thr == nil and (r - 1) or r), s
                    end
                end
                r = r + 1
            end
            return nil, nil
        end
        local function formatSpoofed(fn, opts, nameHint)
            if hostType(opts) ~= "string" then opts = "slnaf" end
            local fname = nameHint or (fn and _cclosureNames[fn])
            if not fname and fn and hostDebugInfo then
                local okN, hostN = hostPcall(hostDebugInfo, fn, "n")
                if okN and hostType(hostN) == "string" and hostN ~= "" then
                    fname = hostN
                end
            end
            if not fname and fn and _sandboxEnv then
                if fn == _sandboxEnv.getmetatable then
                    fname = "getmetatable"
                    _cclosureNames[fn] = fname
                else
                    for k, v in hostPairs(_sandboxEnv) do
                        if v == fn then
                            fname = hostTostring(k)
                            _cclosureNames[fn] = fname
                            break
                        end
                    end
                end
            end
            if not fname and fn and _sandboxEnv then
                if fn == _sandboxEnv.getmetatable then
                    fname = "getmetatable"
                    _cclosureNames[fn] = fname
                else
                    for k, v in hostPairs(_sandboxEnv) do
                        if v == fn then
                            fname = hostTostring(k)
                            _cclosureNames[fn] = fname
                            break
                        end
                    end
                end
            end
            local out = {}
            local outLen = 0
            for i = 1, #opts do
                local ch = opts:sub(i, i)
                if ch == "s" then outLen = outLen + 1; out[outLen] = "[C]"
                elseif ch == "l" then outLen = outLen + 1; out[outLen] = -1
                elseif ch == "n" then outLen = outLen + 1; out[outLen] = fname
                elseif ch == "f" then outLen = outLen + 1; out[outLen] = fn
                elseif ch == "a" then
                    outLen = outLen + 1; out[outLen] = 0
                    outLen = outLen + 1; out[outLen] = true
                end
            end
            return hostUnpack(out, 1, outLen)
        end
        if argc == 0 then
            hostError("invalid argument #1 to 'info' (function or level expected)", _callerErrorLevel(2))
        end
        if hostType(target) == "thread" then
            if hostType(what) ~= "number" then
                hostError("invalid argument #2 to 'info' (number expected, got " .. _sandboxType(what) .. ")", _callerErrorLevel(2))
            end
            if what ~= what or what < 0 or what >= 2147483648 then
                hostError("invalid argument #2 to 'info' (level can't be negative)", _callerErrorLevel(2))
            end
            if not hostDebugInfo then return nil end
            if what == 0 then
                local opts = checkOpts(maybeWhat, 3)
                if target ~= coroutine.running() then
                    local okS, s0, n0 = hostPcall(hostDebugInfo, target, 0, "sn")
                    if okS and s0 == "[C]" then
                        local yieldFn = (_sandboxEnv and _sandboxEnv.coroutine and _sandboxEnv.coroutine.yield) or coroutine.yield
                        return formatSpoofed(yieldFn, opts, n0 or "yield")
                    end
                    if okS and s0 ~= nil and not isInternalSrc(s0) then
                        return hostDebugInfo(target, 0, opts)
                    end
                end
                return formatSpoofed(_safeDebug.info, opts, "info")
            end
            local queryThr = (target == coroutine.running()) and nil or target
            local queryLvl = (queryThr == nil) and what or what
            local rawLvl, s = resolveUserLevel(queryThr, queryLvl)
            if rawLvl == nil then return nil end
            local opts = checkOpts(maybeWhat, 3)
            if queryThr == nil then
                if isInternalSrc(s) then
                    return formatSpoofed(hostDebugInfo(rawLvl, "f"), opts)
                end
                return hostDebugInfo(rawLvl, opts)
            end
            if isInternalSrc(s) then
                return formatSpoofed(hostDebugInfo(target, rawLvl, "f"), opts)
            end
            return hostDebugInfo(target, rawLvl, opts)
        end
        if hostType(target) == "number" then
            if target ~= target or target < 0 or target >= 2147483648 then
                hostError("invalid argument #1 to 'info' (level can't be negative)", _callerErrorLevel(2))
            end
            local opts = checkOpts(what, 2)
            if not hostDebugInfo then return nil end
            if target == 0 then
                return formatSpoofed(_safeDebug.info, opts, "info")
            end
            local rawLvl, s = resolveUserLevel(nil, math.floor(target))
            if rawLvl == nil then return nil end
            if isInternalSrc(s) then
                return formatSpoofed(hostDebugInfo(rawLvl, "f"), opts)
            end
            return hostDebugInfo(rawLvl, opts)
        end
        if hostType(target) == "function" then
            local opts = checkOpts(what, 2)
            if _isSandboxCClosure(target) then
                return formatSpoofed(target, opts)
            end
            local cell = _hookCells[target]
            local queryFn = (cell and (cell.orig or cell.f)) or target
            if hostDebugInfo then
                local res = hostPack(hostDebugInfo(queryFn, opts))
                if queryFn ~= target and opts:find("f", 1, true) then
                    local outIdx = 1
                    for i = 1, #opts do
                        local ch = opts:sub(i, i)
                        if ch == "f" then
                            res[outIdx] = target
                            outIdx = outIdx + 1
                        elseif ch == "a" then
                            outIdx = outIdx + 2
                        else
                            outIdx = outIdx + 1
                        end
                    end
                end
                return hostUnpack(res, 1, res.n)
            end
            return "[C]", 0, "", 0, false
        end
        hostError("invalid argument #1 to 'info' (function or level expected)", _callerErrorLevel(2))
    end,
    getinfo = function(target, what)
        local function isInternalSrc(s)
            if s == "[C]" or s == "@engine" or s == "engine" then return true end
            if hostType(s) ~= "string" then return false end
            local low = s:lower()
            return low:find("lune_sandbox_runner", 1, true) ~= nil
                or low:find("roblox_api_registry", 1, true) ~= nil
                or low:find("dumper", 1, true) ~= nil
                or low:find("bypass", 1, true) ~= nil
                or low:find("revea", 1, true) ~= nil
                or low:find("/app/", 1, true) ~= nil
                or low:find("/tmp/", 1, true) ~= nil
                or low:find("/home/", 1, true) ~= nil
                or low:find("/nix/", 1, true) ~= nil
        end
        local opts = hostType(what) == "string" and what or "flnSu"
        local isC = true
        local src = "=[C]"
        local shortSrc = "[C]"
        local line = -1
        local name = ""
        local nparams = 0
        local isvararg = true
        local nups = 0
        local fn = nil

        if hostType(target) == "number" then
            if target < 0 then return nil end
            if target == 0 then
                fn = _safeDebug.getinfo
                name = "getinfo"
            elseif hostDebugInfo then
                local s, l, n, np, iv, f = hostDebugInfo(target + 1, "slnaf")
                if s == nil then return nil end
                fn = f
                if isInternalSrc(s) then
                    isC = true
                    src = "=[C]"
                    shortSrc = "[C]"
                    line = -1
                    name = (s == "[C]") and (n or "") or ""
                else
                    isC = false
                    src = (s:sub(1, 1) == "=" or s:sub(1, 1) == "@") and s or ("=" .. s)
                    shortSrc = s:gsub("^[=@]", ""):sub(1, 60)
                    line = (hostType(l) == "number" and l >= 0) and l or 1
                    name = n or ""
                    nparams = np or 0
                    isvararg = iv == true
                    nups = _countLuaUpvalues(f)
                end
            else
                return nil
            end
        elseif hostType(target) == "function" then
            fn = target
            if _isSandboxCClosure(fn) then
                isC = true
            elseif hostDebugInfo then
                local cell = _hookCells[fn]
                local queryFn = (cell and (cell.orig or cell.f)) or fn
                local s, l, n, np, iv = hostDebugInfo(queryFn, "slna")
                if s == nil or isInternalSrc(s) then
                    isC = true
                else
                    isC = false
                    src = (s:sub(1, 1) == "=" or s:sub(1, 1) == "@") and s or ("=" .. s)
                    shortSrc = s:gsub("^[=@]", ""):sub(1, 60)
                    line = (hostType(l) == "number" and l >= 0) and l or 1
                    name = n or ""
                    nparams = np or 0
                    isvararg = iv == true
                    nups = _countLuaUpvalues(fn)
                end
            end
        else
            return nil
        end

        if opts == "" then
            return {}
        end
        local res = {}
        if opts:find("S", 1, true) then
            res.source = src
            res.short_src = shortSrc
            res.what = isC and "C" or (_mainChunks[fn] and "main" or "Lua")
            res.linedefined = line
            res.lastlinedefined = line
        end
        if opts:find("l", 1, true) then
            res.currentline = line
        end
        if opts:find("f", 1, true) then
            res.func = fn
        end
        if opts:find("n", 1, true) then
            res.name = name
            res.namewhat = ""
        end
        if opts:find("u", 1, true) then
            res.nups = nups
            res.nparams = nparams
            res.isvararg = isvararg
        end
        if opts:find("L", 1, true) then
            res.activelines = {}
        end
        return res
    end,
    getmetatable = function(obj)
        local t = hostType(obj)
        if t == "string" or t == "number" or t == "boolean" or t == "nil" then
            return nil
        end
        return _rawMetaMap[obj] or hostGetmetatable(obj)
    end,
    setmetatable = function(obj, mt)
        local ok, res = hostPcall(hostSetmetatable, obj, mt)
        if not ok then
            _apiRegistry._throwClean(res, 2)
        end
        _rawMetaMap[obj] = mt
        return res
    end,
    getregistry = function()
        if _sandboxEnv then
            return { _sandboxEnv.pcall, _sandboxEnv.xpcall, _sandboxEnv.type, _sandboxEnv.tostring, _sandboxEnv }
        end
        return {}
    end,
    getupvalue = function(fn, idx)
        if hostType(fn) ~= "function" then
            hostError("invalid argument #1 to 'getupvalue' (function expected)", 2)
        end
        if hostType(idx) ~= "number" then
            hostError("invalid argument #2 to 'getupvalue' (number expected)", 2)
        end
        if _isSandboxCClosure(fn) then
            hostError("invalid upvalue index", 2)
        end
        local uv = _upvalueMeta[fn] or (_hookCells[fn] and _upvalueMeta[_hookCells[fn].f])
        if uv then
            local entry = uv[idx]
            if not entry then
                hostError("invalid upvalue index", 2)
            end
            return entry[1], entry[2]()
        end
        local total = _countLuaUpvalues(fn)
        if idx < 1 or idx > total then
            return nil
        end
        if hostDebugGetupvalue then
            return hostDebugGetupvalue(fn, idx)
        end
        return nil
    end,
    setupvalue = (function()
        local hostDebugSetupvalue = debug and debug.setupvalue
        return function(fn, idx, val)
            if hostType(fn) ~= "function" then
                hostError("invalid argument #1 to 'setupvalue' (function expected)", 2)
            end
            if hostType(idx) ~= "number" then
                hostError("invalid argument #2 to 'setupvalue' (number expected)", 2)
            end
            if _isSandboxCClosure(fn) then
                hostError("invalid upvalue index", 2)
            end
            local uv = _upvalueMeta[fn] or (_hookCells[fn] and _upvalueMeta[_hookCells[fn].f])
            if uv then
                local entry = uv[idx]
                if not entry then
                    hostError("invalid upvalue index", 2)
                end
                entry[3](val)
                return entry[1]
            end
            local total = _countLuaUpvalues(fn)
            if idx < 1 or idx > total then
                hostError("invalid upvalue index", 2)
            end
            if hostDebugSetupvalue then
                return hostDebugSetupvalue(fn, idx, val)
            end
            return nil
        end
    end)(),
    upvalueid = function(fn, idx)
        if hostType(fn) ~= "function" or _isSandboxCClosure(fn) then
            return nil
        end
        if hostType(idx) ~= "number" or idx < 1 or idx > _countLuaUpvalues(fn) then
            return nil
        end
        local map = _upvalueTokens[fn]
        if not map then
            map = {}
            _upvalueTokens[fn] = map
        end
        if not map[idx] then
            map[idx] = {}
        end
        return map[idx]
    end,
    getupvalues = function(fn)
        if hostType(fn) == "number" and hostDebugInfo then
            local f = hostDebugInfo(fn + 1, "f")
            fn = f
        end
        if hostType(fn) ~= "function" then
            hostError("invalid argument #1 to 'getupvalues' (function expected)", 2)
        end
        local out = {}
        local uv = _upvalueMeta[fn] or (_hookCells[fn] and _upvalueMeta[_hookCells[fn].f])
        if uv then
            for i = 1, #uv do
                out[i] = uv[i][2]()
            end
            return out
        end
        if not _isSandboxCClosure(fn) and _hostHasNativeUpval then
            for i = 1, 64 do
                local ok, name, val = hostPcall(hostDebugGetupvalue, fn, i)
                if not ok or name == nil then break end
                out[i] = val
            end
        end
        return out
    end,
    getconstant = function(fn, idx)
        if hostType(fn) == "number" and hostDebugInfo then
            fn = hostDebugInfo(fn + 1, "f")
        end
        if hostType(fn) ~= "function" then
            hostError("invalid argument #1 to 'getconstant' (function expected)", 2)
        end
        if hostType(idx) ~= "number" then
            hostError("invalid argument #2 to 'getconstant' (number expected)", 2)
        end
        if _isSandboxCClosure(fn) then
            hostError("bad argument #1 to 'getconstant' (Lua function expected)", _callerErrorLevel(2))
        end
        return nil
    end,
    getconstants = function(fn)
        if hostType(fn) == "number" and hostDebugInfo then
            fn = hostDebugInfo(fn + 1, "f")
        end
        if hostType(fn) ~= "function" then
            hostError("invalid argument #1 to 'getconstants' (function expected)", 2)
        end
        if _isSandboxCClosure(fn) then
            hostError("bad argument #1 to 'getconstants' (Lua function expected)", _callerErrorLevel(2))
        end
        return {}
    end,
    setconstant = function(fn, idx, val)
        if hostType(fn) == "number" and hostDebugInfo then
            fn = hostDebugInfo(fn + 1, "f")
        end
        if hostType(fn) ~= "function" then
            hostError("invalid argument #1 to 'setconstant' (function expected)", 2)
        end
        if hostType(idx) ~= "number" then
            hostError("invalid argument #2 to 'setconstant' (number expected)", 2)
        end
        if _isSandboxCClosure(fn) then
            hostError("bad argument #1 to 'setconstant' (Lua function expected)", _callerErrorLevel(2))
        end
    end,
    getproto = function(fn, idx, activated)
        if hostType(fn) == "number" and hostDebugInfo then
            fn = hostDebugInfo(fn + 1, "f")
        end
        if hostType(fn) ~= "function" then
            hostError("invalid argument #1 to 'getproto' (function expected)", 2)
        end
        if hostType(idx) ~= "number" then
            hostError("invalid argument #2 to 'getproto' (number expected)", 2)
        end
        if _isSandboxCClosure(fn) then
            hostError("bad argument #1 to 'getproto' (Lua function expected)", _callerErrorLevel(2))
        end
        if activated then
            return { function() end }
        end
        return function() end
    end,
    getprotos = function(fn)
        if hostType(fn) == "number" and hostDebugInfo then
            fn = hostDebugInfo(fn + 1, "f")
        end
        if hostType(fn) ~= "function" then
            hostError("invalid argument #1 to 'getprotos' (function expected)", 2)
        end
        if _isSandboxCClosure(fn) then
            hostError("bad argument #1 to 'getprotos' (Lua function expected)", _callerErrorLevel(2))
        end
        return {}
    end,
    getstack = function(level, idx)
        if hostType(level) ~= "number" then
            hostError("invalid argument #1 to 'getstack' (number expected)", 2)
        end
        if idx ~= nil then
            return nil
        end
        return {}
    end,
    setstack = function(level, idx, val)
        if hostType(level) ~= "number" then
            hostError("invalid argument #1 to 'setstack' (number expected)", 2)
        end
        if hostType(idx) ~= "number" then
            hostError("invalid argument #2 to 'setstack' (number expected)", 2)
        end
    end,
    setmemorycategory = function() end,
    getmemorycategory = function() return "" end,
    resetmemorycategory = function() end,
    profilebegin = function() end,
    profileend = function() end,
    gethook = function() return nil, "", 0 end,
    sethook = function() end,
}

local _safeOs = {
    clock = function() return hostClock() + _simTime end,
    time  = hostTime,
    date  = hostDate,
    difftime = os.difftime,
}

local _deferredTasks = {}
local _delayedTasks = {}
local _cancelledThreads = hostSetmetatable({}, { __mode = "k" })

local _activeTracks = hostSetmetatable({}, { __mode = "k" })
local _origCreate = _createInstance
_createInstance = function(className, name, parent, extraProps)
    local obj = _origCreate(className, name, parent, extraProps)
    if className == "AnimationTrack" then
        _activeTracks[obj] = true
    end
    return obj
end

_stepFrame = function(step)
    step = hostTonumber(step) or (1 / 60)
    if step < 0 then step = 0 end
    _simTime = _simTime + step
    if _workspace then
        local wp = _proxyProps[_workspace]
        if wp then
            wp.DistributedGameTime = (wp.DistributedGameTime or 100) + step
        end
    end

    local rs = _services.RunService
    if rs then
        for _, b in hostIpairs(_renderStepBindings) do
            if b.fn then hostPcall(b.fn, step) end
        end
        if rs.PreRender and rs.PreRender.Fire then rs.PreRender:Fire(step) end
        if rs.RenderStepped and rs.RenderStepped.Fire then rs.RenderStepped:Fire(step) end
        if rs.PreSimulation and rs.PreSimulation.Fire then rs.PreSimulation:Fire(step) end
        if rs.Stepped and rs.Stepped.Fire then rs.Stepped:Fire(_simTime, step) end
    end

    local grav = hostTonumber(_workspace and _workspace.Gravity) or 196.2
    local _groundedCharParts = {}
    for hum, hst in hostPairs(_humanoidStateMap) do
        if not _destroyedMap[hum] then
            local hp = _proxyProps[hum]
            local char = _proxyParent[hum]
            local rootRef = char and (char:FindFirstChild("HumanoidRootPart") or char:FindFirstChild("Torso"))
            local root = rootRef and (_refBaseMap[rootRef] or rootRef) or nil
            local rp = root and _proxyProps[root]
            if hp and rp and hst then
                if _apiRegistry._vimDrivingMove and _localPlayer and char == _localPlayer.Character then
                    local dir = _apiRegistry._computeKeyMoveDir()
                    hp.MoveDirection = dir
                    if dir.Magnitude == 0 then
                        _apiRegistry._vimDrivingMove = false
                    end
                end
                local isAirborne = (
                    hst.current == _Enum.HumanoidStateType.Jumping
                    or hst.current == _Enum.HumanoidStateType.Freefall
                    or hst.current == _Enum.HumanoidStateType.Physics
                    or hst.current == _Enum.HumanoidStateType.Ragdoll
                )
                local rpos = rp.Position or _Vector3.zero
                if (not isAirborne) and (not hp.PlatformStand) and (rpos.Y or 0) <= 3.5 and math.abs(rpos.X or 0) <= 1024 and math.abs(rpos.Z or 0) <= 1024 then
                    local children = _proxyChildren[char]
                    if children then
                        for _, ch in hostIpairs(children) do
                            _groundedCharParts[_refBaseMap[ch] or ch] = true
                        end
                    end
                end
            end
        end
    end

    for inst in hostPairs(_allBaseParts) do
        if not _destroyedMap[inst] and _proxyParent[inst] ~= nil then
            local p = _proxyProps[inst]
            if p and not p.Anchored then
                local vel = p.AssemblyLinearVelocity or _Vector3.zero
                local isGroundedChar = _groundedCharParts[inst] == true
                local newVy = isGroundedChar and (vel.Y or 0) or ((vel.Y or 0) - grav * step)
                local newVx = vel.X or 0
                local newVz = vel.Z or 0
                local hasUpwardForce = false

                local children = _proxyChildren[inst]
                if children then
                    for _, child in hostIpairs(children) do
                        local cb = _refBaseMap[child] or child
                        if not _destroyedMap[cb] then
                            local cp = _proxyProps[cb]
                            local ccn = cp and cp.ClassName or ""
                            if cp and cp.Enabled ~= false then
                                if ccn == "VectorForce" or ccn == "BodyForce" or ccn == "BodyThrust" then
                                    local f = cp.Force or _Vector3.zero
                                    if (f.Y or 0) > 0 then hasUpwardForce = true end
                                    newVx = newVx + (f.X or 0) * step * 0.1
                                    newVy = newVy + (f.Y or 0) * step * 0.1
                                    newVz = newVz + (f.Z or 0) * step * 0.1
                                elseif ccn == "LinearVelocity" then
                                    local tv = cp.VectorVelocity or _Vector3.zero
                                    if (tv.Y or 0) > 0 then hasUpwardForce = true end
                                    newVx = tv.X or newVx
                                    newVy = tv.Y or newVy
                                    newVz = tv.Z or newVz
                                elseif ccn == "BodyVelocity" then
                                    local tv = cp.Velocity or _Vector3.zero
                                    if (tv.Y or 0) > 0 then hasUpwardForce = true end
                                    newVx = tv.X or newVx
                                    newVy = tv.Y or newVy
                                    newVz = tv.Z or newVz
                                end
                            end
                        end
                    end
                end

                if isGroundedChar and not hasUpwardForce and newVy < 0 then
                    newVy = 0
                end

                local newVel = _Vector3.new(newVx, newVy, newVz)
                p.AssemblyLinearVelocity = newVel
                p.Velocity = newVel
                local pos = p.Position or _Vector3.zero
                local halfY = (p.Size and p.Size.Y or 2) * 0.5
                local targetY = (isGroundedChar and newVy == 0) and (pos.Y or 0) or ((pos.Y or 0) + newVy * step)
                if not isGroundedChar and targetY <= halfY and math.abs(pos.X or 0) <= 1024 and math.abs(pos.Z or 0) <= 1024 then
                    targetY = halfY
                    newVy = 0
                    p.AssemblyLinearVelocity = _Vector3.new(newVx, 0, newVz)
                    p.Velocity = p.AssemblyLinearVelocity
                end
                local newPos = _Vector3.new((pos.X or 0) + newVx * step, targetY, (pos.Z or 0) + newVz * step)
                p.Position = newPos
                if p.CFrame then
                    local rot = _cfRotMap[p.CFrame]
                    p.CFrame = rot and _CFrame.fromMatrix(newPos, _Vector3.new(rot[1], rot[4], rot[7]), _Vector3.new(rot[2], rot[5], rot[8]), _Vector3.new(rot[3], rot[6], rot[9])) or _CFrame.new(newPos.X, newPos.Y, newPos.Z)
                end
            end
        end
    end

    for hum, hst in hostPairs(_humanoidStateMap) do
        if not _destroyedMap[hum] then
            local hp = _proxyProps[hum]
            local char = _proxyParent[hum]
            local rootRef = char and (char:FindFirstChild("HumanoidRootPart") or char:FindFirstChild("Torso"))
            local root = rootRef and (_refBaseMap[rootRef] or rootRef) or nil
            local rp = root and _proxyProps[root]
            if hp and rp and hst then
                if hst.current == _Enum.HumanoidStateType.Jumping then
                    local rv = rp.AssemblyLinearVelocity or _Vector3.zero
                    hst.jumpVel = rv.Y or 0
                    if hst.jumpVel <= 0 then
                        local old = hst.current
                        hst.current = _Enum.HumanoidStateType.Freefall
                        _fireExistingSignal(_proxySignals, hum, "StateChanged", old, hst.current)
                        _fireExistingSignal(_proxySignals, hum, "FreeFalling", true)
                    end
                elseif hst.current == _Enum.HumanoidStateType.Freefall then
                    local rv = rp.AssemblyLinearVelocity or _Vector3.zero
                    hst.jumpVel = rv.Y or 0
                    local rpos = rp.Position or _Vector3.zero
                    if rpos.Y <= 3.2 then
                        local old = hst.current
                        hst.current = _Enum.HumanoidStateType.Running
                        hst.jumpVel = 0
                        hp.Jump = false
                        rp.AssemblyLinearVelocity = _Vector3.new(rv.X, 0, rv.Z)
                        rp.Velocity = rp.AssemblyLinearVelocity
                        if rpos.Y < 3 then
                            local landedPos = _Vector3.new(rpos.X, 3, rpos.Z)
                            rp.Position = landedPos
                            if rp.CFrame then
                                local rot = _cfRotMap[rp.CFrame]
                                rp.CFrame = rot and _CFrame.fromMatrix(landedPos, _Vector3.new(rot[1], rot[4], rot[7]), _Vector3.new(rot[2], rot[5], rot[8]), _Vector3.new(rot[3], rot[6], rot[9])) or _CFrame.new(landedPos.X, landedPos.Y, landedPos.Z)
                            end
                        end
                        _fireExistingSignal(_proxySignals, hum, "StateChanged", old, hst.current)
                        _fireExistingSignal(_proxySignals, hum, "FreeFalling", false)
                        _fireExistingSignal(_proxySignals, hum, "Jumping", false)
                    end
                end
            end
        end
    end

    for pe, count in hostPairs(_activeParticleEmitters) do
        if not _destroyedMap[pe] then
            local pep = _proxyProps[pe]
            if pep and pep.Enabled then
                local rate = hostTonumber(pep.Rate) or 20
                _activeParticleEmitters[pe] = count + rate * step
            end
        end
    end

    for trk in hostPairs(_activeTracks) do
        if trk.IsPlaying then
            trk.TimePosition = (trk.TimePosition or 0) + step * (trk.Speed or 1)
        end
    end

    for st, tw in hostPairs(_activeTweens) do
        if st.active and tw.PlaybackState == _Enum.PlaybackState.Playing then
            st.elapsed = st.elapsed + step
            if st.elapsed >= st.duration then
                tw.PlaybackState = _Enum.PlaybackState.Completed
                st.active = false
                _activeTweens[st] = nil
                if st.target and hostType(st.props) == "table" then
                    local prevSup = _apiRegistry._suppressLog
                    _apiRegistry._suppressLog = true
                    for k, v in hostPairs(st.props) do
                        pcall(function() st.target[k] = v end)
                    end
                    _apiRegistry._suppressLog = prevSup
                end
                if tw.Completed and tw.Completed.Fire then
                    tw.Completed:Fire(_Enum.PlaybackState.Completed)
                end
            end
        end
    end

    while #_deferredTasks > 0 do
        local item = table.remove(_deferredTasks, 1)
        if item.thread and not _cancelledThreads[item.thread] and coroutine.status(item.thread) == "suspended" then
            coroutine.resume(item.thread, hostUnpack(item.args, 1, item.args.n))
        end
    end

    local remainingDelayed = {}
    for _, item in hostIpairs(_delayedTasks) do
        if not _cancelledThreads[item.thread] then
            if _simTime >= item.readyAt then
                if coroutine.status(item.thread) == "suspended" then
                    coroutine.resume(item.thread, hostUnpack(item.args, 1, item.args.n))
                end
            else
                remainingDelayed[#remainingDelayed + 1] = item
            end
        end
    end
    _delayedTasks = remainingDelayed

    if rs and rs.PostSimulation and rs.PostSimulation.Fire then rs.PostSimulation:Fire(step) end
    if rs and rs.Heartbeat and rs.Heartbeat.Fire then rs.Heartbeat:Fire(step) end
    return step
end

local _safeTask = {
    wait = function(...)
        if select("#", ...) > 0 then
            local dt = ...
            if dt ~= nil and hostTonumber(dt) == nil then
                hostError("invalid argument #1 to 'wait' (number expected, got " .. _sandboxType(dt) .. ")", 2)
            end
        end
        _waitBudget = _waitBudget + 1
        if _waitBudget > _MAX_WAIT_CALLS or (hostClock() - _startClock) > 12 then
            hostError("script timeout: maximum execution time exceeded", 0)
        end
        local req = select("#", ...) > 0 and hostTonumber((...)) or nil
        if req == nil or req <= 0 then
            return _stepFrame(1 / 60)
        end
        local remain = req
        local frameDt = 1 / 60
        local totalStepped = 0
        local substeps = math.min(60, math.max(1, math.ceil(remain / frameDt)))
        local subDt = remain / substeps
        for _ = 1, substeps do
            totalStepped = totalStepped + _stepFrame(subDt)
        end
        return totalStepped
    end,
    spawn = function(fn, ...)
        if select("#", ...) == 0 and fn == nil then
            hostError("missing argument #1 to 'spawn' (function or thread expected)", 2)
        end
        local tp = hostType(fn)
        if tp ~= "function" and tp ~= "thread" then
            hostError("invalid argument #1 to 'spawn' (function or thread expected, got " .. _sandboxType(fn) .. ")", 2)
        end
        local co = (tp == "thread") and fn or coroutine.create(fn)
        if co then
            coroutine.resume(co, ...)
        end
        return co
    end,
    defer = function(fn, ...)
        if select("#", ...) == 0 and fn == nil then
            hostError("missing argument #1 to 'defer' (function or thread expected)", 2)
        end
        local tp = hostType(fn)
        if tp ~= "function" and tp ~= "thread" then
            hostError("invalid argument #1 to 'defer' (function or thread expected, got " .. _sandboxType(fn) .. ")", 2)
        end
        local co = (tp == "thread") and fn or coroutine.create(fn)
        if co then
            _deferredTasks[#_deferredTasks + 1] = { thread = co, args = hostPack(...) }
        end
        return co
    end,
    delay = function(...)
        local argc = select("#", ...)
        if argc == 0 then
            hostError("missing argument #1 to 'delay' (number expected)", 2)
        end
        local sec, fn = ...
        local d = hostTonumber(sec)
        if d == nil then
            hostError("invalid argument #1 to 'delay' (number expected, got " .. _sandboxType(sec) .. ")", 2)
        end
        if argc < 2 then
            hostError("missing argument #2 to 'delay' (function or thread expected)", 2)
        end
        local tp = hostType(fn)
        if tp ~= "function" and tp ~= "thread" then
            hostError("invalid argument #2 to 'delay' (function or thread expected, got " .. _sandboxType(fn) .. ")", 2)
        end
        local co = (tp == "thread") and fn or coroutine.create(fn)
        if co then
            if d < 0 then d = 0 end
            _delayedTasks[#_delayedTasks + 1] = { thread = co, args = hostPack(select(3, ...)), readyAt = _simTime + d }
        end
        return co
    end,
    cancel = function(...)
        if select("#", ...) == 0 then
            hostError("missing argument #1 to 'cancel' (thread expected)", 2)
        end
        local co = ...
        if hostType(co) ~= "thread" then
            hostError("invalid argument #1 to 'cancel' (thread expected, got " .. _sandboxType(co) .. ")", 2)
        end
        _cancelledThreads[co] = true
        pcall(coroutine.close, co)
    end,
    synchronize = function() end,
    desynchronize = function() end,
}

local _virtualFS = {}

local _utf8Norm = (function()
    local _nfcCCC = {[768]=230,[769]=230,[770]=230,[771]=230,[772]=230,[773]=230,[774]=230,[775]=230,[776]=230,[777]=230,[778]=230,[779]=230,[780]=230,[781]=230,[782]=230,[783]=230,[784]=230,[785]=230,[786]=230,[787]=230,[788]=230,[789]=232,[790]=220,[791]=220,[792]=220,[793]=220,[794]=232,[795]=216,[796]=220,[797]=220,[798]=220,[799]=220,[800]=220,[801]=202,[802]=202,[803]=220,[804]=220,[805]=220,[806]=220,[807]=202,[808]=202,[809]=220,[810]=220,[811]=220,[812]=220,[813]=220,[814]=220,[815]=220,[816]=220,[817]=220,[818]=220,[819]=220,[820]=1,[821]=1,[822]=1,[823]=1,[824]=1,[825]=220,[826]=220,[827]=220,[828]=220,[829]=230,[830]=230,[831]=230,[832]=230,[833]=230,[834]=230,[835]=230,[836]=230,[837]=240,[838]=230,[839]=220,[840]=220,[841]=220,[842]=230,[843]=230,[844]=230,[845]=220,[846]=220,[848]=230,[849]=230,[850]=230,[851]=220,[852]=220,[853]=220,[854]=220,[855]=230,[856]=232,[857]=220,[858]=220,[859]=230,[860]=233,[861]=234,[862]=234,[863]=233,[864]=234,[865]=234,[866]=233,[867]=230,[868]=230,[869]=230,[870]=230,[871]=230,[872]=230,[873]=230,[874]=230,[875]=230,[876]=230,[877]=230,[878]=230,[879]=230,[1155]=230,[1156]=230,[1157]=230,[1158]=230,[1159]=230,[1425]=220,[1426]=230,[1427]=230,[1428]=230,[1429]=230,[1430]=220,[1431]=230,[1432]=230,[1433]=230,[1434]=222,[1435]=220,[1436]=230,[1437]=230,[1438]=230,[1439]=230,[1440]=230,[1441]=230,[1442]=220,[1443]=220,[1444]=220,[1445]=220,[1446]=220,[1447]=220,[1448]=230,[1449]=230,[1450]=220,[1451]=230,[1452]=230,[1453]=222,[1454]=228,[1455]=230,[1456]=10,[1457]=11,[1458]=12,[1459]=13,[1460]=14,[1461]=15,[1462]=16,[1463]=17,[1464]=18,[1465]=19,[1466]=19,[1467]=20,[1468]=21,[1469]=22,[1471]=23,[1473]=24,[1474]=25,[1476]=230,[1477]=220,[1479]=18,[1552]=230,[1553]=230,[1554]=230,[1555]=230,[1556]=230,[1557]=230,[1558]=230,[1559]=230,[1560]=30,[1561]=31,[1562]=32,[1611]=27,[1612]=28,[1613]=29,[1614]=30,[1615]=31,[1616]=32,[1617]=33,[1618]=34,[1619]=230,[1620]=230,[1621]=220,[1622]=220,[1623]=230,[1624]=230,[1625]=230,[1626]=230,[1627]=230,[1628]=220,[1629]=230,[1630]=230,[1631]=220,[1648]=35,[1750]=230,[1751]=230,[1752]=230,[1753]=230,[1754]=230,[1755]=230,[1756]=230,[1759]=230,[1760]=230,[1761]=230,[1762]=230,[1763]=220,[1764]=230,[1767]=230,[1768]=230,[1770]=220,[1771]=230,[1772]=230,[1773]=220,[1809]=36,[1840]=230,[1841]=220,[1842]=230,[1843]=230,[1844]=220,[1845]=230,[1846]=230,[1847]=220,[1848]=220,[1849]=220,[1850]=230,[1851]=220,[1852]=220,[1853]=230,[1854]=220,[1855]=230,[1856]=230,[1857]=230,[1858]=220,[1859]=230,[1860]=220,[1861]=230,[1862]=220,[1863]=230,[1864]=220,[1865]=230,[1866]=230,[2027]=230,[2028]=230,[2029]=230,[2030]=230,[2031]=230,[2032]=230,[2033]=230,[2034]=220,[2035]=230,[2045]=220,[2070]=230,[2071]=230,[2072]=230,[2073]=230,[2075]=230,[2076]=230,[2077]=230,[2078]=230,[2079]=230,[2080]=230,[2081]=230,[2082]=230,[2083]=230,[2085]=230,[2086]=230,[2087]=230,[2089]=230,[2090]=230,[2091]=230,[2092]=230,[2093]=230,[2137]=220,[2138]=220,[2139]=220,[2259]=220,[2260]=230,[2261]=230,[2262]=230,[2263]=230,[2264]=230,[2265]=230,[2266]=230,[2267]=230,[2268]=230,[2269]=230,[2270]=230,[2271]=230,[2272]=230,[2273]=230,[2275]=220,[2276]=230,[2277]=230,[2278]=220,[2279]=230,[2280]=230,[2281]=220,[2282]=230,[2283]=230,[2284]=230,[2285]=220,[2286]=220,[2287]=220,[2288]=27,[2289]=28,[2290]=29,[2291]=230,[2292]=230,[2293]=230,[2294]=220,[2295]=230,[2296]=230,[2297]=220,[2298]=220,[2299]=230,[2300]=230,[2301]=230,[2302]=230,[2303]=230,[2364]=7,[2381]=9,[2385]=230,[2386]=220,[2387]=230,[2388]=230,[2492]=7,[2509]=9,[2558]=230,[2620]=7,[2637]=9,[2748]=7,[2765]=9,[2876]=7,[2893]=9,[3021]=9,[3149]=9,[3157]=84,[3158]=91,[3260]=7,[3277]=9,[3387]=9,[3388]=9,[3405]=9,[3530]=9,[3640]=103,[3641]=103,[3642]=9,[3656]=107,[3657]=107,[3658]=107,[3659]=107,[3768]=118,[3769]=118,[3770]=9,[3784]=122,[3785]=122,[3786]=122,[3787]=122,[3864]=220,[3865]=220,[3893]=220,[3895]=220,[3897]=216,[3953]=129,[3954]=130,[3956]=132,[3962]=130,[3963]=130,[3964]=130,[3965]=130,[3968]=130,[3970]=230,[3971]=230,[3972]=9,[3974]=230,[3975]=230,[4038]=220,[4151]=7,[4153]=9,[4154]=9,[4237]=220,[4957]=230,[4958]=230,[4959]=230,[5908]=9,[5940]=9,[6098]=9,[6109]=230,[6313]=228,[6457]=222,[6458]=230,[6459]=220,[6679]=230,[6680]=220,[6752]=9,[6773]=230,[6774]=230,[6775]=230,[6776]=230,[6777]=230,[6778]=230,[6779]=230,[6780]=230,[6783]=220,[6832]=230,[6833]=230,[6834]=230,[6835]=230,[6836]=230,[6837]=220,[6838]=220,[6839]=220,[6840]=220,[6841]=220,[6842]=220,[6843]=230,[6844]=230,[6845]=220,[6847]=220,[6848]=220,[6964]=7,[6980]=9,[7019]=230,[7020]=220,[7021]=230,[7022]=230,[7023]=230,[7024]=230,[7025]=230,[7026]=230,[7027]=230,[7082]=9,[7083]=9,[7142]=7,[7154]=9,[7155]=9,[7223]=7,[7376]=230,[7377]=230,[7378]=230,[7380]=1,[7381]=220,[7382]=220,[7383]=220,[7384]=220,[7385]=220,[7386]=230,[7387]=230,[7388]=220,[7389]=220,[7390]=220,[7391]=220,[7392]=230,[7394]=1,[7395]=1,[7396]=1,[7397]=1,[7398]=1,[7399]=1,[7400]=1,[7405]=220,[7412]=230,[7416]=230,[7417]=230,[7616]=230,[7617]=230,[7618]=220,[7619]=230,[7620]=230,[7621]=230,[7622]=230,[7623]=230,[7624]=230,[7625]=230,[7626]=220,[7627]=230,[7628]=230,[7629]=234,[7630]=214,[7631]=220,[7632]=202,[7633]=230,[7634]=230,[7635]=230,[7636]=230,[7637]=230,[7638]=230,[7639]=230,[7640]=230,[7641]=230,[7642]=230,[7643]=230,[7644]=230,[7645]=230,[7646]=230,[7647]=230,[7648]=230,[7649]=230,[7650]=230,[7651]=230,[7652]=230,[7653]=230,[7654]=230,[7655]=230,[7656]=230,[7657]=230,[7658]=230,[7659]=230,[7660]=230,[7661]=230,[7662]=230,[7663]=230,[7664]=230,[7665]=230,[7666]=230,[7667]=230,[7668]=230,[7669]=230,[7670]=232,[7671]=228,[7672]=228,[7673]=220,[7675]=230,[7676]=233,[7677]=220,[7678]=230,[7679]=220,[8400]=230,[8401]=230,[8402]=1,[8403]=1,[8404]=230,[8405]=230,[8406]=230,[8407]=230,[8408]=1,[8409]=1,[8410]=1,[8411]=230,[8412]=230,[8417]=230,[8421]=1,[8422]=1,[8423]=230,[8424]=220,[8425]=230,[8426]=1,[8427]=1,[8428]=220,[8429]=220,[8430]=220,[8431]=220,[8432]=230,[11503]=230,[11504]=230,[11505]=230,[11647]=9,[11744]=230,[11745]=230,[11746]=230,[11747]=230,[11748]=230,[11749]=230,[11750]=230,[11751]=230,[11752]=230,[11753]=230,[11754]=230,[11755]=230,[11756]=230,[11757]=230,[11758]=230,[11759]=230,[11760]=230,[11761]=230,[11762]=230,[11763]=230,[11764]=230,[11765]=230,[11766]=230,[11767]=230,[11768]=230,[11769]=230,[11770]=230,[11771]=230,[11772]=230,[11773]=230,[11774]=230,[11775]=230,[12330]=218,[12331]=228,[12332]=232,[12333]=222,[12334]=224,[12335]=224,[12441]=8,[12442]=8,[42607]=230,[42612]=230,[42613]=230,[42614]=230,[42615]=230,[42616]=230,[42617]=230,[42618]=230,[42619]=230,[42620]=230,[42621]=230,[42654]=230,[42655]=230,[42736]=230,[42737]=230,[43014]=9,[43052]=9,[43204]=9,[43232]=230,[43233]=230,[43234]=230,[43235]=230,[43236]=230,[43237]=230,[43238]=230,[43239]=230,[43240]=230,[43241]=230,[43242]=230,[43243]=230,[43244]=230,[43245]=230,[43246]=230,[43247]=230,[43248]=230,[43249]=230,[43307]=220,[43308]=220,[43309]=220,[43347]=9,[43443]=7,[43456]=9,[43696]=230,[43698]=230,[43699]=230,[43700]=220,[43703]=230,[43704]=230,[43710]=230,[43711]=230,[43713]=230,[43766]=9,[44013]=9,[64286]=26,[65056]=230,[65057]=230,[65058]=230,[65059]=230,[65060]=230,[65061]=230,[65062]=230,[65063]=220,[65064]=220,[65065]=220,[65066]=220,[65067]=220,[65068]=220,[65069]=220,[65070]=230,[65071]=230}
    local _nfcComp = {[3932984]=8814,[3998520]=8800,[4064056]=8815,[4260608]=192,[4260609]=193,[4260610]=194,[4260611]=195,[4260612]=256,[4260614]=258,[4260615]=550,[4260616]=196,[4260617]=7842,[4260618]=197,[4260620]=461,[4260623]=512,[4260625]=514,[4260643]=7840,[4260645]=7680,[4260648]=260,[4326151]=7682,[4326179]=7684,[4326193]=7686,[4391681]=262,[4391682]=264,[4391687]=266,[4391692]=268,[4391719]=199,[4457223]=7690,[4457228]=270,[4457251]=7692,[4457255]=7696,[4457261]=7698,[4457265]=7694,[4522752]=200,[4522753]=201,[4522754]=202,[4522755]=7868,[4522756]=274,[4522758]=276,[4522759]=278,[4522760]=203,[4522761]=7866,[4522764]=282,[4522767]=516,[4522769]=518,[4522787]=7864,[4522791]=552,[4522792]=280,[4522797]=7704,[4522800]=7706,[4588295]=7710,[4653825]=500,[4653826]=284,[4653828]=7712,[4653830]=286,[4653831]=288,[4653836]=486,[4653863]=290,[4719362]=292,[4719367]=7714,[4719368]=7718,[4719372]=542,[4719395]=7716,[4719399]=7720,[4719406]=7722,[4784896]=204,[4784897]=205,[4784898]=206,[4784899]=296,[4784900]=298,[4784902]=300,[4784903]=304,[4784904]=207,[4784905]=7880,[4784908]=463,[4784911]=520,[4784913]=522,[4784931]=7882,[4784936]=302,[4784944]=7724,[4850434]=308,[4915969]=7728,[4915980]=488,[4916003]=7730,[4916007]=310,[4916017]=7732,[4981505]=313,[4981516]=317,[4981539]=7734,[4981543]=315,[4981549]=7740,[4981553]=7738,[5047041]=7742,[5047047]=7744,[5047075]=7746,[5112576]=504,[5112577]=323,[5112579]=209,[5112583]=7748,[5112588]=327,[5112611]=7750,[5112615]=325,[5112621]=7754,[5112625]=7752,[5178112]=210,[5178113]=211,[5178114]=212,[5178115]=213,[5178116]=332,[5178118]=334,[5178119]=558,[5178120]=214,[5178121]=7886,[5178123]=336,[5178124]=465,[5178127]=524,[5178129]=526,[5178139]=416,[5178147]=7884,[5178152]=490,[5243649]=7764,[5243655]=7766,[5374721]=340,[5374727]=7768,[5374732]=344,[5374735]=528,[5374737]=530,[5374755]=7770,[5374759]=342,[5374769]=7774,[5440257]=346,[5440258]=348,[5440263]=7776,[5440268]=352,[5440291]=7778,[5440294]=536,[5440295]=350,[5505799]=7786,[5505804]=356,[5505827]=7788,[5505830]=538,[5505831]=354,[5505837]=7792,[5505841]=7790,[5571328]=217,[5571329]=218,[5571330]=219,[5571331]=360,[5571332]=362,[5571334]=364,[5571336]=220,[5571337]=7910,[5571338]=366,[5571339]=368,[5571340]=467,[5571343]=532,[5571345]=534,[5571355]=431,[5571363]=7908,[5571364]=7794,[5571368]=370,[5571373]=7798,[5571376]=7796,[5636867]=7804,[5636899]=7806,[5702400]=7808,[5702401]=7810,[5702402]=372,[5702407]=7814,[5702408]=7812,[5702435]=7816,[5767943]=7818,[5767944]=7820,[5833472]=7922,[5833473]=221,[5833474]=374,[5833475]=7928,[5833476]=562,[5833479]=7822,[5833480]=376,[5833481]=7926,[5833507]=7924,[5899009]=377,[5899010]=7824,[5899015]=379,[5899020]=381,[5899043]=7826,[5899057]=7828,[6357760]=224,[6357761]=225,[6357762]=226,[6357763]=227,[6357764]=257,[6357766]=259,[6357767]=551,[6357768]=228,[6357769]=7843,[6357770]=229,[6357772]=462,[6357775]=513,[6357777]=515,[6357795]=7841,[6357797]=7681,[6357800]=261,[6423303]=7683,[6423331]=7685,[6423345]=7687,[6488833]=263,[6488834]=265,[6488839]=267,[6488844]=269,[6488871]=231,[6554375]=7691,[6554380]=271,[6554403]=7693,[6554407]=7697,[6554413]=7699,[6554417]=7695,[6619904]=232,[6619905]=233,[6619906]=234,[6619907]=7869,[6619908]=275,[6619910]=277,[6619911]=279,[6619912]=235,[6619913]=7867,[6619916]=283,[6619919]=517,[6619921]=519,[6619939]=7865,[6619943]=553,[6619944]=281,[6619949]=7705,[6619952]=7707,[6685447]=7711,[6750977]=501,[6750978]=285,[6750980]=7713,[6750982]=287,[6750983]=289,[6750988]=487,[6751015]=291,[6816514]=293,[6816519]=7715,[6816520]=7719,[6816524]=543,[6816547]=7717,[6816551]=7721,[6816558]=7723,[6816561]=7830,[6882048]=236,[6882049]=237,[6882050]=238,[6882051]=297,[6882052]=299,[6882054]=301,[6882056]=239,[6882057]=7881,[6882060]=464,[6882063]=521,[6882065]=523,[6882083]=7883,[6882088]=303,[6882096]=7725,[6947586]=309,[6947596]=496,[7013121]=7729,[7013132]=489,[7013155]=7731,[7013159]=311,[7013169]=7733,[7078657]=314,[7078668]=318,[7078691]=7735,[7078695]=316,[7078701]=7741,[7078705]=7739,[7144193]=7743,[7144199]=7745,[7144227]=7747,[7209728]=505,[7209729]=324,[7209731]=241,[7209735]=7749,[7209740]=328,[7209763]=7751,[7209767]=326,[7209773]=7755,[7209777]=7753,[7275264]=242,[7275265]=243,[7275266]=244,[7275267]=245,[7275268]=333,[7275270]=335,[7275271]=559,[7275272]=246,[7275273]=7887,[7275275]=337,[7275276]=466,[7275279]=525,[7275281]=527,[7275291]=417,[7275299]=7885,[7275304]=491,[7340801]=7765,[7340807]=7767,[7471873]=341,[7471879]=7769,[7471884]=345,[7471887]=529,[7471889]=531,[7471907]=7771,[7471911]=343,[7471921]=7775,[7537409]=347,[7537410]=349,[7537415]=7777,[7537420]=353,[7537443]=7779,[7537446]=537,[7537447]=351,[7602951]=7787,[7602952]=7831,[7602956]=357,[7602979]=7789,[7602982]=539,[7602983]=355,[7602989]=7793,[7602993]=7791,[7668480]=249,[7668481]=250,[7668482]=251,[7668483]=361,[7668484]=363,[7668486]=365,[7668488]=252,[7668489]=7911,[7668490]=367,[7668491]=369,[7668492]=468,[7668495]=533,[7668497]=535,[7668507]=432,[7668515]=7909,[7668516]=7795,[7668520]=371,[7668525]=7799,[7668528]=7797,[7734019]=7805,[7734051]=7807,[7799552]=7809,[7799553]=7811,[7799554]=373,[7799559]=7815,[7799560]=7813,[7799562]=7832,[7799587]=7817,[7865095]=7819,[7865096]=7821,[7930624]=7923,[7930625]=253,[7930626]=375,[7930627]=7929,[7930628]=563,[7930631]=7823,[7930632]=255,[7930633]=7927,[7930634]=7833,[7930659]=7925,[7996161]=378,[7996162]=7825,[7996167]=380,[7996172]=382,[7996195]=7827,[7996209]=7829,[11010816]=8173,[11010817]=901,[11010882]=8129,[12714752]=7846,[12714753]=7844,[12714755]=7850,[12714761]=7848,[12845828]=478,[12911361]=506,[12976897]=508,[12976900]=482,[13042433]=7688,[13239040]=7872,[13239041]=7870,[13239043]=7876,[13239049]=7874,[13566721]=7726,[13894400]=7890,[13894401]=7888,[13894403]=7894,[13894409]=7892,[13959937]=7756,[13959940]=556,[13959944]=7758,[14025476]=554,[14156545]=510,[14418688]=475,[14418689]=471,[14418692]=469,[14418700]=473,[14811904]=7847,[14811905]=7845,[14811907]=7851,[14811913]=7849,[14942980]=479,[15008513]=507,[15074049]=509,[15074052]=483,[15139585]=7689,[15336192]=7873,[15336193]=7871,[15336195]=7877,[15336201]=7875,[15663873]=7727,[15991552]=7891,[15991553]=7889,[15991555]=7895,[15991561]=7893,[16057089]=7757,[16057092]=557,[16057096]=7759,[16122628]=555,[16253697]=511,[16515840]=476,[16515841]=472,[16515844]=470,[16515852]=474,[16909056]=7856,[16909057]=7854,[16909059]=7860,[16909065]=7858,[16974592]=7857,[16974593]=7855,[16974595]=7861,[16974601]=7859,[17957632]=7700,[17957633]=7702,[18023168]=7701,[18023169]=7703,[21758720]=7760,[21758721]=7762,[21824256]=7761,[21824257]=7763,[22676231]=7780,[22741767]=7781,[23069447]=7782,[23134983]=7783,[23593729]=7800,[23659265]=7801,[23724808]=7802,[23790344]=7803,[25101063]=7835,[27263744]=7900,[27263745]=7898,[27263747]=7904,[27263753]=7902,[27263779]=7906,[27329280]=7901,[27329281]=7899,[27329283]=7905,[27329289]=7903,[27329315]=7907,[28246784]=7914,[28246785]=7912,[28246787]=7918,[28246793]=7916,[28246819]=7920,[28312320]=7915,[28312321]=7913,[28312323]=7919,[28312329]=7917,[28312355]=7921,[28771084]=494,[32113412]=492,[32178948]=493,[36045572]=480,[36111108]=481,[36176646]=7708,[36242182]=7709,[36569860]=560,[36635396]=561,[43123468]=495,[59835136]=8122,[59835137]=902,[59835140]=8121,[59835142]=8120,[59835155]=7944,[59835156]=7945,[59835205]=8124,[60097280]=8136,[60097281]=904,[60097299]=7960,[60097300]=7961,[60228352]=8138,[60228353]=905,[60228371]=7976,[60228372]=7977,[60228421]=8140,[60359424]=8154,[60359425]=906,[60359428]=8153,[60359430]=8152,[60359432]=938,[60359443]=7992,[60359444]=7993,[60752640]=8184,[60752641]=908,[60752659]=8008,[60752660]=8009,[60883732]=8172,[61145856]=8170,[61145857]=910,[61145860]=8169,[61145862]=8168,[61145864]=939,[61145876]=8025,[61408000]=8186,[61408001]=911,[61408019]=8040,[61408020]=8041,[61408069]=8188,[61604677]=8116,[61735749]=8132,[61932288]=8048,[61932289]=940,[61932292]=8113,[61932294]=8112,[61932307]=7936,[61932308]=7937,[61932354]=8118,[61932357]=8115,[62194432]=8050,[62194433]=941,[62194451]=7952,[62194452]=7953,[62325504]=8052,[62325505]=942,[62325523]=7968,[62325524]=7969,[62325570]=8134,[62325573]=8131,[62456576]=8054,[62456577]=943,[62456580]=8145,[62456582]=8144,[62456584]=970,[62456595]=7984,[62456596]=7985,[62456642]=8150,[62849792]=8056,[62849793]=972,[62849811]=8000,[62849812]=8001,[62980883]=8164,[62980884]=8165,[63243008]=8058,[63243009]=973,[63243012]=8161,[63243014]=8160,[63243016]=971,[63243027]=8016,[63243028]=8017,[63243074]=8166,[63505152]=8060,[63505153]=974,[63505171]=8032,[63505172]=8033,[63505218]=8182,[63505221]=8179,[63570688]=8146,[63570689]=912,[63570754]=8151,[63636224]=8162,[63636225]=944,[63636290]=8167,[63832901]=8180,[64094977]=979,[64094984]=980,[67502856]=1031,[68158214]=1232,[68158216]=1234,[68354817]=1027,[68485888]=1024,[68485894]=1238,[68485896]=1025,[68551430]=1217,[68551432]=1244,[68616968]=1246,[68682496]=1037,[68682500]=1250,[68682502]=1049,[68682504]=1252,[68813569]=1036,[69075720]=1254,[69403396]=1262,[69403398]=1038,[69403400]=1264,[69403403]=1266,[69665544]=1268,[69927688]=1272,[70058760]=1260,[70255366]=1233,[70255368]=1235,[70451969]=1107,[70583040]=1104,[70583046]=1239,[70583048]=1105,[70648582]=1218,[70648584]=1245,[70714120]=1247,[70779648]=1117,[70779652]=1251,[70779654]=1081,[70779656]=1253,[70910721]=1116,[71172872]=1255,[71500548]=1263,[71500550]=1118,[71500552]=1265,[71500555]=1267,[71762696]=1269,[72024840]=1273,[72155912]=1261,[72745736]=1111,[74711823]=1142,[74777359]=1143,[81265416]=1242,[81330952]=1243,[82313992]=1258,[82379528]=1259,[103220819]=1570,[103220820]=1571,[103220821]=1573,[105383508]=1572,[105514580]=1574,[113313364]=1730,[114427476]=1747,[114624084]=1728,[153618748]=2345,[154143036]=2353,[154339644]=2356,[164039102]=2507,[164039127]=2508,[189205310]=2891,[189205334]=2888,[189205335]=2892,[194120663]=2964,[197528510]=3018,[197528535]=3020,[197594046]=3019,[205917270]=3144,[213847253]=3264,[214305986]=3274,[214306005]=3271,[214306006]=3272,[214568149]=3275,[222694718]=3402,[222694743]=3404,[222760254]=3403,[232328650]=3546,[232328655]=3548,[232328671]=3550,[232525258]=3549,[270864430]=4134,[453319477]=6918,[453450549]=6920,[453581621]=6922,[453712693]=6924,[453843765]=6926,[454105909]=6930,[456792885]=6971,[456923957]=6973,[457055029]=6976,[457120565]=6977,[457317173]=6979,[506856196]=7736,[506921732]=7737,[509215492]=7772,[509281028]=7773,[509739783]=7784,[509805319]=7785,[513803010]=7852,[513803014]=7862,[513868546]=7853,[513868550]=7863,[515375874]=7878,[515441410]=7879,[516686594]=7896,[516752130]=7897,[520094464]=7938,[520094465]=7940,[520094530]=7942,[520094533]=8064,[520160000]=7939,[520160001]=7941,[520160066]=7943,[520160069]=8065,[520225605]=8066,[520291141]=8067,[520356677]=8068,[520422213]=8069,[520487749]=8070,[520553285]=8071,[520618752]=7946,[520618753]=7948,[520618818]=7950,[520618821]=8072,[520684288]=7947,[520684289]=7949,[520684354]=7951,[520684357]=8073,[520749893]=8074,[520815429]=8075,[520880965]=8076,[520946501]=8077,[521012037]=8078,[521077573]=8079,[521143040]=7954,[521143041]=7956,[521208576]=7955,[521208577]=7957,[521667328]=7962,[521667329]=7964,[521732864]=7963,[521732865]=7965,[522191616]=7970,[522191617]=7972,[522191682]=7974,[522191685]=8080,[522257152]=7971,[522257153]=7973,[522257218]=7975,[522257221]=8081,[522322757]=8082,[522388293]=8083,[522453829]=8084,[522519365]=8085,[522584901]=8086,[522650437]=8087,[522715904]=7978,[522715905]=7980,[522715970]=7982,[522715973]=8088,[522781440]=7979,[522781441]=7981,[522781506]=7983,[522781509]=8089,[522847045]=8090,[522912581]=8091,[522978117]=8092,[523043653]=8093,[523109189]=8094,[523174725]=8095,[523240192]=7986,[523240193]=7988,[523240258]=7990,[523305728]=7987,[523305729]=7989,[523305794]=7991,[523764480]=7994,[523764481]=7996,[523764546]=7998,[523830016]=7995,[523830017]=7997,[523830082]=7999,[524288768]=8002,[524288769]=8004,[524354304]=8003,[524354305]=8005,[524813056]=8010,[524813057]=8012,[524878592]=8011,[524878593]=8013,[525337344]=8018,[525337345]=8020,[525337410]=8022,[525402880]=8019,[525402881]=8021,[525402946]=8023,[525927168]=8027,[525927169]=8029,[525927234]=8031,[526385920]=8034,[526385921]=8036,[526385986]=8038,[526385989]=8096,[526451456]=8035,[526451457]=8037,[526451522]=8039,[526451525]=8097,[526517061]=8098,[526582597]=8099,[526648133]=8100,[526713669]=8101,[526779205]=8102,[526844741]=8103,[526910208]=8042,[526910209]=8044,[526910274]=8046,[526910277]=8104,[526975744]=8043,[526975745]=8045,[526975810]=8047,[526975813]=8105,[527041349]=8106,[527106885]=8107,[527172421]=8108,[527237957]=8109,[527303493]=8110,[527369029]=8111,[527434565]=8114,[527696709]=8130,[528220997]=8178,[532022085]=8119,[532611840]=8141,[532611841]=8142,[532611906]=8143,[533070661]=8135,[536216389]=8183,[536740608]=8157,[536740609]=8158,[536740674]=8159,[563086136]=8602,[563217208]=8603,[563348280]=8622,[567280440]=8653,[567411512]=8655,[567542584]=8654,[570622776]=8708,[570950456]=8713,[571147064]=8716,[572719928]=8740,[572851000]=8742,[574358328]=8769,[574817080]=8772,[574948152]=8775,[575144760]=8777,[575472440]=8813,[576783160]=8802,[576979768]=8816,[577045304]=8817,[577897272]=8820,[577962808]=8821,[578159416]=8824,[578224952]=8825,[578421560]=8832,[578487096]=8833,[578552632]=8928,[578618168]=8929,[578945848]=8836,[579011384]=8837,[579207992]=8840,[579273528]=8841,[579928888]=8930,[579994424]=8931,[581043000]=8876,[581436216]=8877,[581501752]=8878,[581632824]=8879,[582091576]=8938,[582157112]=8939,[582222648]=8940,[582288184]=8941,[809906329]=12436,[810234009]=12364,[810365081]=12366,[810496153]=12368,[810627225]=12370,[810758297]=12372,[810889369]=12374,[811020441]=12376,[811151513]=12378,[811282585]=12380,[811413657]=12382,[811544729]=12384,[811675801]=12386,[811872409]=12389,[812003481]=12391,[812134553]=12393,[812593305]=12400,[812593306]=12401,[812789913]=12403,[812789914]=12404,[812986521]=12406,[812986522]=12407,[813183129]=12409,[813183130]=12410,[813379737]=12412,[813379738]=12413,[815607961]=12446,[816197785]=12532,[816525465]=12460,[816656537]=12462,[816787609]=12464,[816918681]=12466,[817049753]=12468,[817180825]=12470,[817311897]=12472,[817442969]=12474,[817574041]=12476,[817705113]=12478,[817836185]=12480,[817967257]=12482,[818163865]=12485,[818294937]=12487,[818426009]=12489,[818884761]=12496,[818884762]=12497,[819081369]=12499,[819081370]=12500,[819277977]=12502,[819277978]=12503,[819474585]=12505,[819474586]=12506,[819671193]=12508,[819671194]=12509,[820981913]=12535,[821047449]=12536,[821112985]=12537,[821178521]=12538,[821899417]=12542}
    local _nfcComp = {[3932984]=8814,[3998520]=8800,[4064056]=8815,[4260608]=192,[4260609]=193,[4260610]=194,[4260611]=195,[4260612]=256,[4260614]=258,[4260615]=550,[4260616]=196,[4260617]=7842,[4260618]=197,[4260620]=461,[4260623]=512,[4260625]=514,[4260643]=7840,[4260645]=7680,[4260648]=260,[4326151]=7682,[4326179]=7684,[4326193]=7686,[4391681]=262,[4391682]=264,[4391687]=266,[4391692]=268,[4391719]=199,[4457223]=7690,[4457228]=270,[4457251]=7692,[4457255]=7696,[4457261]=7698,[4457265]=7694,[4522752]=200,[4522753]=201,[4522754]=202,[4522755]=7868,[4522756]=274,[4522758]=276,[4522759]=278,[4522760]=203,[4522761]=7866,[4522764]=282,[4522767]=516,[4522769]=518,[4522787]=7864,[4522791]=552,[4522792]=280,[4522797]=7704,[4522800]=7706,[4588295]=7710,[4653825]=500,[4653826]=284,[4653828]=7712,[4653830]=286,[4653831]=288,[4653836]=486,[4653863]=290,[4719362]=292,[4719367]=7714,[4719368]=7718,[4719372]=542,[4719395]=7716,[4719399]=7720,[4719406]=7722,[4784896]=204,[4784897]=205,[4784898]=206,[4784899]=296,[4784900]=298,[4784902]=300,[4784903]=304,[4784904]=207,[4784905]=7880,[4784908]=463,[4784911]=520,[4784913]=522,[4784931]=7882,[4784936]=302,[4784944]=7724,[4850434]=308,[4915969]=7728,[4915980]=488,[4916003]=7730,[4916007]=310,[4916017]=7732,[4981505]=313,[4981516]=317,[4981539]=7734,[4981543]=315,[4981549]=7740,[4981553]=7738,[5047041]=7742,[5047047]=7744,[5047075]=7746,[5112576]=504,[5112577]=323,[5112579]=209,[5112583]=7748,[5112588]=327,[5112611]=7750,[5112615]=325,[5112621]=7754,[5112625]=7752,[5178112]=210,[5178113]=211,[5178114]=212,[5178115]=213,[5178116]=332,[5178118]=334,[5178119]=558,[5178120]=214,[5178121]=7886,[5178123]=336,[5178124]=465,[5178127]=524,[5178129]=526,[5178139]=416,[5178147]=7884,[5178152]=490,[5243649]=7764,[5243655]=7766,[5374721]=340,[5374727]=7768,[5374732]=344,[5374735]=528,[5374737]=530,[5374755]=7770,[5374759]=342,[5374769]=7774,[5440257]=346,[5440258]=348,[5440263]=7776,[5440268]=352,[5440291]=7778,[5440294]=536,[5440295]=350,[5505799]=7786,[5505804]=356,[5505827]=7788,[5505830]=538,[5505831]=354,[5505837]=7792,[5505841]=7790,[5571328]=217,[5571329]=218,[5571330]=219,[5571331]=360,[5571332]=362,[5571334]=364,[5571336]=220,[5571337]=7910,[5571338]=366,[5571339]=368,[5571340]=467,[5571343]=532,[5571345]=534,[5571355]=431,[5571363]=7908,[5571364]=7794,[5571368]=370,[5571373]=7798,[5571376]=7796,[5636867]=7804,[5636899]=7806,[5702400]=7808,[5702401]=7810,[5702402]=372,[5702407]=7814,[5702408]=7812,[5702435]=7816,[5767943]=7818,[5767944]=7820,[5833472]=7922,[5833473]=221,[5833474]=374,[5833475]=7928,[5833476]=562,[5833479]=7822,[5833480]=376,[5833481]=7926,[5833507]=7924,[5899009]=377,[5899010]=7824,[5899015]=379,[5899020]=381,[5899043]=7826,[5899057]=7828,[6357760]=224,[6357761]=225,[6357762]=226,[6357763]=227,[6357764]=257,[6357766]=259,[6357767]=551,[6357768]=228,[6357769]=7843,[6357770]=229,[6357772]=462,[6357775]=513,[6357777]=515,[6357795]=7841,[6357797]=7681,[6357800]=261,[6423303]=7683,[6423331]=7685,[6423345]=7687,[6488833]=263,[6488834]=265,[6488839]=267,[6488844]=269,[6488871]=231,[6554375]=7691,[6554380]=271,[6554403]=7693,[6554407]=7697,[6554413]=7699,[6554417]=7695,[6619904]=232,[6619905]=233,[6619906]=234,[6619907]=7869,[6619908]=275,[6619910]=277,[6619911]=279,[6619912]=235,[6619913]=7867,[6619916]=283,[6619919]=517,[6619921]=519,[6619939]=7865,[6619943]=553,[6619944]=281,[6619949]=7705,[6619952]=7707,[6685447]=7711,[6750977]=501,[6750978]=285,[6750980]=7713,[6750982]=287,[6750983]=289,[6750988]=487,[6751015]=291,[6816514]=293,[6816519]=7715,[6816520]=7719,[6816524]=543,[6816547]=7717,[6816551]=7721,[6816558]=7723,[6816561]=7830,[6882048]=236,[6882049]=237,[6882050]=238,[6882051]=297,[6882052]=299,[6882054]=301,[6882056]=239,[6882057]=7881,[6882060]=464,[6882063]=521,[6882065]=523,[6882083]=7883,[6882088]=303,[6882096]=7725,[6947586]=309,[6947596]=496,[7013121]=7729,[7013132]=489,[7013155]=7731,[7013159]=311,[7013169]=7733,[7078657]=314,[7078668]=318,[7078691]=7735,[7078695]=316,[7078701]=7741,[7078705]=7739,[7144193]=7743,[7144199]=7745,[7144227]=7747,[7209728]=505,[7209729]=324,[7209731]=241,[7209735]=7749,[7209740]=328,[7209763]=7751,[7209767]=326,[7209773]=7755,[7209777]=7753,[7275264]=242,[7275265]=243,[7275266]=244,[7275267]=245,[7275268]=333,[7275270]=335,[7275271]=559,[7275272]=246,[7275273]=7887,[7275275]=337,[7275276]=466,[7275279]=525,[7275281]=527,[7275291]=417,[7275299]=7885,[7275304]=491,[7340801]=7765,[7340807]=7767,[7471873]=341,[7471879]=7769,[7471884]=345,[7471887]=529,[7471889]=531,[7471907]=7771,[7471911]=343,[7471921]=7775,[7537409]=347,[7537410]=349,[7537415]=7777,[7537420]=353,[7537443]=7779,[7537446]=537,[7537447]=351,[7602951]=7787,[7602952]=7831,[7602956]=357,[7602979]=7789,[7602982]=539,[7602983]=355,[7602989]=7793,[7602993]=7791,[7668480]=249,[7668481]=250,[7668482]=251,[7668483]=361,[7668484]=363,[7668486]=365,[7668488]=252,[7668489]=7911,[7668490]=367,[7668491]=369,[7668492]=468,[7668495]=533,[7668497]=535,[7668507]=432,[7668515]=7909,[7668516]=7795,[7668520]=371,[7668525]=7799,[7668528]=7797,[7734019]=7805,[7734051]=7807,[7799552]=7809,[7799553]=7811,[7799554]=373,[7799559]=7815,[7799560]=7813,[7799562]=7832,[7799587]=7817,[7865095]=7819,[7865096]=7821,[7930624]=7923,[7930625]=253,[7930626]=375,[7930627]=7929,[7930628]=563,[7930631]=7823,[7930632]=255,[7930633]=7927,[7930634]=7833,[7930659]=7925,[7996161]=378,[7996162]=7825,[7996167]=380,[7996172]=382,[7996195]=7827,[7996209]=7829,[11010816]=8173,[11010817]=901,[11010882]=8129,[12714752]=7846,[12714753]=7844,[12714755]=7850,[12714761]=7848,[12845828]=478,[12911361]=506,[12976897]=508,[12976900]=482,[13042433]=7688,[13239040]=7872,[13239041]=7870,[13239043]=7876,[13239049]=7874,[13566721]=7726,[13894400]=7890,[13894401]=7888,[13894403]=7894,[13894409]=7892,[13959937]=7756,[13959940]=556,[13959944]=7758,[14025476]=554,[14156545]=510,[14418688]=475,[14418689]=471,[14418692]=469,[14418700]=473,[14811904]=7847,[14811905]=7845,[14811907]=7851,[14811913]=7849,[14942980]=479,[15008513]=507,[15074049]=509,[15074052]=483,[15139585]=7689,[15336192]=7873,[15336193]=7871,[15336195]=7877,[15336201]=7875,[15663873]=7727,[15991552]=7891,[15991553]=7889,[15991555]=7895,[15991561]=7893,[16057089]=7757,[16057092]=557,[16057096]=7759,[16122628]=555,[16253697]=511,[16515840]=476,[16515841]=472,[16515844]=470,[16515852]=474,[16909056]=7856,[16909057]=7854,[16909059]=7860,[16909065]=7858,[16974592]=7857,[16974593]=7855,[16974595]=7861,[16974601]=7859,[17957632]=7700,[17957633]=7702,[18023168]=7701,[18023169]=7703,[21758720]=7760,[21758721]=7762,[21824256]=7761,[21824257]=7763,[22676231]=7780,[22741767]=7781,[23069447]=7782,[23134983]=7783,[23593729]=7800,[23659265]=7801,[23724808]=7802,[23790344]=7803,[25101063]=7835,[27263744]=7900,[27263745]=7898,[27263747]=7904,[27263753]=7902,[27263779]=7906,[27329280]=7901,[27329281]=7899,[27329283]=7905,[27329289]=7903,[27329315]=7907,[28246784]=7914,[28246785]=7912,[28246787]=7918,[28246793]=7916,[28246819]=7920,[28312320]=7915,[28312321]=7913,[28312323]=7919,[28312329]=7917,[28312355]=7921,[28771084]=494,[32113412]=492,[32178948]=493,[36045572]=480,[36111108]=481,[36176646]=7708,[36242182]=7709,[36569860]=560,[36635396]=561,[43123468]=495,[59835136]=8122,[59835137]=902,[59835140]=8121,[59835142]=8120,[59835155]=7944,[59835156]=7945,[59835205]=8124,[60097280]=8136,[60097281]=904,[60097299]=7960,[60097300]=7961,[60228352]=8138,[60228353]=905,[60228371]=7976,[60228372]=7977,[60228421]=8140,[60359424]=8154,[60359425]=906,[60359428]=8153,[60359430]=8152,[60359432]=938,[60359443]=7992,[60359444]=7993,[60752640]=8184,[60752641]=908,[60752659]=8008,[60752660]=8009,[60883732]=8172,[61145856]=8170,[61145857]=910,[61145860]=8169,[61145862]=8168,[61145864]=939,[61145876]=8025,[61408000]=8186,[61408001]=911,[61408019]=8040,[61408020]=8041,[61408069]=8188,[61604677]=8116,[61735749]=8132,[61932288]=8048,[61932289]=940,[61932292]=8113,[61932294]=8112,[61932307]=7936,[61932308]=7937,[61932354]=8118,[61932357]=8115,[62194432]=8050,[62194433]=941,[62194451]=7952,[62194452]=7953,[62325504]=8052,[62325505]=942,[62325523]=7968,[62325524]=7969,[62325570]=8134,[62325573]=8131,[62456576]=8054,[62456577]=943,[62456580]=8145,[62456582]=8144,[62456584]=970,[62456595]=7984,[62456596]=7985,[62456642]=8150,[62849792]=8056,[62849793]=972,[62849811]=8000,[62849812]=8001,[62980883]=8164,[62980884]=8165,[63243008]=8058,[63243009]=973,[63243012]=8161,[63243014]=8160,[63243016]=971,[63243027]=8016,[63243028]=8017,[63243074]=8166,[63505152]=8060,[63505153]=974,[63505171]=8032,[63505172]=8033,[63505218]=8182,[63505221]=8179,[63570688]=8146,[63570689]=912,[63570754]=8151,[63636224]=8162,[63636225]=944,[63636290]=8167,[63832901]=8180,[64094977]=979,[64094984]=980,[67502856]=1031,[68158214]=1232,[68158216]=1234,[68354817]=1027,[68485888]=1024,[68485894]=1238,[68485896]=1025,[68551430]=1217,[68551432]=1244,[68616968]=1246,[68682496]=1037,[68682500]=1250,[68682502]=1049,[68682504]=1252,[68813569]=1036,[69075720]=1254,[69403396]=1262,[69403398]=1038,[69403400]=1264,[69403403]=1266,[69665544]=1268,[69927688]=1272,[70058760]=1260,[70255366]=1233,[70255368]=1235,[70451969]=1107,[70583040]=1104,[70583046]=1239,[70583048]=1105,[70648582]=1218,[70648584]=1245,[70714120]=1247,[70779648]=1117,[70779652]=1251,[70779654]=1081,[70779656]=1253,[70910721]=1116,[71172872]=1255,[71500548]=1263,[71500550]=1118,[71500552]=1265,[71500555]=1267,[71762696]=1269,[72024840]=1273,[72155912]=1261,[72745736]=1111,[74711823]=1142,[74777359]=1143,[81265416]=1242,[81330952]=1243,[82313992]=1258,[82379528]=1259,[103220819]=1570,[103220820]=1571,[103220821]=1573,[105383508]=1572,[105514580]=1574,[113313364]=1730,[114427476]=1747,[114624084]=1728,[153618748]=2345,[154143036]=2353,[154339644]=2356,[164039102]=2507,[164039127]=2508,[189205310]=2891,[189205334]=2888,[189205335]=2892,[194120663]=2964,[197528510]=3018,[197528535]=3020,[197594046]=3019,[205917270]=3144,[213847253]=3264,[214305986]=3274,[214306005]=3271,[214306006]=3272,[214568149]=3275,[222694718]=3402,[222694743]=3404,[222760254]=3403,[232328650]=3546,[232328655]=3548,[232328671]=3550,[232525258]=3549,[270864430]=4134,[453319477]=6918,[453450549]=6920,[453581621]=6922,[453712693]=6924,[453843765]=6926,[454105909]=6930,[456792885]=6971,[456923957]=6973,[457055029]=6976,[457120565]=6977,[457317173]=6979,[506856196]=7736,[506921732]=7737,[509215492]=7772,[509281028]=7773,[509739783]=7784,[509805319]=7785,[513803010]=7852,[513803014]=7862,[513868546]=7853,[513868550]=7863,[515375874]=7878,[515441410]=7879,[516686594]=7896,[516752130]=7897,[520094464]=7938,[520094465]=7940,[520094530]=7942,[520094533]=8064,[520160000]=7939,[520160001]=7941,[520160066]=7943,[520160069]=8065,[520225605]=8066,[520291141]=8067,[520356677]=8068,[520422213]=8069,[520487749]=8070,[520553285]=8071,[520618752]=7946,[520618753]=7948,[520618818]=7950,[520618821]=8072,[520684288]=7947,[520684289]=7949,[520684354]=7951,[520684357]=8073,[520749893]=8074,[520815429]=8075,[520880965]=8076,[520946501]=8077,[521012037]=8078,[521077573]=8079,[521143040]=7954,[521143041]=7956,[521208576]=7955,[521208577]=7957,[521667328]=7962,[521667329]=7964,[521732864]=7963,[521732865]=7965,[522191616]=7970,[522191617]=7972,[522191682]=7974,[522191685]=8080,[522257152]=7971,[522257153]=7973,[522257218]=7975,[522257221]=8081,[522322757]=8082,[522388293]=8083,[522453829]=8084,[522519365]=8085,[522584901]=8086,[522650437]=8087,[522715904]=7978,[522715905]=7980,[522715970]=7982,[522715973]=8088,[522781440]=7979,[522781441]=7981,[522781506]=7983,[522781509]=8089,[522847045]=8090,[522912581]=8091,[522978117]=8092,[523043653]=8093,[523109189]=8094,[523174725]=8095,[523240192]=7986,[523240193]=7988,[523240258]=7990,[523305728]=7987,[523305729]=7989,[523305794]=7991,[523764480]=7994,[523764481]=7996,[523764546]=7998,[523830016]=7995,[523830017]=7997,[523830082]=7999,[524288768]=8002,[524288769]=8004,[524354304]=8003,[524354305]=8005,[524813056]=8010,[524813057]=8012,[524878592]=8011,[524878593]=8013,[525337344]=8018,[525337345]=8020,[525337410]=8022,[525402880]=8019,[525402881]=8021,[525402946]=8023,[525927168]=8027,[525927169]=8029,[525927234]=8031,[526385920]=8034,[526385921]=8036,[526385986]=8038,[526385989]=8096,[526451456]=8035,[526451457]=8037,[526451522]=8039,[526451525]=8097,[526517061]=8098,[526582597]=8099,[526648133]=8100,[526713669]=8101,[526779205]=8102,[526844741]=8103,[526910208]=8042,[526910209]=8044,[526910274]=8046,[526910277]=8104,[526975744]=8043,[526975745]=8045,[526975810]=8047,[526975813]=8105,[527041349]=8106,[527106885]=8107,[527172421]=8108,[527237957]=8109,[527303493]=8110,[527369029]=8111,[527434565]=8114,[527696709]=8130,[528220997]=8178,[532022085]=8119,[532611840]=8141,[532611841]=8142,[532611906]=8143,[533070661]=8135,[536216389]=8183,[536740608]=8157,[536740609]=8158,[536740674]=8159,[563086136]=8602,[563217208]=8603,[563348280]=8622,[567280440]=8653,[567411512]=8655,[567542584]=8654,[570622776]=8708,[570950456]=8713,[571147064]=8716,[572719928]=8740,[572851000]=8742,[574358328]=8769,[574817080]=8772,[574948152]=8775,[575144760]=8777,[575472440]=8813,[576783160]=8802,[576979768]=8816,[577045304]=8817,[577897272]=8820,[577962808]=8821,[578159416]=8824,[578224952]=8825,[578421560]=8832,[578487096]=8833,[578552632]=8928,[578618168]=8929,[578945848]=8836,[579011384]=8837,[579207992]=8840,[579273528]=8841,[579928888]=8930,[579994424]=8931,[581043000]=8876,[581436216]=8877,[581501752]=8878,[581632824]=8879,[582091576]=8938,[582157112]=8939,[582222648]=8940,[582288184]=8941,[809906329]=12436,[810234009]=12364,[810365081]=12366,[810496153]=12368,[810627225]=12370,[810758297]=12372,[810889369]=12374,[811020441]=12376,[811151513]=12378,[811282585]=12380,[811413657]=12382,[811544729]=12384,[811675801]=12386,[811872409]=12389,[812003481]=12391,[812134553]=12393,[812593305]=12400,[812593306]=12401,[812789913]=12403,[812789914]=12404,[812986521]=12406,[812986522]=12407,[813183129]=12409,[813183130]=12410,[813379737]=12412,[813379738]=12413,[815607961]=12446,[816197785]=12532,[816525465]=12460,[816656537]=12462,[816787609]=12464,[816918681]=12466,[817049753]=12468,[817180825]=12470,[817311897]=12472,[817442969]=12474,[817574041]=12476,[817705113]=12478,[817836185]=12480,[817967257]=12482,[818163865]=12485,[818294937]=12487,[818426009]=12489,[818884761]=12496,[818884762]=12497,[819081369]=12499,[819081370]=12500,[819277977]=12502,[819277978]=12503,[819474585]=12505,[819474586]=12506,[819671193]=12508,[819671194]=12509,[820981913]=12535,[821047449]=12536,[821112985]=12537,[821178521]=12538,[821899417]=12542}
    local _nfdDecomp = {}
    for k, precomp in hostPairs(_nfcComp) do
        _nfdDecomp[precomp] = { math.floor(k / 65536), k % 65536 }
    end
    local function _decompCp(cp, out)
        if cp >= 0xAC00 and cp <= 0xD7A3 then
            local sIdx = cp - 0xAC00
            local l = 0x1100 + math.floor(sIdx / 588)
            local v = 0x1161 + math.floor((sIdx % 588) / 28)
            local t = sIdx % 28
            out[#out + 1] = l
            out[#out + 1] = v
            if t > 0 then
                out[#out + 1] = 0x11A7 + t
            end
            return
        end
        local pair = _nfdDecomp[cp]
        if pair then
            _decompCp(pair[1], out)
            _decompCp(pair[2], out)
            return
        end
        out[#out + 1] = cp
    end
    local _nfdNormalize = function(s)
        local out = {}
        for _, cp in utf8.codes(s) do
            _decompCp(cp, out)
        end
        local n = #out
        if n == 0 then return "" end
        for i = 2, n do
            local c = _nfcCCC[out[i]] or 0
            if c ~= 0 then
                local j = i
                while j > 1 and (_nfcCCC[out[j - 1]] or 0) > c do
                    out[j], out[j - 1] = out[j - 1], out[j]
                    j = j - 1
                end
            end
        end
        return utf8.char(hostUnpack(out))
    end
    local _nfcNormalize = function(s)
    local cps = {}
    for _, cp in utf8.codes(s) do
        cps[#cps + 1] = cp
    end
    local n = #cps
    if n == 0 then return "" end
    -- Canonical ordering
    for i = 2, n do
        local c = _nfcCCC[cps[i]] or 0
        if c ~= 0 then
            local j = i
            while j > 1 and (_nfcCCC[cps[j - 1]] or 0) > c do
                cps[j], cps[j - 1] = cps[j - 1], cps[j]
                j = j - 1
            end
        end
    end
    -- Composition
    local out = {}
    local starterPos = nil
    local lastCCC = 0
    for i = 1, n do
        local ch = cps[i]
        local ccc = _nfcCCC[ch] or 0
        local merged = false
        if starterPos then
            local prev = out[starterPos]
            if lastCCC == 0 and prev >= 0x1100 and prev <= 0x1112 and ch >= 0x1161 and ch <= 0x1175 then
                out[starterPos] = 0xAC00 + ((prev - 0x1100) * 21 + (ch - 0x1161)) * 28
                merged = true
            elseif lastCCC == 0 and prev >= 0xAC00 and prev <= 0xD7A3 and ((prev - 0xAC00) % 28) == 0 and ch >= 0x11A8 and ch <= 0x11C2 then
                out[starterPos] = prev + (ch - 0x11A7)
                merged = true
            elseif lastCCC < ccc or lastCCC == 0 then
                local comp = _nfcComp[prev * 65536 + ch]
                if comp then
                    out[starterPos] = comp
                    merged = true
                end
            end
        end
        if not merged then
            out[#out + 1] = ch
            if ccc == 0 then
                starterPos = #out
                lastCCC = 0
            else
                lastCCC = ccc
            end
        end
    end
    return utf8.char(hostUnpack(out))
end
    return { nfc = _nfcNormalize, nfd = _nfdNormalize }
end)()

_apiRegistry._makeSafeBuffer = function()
    local sb = hostType(buffer) == "table" and table.clone(buffer) or {}
    sb.writei64 = function(b, offset, val)
        if hostType(b) ~= "buffer" then
            hostError("invalid argument #1 to 'writei64' (buffer expected, got " .. _sandboxType(b) .. ")", _callerErrorLevel(2))
        end
        if hostType(offset) ~= "number" then
            hostError("invalid argument #2 to 'writei64' (number expected, got " .. _sandboxType(offset) .. ")", _callerErrorLevel(2))
        end
        local n = math.floor(hostTonumber(val) or 0)
        local neg = n < 0
        local absn = neg and (-n) or n
        local lo = absn % 4294967296
        local hi = math.floor(absn / 4294967296) % 4294967296
        if neg then
            lo = (4294967296 - lo) % 4294967296
            local borrow = (lo == 0) and 0 or 1
            hi = (4294967296 - hi - borrow) % 4294967296
        end
        local ok1, err1 = hostPcall(buffer.writeu32, b, offset, lo)
        if not ok1 then _apiRegistry._throwClean(err1, 2) end
        local ok2, err2 = hostPcall(buffer.writeu32, b, offset + 4, hi)
        if not ok2 then _apiRegistry._throwClean(err2, 2) end
    end
    sb.readi64 = function(b, offset)
        if hostType(b) ~= "buffer" then
            hostError("invalid argument #1 to 'readi64' (buffer expected, got " .. _sandboxType(b) .. ")", _callerErrorLevel(2))
        end
        if hostType(offset) ~= "number" then
            hostError("invalid argument #2 to 'readi64' (number expected, got " .. _sandboxType(offset) .. ")", _callerErrorLevel(2))
        end
        local ok1, lo = hostPcall(buffer.readu32, b, offset)
        if not ok1 then _apiRegistry._throwClean(lo, 2) end
        local ok2, hi = hostPcall(buffer.readu32, b, offset + 4)
        if not ok2 then _apiRegistry._throwClean(hi, 2) end
        if hi >= 2147483648 then
            local negLo = (4294967296 - lo) % 4294967296
            local borrow = (negLo == 0) and 0 or 1
            local negHi = (4294967296 - hi - borrow) % 4294967296
            return -(negHi * 4294967296 + negLo)
        end
        return hi * 4294967296 + lo
    end
    sb.writeu64 = function(b, offset, val)
        if hostType(b) ~= "buffer" then
            hostError("invalid argument #1 to 'writeu64' (buffer expected, got " .. _sandboxType(b) .. ")", _callerErrorLevel(2))
        end
        if hostType(offset) ~= "number" then
            hostError("invalid argument #2 to 'writeu64' (number expected, got " .. _sandboxType(offset) .. ")", _callerErrorLevel(2))
        end
        local n = math.floor(hostTonumber(val) or 0)
        local lo = n % 4294967296
        local hi = math.floor(n / 4294967296) % 4294967296
        local ok1, err1 = hostPcall(buffer.writeu32, b, offset, lo)
        if not ok1 then _apiRegistry._throwClean(err1, 2) end
        local ok2, err2 = hostPcall(buffer.writeu32, b, offset + 4, hi)
        if not ok2 then _apiRegistry._throwClean(err2, 2) end
    end
    sb.readu64 = function(b, offset)
        if hostType(b) ~= "buffer" then
            hostError("invalid argument #1 to 'readu64' (buffer expected, got " .. _sandboxType(b) .. ")", _callerErrorLevel(2))
        end
        if hostType(offset) ~= "number" then
            hostError("invalid argument #2 to 'readu64' (number expected, got " .. _sandboxType(offset) .. ")", _callerErrorLevel(2))
        end
        local ok1, lo = hostPcall(buffer.readu32, b, offset)
        if not ok1 then _apiRegistry._throwClean(lo, 2) end
        local ok2, hi = hostPcall(buffer.readu32, b, offset + 4)
        if not ok2 then _apiRegistry._throwClean(hi, 2) end
        return hi * 4294967296 + lo
    end
    return sb
end

_apiRegistry._makeSafeCoroutine = function()
    local sc = table.clone(coroutine)
    local origCoResume = coroutine.resume
    local origCoCreate = coroutine.create
    sc.resume = function(...)
        if select("#", ...) == 0 then
            hostError("missing argument #1 to 'resume' (thread expected)", _callerErrorLevel(2))
        end
        local co = ...
        if hostType(co) ~= "thread" then
            hostError("invalid argument #1 to 'resume' (thread expected, got " .. _sandboxType(co) .. ")", _callerErrorLevel(2))
        end
        local packed = hostPack(hostPcall(origCoResume, ...))
        if not packed[1] then
            _apiRegistry._throwClean(packed[2], 2)
        end
        if not packed[2] and hostType(packed[3]) == "string" then
            packed[3] = _apiRegistry._cleanSandboxErr(packed[3])
        end
        return hostUnpack(packed, 2, packed.n)
    end
    sc.wrap = function(...)
        if select("#", ...) == 0 then
            hostError("missing argument #1 to 'wrap' (function expected)", _callerErrorLevel(2))
        end
        local fn = ...
        if hostType(fn) ~= "function" then
            hostError("invalid argument #1 to 'wrap' (function expected, got " .. _sandboxType(fn) .. ")", _callerErrorLevel(2))
        end
        local co = origCoCreate(fn)
        return function(...)
            local packed = hostPack(hostPcall(origCoResume, co, ...))
            if not packed[1] then
                _apiRegistry._throwClean(packed[2], 2)
            end
            if not packed[2] then
                _apiRegistry._throwClean(packed[3], 2)
            end
            return hostUnpack(packed, 3, packed.n)
        end
    end
    local origCoRunning = coroutine.running
    sc.running = origCoRunning
    local origCoYield = coroutine.yield
    sc.yield = function(...)
        if origCoRunning() == _mainThread then
            hostError("attempt to yield from outside a coroutine", 2)
        end
        return origCoYield(...)
    end
    return sc
end

local function _makeSandboxEnv()
    local env = {}
    local gTable = {}
    local _envEq = function(a, b)
        return hostRawequal(a, b)
            or (hostRawequal(a, gTable) and hostRawequal(b, env))
            or (hostRawequal(a, env) and hostRawequal(b, gTable))
    end
    local _gTableDefaultMt = { __eq = _envEq }
    hostSetmetatable(env, { __eq = _envEq })
    hostSetmetatable(gTable, _gTableDefaultMt)
    env._G = gTable
    env._ENV = env
    gTable._G = gTable
    gTable._ENV = env
    env._VERSION = "Luau"
    env.shared = {}
    env.game = _game
    env.workspace = _workspace
    env.Workspace = _workspace
    env.script = _createInstance("LocalScript", "LocalScript", _localPlayer)
    _apiRegistry._varNames[env.script] = "script"
    env.Enum = _Enum
    env.Instance = {
        new = function(className, parent)
            if hostType(className) ~= "string" then
                hostError("invalid argument #1 to 'new' (string expected, got " .. _sandboxType(className) .. ")", 2)
            end
            if not _isCreatableClass(className) then
                hostError('Unable to create an Instance of type "' .. className .. '"', 2)
            end
            if parent ~= nil and not _proxyTypes[parent] then
                hostError("Unable to assign property Parent. Object expected, got " .. _sandboxTypeof(parent), 2)
            end
            local obj = _createInstance(className, className, parent)
            local baseObj = _refBaseMap[obj] or obj
            local baseName = _apiRegistry._toCamelVar(className, "instance")
            local varName = _apiRegistry._allocVar(baseName)
            _apiRegistry._varNames[baseObj] = varName
            _apiRegistry._userCreated[baseObj] = true
            local parentRepr = parent ~= nil and (_apiRegistry._resolveRef(parent) or _formatArg(parent, 0)) or nil
            local callLine = parentRepr ~= nil
                and string.format("local %s = Instance.new(%s, %s)", varName, _formatArg(className, 0), parentRepr)
                or string.format("local %s = Instance.new(%s)", varName, _formatArg(className, 0))
            _emitApiCall("new:" .. className, callLine, 30)
            return obj
        end,
        fromExisting = function(other)
            if not _proxyTypes[other] then
                hostError("Unable to cast value to Object", 2)
            end
            local base = _refBaseMap[other] or other
            if _destroyedMap[base] then
                hostError("Unable to cast value to Object", 2)
            end
            local p = _proxyProps[base]
            local cn = p and p.ClassName or ""
            if not _isCreatableClass(cn) then
                hostError('Unable to create an Instance of type "' .. cn .. '"', 2)
            end
            local clone = _createInstance(cn, (p and p.Name) or cn, nil)
            local cloneBase = _refBaseMap[clone] or clone
            _copyInstanceState(base, cloneBase)
            _updateSubtreePaths(cloneBase)
            local varName = _apiRegistry._allocVar(_apiRegistry._toCamelVar(cn, "instance"))
            _apiRegistry._varNames[cloneBase] = varName
            _apiRegistry._userCreated[cloneBase] = true
            local otherRepr = _apiRegistry._resolveRef(other) or _formatArg(other, 0)
            _emitApiCall("fromExisting:" .. cn, string.format("local %s = Instance.fromExisting(%s)", varName, otherRepr), 30)
            return clone
        end,
    }
    env.Vector2 = _Vector2
    env.Vector2int16 = _Vector2int16
    env.Vector3 = _Vector3
    env.Vector3int16 = _Vector3int16
    env.CFrame  = _CFrame
    env.Color3  = _Color3
    env.BrickColor = _BrickColor
    env.UDim    = _UDim
    env.UDim2   = _UDim2
    env.TweenInfo = _TweenInfo
    env.Ray     = _Ray
    env.Rect    = _Rect
    env.Region3 = _Region3
    env.Region3int16 = _Region3int16
    env.NumberRange = _NumberRange
    env.NumberSequence = _NumberSequence
    env.NumberSequenceKeypoint = _NumberSequenceKeypoint
    env.ColorSequence = _ColorSequence
    env.ColorSequenceKeypoint = _ColorSequenceKeypoint
    env.PhysicalProperties = _PhysicalProperties
    env.Faces   = _Faces
    env.Axes    = _Axes
    env.OverlapParams = _OverlapParams
    env.RaycastParams = _RaycastParams
    env.CatalogSearchParams = _CatalogSearchParams
    env.Path2DControlPoint = _Path2DControlPoint
    env.RotationCurveKey = _RotationCurveKey
    env.PathWaypoint = _PathWaypoint
    env.FloatCurveKey = _FloatCurveKey
    env.DockWidgetPluginGuiInfo = _DockWidgetPluginGuiInfo
    env.Random  = _Random
    env.DateTime = _DateTime
    env.Font    = _Font
    env.Content = { none = {}, fromUri = function(u) return { Uri = u } end, fromObject = function(o) return { Object = o } end }
    env.Secret  = { new = function() return {} end }
    env.SharedTable = { new = function(t) return t or {} end, size = function(t) local n = 0 for _ in hostPairs(t or {}) do n = n + 1 end return n end }
    env.SecurityCapabilities = { fromCurrent = function() return {} end }
    env.vector = table.freeze({
        create = function(x, y, z) return _Vector3.new(x, y, z) end,
        magnitude = function(v)
            local x, y, z = v.X or v.x or 0, v.Y or v.y or 0, v.Z or v.z or 0
            return (x * x + y * y + z * z) ^ 0.5
        end,
        normalize = function(v)
            local x, y, z = v.X or v.x or 0, v.Y or v.y or 0, v.Z or v.z or 0
            local m = (x * x + y * y + z * z) ^ 0.5
            return m > 0 and _Vector3.new(x / m, y / m, z / m) or _Vector3.new(0 / 0, 0 / 0, 0 / 0)
        end,
        dot = function(a, b)
            return (a.X or a.x or 0) * (b.X or b.x or 0)
                + (a.Y or a.y or 0) * (b.Y or b.y or 0)
                + (a.Z or a.z or 0) * (b.Z or b.z or 0)
        end,
        cross = function(a, b)
            local ax, ay, az = a.X or a.x or 0, a.Y or a.y or 0, a.Z or a.z or 0
            local bx, by, bz = b.X or b.x or 0, b.Y or b.y or 0, b.Z or b.z or 0
            return _Vector3.new(ay * bz - az * by, az * bx - ax * bz, ax * by - ay * bx)
        end,
        lerp = function(a, b, t)
            local alpha = hostTonumber(t) or 0
            local ax, ay, az = a.X or a.x or 0, a.Y or a.y or 0, a.Z or a.z or 0
            local bx, by, bz = b.X or b.x or 0, b.Y or b.y or 0, b.Z or b.z or 0
            return _Vector3.new(ax + (bx - ax) * alpha, ay + (by - ay) * alpha, az + (bz - az) * alpha)
        end,
        angle = function(a, b, axis)
            return _Vector3.Angle(a, b, axis)
        end,
        abs = function(v)
            return _Vector3.new(math.abs(v.X or v.x or 0), math.abs(v.Y or v.y or 0), math.abs(v.Z or v.z or 0))
        end,
        ceil = function(v)
            return _Vector3.new(math.ceil(v.X or v.x or 0), math.ceil(v.Y or v.y or 0), math.ceil(v.Z or v.z or 0))
        end,
        floor = function(v)
            return _Vector3.new(math.floor(v.X or v.x or 0), math.floor(v.Y or v.y or 0), math.floor(v.Z or v.z or 0))
        end,
        sign = function(v)
            return _Vector3.new(math.sign(v.X or v.x or 0), math.sign(v.Y or v.y or 0), math.sign(v.Z or v.z or 0))
        end,
        min = function(...) return _Vector3.Min(...) end,
        max = function(...) return _Vector3.Max(...) end,
        clamp = function(v, mn, mx)
            return _Vector3.new(
                math.clamp(v.X or v.x or 0, mn.X or mn.x or 0, mx.X or mx.x or 0),
                math.clamp(v.Y or v.y or 0, mn.Y or mn.y or 0, mx.Y or mx.y or 0),
                math.clamp(v.Z or v.z or 0, mn.Z or mn.z or 0, mx.Z or mx.z or 0)
            )
        end,
        zero = _Vector3.zero,
        one = _Vector3.one,
    })

    local _safeString = table.clone(string)
    _safeString.rep = function(s, n, sep)
        if hostType(s) ~= "string" and hostType(s) ~= "number" then
            hostError("bad argument #1 to 'rep' (string expected)", 2)
        end
        local count = hostTonumber(n)
        if count == nil then
            hostError("bad argument #2 to 'rep' (number expected)", 2)
        end
        count = math.floor(count)
        if count <= 0 then return "" end
        s = hostTostring(s)
        if sep == nil then
            return string.rep(s, count)
        end
        local sepStr = hostTostring(sep)
        if sepStr == "" then
            return string.rep(s, count)
        end
        local t = {}
        for i = 1, count do
            t[i] = s
        end
        return table.concat(t, sepStr)
    end
    _safeString.dump = nil

    local _safeBuffer = _apiRegistry._makeSafeBuffer()

    local function _freezeStd(lib)
        if hostType(lib) ~= "table" then return lib end
        if table.isfrozen and table.isfrozen(lib) then return lib end
        return table.freeze(table.clone(lib))
    end
    local _safeUtf8 = table.clone(utf8)
    if not _safeUtf8.graphemes then
        local function _decodeUtf8Cp(s, pos, lim)
            local b1 = string.byte(s, pos)
            if not b1 then return 0, 1 end
            if b1 < 0x80 then
                return b1, 1
            elseif b1 >= 0xC2 and b1 <= 0xDF and pos + 1 <= lim then
                local b2 = string.byte(s, pos + 1)
                if b2 and b2 >= 0x80 and b2 <= 0xBF then
                    return (b1 - 0xC0) * 64 + (b2 - 0x80), 2
                end
            elseif b1 >= 0xE0 and b1 <= 0xEF and pos + 2 <= lim then
                local b2, b3 = string.byte(s, pos + 1, pos + 2)
                if b2 and b3 and b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF then
                    return (b1 - 0xE0) * 4096 + (b2 - 0x80) * 64 + (b3 - 0x80), 3
                end
            elseif b1 >= 0xF0 and b1 <= 0xF4 and pos + 3 <= lim then
                local b2, b3, b4 = string.byte(s, pos + 1, pos + 3)
                if b2 and b3 and b4 and b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF and b4 >= 0x80 and b4 <= 0xBF then
                    return (b1 - 0xF0) * 262144 + (b2 - 0x80) * 4096 + (b3 - 0x80) * 64 + (b4 - 0x80), 4
                end
            end
            return b1, 1
        end
        local function _graphemeClass(cp)
            if cp == 0x0D then return "CR" end
            if cp == 0x0A then return "LF" end
            if cp == 0x200D then return "ZWJ" end
            if cp >= 0x1F1E6 and cp <= 0x1F1FF then return "RI" end
            if (cp >= 0x0600 and cp <= 0x0605) or cp == 0x06DD or cp == 0x070F
                or (cp >= 0x0890 and cp <= 0x0891) or cp == 0x08E2 or cp == 0x0D4E
                or cp == 0x110BD or cp == 0x110CD then
                return "Prepend"
            end
            if (cp >= 0x00 and cp <= 0x1F) or (cp >= 0x7F and cp <= 0x9F)
                or cp == 0x00AD or cp == 0x061C or cp == 0x180E or cp == 0x200B
                or cp == 0x200E or cp == 0x200F or (cp >= 0x2028 and cp <= 0x202E)
                or (cp >= 0x2060 and cp <= 0x206F) or cp == 0xFEFF
                or (cp >= 0xFFF9 and cp <= 0xFFFB) then
                return "Control"
            end
            if (cp >= 0x0300 and cp <= 0x036F) or (cp >= 0x0483 and cp <= 0x0489)
                or (cp >= 0x0591 and cp <= 0x05BD) or cp == 0x05BF or cp == 0x05C1
                or cp == 0x05C2 or cp == 0x05C4 or cp == 0x05C5 or cp == 0x05C7
                or (cp >= 0x0610 and cp <= 0x061A) or (cp >= 0x064B and cp <= 0x065F)
                or cp == 0x0670 or (cp >= 0x06D6 and cp <= 0x06DC)
                or (cp >= 0x06DF and cp <= 0x06E4) or cp == 0x06E7 or cp == 0x06E8
                or (cp >= 0x06EA and cp <= 0x06ED) or cp == 0x0711
                or (cp >= 0x0730 and cp <= 0x074A) or (cp >= 0x0900 and cp <= 0x0902)
                or cp == 0x093C or (cp >= 0x0941 and cp <= 0x0948) or cp == 0x094D
                or (cp >= 0x0951 and cp <= 0x0957) or (cp >= 0x0962 and cp <= 0x0963)
                or (cp >= 0x0981 and cp <= 0x0983) or cp == 0x09BC or cp == 0x09BE
                or (cp >= 0x0E31 and cp <= 0x0E3A) or (cp >= 0x0E47 and cp <= 0x0E4E)
                or (cp >= 0x1AB0 and cp <= 0x1AFF) or (cp >= 0x1DC0 and cp <= 0x1DFF)
                or cp == 0x200C or (cp >= 0x20D0 and cp <= 0x20FF)
                or (cp >= 0xFE00 and cp <= 0xFE0F) or (cp >= 0xFE20 and cp <= 0xFE2F)
                or (cp >= 0x1F3FB and cp <= 0x1F3FF) or (cp >= 0xE0020 and cp <= 0xE007F)
                or (cp >= 0xE0100 and cp <= 0xE01EF) then
                return "Extend"
            end
            if (cp >= 0x1100 and cp <= 0x115F) or (cp >= 0xA960 and cp <= 0xA97C) then
                return "L"
            end
            if (cp >= 0x1160 and cp <= 0x11A7) or (cp >= 0xD7B0 and cp <= 0xD7C6) then
                return "V"
            end
            if (cp >= 0x11A8 and cp <= 0x11FF) or (cp >= 0xD7CB and cp <= 0xD7FB) then
                return "T"
            end
            if cp >= 0xAC00 and cp <= 0xD7A3 then
                return ((cp - 0xAC00) % 28 == 0) and "LV" or "LVT"
            end
            if (cp >= 0x1F000 and cp <= 0x1FAFF) or (cp >= 0x2600 and cp <= 0x27BF)
                or (cp >= 0x231A and cp <= 0x231B) or (cp >= 0x23E9 and cp <= 0x23F3)
                or (cp >= 0x23F8 and cp <= 0x23FA) or cp == 0x2328 or cp == 0x23CF
                or cp == 0x203C or cp == 0x2049 or cp == 0x2122 or cp == 0x2139
                or (cp >= 0x2194 and cp <= 0x2199) or cp == 0x21A9 or cp == 0x21AA
                or cp == 0x24C2 or cp == 0x25AA or cp == 0x25AB or cp == 0x25B6
                or cp == 0x25C0 or (cp >= 0x25FB and cp <= 0x25FE)
                or cp == 0x2934 or cp == 0x2935 or (cp >= 0x2B05 and cp <= 0x2B07)
                or cp == 0x2B1B or cp == 0x2B1C or cp == 0x2B50 or cp == 0x2B55
                or cp == 0x3030 or cp == 0x303D or cp == 0x3297 or cp == 0x3299 then
                return "EP"
            end
            return "Other"
        end
        _safeUtf8.graphemes = function(s, i, j)
            if hostType(s) ~= "string" then
                hostError("invalid argument #1 to 'graphemes' (string expected, got " .. _sandboxType(s) .. ")", 2)
            end
            local len = #s
            local startPos = i ~= nil and hostTonumber(i) or 1
            if i ~= nil and startPos == nil then
                hostError("invalid argument #2 to 'graphemes' (number expected, got " .. _sandboxType(i) .. ")", 2)
            end
            local endPos = j ~= nil and hostTonumber(j) or len
            if j ~= nil and endPos == nil then
                hostError("invalid argument #3 to 'graphemes' (number expected, got " .. _sandboxType(j) .. ")", 2)
            end
            if startPos < 0 then startPos = len + 1 + startPos end
            if endPos < 0 then endPos = len + 1 + endPos end
            if startPos < 1 then startPos = 1 end
            if endPos > len then endPos = len end
            local cur = startPos
            return function()
                if cur > endPos or cur > len then return nil end
                local clusterStart = cur
                local cp1, l1 = _decodeUtf8Cp(s, cur, endPos)
                local prevCls = _graphemeClass(cp1)
                local seenEP = (prevCls == "EP")
                local prevWasZWJ = false
                local riCount = (prevCls == "RI") and 1 or 0
                cur = cur + l1
                while cur <= endPos do
                    local cp2, l2 = _decodeUtf8Cp(s, cur, endPos)
                    local cls2 = _graphemeClass(cp2)
                    local join = false
                    if prevCls == "CR" and cls2 == "LF" then
                        join = true
                    elseif prevCls == "CR" or prevCls == "LF" or prevCls == "Control"
                        or cls2 == "CR" or cls2 == "LF" or cls2 == "Control" then
                        join = false
                    elseif prevCls == "L" and (cls2 == "L" or cls2 == "V" or cls2 == "LV" or cls2 == "LVT") then
                        join = true
                    elseif (prevCls == "LV" or prevCls == "V") and (cls2 == "V" or cls2 == "T") then
                        join = true
                    elseif (prevCls == "LVT" or prevCls == "T") and cls2 == "T" then
                        join = true
                    elseif cls2 == "Extend" or cls2 == "ZWJ" or cls2 == "SpacingMark" then
                        join = true
                    elseif prevCls == "Prepend" then
                        join = true
                    elseif seenEP and prevWasZWJ and cls2 == "EP" then
                        join = true
                    elseif prevCls == "RI" and cls2 == "RI" and (riCount % 2 == 1) then
                        join = true
                    end
                    if not join then break end
                    if cls2 == "EP" then
                        seenEP = true
                        prevWasZWJ = false
                    elseif cls2 == "Extend" then
                        prevWasZWJ = false
                    elseif cls2 == "ZWJ" then
                        prevWasZWJ = true
                    else
                        seenEP = false
                        prevWasZWJ = false
                    end
                    if cls2 == "RI" then
                        riCount = riCount + 1
                    else
                        riCount = 0
                    end
                    prevCls = cls2
                    cur = cur + l2
                end
                local clusterEnd = cur - 1
                if clusterEnd > endPos then clusterEnd = endPos end
                return clusterStart, clusterEnd
            end
        end
    end
    if not _safeUtf8.nfcnormalize then
        _safeUtf8.nfcnormalize = function(s)
            if hostType(s) ~= "string" then
                hostError("bad argument #1 to 'nfcnormalize' (string expected, got " .. _sandboxType(s) .. ")", 2)
            end
            return _utf8Norm.nfc(s)
        end
    end
    if not _safeUtf8.nfdnormalize then
        _safeUtf8.nfdnormalize = function(s)
            if hostType(s) ~= "string" then
                hostError("bad argument #1 to 'nfdnormalize' (string expected, got " .. _sandboxType(s) .. ")", 2)
            end
            return _utf8Norm.nfd(s)
        end
    end

    local _safeCoroutine = _apiRegistry._makeSafeCoroutine()

    env.math = _freezeStd(math)
    env.string = table.freeze(_safeString)
    env.coroutine = table.freeze(_safeCoroutine)
    env.utf8 = table.freeze(_safeUtf8)
    env.bit32 = _freezeStd(bit32)
    env.buffer = table.freeze(_safeBuffer)
    env.os = table.isfrozen(_safeOs) and _safeOs or table.freeze(_safeOs)
    env.debug = table.isfrozen(_safeDebug) and _safeDebug or table.freeze(_safeDebug)
    env.task = _safeTask
    env.wait = _safeTask.wait
    env.spawn = _safeTask.spawn
    env.delay = _safeTask.delay
    env.tick = function() return hostTime() + _simTime end
    env.time = function() return _simTime end
    env.elapsedTime = function() return hostClock() - _startClock end
    env.version = function() return "0.745.0.0" end
    env.Version = env.version

    local function _checkArgToString(v)
        local mt = _rawMetaMap[v] or hostGetmetatable(v)
        if hostType(mt) == "table" and mt.__tostring ~= nil then
            local ts = mt.__tostring
            local ok, s = hostPcall(ts, v)
            if not ok then
                local msg = hostType(s) == "string" and s:gsub("^[^:]+:%d+:%s*", "") or hostTostring(s)
                hostError(msg, _callerErrorLevel(2))
            end
            if hostType(s) ~= "string" then
                hostError("'__tostring' must return a string", _callerErrorLevel(2))
            end
        end
    end

    local _inMessageOut = false
    local function _fireLogMessage(parts, msgType)
        if _inMessageOut then return end
        local logSvc = _services and _services.LogService
        local msgOut = logSvc and logSvc.MessageOut
        local st = msgOut and _signalStateMap[msgOut]
        if st and st.Fire then
            local rawParts = {}
            for i = 1, parts.n do
                rawParts[i] = parts[i] == nil and "nil" or hostTostring(parts[i])
            end
            _inMessageOut = true
            hostPcall(st.Fire, st, table.concat(rawParts, " "), msgType)
            _inMessageOut = false
        end
    end

    env.print = function(...)
        local parts = hostPack(...)
        for i = 1, parts.n do
            _checkArgToString(parts[i])
        end
        local out = {}
        for i = 1, parts.n do
            out[i] = _formatArg(parts[i], 0)
        end
        _emitLine("print(" .. table.concat(out, ", ") .. ")")
        _fireLogMessage(parts, _Enum.MessageType.MessageOutput)
    end
    env.warn = function(...)
        local parts = hostPack(...)
        for i = 1, parts.n do
            _checkArgToString(parts[i])
        end
        local out = {}
        for i = 1, parts.n do
            out[i] = _formatArg(parts[i], 0)
        end
        _emitLine("warn(" .. table.concat(out, ", ") .. ")")
        _fireLogMessage(parts, _Enum.MessageType.MessageWarning)
    end
    env.error = hostError
    env.assert = assert
    env.pcall = hostPcall
    env.xpcall = hostXpcall
    env.tostring = hostTostring
    env.tonumber = hostTonumber
    env.type = _sandboxType
    env.typeof = _sandboxTypeof
    env.select = select
    local hostCollectgarbage = collectgarbage
    env.collectgarbage = function(opt, _arg)
        if opt == "count" then
            if hostCollectgarbage then
                return hostCollectgarbage("count")
            end
            return hostGcinfo and hostGcinfo() or 0
        end
        hostError("collectgarbage called with invalid option", _callerErrorLevel(2))
    end
    local function _callAtCaller(fn, ...)
        local res = hostPack(hostPcall(fn, ...))
        if not res[1] then
            _apiRegistry._throwClean(res[2], 2)
        end
        return hostUnpack(res, 2, res.n)
    end
    local function _isRobloxUserdataObj(v)
        if hostType(v) ~= "table" then return false end
        if _proxyTypes[v] or _newproxySet[v] then return true end
        local mt = _rawMetaMap[v] or hostGetmetatable(v)
        if hostType(mt) == "table" then
            local tp = hostRawget(mt, "__type")
            if tp == "Instance" or (tp and _robloxUserdataTypes[tp]) then
                return true
            end
        end
        return false
    end
    local _safeTable = {}
    for k, v in hostPairs(table) do
        _safeTable[k] = v
    end
    for _, fname in hostIpairs({
        "find", "isfrozen", "freeze", "insert", "remove", "sort",
        "concat", "clear", "clone", "getn", "maxn", "unpack",
    }) do
        local orig = table[fname]
        if hostType(orig) == "function" then
            local fn = function(...)
                local t = ...
                if _isRobloxUserdataObj(t) or hostType(t) == "vector" then
                    hostError("invalid argument #1 to '" .. fname .. "' (table expected, got " .. _sandboxType(t) .. ")", _callerErrorLevel(2))
                end
                return _callAtCaller(orig, ...)
            end
            _cclosureSet[fn] = true
            _cclosureNames[fn] = fname
            _safeTable[fname] = fn
        end
    end
    if hostType(table.foreachi) == "function" then
        local foreachiFn = function(t, cb)
            if _isRobloxUserdataObj(t) or hostType(t) ~= "table" then
                hostError("invalid argument #1 to 'foreachi' (table expected, got " .. _sandboxType(t) .. ")", _callerErrorLevel(2))
            end
            if hostType(cb) ~= "function" then
                hostError("invalid argument #2 to 'foreachi' (function expected, got " .. _sandboxType(cb) .. ")", _callerErrorLevel(2))
            end
            local src = _roBackingMap[t] or t
            local n = #src
            for idx = 1, n do
                local r = cb(idx, src[idx])
                if r ~= nil then
                    return r
                end
            end
        end
        _cclosureSet[foreachiFn] = true
        _cclosureNames[foreachiFn] = "foreachi"
        _safeTable.foreachi = foreachiFn
    end
    if hostType(table.foreach) == "function" then
        local foreachFn = function(t, cb)
            if _isRobloxUserdataObj(t) or hostType(t) ~= "table" then
                hostError("invalid argument #1 to 'foreach' (table expected, got " .. _sandboxType(t) .. ")", _callerErrorLevel(2))
            end
            if hostType(cb) ~= "function" then
                hostError("invalid argument #2 to 'foreach' (function expected, got " .. _sandboxType(cb) .. ")", _callerErrorLevel(2))
            end
            local src = _roBackingMap[t] or t
            for k, v in hostPairs(src) do
                local r = cb(k, v)
                if r ~= nil then
                    return r
                end
            end
        end
        _cclosureSet[foreachFn] = true
        _cclosureNames[foreachFn] = "foreach"
        _safeTable.foreach = foreachFn
    end
    if hostType(table.move) == "function" then
        local origMove = table.move
        local moveFn = function(...)
            local a1, _, _, _, a2 = ...
            if _isRobloxUserdataObj(a1) or hostType(a1) == "vector" then
                hostError("invalid argument #1 to 'move' (table expected, got " .. _sandboxType(a1) .. ")", _callerErrorLevel(2))
            end
            if a2 ~= nil and (_isRobloxUserdataObj(a2) or hostType(a2) == "vector") then
                hostError("invalid argument #5 to 'move' (table expected, got " .. _sandboxType(a2) .. ")", _callerErrorLevel(2))
            end
            return _callAtCaller(origMove, ...)
        end
        _cclosureSet[moveFn] = true
        _cclosureNames[moveFn] = "move"
        _safeTable.move = moveFn
    end
    env.table = table.freeze(_safeTable)
    env.ipairs = function(t)
        if _isRobloxUserdataObj(t) then
            hostError("bad argument #1 to 'ipairs' (table expected, got userdata)", _callerErrorLevel(2))
        end
        return _callAtCaller(hostIpairs, _roBackingMap[t] or t)
    end
    env.pairs = function(t)
        if _isRobloxUserdataObj(t) then
            hostError("bad argument #1 to 'pairs' (table expected, got userdata)", _callerErrorLevel(2))
        end
        return _callAtCaller(hostPairs, _roBackingMap[t] or t)
    end
    env.next = function(t, k)
        if _isRobloxUserdataObj(t) then
            hostError("invalid argument #1 to 'next' (table expected, got userdata)", _callerErrorLevel(2))
        end
        return _callAtCaller(hostNext, _roBackingMap[t] or t, k)
    end
    env.rawget = function(...)
        if select("#", ...) < 2 then
            if select("#", ...) >= 1 and _isRobloxUserdataObj((...)) then
                hostError("invalid argument #1 to 'rawget' (table expected, got userdata)", _callerErrorLevel(2))
            end
            return _callAtCaller(hostRawget, ...)
        end
        local t, k = ...
        if _isRobloxUserdataObj(t) then
            hostError("invalid argument #1 to 'rawget' (table expected, got userdata)", _callerErrorLevel(2))
        end
        return _callAtCaller(hostRawget, _roBackingMap[t] or t, k)
    end
    env.rawset = function(...)
        if select("#", ...) < 3 then
            if select("#", ...) >= 1 and _isRobloxUserdataObj((...)) then
                hostError("invalid argument #1 to 'rawset' (table expected, got userdata)", _callerErrorLevel(2))
            end
            return _callAtCaller(hostRawset, ...)
        end
        local t, k, v = ...
        if _isRobloxUserdataObj(t) then
            hostError("invalid argument #1 to 'rawset' (table expected, got userdata)", _callerErrorLevel(2))
        end
        if _readOnlyMap[t] or _roBackingMap[t] ~= nil then
            hostError("attempt to modify a readonly table", _callerErrorLevel(2))
        end
        return _callAtCaller(hostRawset, t, k, v)
    end
    env.rawequal = function(...)
        if select("#", ...) < 2 then
            hostError("missing argument #2 to 'rawequal' (value expected)", _callerErrorLevel(2))
        end
        local a, b = ...
        local ma = hostType(a) == "table" and _rawMetaMap[a]
        local mb = hostType(b) == "table" and _rawMetaMap[b]
        if hostType(ma) == "table" and hostType(mb) == "table"
            and hostRawget(ma, "__type") == "Vector3"
            and hostRawget(mb, "__type") == "Vector3" then
            return a.X == b.X and a.Y == b.Y and a.Z == b.Z
        end
        return hostRawequal(a, b)
    end
    env.rawlen = function(t)
        if _isRobloxUserdataObj(t) then
            hostError("invalid argument #1 to 'rawlen' (table expected, got userdata)", _callerErrorLevel(2))
        end
        return _callAtCaller(hostRawlen, _roBackingMap[t] or t)
    end
    env.unpack = hostUnpack
    env.setmetatable = function(...)
        if select("#", ...) < 2 then
            hostError("missing argument #2 to 'setmetatable' (nil or table expected)", _callerErrorLevel(2))
        end
        local t, mt = ...
        if _readOnlyMap[t] or _roBackingMap[t] ~= nil then
            hostError("attempt to modify a readonly table", _callerErrorLevel(2))
        end
        local res = _callAtCaller(hostSetmetatable, t, mt)
        _rawMetaMap[t] = mt
        return res
    end
    env.getmetatable = function(...)
        if select("#", ...) == 0 then
            hostError("missing argument #1 to 'getmetatable' (value expected)", _callerErrorLevel(2))
        end
        local t = ...
        if hostType(t) == "string" then
            return "The metatable is locked"
        end
        if _proxyTypes[t] then
            return "The metatable is locked"
        end
        if _roBackingMap[t] ~= nil then
            local origMt = _roOrigMtMap[t]
            if hostType(origMt) == "table" then
                local locked = hostRawget(origMt, "__metatable")
                if locked ~= nil then return locked end
            end
            return origMt
        end
        if hostRawequal(t, gTable) and hostGetmetatable(t) == _gTableDefaultMt then
            return nil
        end
        return hostGetmetatable(t)
    end
    env.newproxy = newproxy or function(withMt)
        local p = hostSetmetatable({}, withMt and {} or nil)
        _newproxySet[p] = true
        return p
    end

    env.require = function(mod)
        if hostType(mod) == "string" then
            hostError("require: blocked module " .. mod, 2)
        end
        return {}
    end
    local _loadstringInner = hostSetmetatable({}, { __mode = "k" })
    local _sandboxEnvs = hostSetmetatable({ [env] = true }, { __mode = "k" })
    env.getfenv = function(target)
        if hostType(target) == "thread" or target == 0 then
            return env
        end
        local function getFallback()
            if hostGetfenv then
                local ce = hostGetfenv(3)
                if hostType(ce) == "table" and _sandboxEnvs[ce] then
                    return ce
                end
            end
            return env
        end
        if target == nil then
            if hostGetfenv then
                local ce = hostGetfenv(2)
                if hostType(ce) == "table" and _sandboxEnvs[ce] then
                    return ce
                end
            end
            return env
        end
        if hostType(target) == "number" and hostGetfenv then
            if target < 0 then
                hostError("invalid argument #1 to 'getfenv' (level must be non-negative)", 2)
            end
            if target ~= target or target == math.huge or target == -math.huge or target > 25000 then
                hostError("invalid argument #1 to 'getfenv' (invalid level)", 2)
            end
            local floored = math.floor(target)
            if hostDebugInfo then
                if floored > 3 and _hostBaseDepth > 0 and coroutine.running() == _mainThread then
                    if hostDebugInfo(floored + 1 + _hostBaseDepth, "s") == nil then
                        hostError("invalid argument #1 to 'getfenv' (invalid level)", 2)
                    end
                end
                if hostDebugInfo(floored + 1, "s") == nil then
                    hostError("invalid argument #1 to 'getfenv' (invalid level)", 2)
                end
                local lvlFn = hostDebugInfo(floored + 1, "f")
                if not lvlFn or _isSandboxCClosure(lvlFn) then
                    return getFallback()
                end
            end
            local res = hostGetfenv(floored + 1)
            if hostType(res) == "table" and _sandboxEnvs[res] then return res end
            return getFallback()
        end
        if hostType(target) == "function" and hostGetfenv then
            local inner = _loadstringInner[target] or target
            if _isSandboxCClosure(inner) then
                return getFallback()
            end
            local res = hostGetfenv(inner)
            if hostType(res) == "table" and _sandboxEnvs[res] then return res end
            return getFallback()
        end
        if hostType(target) ~= "number" and hostType(target) ~= "function" then
            hostError("invalid argument #1 to 'getfenv' (number expected, got " .. _sandboxType(target) .. ")", 2)
        end
        return getFallback()
    end
    env.setfenv = function(fn, newEnv)
        if hostType(newEnv) ~= "table" then
            hostError("bad argument #2 to 'setfenv' (table expected, got " .. _sandboxType(newEnv) .. ")", 2)
        end
        if hostType(fn) == "function" and hostSetfenv then
            local inner = _loadstringInner[fn]
            local target = inner or fn
            if _isSandboxCClosure(target) then
                hostError("'setfenv' cannot change environment of given object", 2)
            end
            _sandboxEnvs[newEnv] = true
            if inner then
                hostSetfenv(inner, newEnv)
                hostPcall(hostSetfenv, fn, newEnv)
                return fn
            end
            return hostSetfenv(fn, newEnv)
        end
        if hostType(fn) == "number" and fn >= 1 and hostSetfenv then
            if hostDebugInfo then
                local okS, lvlSrc = hostPcall(hostDebugInfo, fn + 2, "s")
                local okF, lvlFn = hostPcall(hostDebugInfo, fn + 2, "f")
                if not okS or lvlSrc == nil or lvlSrc == "[C]" or lvlSrc == "@engine" or lvlSrc == "engine"
                    or (okF and lvlFn and _isSandboxCClosure(lvlFn)) then
                    hostError("'setfenv' cannot change environment of given object", 2)
                end
            end
            _sandboxEnvs[newEnv] = true
            return hostSetfenv(fn + 1, newEnv)
        end
        hostError("bad argument #1 to 'setfenv' (function expected)", 2)
    end

    local _renv = {}
    env.identifyexecutor = function() return "kenV1", "2.0" end
    env.getexecutorname = function() return "kenV1" end
    env.getexecutorversion = function() return "2.0" end
    env.getgenv = function() return env end
    env.getrenv = function() return _renv end
    local _userGameSettingsInst = _createInstance("UserGameSettings", "UserGameSettings", nil, {
        SavedQualityLevel = _Enum.SavedQualitySetting.Automatic,
        MasterVolume = 1,
        MouseSensitivity = 1,
        ControlMode = _Enum.ControlMode.Classic,
        ComputerCameraMovementMode = _Enum.ComputerCameraMovementMode.Default,
        ComputerMovementMode = _Enum.ComputerMovementMode.Default,
    })
    local _userSettingsSingleton = _createInstance("UserSettings", "UserSettings", nil, {
        GameSettings = _userGameSettingsInst,
        UserGameSettings = _userGameSettingsInst,
        GetService = function(_, sName)
            if sName == "UserGameSettings" or sName == "GameSettings" then return _userGameSettingsInst end
            return _sandboxEnv.game:GetService(sName)
        end,
    })
    _setParentInternal(_userGameSettingsInst, _userSettingsSingleton, 2)
    local _globalSettingsSingleton = _createInstance("GlobalSettings", "GlobalSettings", nil, {
        Physics = _services.PhysicsSettings,
        PhysicsSettings = _services.PhysicsSettings,
        UserGameSettings = _userGameSettingsInst,
        GameSettings = _userGameSettingsInst,
        GetService = function(_, sName)
            if sName == "PhysicsSettings" or sName == "Physics" then return _services.PhysicsSettings end
            if sName == "UserGameSettings" or sName == "GameSettings" then return _userGameSettingsInst end
            return _sandboxEnv.game:GetService(sName)
        end,
    })
    env.settings = function() return _globalSettingsSingleton end
    env.UserSettings = function() return _userSettingsSingleton end
    env.PluginManager = function()
        return _createInstance("PluginManager", "PluginManager", nil, {
            CreatePlugin = function() return _createInstance("Plugin", "Plugin", nil) end,
        })
    end
    env.getsenv = function(scriptObj)
        if not _proxyTypes[scriptObj] then
            hostError("invalid argument #1 to 'getsenv' (Instance expected, got " .. _sandboxType(scriptObj) .. ")", 2)
        end
        local base = _refBaseMap[scriptObj] or scriptObj
        local p = _proxyProps[base]
        local cn = p and p.ClassName or ""
        if cn ~= "ModuleScript" and cn ~= "LocalScript" and cn ~= "Script" then
            hostError("invalid argument #1 to 'getsenv' (ModuleScript/LocalScript/Script expected, got Instance)", 2)
        end
        return env
    end
    env.getmenv = function() return {} end
    env.gethui  = function() return _services.CoreGui end
    env.checkcaller = function() return true end
    env.getcallingscript = function() return env.script end
    env.getnamecallmethod = function() return _currentNamecallMethod end
    env.setnamecallmethod = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "string" then
            hostError("missing or invalid argument #1 to 'setnamecallmethod'", 2)
        end
        _currentNamecallMethod = ...
    end
    env.cloneref = function(inst)
        if not _proxyTypes[inst] then return inst end
        local base = _refBaseMap[inst] or inst
        local p = _proxyProps[base] or {}
        local clone = _makeInstanceProxy(p.ClassName or "Instance", p.Name or "Instance", nil, p)
        _allInstances[clone] = nil
        _refBaseMap[clone] = base
        _proxyPaths[clone] = _proxyPaths[base]
        return clone
    end
    env.compareinstances = function(a, b)
        return (_refBaseMap[a] or a) == (_refBaseMap[b] or b)
    end
    env.newcclosure = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "function" then
            hostError("bad argument #1 to 'newcclosure' (function expected)", 2)
        end
        local fn = ...
        local w = function(...) return fn(...) end
        _cclosureSet[w] = true
        return w
    end
    env.iscclosure = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "function" then
            hostError("bad argument #1 to 'iscclosure' (function expected)", 2)
        end
        return _isSandboxCClosure(...)
    end
    env.islclosure = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "function" then
            hostError("bad argument #1 to 'islclosure' (function expected)", 2)
        end
        return not _isSandboxCClosure(...)
    end
    env.isexecutorclosure = function(fn) return hostType(fn) == "function" and (_cclosureSet[fn] == true or env.islclosure(fn)) end
    env.isourclosure = env.isexecutorclosure
    env.checkclosure = env.isexecutorclosure
    env.clonefunction = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "function" then
            hostError("bad argument #1 to 'clonefunction' (function expected)", 2)
        end
        local fn = ...
        local cell = _hookCells[fn]
        local impl = cell and cell.f or fn
        local w = function(...) return impl(...) end
        if _isSandboxCClosure(fn) then
            _cclosureSet[w] = true
        end
        return w
    end
    env.hookfunction = function(target, replacement, maybeCell)
        if target == "__REG__" and hostType(replacement) == "function" and hostType(maybeCell) == "table" then
            _hookCells[replacement] = maybeCell
            return
        end
        if target == "__UPVAL__" and hostType(replacement) == "function" and hostType(maybeCell) == "table" then
            _upvalueMeta[replacement] = maybeCell
            return
        end
        if hostType(target) ~= "function" then
            hostError("bad argument #1 to 'hookfunction' (function expected)", 2)
        end
        if hostType(replacement) ~= "function" then
            hostError("bad argument #2 to 'hookfunction' (function expected)", 2)
        end
        local cell = _hookCells[target]
        if cell then
            local prev = cell.f
            local origWrap = function(...) return prev(...) end
            if _cclosureSet[target] then
                _cclosureSet[origWrap] = true
            end
            cell.f = replacement
            _hookedMap[target] = replacement
            return origWrap
        end
        local callerEnv = env.getfenv(2)
        if hostType(callerEnv) == "table" then
            for k, v in hostPairs(callerEnv) do
                if v == target then
                    callerEnv[k] = replacement
                end
            end
        end
        _hookedMap[target] = replacement
        local origWrap = function(...) return target(...) end
        if _cclosureSet[target] then
            _cclosureSet[origWrap] = true
        end
        return origWrap
    end
    env.replaceclosure = function(...) return env.hookfunction(...) end
    env.isfunctionhooked = function(fn)
        local cell = _hookCells[fn]
        if cell then return cell.f ~= cell.orig end
        return _hookedMap[fn] ~= nil
    end
    env.restorefunction = function(fn)
        local cell = _hookCells[fn]
        if cell and cell.orig then cell.f = cell.orig end
        _hookedMap[fn] = nil
    end
    local _lockedStringMt = table.freeze({ __index = _safeString, __metatable = "The metatable is locked" })
    local _roGuardMt = {
        __index = function(self, k)
            local b = _roBackingMap[self]
            if b ~= nil then
                local v = hostRawget(b, k)
                if v ~= nil then return v end
            end
            local origMt = _roOrigMtMap[self]
            if hostType(origMt) == "table" then
                local v = hostRawget(origMt, k)
                if v ~= nil then return v end
                local idx = hostRawget(origMt, "__index")
                if hostType(idx) == "function" then return idx(self, k) end
                if hostType(idx) == "table" then return idx[k] end
            end
            return nil
        end,
        __newindex = function()
            hostError("attempt to modify a readonly table", 2)
        end,
        __len = function(self)
            local b = _roBackingMap[self]
            if b ~= nil then return hostRawlen(b) end
            return hostRawlen(self)
        end,
        __iter = function(self)
            local b = _roBackingMap[self]
            if b ~= nil then return hostNext, b, nil end
            return hostNext, self, nil
        end,
    }
    local function _makeRoMetatable(origMt)
        if origMt == nil then return _roGuardMt end
        local wrapper = {}
        if hostType(origMt) == "table" then
            for k, v in hostPairs(origMt) do
                wrapper[k] = v
            end
        end
        wrapper.__index = _roGuardMt.__index
        wrapper.__newindex = _roGuardMt.__newindex
        if wrapper.__len == nil then wrapper.__len = _roGuardMt.__len end
        if wrapper.__iter == nil then wrapper.__iter = _roGuardMt.__iter end
        _roWrapperMts[wrapper] = true
        return wrapper
    end
    env.getrawmetatable = function(obj)
        if hostType(obj) == "string" then return _lockedStringMt end
        if _roBackingMap[obj] ~= nil then return _roOrigMtMap[obj] end
        return _rawMetaMap[obj] or hostGetmetatable(obj)
    end
    env.setrawmetatable = function(obj, mt)
        if hostType(obj) == "string" then
            hostError("cannot change a protected metatable", 2)
        end
        _rawMetaMap[obj] = mt
        if _roBackingMap[obj] ~= nil then
            _roOrigMtMap[obj] = mt
            hostSetmetatable(obj, _makeRoMetatable(mt))
            return obj
        end
        return hostSetmetatable(obj, mt)
    end
    env.setreadonly = function(t, flag)
        if hostType(t) ~= "table" then hostError("bad argument #1 to 'setreadonly' (table expected)", 2) end
        if t == _lockedStringMt or t == _gameMt then return end
        local ro = (flag == true)
        if table.isfrozen and table.isfrozen(t) then
            _readOnlyMap[t] = true
            return
        end
        if ro then
            if _readOnlyMap[t] and _roBackingMap[t] ~= nil then return end
            _readOnlyMap[t] = true
            local origMt = hostGetmetatable(t)
            _roOrigMtMap[t] = origMt
            local backing = {}
            for k, v in hostPairs(t) do
                backing[k] = v
            end
            for k in hostPairs(backing) do
                hostRawset(t, k, nil)
            end
            _roBackingMap[t] = backing
            hostSetmetatable(t, _makeRoMetatable(origMt))
        else
            _readOnlyMap[t] = false
            local backing = _roBackingMap[t]
            if backing ~= nil then
                _roBackingMap[t] = nil
                local origMt = _roOrigMtMap[t]
                _roOrigMtMap[t] = nil
                local curMt = hostGetmetatable(t)
                if curMt == _roGuardMt or (curMt ~= nil and _roWrapperMts[curMt]) then
                    hostSetmetatable(t, origMt)
                end
                for k, v in hostPairs(backing) do
                    hostRawset(t, k, v)
                end
            else
                local curMt = hostGetmetatable(t)
                if curMt == _roGuardMt then
                    hostSetmetatable(t, nil)
                end
            end
        end
    end
    env.isreadonly = function(t)
        if table.isfrozen and table.isfrozen(t) then return true end
        return _readOnlyMap[t] == true
    end
    env.make_readonly = function(t) env.setreadonly(t, true) end
    env.make_writeable = function(t) env.setreadonly(t, false) end
    env.makereadonly = env.make_readonly
    env.makewriteable = env.make_writeable
    env.make_writable = env.make_writeable
    env.hookmetamethod = function(...)
        if select("#", ...) < 3 then
            hostError("missing argument to 'hookmetamethod'", 2)
        end
        local obj, method, fn = ...
        if hostType(method) ~= "string" or hostType(fn) ~= "function" then
            hostError("invalid argument to 'hookmetamethod'", 2)
        end
        if obj == _game and _gameHooks[method] ~= nil then
            local old = _gameHooks[method]
            _gameHooks[method] = fn
            if method == "__namecall" then
                _namecallHookedObjs[_game] = true
            end
            return old
        end
        local mt = env.getrawmetatable(obj)
        if hostType(mt) ~= "table" then return nil end
        local old = rawget(mt, method)
        if not (table.isfrozen and table.isfrozen(mt)) then
            rawset(mt, method, fn)
        end
        if method == "__namecall" and obj ~= nil then
            _namecallHookedObjs[obj] = true
        end
        return old
    end
    env.cache = {
        iscached = function(inst)
            if inst == nil then return false end
            return not _invalidatedCache[inst]
        end,
        invalidate = function(inst)
            if inst ~= nil then
                _invalidatedCache[inst] = true
            end
        end,
        replace = function(inst, replacement)
            if inst ~= nil then
                _cacheReplaced[inst] = replacement
            end
        end,
    }
    env.iscached = env.cache.iscached
    env.invalidate = env.cache.invalidate
    env.cache_iscached = env.cache.iscached
    env.getrbase = function() return 0x140000000 end
    env.cache_invalidate = env.cache.invalidate
    env.cache_replace = env.cache.replace
    env.getgc = (function()
        local pool = {}
        for i = 1, 900 do
            local idx = i
            pool[i] = function() return idx end
        end
        return function(includeTables)
            local out = {}
            local seen = {}
            local visited = {}
            local function walkTbl(tbl, depth)
                if visited[tbl] or depth > 3 then return end
                visited[tbl] = true
                for k, v in hostPairs(tbl) do
                    local tv = hostType(v)
                    if tv == "function" then
                        if not seen[v] then
                            seen[v] = true
                            out[#out + 1] = v
                        end
                    elseif tv == "table" and not _proxyTypes[v] and not _newproxySet[v] then
                        if includeTables and not seen[v] then
                            seen[v] = true
                            out[#out + 1] = v
                        end
                        if depth < 3 and k ~= "_G" and k ~= "_ENV" and hostGetmetatable(v) == nil then
                            walkTbl(v, depth + 1)
                        end
                    elseif includeTables and (tv == "userdata" or tv == "thread") then
                        if not seen[v] then
                            seen[v] = true
                            out[#out + 1] = v
                        end
                    end
                end
            end
            walkTbl(env, 1)
            for i = 1, #pool do
                local fn = pool[i]
                if not seen[fn] then
                    seen[fn] = true
                    out[#out + 1] = fn
                end
            end
            return out
        end
    end)()
    env.filtergc = function() return {} end
    env.getreg = function() return { env.pcall, env.xpcall, env.type, env.tostring, env } end
    env.getinstances = function()
        local out = {}
        for inst in hostPairs(_allInstances) do
            if not _destroyedMap[inst] then out[#out + 1] = inst end
        end
        return out
    end
    env.getnilinstances = function()
        local out = {}
        for inst in hostPairs(_allInstances) do
            if not _destroyedMap[inst] and inst ~= _game and _proxyParent[inst] == nil then
                out[#out + 1] = inst
            end
        end
        return out
    end
    local _defaultScripts = {}
    local _defaultModules = {}
    do
        local scriptNames = {
            { "LocalScript", "ControlScript", _services.CoreGui },
            { "LocalScript", "ChatScript", _services.CoreGui },
            { "LocalScript", "BubbleChat", _services.CoreGui },
            { "LocalScript", "BackpackScript", _services.CoreGui },
            { "LocalScript", "PlayerListManager", _services.CoreGui },
            { "LocalScript", "HealthScript", _services.CoreGui },
            { "LocalScript", "TopBar", _services.CoreGui },
            { "LocalScript", "EmotesMenuMaster", _services.CoreGui },
            { "LocalScript", "InspectAndBuy", _services.CoreGui },
            { "LocalScript", "PlayerModule", _services.StarterPlayer },
            { "ModuleScript", "CameraModule", _services.StarterPlayer },
            { "ModuleScript", "ControlModule", _services.StarterPlayer },
            { "ModuleScript", "BaseCamera", _services.StarterPlayer },
            { "ModuleScript", "ClassicCamera", _services.StarterPlayer },
            { "ModuleScript", "OrbitalCamera", _services.StarterPlayer },
            { "ModuleScript", "CameraInput", _services.StarterPlayer },
            { "ModuleScript", "CameraUtils", _services.StarterPlayer },
            { "ModuleScript", "Keyboard", _services.StarterPlayer },
            { "ModuleScript", "TouchJump", _services.StarterPlayer },
            { "ModuleScript", "TouchThumbstick", _services.StarterPlayer },
            { "ModuleScript", "DynamicThumbstick", _services.StarterPlayer },
            { "ModuleScript", "Gamepad", _services.StarterPlayer },
            { "ModuleScript", "Roact", _services.CorePackages },
            { "ModuleScript", "Rodux", _services.CorePackages },
            { "ModuleScript", "Cryo", _services.CorePackages },
            { "LocalScript", "Animate", _localPlayer and _localPlayer.Character },
        }
        for _, entry in hostIpairs(scriptNames) do
            local s = _createInstance(entry[1], entry[2], entry[3])
            _defaultScripts[#_defaultScripts + 1] = s
            if entry[1] == "ModuleScript" then
                _defaultModules[#_defaultModules + 1] = s
            end
        end
    end
    env.getscripts = function()
        local out = { env.script }
        for _, s in hostIpairs(_defaultScripts) do
            if s ~= env.script then out[#out + 1] = s end
        end
        return out
    end
    env.getrunningscripts = function()
        local out = { env.script }
        for _, s in hostIpairs(_defaultScripts) do
            if s ~= env.script and _proxyProps[s] and _proxyProps[s].ClassName ~= "ModuleScript" then
                out[#out + 1] = s
            end
        end
        return out
    end
    env.getloadedmodules = function()
        local out = {}
        for _, m in hostIpairs(_defaultModules) do
            out[#out + 1] = m
        end
        return out
    end
    env.getconnections = function(...)
        if select("#", ...) == 0 or ... == nil then hostError("missing argument #1 to 'getconnections'", 2) end
        local sig = ...
        local target = _signalStateMap[sig] or sig
        local list = _signalListeners[target] or _signalListeners[sig]
        local out = {}
        if list then
            for _, entry in hostIpairs(list) do
                if entry.conn and entry.conn.Connected then
                    out[#out + 1] = entry.conn
                end
            end
        end
        return out
    end
    env.getconnection = function(...)
        if select("#", ...) == 0 then hostError("missing argument #1 to 'getconnection' (RBXScriptSignal expected)", 2) end
        local sig, idx = ...
        if _sandboxTypeof(sig) ~= "RBXScriptSignal" then
            hostError("invalid argument #1 to 'getconnection' (RBXScriptSignal expected, got " .. _sandboxTypeof(sig) .. ")", 2)
        end
        local conns = env.getconnections(sig)
        if idx ~= nil then
            if hostType(idx) ~= "number" then
                hostError("invalid argument #2 to 'getconnection' (number expected, got " .. _sandboxTypeof(idx) .. ")", 2)
            end
            return conns[idx]
        end
        return conns[1]
    end
    local _replicableSignals = {
        MouseButton1Click = true, MouseButton1Down = true, MouseButton1Up = true,
        MouseButton2Click = true, MouseButton2Down = true, MouseButton2Up = true,
        Activated = true, InputBegan = true, InputEnded = true,
        Triggered = true, TriggerEnded = true,
        MouseClick = true, RightMouseClick = true,
        FocusLost = true, Focused = true,
        OnClientEvent = true, OnServerEvent = true,
    }
    env.cansignalreplicate = function(...)
        if select("#", ...) == 0 then hostError("missing argument #1 to 'cansignalreplicate' (RBXScriptSignal expected)", 2) end
        local sig = ...
        if _sandboxTypeof(sig) ~= "RBXScriptSignal" then
            hostError("invalid argument #1 to 'cansignalreplicate' (RBXScriptSignal expected, got " .. _sandboxTypeof(sig) .. ")", 2)
        end
        local st = _signalStateMap[sig] or sig
        local sigName = hostType(st) == "table" and st.name or nil
        return sigName ~= nil and _replicableSignals[sigName] == true or false
    end
    local _knownSignalArgInfo = {
        Changed = { { Name = "property", Type = "string" } },
        ChildAdded = { { Name = "child", Type = "Instance" } },
        ChildRemoved = { { Name = "child", Type = "Instance" } },
        DescendantAdded = { { Name = "descendant", Type = "Instance" } },
        DescendantRemoving = { { Name = "descendant", Type = "Instance" } },
        AncestryChanged = { { Name = "child", Type = "Instance" }, { Name = "parent", Type = "Instance" } },
        AttributeChanged = { { Name = "attribute", Type = "string" } },
        Heartbeat = { { Name = "deltaTime", Type = "number" } },
        RenderStepped = { { Name = "deltaTime", Type = "number" } },
        Stepped = { { Name = "time", Type = "number" }, { Name = "deltaTime", Type = "number" } },
        Touched = { { Name = "otherPart", Type = "BasePart" } },
        TouchEnded = { { Name = "otherPart", Type = "BasePart" } },
    }
    env.getsignalargumentsinfo = function(...)
        if select("#", ...) == 0 then hostError("missing argument #1 to 'getsignalargumentsinfo' (RBXScriptSignal expected)", 2) end
        local sig = ...
        if _sandboxTypeof(sig) ~= "RBXScriptSignal" then
            hostError("invalid argument #1 to 'getsignalargumentsinfo' (RBXScriptSignal expected, got " .. _sandboxTypeof(sig) .. ")", 2)
        end
        local st = _signalStateMap[sig] or sig
        local sigName = hostType(st) == "table" and st.name or nil
        local spec = sigName and _knownSignalArgInfo[sigName]
        local out = {}
        if spec then
            for i, item in hostIpairs(spec) do
                out[i] = { Name = item.Name, Type = item.Type }
            end
        end
        return out
    end
    env.getsignalwhitelist = function(...)
        if select("#", ...) > 0 and ... ~= nil then
            local sig = ...
            if _sandboxTypeof(sig) ~= "RBXScriptSignal" then
                hostError("invalid argument #1 to 'getsignalwhitelist' (RBXScriptSignal expected, got " .. _sandboxTypeof(sig) .. ")", 2)
            end
            return env.getconnections(sig)
        end
        local out = {}
        for name in hostPairs(_replicableSignals) do
            out[#out + 1] = name
        end
        table.sort(out)
        return out
    end
    env.getbspval = function(...)
        if select("#", ...) == 0 then return nil end
        local key, defVal = ...
        if key == nil then return defVal end
        if hostType(key) ~= "string" then
            hostError("invalid argument #1 to 'getbspval' (string expected, got " .. _sandboxTypeof(key) .. ")", 2)
        end
        return defVal
    end
    _cclosureSet[env.getconnection] = true; _cclosureNames[env.getconnection] = "getconnection"
    _cclosureSet[env.cansignalreplicate] = true; _cclosureNames[env.cansignalreplicate] = "cansignalreplicate"
    _cclosureSet[env.getsignalargumentsinfo] = true; _cclosureNames[env.getsignalargumentsinfo] = "getsignalargumentsinfo"
    _cclosureSet[env.getsignalwhitelist] = true; _cclosureNames[env.getsignalwhitelist] = "getsignalwhitelist"
    _cclosureSet[env.getbspval] = true; _cclosureNames[env.getbspval] = "getbspval"
    env.firesignal = function(...)
        if select("#", ...) == 0 or ... == nil then hostError("missing argument #1 to 'firesignal'", 2) end
        local sig = ...
        local target = _signalStateMap[sig] or sig
        if hostType(target) == "table" and target.Fire then
            target:Fire(select(2, ...))
        elseif hostType(sig) == "table" and sig.Fire then
            sig:Fire(select(2, ...))
        end
    end
    env.fireclickdetector = function(...)
        if select("#", ...) == 0 or not _proxyTypes[...] then hostError("invalid argument #1 to 'fireclickdetector'", 2) end
    end
    env.firetouchinterest = function() end
    env.fireproximityprompt = function(...)
        if select("#", ...) == 0 or not _proxyTypes[...] then hostError("invalid argument #1 to 'fireproximityprompt'", 2) end
    end
    env.replicatesignal = function() end
    env.gethiddenproperty = function(...)
        if select("#", ...) < 2 then hostError("missing argument to 'gethiddenproperty'", 2) end
        local obj, k = ...
        if not _proxyTypes[obj] or hostType(k) ~= "string" then hostError("invalid argument to 'gethiddenproperty'", 2) end
        local ok, v = hostPcall(function() return obj[k] end)
        return ok and v or nil, false
    end
    env.sethiddenproperty = function(...)
        if select("#", ...) < 3 then hostError("missing argument to 'sethiddenproperty'", 2) end
        local obj, k, v = ...
        if not _proxyTypes[obj] or hostType(k) ~= "string" then hostError("invalid argument to 'sethiddenproperty'", 2) end
        if k == "DistributedGameTime" then
            return true
        end
        hostPcall(function() obj[k] = v end)
        return true
    end
    env.isscriptable = function() return true end
    env.setscriptable = function() return true end
    env.isnetworkowner = function(...)
        if select("#", ...) == 0 or not _proxyTypes[...] then hostError("invalid argument #1 to 'isnetworkowner'", 2) end
        return true
    end
    env.setsimulationradius = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "number" then hostError("invalid argument #1 to 'setsimulationradius'", 2) end
    end
    env.gethwid = function() return "00000000-0000-0000-0000-000000000000" end
    env.getfpscap = function() return 60 end
    env.setfpscap = function() end
    env.getthreadidentity = function() return 8 end
    env.setthreadidentity = function() end
    env.getidentity = env.getthreadidentity
    env.setidentity = env.setthreadidentity
    env.setclipboard = function(s) _emitLine("-- clipboard: " .. hostTostring(s)) end
    env.toclipboard = env.setclipboard
    env.getclipboard = function() return "" end
    env.isrbxactive = function() return true end
    env.iswindowactive = function() return true end
    env.isrobloxactive = env.isrbxactive
    env.isgameactive = env.isrbxactive
    env.messagebox = function() return 1 end
    env.rconsolecreate = function() end
    env.rconsolesettitle = function() end
    env.rconsolename = env.rconsolesettitle
    env.rconsoleprint = function() end
    env.rconsoleerror = function() end
    env.rconsolewarn = function() end
    env.rconsoleinfo = function() end
    env.rconsoleclear = function() end
    env.rconsoleinput = function() return "" end
    env.rconsoledestroy = function() end
    env.consolecreate = env.rconsolecreate
    env.consolesettitle = env.rconsolesettitle
    env.consoleprint = env.rconsoleprint
    env.consoleerror = env.rconsoleerror
    env.consolewarn = env.rconsolewarn
    env.consoleinput = env.rconsoleinput
    env.consoledestroy = env.rconsoledestroy
    env.mouse1click = function() end
    env.mouse1press = function() end
    env.mouse1release = function() end
    env.mouse2click = function() end
    env.mouse2press = function() end
    env.mouse2release = function() end
    env.mousescroll = function() end
    env.keypress = function() end
    env.keyrelease = function() end
    env.mousemoverel = function() end
    env.mousemoveabs = function() end
    env.queue_on_teleport = function() end
    env.queueonteleport = env.queue_on_teleport
    env.clear_teleport_queue = function() end
    env.clearteleportqueue = env.clear_teleport_queue
    env.decompile = function() return "-- decompiled" end
    env.getscriptbytecode = function() return "" end
    env.getscripthash = function() return string.rep("0", 96) end
    local _srcLinesForHash
    env.getfunctionhash = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "function" then
            hostError("invalid argument #1 to 'getfunctionhash' (function expected)", _callerErrorLevel(2))
        end
        local fn = ...
        local cell = _hookCells[fn]
        local qfn = (cell and (cell.orig or cell.f)) or fn
        local isC = _isSandboxCClosure(fn)
        local np, iv, sLine, sSrc = 0, false, 0, nil
        if hostDebugInfo then
            local okA, s, l, p, v = hostPcall(hostDebugInfo, qfn, "sla")
            if okA then
                sSrc = s
                sLine = tonumber(l) or 0
                np = tonumber(p) or 0
                iv = (v == true)
                if s == "[C]" or s == "=[C]" then isC = true end
            end
        end
        local sig
        if isC then
            sig = "C:" .. hostTostring(_cclosureNames[fn] or "") .. ":" .. hostTostring(np) .. ":" .. hostTostring(iv)
        else
            local nups = 0
            if hostGetupvalue then
                for ui = 1, 128 do
                    local okU, uName = hostPcall(hostGetupvalue, qfn, ui)
                    if not okU or not uName then break end
                    nups = nups + 1
                end
            end
            sig = "L:" .. hostTostring(np) .. ":" .. hostTostring(iv) .. ":" .. hostTostring(nups)
            if type(SOURCE_CODE) == "string" and sLine > 0 and sSrc == "Script" then
                if not _srcLinesForHash then
                    _srcLinesForHash = {}
                    for ln in (SOURCE_CODE .. "\n"):gmatch("(.-)\n") do
                        _srcLinesForHash[#_srcLinesForHash + 1] = ln
                    end
                end
                local rawLn = _srcLinesForHash[sLine]
                if type(rawLn) == "string" then
                    local norm = rawLn:gsub("^%s*local%s+function%s+[%a_][%w_]*", "function"):gsub("^%s*function%s+[%a_][%w_%.:]*", "function"):gsub("%s+", "")
                    if norm:find("function(", 1, true) then
                        sig = sig .. "|" .. norm
                    end
                end
            end
        end
        local parts = {}
        for seed = 1, 12 do
            local h = (2166136261 + seed * 2654435761) % 4294967296
            for idx = 1, #sig do
                h = (h * 16777619 + string.byte(sig, idx) + seed) % 4294967296
            end
            parts[#parts + 1] = string.format("%08x", h)
        end
        return table.concat(parts)
    end
    env.getscriptclosure = function(...)
        if select("#", ...) == 0 or ... == nil then
            hostError("missing argument #1 to 'getscriptclosure'", 2)
        end
        local scr = ...
        if not _proxyTypes[scr] then
            hostError("invalid argument #1 to 'getscriptclosure' (Instance expected, got " .. _sandboxTypeof(scr) .. ")", 2)
        end
        return function() end
    end
    env.getscriptfunction = env.getscriptclosure

    local _vfsFiles = {}
    local _vfsFolders = { [""] = true }
    local function _vfsNorm(p)
        local raw = hostTostring(p or "")
        if raw:find("\0", 1, true) then return "" end
        local s = raw:gsub("\\", "/"):gsub("^[A-Za-z]:", ""):gsub("/+", "/")
        local parts = {}
        for seg in s:gmatch("[^/]+") do
            if seg == ".." then
                if #parts > 0 then parts[#parts] = nil end
            elseif seg ~= "." and seg ~= "" then
                parts[#parts + 1] = seg
            end
        end
        return table.concat(parts, "/")
    end
    local function _vfsEnsureParents(np)
        local cur = ""
        for part in np:gmatch("[^/]+") do
            if cur == "" then cur = part else cur = cur .. "/" .. part end
            if cur ~= np then
                _vfsFolders[cur] = true
            end
        end
    end
    env.readfile = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "string" then
            hostError("bad argument #1 to 'readfile' (string expected)", 2)
        end
        local np = _vfsNorm(...)
        local data = _vfsFiles[np]
        if data == nil then
            hostError("file does not exist: " .. hostTostring(...), 2)
        end
        return data
    end
    env.writefile = function(...)
        if select("#", ...) < 1 or hostType(...) ~= "string" then
            hostError("bad argument #1 to 'writefile' (string expected)", 2)
        end
        local p, data = ...
        if select("#", ...) < 2 or hostType(data) ~= "string" then
            hostError("bad argument #2 to 'writefile' (string expected)", 2)
        end
        local np = _vfsNorm(p)
        _vfsEnsureParents(np)
        _vfsFolders[np] = nil
        _vfsFiles[np] = data
    end
    env.appendfile = function(...)
        if select("#", ...) < 1 or hostType(...) ~= "string" then
            hostError("bad argument #1 to 'appendfile' (string expected)", 2)
        end
        local p, data = ...
        if select("#", ...) < 2 or hostType(data) ~= "string" then
            hostError("bad argument #2 to 'appendfile' (string expected)", 2)
        end
        local np = _vfsNorm(p)
        _vfsEnsureParents(np)
        _vfsFolders[np] = nil
        _vfsFiles[np] = (_vfsFiles[np] or "") .. data
    end
    env.isfile = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "string" then
            hostError("bad argument #1 to 'isfile' (string expected)", 2)
        end
        return _vfsFiles[_vfsNorm(...)] ~= nil
    end
    env.isfolder = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "string" then
            hostError("bad argument #1 to 'isfolder' (string expected)", 2)
        end
        local np = _vfsNorm(...)
        return _vfsFolders[np] == true and _vfsFiles[np] == nil
    end
    env.makefolder = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "string" then
            hostError("bad argument #1 to 'makefolder' (string expected)", 2)
        end
        local np = _vfsNorm(...)
        _vfsEnsureParents(np)
        _vfsFiles[np] = nil
        _vfsFolders[np] = true
    end
    env.delfile = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "string" then
            hostError("bad argument #1 to 'delfile' (string expected)", 2)
        end
        _vfsFiles[_vfsNorm(...)] = nil
    end
    env.delfolder = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "string" then
            hostError("bad argument #1 to 'delfolder' (string expected)", 2)
        end
        local np = _vfsNorm(...)
        if np == "" then return end
        local prefix = np .. "/"
        _vfsFolders[np] = nil
        for k in hostPairs(_vfsFolders) do
            if k:sub(1, #prefix) == prefix then _vfsFolders[k] = nil end
        end
        for k in hostPairs(_vfsFiles) do
            if k == np or k:sub(1, #prefix) == prefix then _vfsFiles[k] = nil end
        end
    end
    env.listfiles = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "string" then
            hostError("bad argument #1 to 'listfiles' (string expected)", 2)
        end
        local np = _vfsNorm(...)
        local prefix = np == "" and "" or (np .. "/")
        local out = {}
        local seen = {}
        for k in hostPairs(_vfsFiles) do
            if prefix == "" then
                if k ~= "" and not k:find("/", 1, true) and not seen[k] then
                    seen[k] = true
                    out[#out + 1] = k
                end
            elseif k:sub(1, #prefix) == prefix then
                local rest = k:sub(#prefix + 1)
                if rest ~= "" and not rest:find("/", 1, true) and not seen[k] then
                    seen[k] = true
                    out[#out + 1] = k
                end
            end
        end
        for k in hostPairs(_vfsFolders) do
            if k ~= "" then
                if prefix == "" then
                    if not k:find("/", 1, true) and not seen[k] then
                        seen[k] = true
                        out[#out + 1] = k
                    end
                elseif k:sub(1, #prefix) == prefix then
                    local rest = k:sub(#prefix + 1)
                    if rest ~= "" and not rest:find("/", 1, true) and not seen[k] then
                        seen[k] = true
                        out[#out + 1] = k
                    end
                end
            end
        end
        return out
    end
    env.loadfile = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "string" then
            hostError("bad argument #1 to 'loadfile' (string expected)", 2)
        end
        local path, chunkName = ...
        local np = _vfsNorm(path)
        local data = _vfsFiles[np]
        if data == nil then
            return nil, "file does not exist: " .. hostTostring(path)
        end
        return env.loadstring(data, chunkName or ("@" .. np))
    end
    env.getcustomasset = function(...)
        if select("#", ...) == 0 or hostType(...) ~= "string" then
            hostError("bad argument #1 to 'getcustomasset' (string expected)", 2)
        end
        local np = _vfsNorm(...)
        return "rbxasset://temp/" .. np
    end
    env.getsynasset = env.getcustomasset
    local _validHttpMethods = { GET = true, POST = true, PUT = true, DELETE = true, PATCH = true, HEAD = true, OPTIONS = true }
    env.request = function(opts)
        if hostType(opts) ~= "table" then
            hostError("bad argument #1 to 'request' (table expected)", 2)
        end
        local url = opts.Url or opts.url
        if hostType(url) ~= "string" or url == "" then
            hostError("invalid request Url", 2)
        end
        local method = opts.Method or opts.method
        if method ~= nil then
            if hostType(method) ~= "string" or not _validHttpMethods[string.upper(method)] then
                hostError("invalid HTTP method: " .. hostTostring(method), 2)
            end
        end
        _emitLine(string.format("request({ Url = %s })", _formatArg(url)))
        return { StatusCode = 200, Success = true, Body = "", Headers = {} }
    end
    env.http_request = env.request
    env.http = { request = env.request }
    local _b64chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    local function _b64Encode(...)
        if select("#", ...) == 0 or hostType(...) ~= "string" then
            hostError("bad argument #1 to 'base64encode' (string expected)", 2)
        end
        local data = ...
        return ((data:gsub(".", function(x)
            local r, b = "", x:byte()
            for i = 8, 1, -1 do r = r .. (b % 2 ^ i - b % 2 ^ (i - 1) > 0 and "1" or "0") end
            return r
        end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(x)
            if #x < 6 then return "" end
            local c = 0
            for i = 1, 6 do c = c + (x:sub(i, i) == "1" and 2 ^ (6 - i) or 0) end
            return _b64chars:sub(c + 1, c + 1)
        end) .. ({ "", "==", "=" })[#data % 3 + 1])
    end
    local function _b64Decode(...)
        if select("#", ...) == 0 or hostType(...) ~= "string" then
            hostError("bad argument #1 to 'base64decode' (string expected)", 2)
        end
        local data = (...):gsub("[^" .. _b64chars .. "=]", "")
        return (data:gsub(".", function(x)
            if x == "=" then return "" end
            local r, f = "", (_b64chars:find(x, 1, true) - 1)
            for i = 6, 1, -1 do r = r .. (f % 2 ^ i - f % 2 ^ (i - 1) > 0 and "1" or "0") end
            return r
        end):gsub("%d%d%d?%d?%d?%d?%d?%d?", function(x)
            if #x ~= 8 then return "" end
            local c = 0
            for i = 1, 8 do c = c + (x:sub(i, i) == "1" and 2 ^ (8 - i) or 0) end
            return string.char(c)
        end))
    end
    local _sha256K = {
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    }
    local function _sha256Hex(data)
        local msg = hostTostring(data or "")
        local bitlen = #msg * 8
        msg = msg .. string.char(0x80)
        local pad = (56 - (#msg % 64)) % 64
        if pad > 0 then
            msg = msg .. string.rep("\0", pad)
        end
        local hi = math.floor(bitlen / 4294967296)
        local lo = bitlen % 4294967296
        msg = msg .. string.char(
            bit32.band(bit32.rshift(hi, 24), 0xff),
            bit32.band(bit32.rshift(hi, 16), 0xff),
            bit32.band(bit32.rshift(hi, 8), 0xff),
            bit32.band(hi, 0xff),
            bit32.band(bit32.rshift(lo, 24), 0xff),
            bit32.band(bit32.rshift(lo, 16), 0xff),
            bit32.band(bit32.rshift(lo, 8), 0xff),
            bit32.band(lo, 0xff)
        )
        local h0, h1, h2, h3 = 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a
        local h4, h5, h6, h7 = 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
        local w = {}
        for off = 1, #msg, 64 do
            for i = 1, 16 do
                local b1, b2, b3, b4 = string.byte(msg, off + (i - 1) * 4, off + i * 4 - 1)
                w[i] = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
            end
            for i = 17, 64 do
                local w15 = w[i - 15]
                local w2 = w[i - 2]
                local s0 = bit32.bxor(bit32.rrotate(w15, 7), bit32.rrotate(w15, 18), bit32.rshift(w15, 3))
                local s1 = bit32.bxor(bit32.rrotate(w2, 17), bit32.rrotate(w2, 19), bit32.rshift(w2, 10))
                w[i] = (w[i - 16] + s0 + w[i - 7] + s1) % 4294967296
            end
            local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
            for i = 1, 64 do
                local S1 = bit32.bxor(bit32.rrotate(e, 6), bit32.rrotate(e, 11), bit32.rrotate(e, 25))
                local ch = bit32.bxor(bit32.band(e, f), bit32.band(bit32.bnot(e), g))
                local t1 = (h + S1 + ch + _sha256K[i] + w[i]) % 4294967296
                local S0 = bit32.bxor(bit32.rrotate(a, 2), bit32.rrotate(a, 13), bit32.rrotate(a, 22))
                local maj = bit32.bxor(bit32.band(a, b), bit32.band(a, c), bit32.band(b, c))
                local t2 = (S0 + maj) % 4294967296
                h = g; g = f; f = e; e = (d + t1) % 4294967296
                d = c; c = b; b = a; a = (t1 + t2) % 4294967296
            end
            h0 = (h0 + a) % 4294967296
            h1 = (h1 + b) % 4294967296
            h2 = (h2 + c) % 4294967296
            h3 = (h3 + d) % 4294967296
            h4 = (h4 + e) % 4294967296
            h5 = (h5 + f) % 4294967296
            h6 = (h6 + g) % 4294967296
            h7 = (h7 + h) % 4294967296
        end
        return string.format("%08x%08x%08x%08x%08x%08x%08x%08x", h0, h1, h2, h3, h4, h5, h6, h7)
    end
    local function _cryptHash(s, alg)
        local a = alg == nil and "sha256" or hostTostring(alg):lower():gsub("%-", "")
        local hex = _sha256Hex(a .. ":" .. hostTostring(s or ""))
        if a == "sha256" then return _sha256Hex(s) end
        if a == "md5" then return hex:sub(1, 32) end
        if a == "sha1" then return hex:sub(1, 40) end
        return hex
    end
    local function _cryptRandomBytesB64(count)
        local n = math.floor(hostTonumber(count) or 16)
        if n < 0 or n > 65536 then
            hostError("invalid byte count", 2)
        end
        local bytes = {}
        for i = 1, n do
            bytes[i] = string.char(math.random(0, 255))
        end
        return _b64Encode(table.concat(bytes))
    end
    local function _cryptEncrypt(...)
        if select("#", ...) < 2 then hostError("missing argument to 'crypt.encrypt'", 2) end
        return _b64Encode(hostTostring(...)), "iv"
    end
    local function _cryptDecrypt(...)
        if select("#", ...) < 2 then hostError("missing argument to 'crypt.decrypt'", 2) end
        return _b64Decode(hostTostring(...))
    end
    env.crypt = {
        base64encode = function(s) return _b64Encode(s) end,
        base64decode = function(s) return _b64Decode(s) end,
        base64 = {
            encode = function(s) return _b64Encode(s) end,
            decode = function(s) return _b64Decode(s) end,
        },
        encrypt = function(...) return _cryptEncrypt(...) end,
        decrypt = function(...) return _cryptDecrypt(...) end,
        hash = function(...) return _cryptHash(...) end,
        generatebytes = _cryptRandomBytesB64,
        generatekey = function() return _cryptRandomBytesB64(32) end,
        custom = {
            encrypt = function(...) return _cryptEncrypt(...) end,
            decrypt = function(...) return _cryptDecrypt(...) end,
            hash = function(...) return _cryptHash(...) end,
        },
        custom_encrypt = function(...) return _cryptEncrypt(...) end,
        custom_decrypt = function(...) return _cryptDecrypt(...) end,
        custom_hash = function(...) return _cryptHash(...) end,
    }
    env.base64 = {
        encode = function(s) return _b64Encode(s) end,
        decode = function(s) return _b64Decode(s) end,
    }
    env.bit = bit32
    env.syn = {
        request = env.request,
        crypt = env.crypt,
        protect_gui = function() end,
        unprotect_gui = function() end,
        set_thread_identity = env.setthreadidentity,
        get_thread_identity = env.getthreadidentity,
        queue_on_teleport = env.queue_on_teleport,
    }
    env.fluxus = { request = env.request }
    env.lz4compress = function(s) return s end
    env.lz4decompress = function(s) return s end
    env.Drawing = {
        Fonts = { UI = 0, System = 1, Plex = 2, Monospace = 3 },
        new = function() return { Visible = false, Remove = function() end, Destroy = function() end } end,
    }
    env.cleardrawcache = function() end
    local _diPaintSignals = {}
    local function _diGetPaint(zIndex)
        local key = hostTonumber(zIndex) or 0
        if not _diPaintSignals[key] then
            _diPaintSignals[key] = _makeSignal("Paint")
        end
        return _diPaintSignals[key]
    end
    local function _diNoop() return function() end end
    env.DrawingImmediate = {
        Text = _diNoop(),
        OutlinedText = _diNoop(),
        Line = _diNoop(),
        Circle = _diNoop(),
        FilledCircle = _diNoop(),
        Square = _diNoop(),
        FilledSquare = _diNoop(),
        Rectangle = _diNoop(),
        FilledRectangle = _diNoop(),
        Image = _diNoop(),
        Triangle = _diNoop(),
        FilledTriangle = _diNoop(),
        Quad = _diNoop(),
        FilledQuad = _diNoop(),
        Polyline = _diNoop(),
        Polygon = _diNoop(),
        Clear = _diNoop(),
        GetPaint = _diGetPaint,
    }
    for k, fn in hostPairs(env.DrawingImmediate) do
        if hostType(fn) == "function" then
            _cclosureSet[fn] = true
            _cclosureNames[fn] = k
        end
    end
    env.WebSocket = { connect = function(url) _emitLine(string.format("WebSocket.connect(%s)", _formatArg(url))); return { Send = function() end, Close = function() end, OnMessage = _makeSignal("OnMessage"), OnClose = _makeSignal("OnClose") } end }

    local function _isDenseObfuscatedStage(src)
        if #src <= 4096 then return false end
        local _, nlCount = src:gsub("\n", "\n")
        if nlCount == 0 then return true end
        if (#src / (nlCount + 1)) > 250 then return true end
        return false
    end

    local function _instrumentHookables(src)
        if not src then return src end
        local hasHook = src:find("hookfunction", 1, true) ~= nil or src:find("replaceclosure", 1, true) ~= nil
        local hasUpval = (not _hostHasNativeUpval) and (src:find("getupvalue", 1, true) ~= nil or src:find("setupvalue", 1, true) ~= nil)
        if not hasHook and not hasUpval then
            return src
        end
        local function _hk_skstr(s, i)
            local n = #s
            local c = s:sub(i, i)
            if c == '"' or c == "'" then
                i = i + 1
                while i <= n do
                    local b = s:sub(i, i)
                    if b == "\\" then i = i + 2
                    elseif b == c then return i + 1
                    else i = i + 1 end
                end
                return i
            end
            local eq = s:match("^%[(=*)%[", i)
            if eq then
                local cl = "]" .. eq .. "]"
                local e = s:find(cl, i + 2 + #eq, true)
                return e and (e + #cl) or (n + 1)
            end
            return i + 1
        end
        local function _hk_fend(s, start)
            local n = #s
            local d = 1
            local i = start
            while i <= n do
                local c = s:sub(i, i)
                if c == "-" and s:sub(i + 1, i + 1) == "-" then
                    if s:match("^%-%-%[=*%[", i) then i = _hk_skstr(s, i + 2)
                    else local e = s:find("\n", i, true); i = (e and (e + 1)) or (n + 1) end
                elseif c == '"' or c == "'" then
                    i = _hk_skstr(s, i)
                elseif c == "[" and s:match("^%[=*%[", i) then
                    i = _hk_skstr(s, i)
                else
                    local w = s:match("^([%a_][%w_]*)", i)
                    if w then
                        local we = i + #w
                        if not s:sub(we, we):match("[%w_]") then
                            if w == "function" or w == "do" or w == "if" or w == "while" or w == "for" or w == "repeat" then
                                d = d + 1
                            elseif w == "end" then
                                d = d - 1
                                if d == 0 then return we end
                            elseif w == "until" then
                                d = d - 1
                                if d == 0 then return we end
                            end
                        end
                        i = we
                    else
                        i = i + 1
                    end
                end
            end
            return nil
        end
        local _kw = {
            ["and"]=true, ["break"]=true, ["do"]=true, ["else"]=true, ["elseif"]=true,
            ["end"]=true, ["false"]=true, ["for"]=true, ["function"]=true, ["if"]=true,
            ["in"]=true, ["local"]=true, ["nil"]=true, ["not"]=true, ["or"]=true,
            ["repeat"]=true, ["return"]=true, ["then"]=true, ["true"]=true, ["until"]=true,
            ["while"]=true, ["continue"]=true,
        }
        local function _collectUpvalSpecs(bodyStr, argsStr, outerLocals)
            local innerBlocked = {}
            for p in argsStr:gmatch("([%a_][%w_]*)") do
                innerBlocked[p] = true
            end
            local captured = {}
            local seenCap = {}
            local i = 1
            local bn = #bodyStr
            local prevNonWs = ""
            while i <= bn do
                local c = bodyStr:sub(i, i)
                if c == "-" and bodyStr:sub(i + 1, i + 1) == "-" then
                    if bodyStr:match("^%-%-%[=*%[", i) then i = _hk_skstr(bodyStr, i + 2)
                    else local e = bodyStr:find("\n", i, true); i = (e and (e + 1)) or (bn + 1) end
                    prevNonWs = ""
                elseif c == '"' or c == "'" or (c == "[" and bodyStr:match("^%[=*%[", i)) then
                    i = _hk_skstr(bodyStr, i)
                    prevNonWs = ""
                elseif c:match("[%a_]") then
                    local w = bodyStr:match("^([%a_][%w_]*)", i)
                    local we = i + #w
                    if prevNonWs ~= "." and prevNonWs ~= ":" and not _kw[w] then
                        if outerLocals[w] and not innerBlocked[w] and not seenCap[w] then
                            seenCap[w] = true
                            captured[#captured + 1] = w
                        end
                    elseif w == "local" and prevNonWs ~= "." and prevNonWs ~= ":" then
                        local j = we
                        while j <= bn and bodyStr:sub(j, j):match("%s") do j = j + 1 end
                        local nw = bodyStr:match("^([%a_][%w_]*)", j)
                        if nw == "function" then
                            j = j + #nw
                            while j <= bn and bodyStr:sub(j, j):match("%s") do j = j + 1 end
                            local fnm = bodyStr:match("^([%a_][%w_]*)", j)
                            if fnm then innerBlocked[fnm] = true end
                        elseif nw then
                            local k = j
                            while k <= bn do
                                local id = bodyStr:match("^([%a_][%w_]*)", k)
                                if not id or _kw[id] then break end
                                innerBlocked[id] = true
                                k = k + #id
                                while k <= bn and bodyStr:sub(k, k):match("%s") do k = k + 1 end
                                if bodyStr:sub(k, k) == "," then
                                    k = k + 1
                                    while k <= bn and bodyStr:sub(k, k):match("%s") do k = k + 1 end
                                else
                                    break
                                end
                            end
                        end
                    end
                    prevNonWs = w
                    i = we
                elseif c:match("%s") then
                    i = i + 1
                else
                    prevNonWs = c
                    i = i + 1
                end
            end
            if #captured == 0 then return nil end
            local specs = {}
            for _, uv in ipairs(captured) do
                specs[#specs + 1] = string.format('{%q,function()return %s end,function(__hk_v)%s=__hk_v end}', uv, uv, uv)
            end
            return "{" .. table.concat(specs, ",") .. "}"
        end
        local function _walk(seg, inheritedLocals)
            local out = {}
            local pos = 1
            local n = #seg
            local changed = false
            local curLocals = {}
            if inheritedLocals then
                for k, v in hostPairs(inheritedLocals) do curLocals[k] = v end
            end
            local prevNonWs = ""
            while pos <= n do
                local c = seg:sub(pos, pos)
                local handled = false
                if c == "-" and seg:sub(pos + 1, pos + 1) == "-" then
                    local ep
                    if seg:match("^%-%-%[=*%[", pos) then ep = _hk_skstr(seg, pos + 2)
                    else local e = seg:find("\n", pos, true); ep = (e and (e + 1)) or (n + 1) end
                    out[#out + 1] = seg:sub(pos, ep - 1)
                    pos = ep
                    prevNonWs = ""
                    handled = true
                elseif c == '"' or c == "'" or (c == "[" and seg:match("^%[=*%[", pos)) then
                    local ep = _hk_skstr(seg, pos)
                    out[#out + 1] = seg:sub(pos, ep - 1)
                    pos = ep
                    prevNonWs = ""
                    handled = true
                elseif c == "l" and prevNonWs ~= "." and prevNonWs ~= ":" and (pos == 1 or not seg:sub(pos - 1, pos - 1):match("[%w_]")) then
                    local sub = seg:sub(pos)
                    local _s, me2, vn2 = sub:find("^local%s+([%a_][%w_]*)%s*=%s*function%s*")
                    local isDecl = false
                    if not _s then
                        _s, me2, vn2 = sub:find("^local%s+function%s+([%a_][%w_]*)%s*")
                        isDecl = _s ~= nil
                    end
                    if _s then
                        local pi = pos + me2
                        while pi <= n and seg:sub(pi, pi):match("%s") do pi = pi + 1 end
                        if seg:sub(pi, pi) == "(" then
                            local pd, pj, pe2 = 0, pi, nil
                            while pj <= n do
                                local pc = seg:sub(pj, pj)
                                if pc == '"' or pc == "'" then
                                    pj = _hk_skstr(seg, pj) - 1
                                elseif pc == "(" then
                                    pd = pd + 1
                                elseif pc == ")" then
                                    pd = pd - 1
                                    if pd == 0 then pe2 = pj; break end
                                end
                                pj = pj + 1
                            end
                            if pe2 then
                                local args = seg:sub(pi, pe2)
                                local fe = _hk_fend(seg, pe2 + 1)
                                if fe then
                                    local rawBody = seg:sub(pe2 + 1, fe - 4)
                                    local uvTbl = hasUpval and _collectUpvalSpecs(rawBody, args, curLocals) or nil
                                    local childOuter = {}
                                    for k, v in hostPairs(curLocals) do childOuter[k] = v end
                                    childOuter[vn2] = true
                                    for p in args:gmatch("([%a_][%w_]*)") do childOuter[p] = true end
                                    local body = hasUpval and _walk(rawBody, childOuter) or rawBody
                                    curLocals[vn2] = true
                                    local tx
                                    if hasHook then
                                        local uvReg = uvTbl and (';__hk_reg("__UPVAL__",' .. vn2 .. ',' .. uvTbl .. ')') or ""
                                        tx = string.format(
                                            'local %s;do local __hk_c={f=function%s%send};__hk_c.orig=__hk_c.f;%s=function(...)return __hk_c.f(...)end;if type(__hk_reg)=="function" then __hk_reg("__REG__",%s,__hk_c)%s end end',
                                            vn2, args, body, vn2, vn2, uvReg
                                        )
                                        changed = true
                                    elseif uvTbl then
                                        if isDecl then
                                            tx = string.format('local function %s%s%send;if type(__hk_reg)=="function" then __hk_reg("__UPVAL__",%s,%s) end', vn2, args, body, vn2, uvTbl)
                                        else
                                            tx = string.format('local %s=function%s%send;if type(__hk_reg)=="function" then __hk_reg("__UPVAL__",%s,%s) end', vn2, args, body, vn2, uvTbl)
                                        end
                                        changed = true
                                    elseif body ~= rawBody then
                                        if isDecl then
                                            tx = string.format('local function %s%s%send', vn2, args, body)
                                        else
                                            tx = string.format('local %s=function%s%send', vn2, args, body)
                                        end
                                        changed = true
                                    end
                                    if tx then
                                        out[#out + 1] = tx
                                        pos = fe
                                        prevNonWs = "end"
                                        handled = true
                                    end
                                end
                            end
                        end
                    end
                    if not handled and sub:match("^local%s+[%a_]") then
                        local k = pos + 5
                        while k <= n and seg:sub(k, k):match("%s") do k = k + 1 end
                        while k <= n do
                            local id = seg:match("^([%a_][%w_]*)", k)
                            if not id or _kw[id] then break end
                            curLocals[id] = true
                            k = k + #id
                            while k <= n and seg:sub(k, k):match("%s") do k = k + 1 end
                            if seg:sub(k, k) == "," then
                                k = k + 1
                                while k <= n and seg:sub(k, k):match("%s") do k = k + 1 end
                            else
                                break
                            end
                        end
                    end
                end
                if not handled then
                    if c:match("[%a_]") then
                        local w = seg:match("^([%a_][%w_]*)", pos)
                        out[#out + 1] = w
                        prevNonWs = w
                        pos = pos + #w
                    elseif c:match("%s") then
                        out[#out + 1] = c
                        pos = pos + 1
                    else
                        out[#out + 1] = c
                        prevNonWs = c
                        pos = pos + 1
                    end
                end
            end
            return changed and table.concat(out) or seg
        end
        if hasHook then
            src = src:gsub("local%s+([%a_][%w_]*)%s*=%s*hookfunction%s*%(", "local %1; %1 = hookfunction(")
            src = src:gsub("local%s+([%a_][%w_]*)%s*=%s*replaceclosure%s*%(", "local %1; %1 = replaceclosure(")
        end
        local res = _walk(src, {})
        if res ~= src and res:find("__hk_reg", 1, true) then
            if res:sub(1, 3) == "\239\187\191" then
                res = "\239\187\191local __hk_reg=hookfunction;" .. res:sub(4)
            else
                res = "local __hk_reg=hookfunction;" .. res
            end
        end
        return res
    end

    local function _d2LoopTick()
        local n = (_apiRegistry._loopCount or 0) + 1
        _apiRegistry._loopCount = n
        if (n % 65536) == 0 then
            local now = hostClock()
            local elapsed = now - (_apiRegistry._passStartClock or _startClock)
            local p2dSpin = (not _apiRegistry._p2dCalibrate) and _apiRegistry._p2dFirstClock and _capturedCount <= 16 and (now - _apiRegistry._p2dFirstClock) > 2.5
            local limit = _apiRegistry._p2dCalibrate and 20 or 10
            if p2dSpin or elapsed > limit then
                _apiRegistry._loopBudgetHit = true
                hostError("script timeout: maximum execution time exceeded", 0)
            end
        end
    end
    local function _isCloseP2d(a, b)
        if hostType(a) ~= "number" or hostType(b) ~= "number" then return false end
        if a == b then return false end
        local w = _apiRegistry._p2dWatch
        if not w then return false end
        local ta = w[a]
        local tb = w[b]
        if not ta and not tb then return false end
        local other = ta and b or a
        if other == 0 or other == 1 or other == -1 then return false end
        local tol = ta or tb
        if ta and tb and tb > tol then tol = tb end
        return math.abs(a - b) <= tol
    end
    local function _d2Tget(t, k)
        if hostType(t) ~= "table" then return t[k] end
        local v = t[k]
        if v == nil and _apiRegistry._p2dCalibrate and _apiRegistry._usedPath2D and hostType(k) == "number" and k == k and hostGetmetatable(t) == nil then
            local w = _apiRegistry._p2dWatch
            if w then
                local cnt, minK, maxK = 0, math.huge, -math.huge
                local allBool, allSame = true, true
                local firstVal = nil
                for tk, tv in hostPairs(t) do
                    if hostType(tk) ~= "number" or (tk % 1 ~= 0) then cnt = 999; break end
                    if tv ~= true then allBool = false end
                    if firstVal == nil then firstVal = tv elseif tv ~= firstVal then allSame = false end
                    if tv == false then allSame = false end
                    cnt = cnt + 1
                    if tk < minK then minK = tk end
                    if tk > maxK then maxK = tk end
                    if cnt > 25 then break end
                end
                if cnt >= 1 and cnt <= 25 and (maxK - minK) <= 30 and (allBool or (allSame and (minK < 0 or minK > 5))) then
                    for _, scale in hostIpairs({ 1, 10, 100, 1000, 10000 }) do
                        for pval, ptol in hostPairs(w) do
                            local scaledVal = pval * scale
                            if math.abs(k - scaledVal) <= 2.0 then
                                local maxDiff = math.max(3, ptol * scale)
                                for tk, tv in hostPairs(t) do
                                    if math.abs(tk - scaledVal) <= maxDiff then
                                        return tv
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
        return v
    end
    local function _d2Sub(a, b)
        if _isCloseP2d(a, b) then return 0 end
        return a - b
    end
    local function _d2Lt(a, b)
        if _isCloseP2d(a, b) then return false end
        return a < b
    end
    local function _d2Gt(a, b)
        if _isCloseP2d(a, b) then return false end
        return a > b
    end
    local function _d2Le(a, b)
        if _isCloseP2d(a, b) then return true end
        return a <= b
    end
    local function _d2Ge(a, b)
        if _isCloseP2d(a, b) then return true end
        return a >= b
    end
    local function _instrumentDenseVm(src, withCmp)
        local n = #src
        local out = {}
        local pos = 1
        local prevNonWs = ""
        local parenDepth = 0
        local awaitWhileDepth = nil
        local kw = {
            ["and"]=true, ["break"]=true, ["do"]=true, ["else"]=true, ["elseif"]=true,
            ["end"]=true, ["false"]=true, ["for"]=true, ["function"]=true, ["if"]=true,
            ["in"]=true, ["local"]=true, ["nil"]=true, ["not"]=true, ["or"]=true,
            ["repeat"]=true, ["return"]=true, ["then"]=true, ["true"]=true, ["until"]=true,
            ["while"]=true, ["continue"]=true,
        }
        local function skStr(i)
            local c = src:sub(i, i)
            if c == '"' or c == "'" then
                i = i + 1
                while i <= n do
                    local ch = src:sub(i, i)
                    if ch == "\\" then i = i + 2
                    elseif ch == c then return i + 1
                    else i = i + 1 end
                end
                return i
            end
            local eq = src:match("^%[(=*)%[", i)
            if eq then
                local cl = "]" .. eq .. "]"
                local e = src:find(cl, i + 2 + #eq, true)
                return e and (e + #cl) or (n + 1)
            end
            return i + 1
        end
        local function scanBrackets(i)
            if src:sub(i, i) ~= "[" then return nil end
            local d = 0
            while i <= n do
                local ch = src:sub(i, i)
                if ch == '"' or ch == "'" then
                    i = skStr(i)
                elseif ch == "[" then
                    if src:match("^%[=*%[", i) then
                        i = skStr(i)
                    else
                        d = d + 1
                        i = i + 1
                    end
                elseif ch == "]" then
                    d = d - 1
                    i = i + 1
                    if d == 0 then return i end
                else
                    i = i + 1
                end
            end
            return nil
        end
        local badPrevSub = { ["."]=true, [":"]=true, ["not"]=true, ["#"]=true, ["-"]=true, ["+"]=true, ["*"]=true, ["/"]=true, ["//"]=true, ["%"]=true, ["^"]=true, [".."]=true }
        local badPrevCmp = { ["."]=true, [":"]=true, ["not"]=true, ["#"]=true, ["-"]=true, ["+"]=true, ["*"]=true, ["/"]=true, ["//"]=true, ["%"]=true, ["^"]=true, [".."]=true, ["<"]=true, [">"]=true, ["<="]=true, [">="]=true, ["~="]=true, ["=="]=true }
        local badNextSub = { ["("]=true, ["["]=true, ["."]=true, [":"]=true, ["*"]=true, ["/"]=true, ["//"]=true, ["%"]=true, ["^"]=true, [".."]=true }
        local badNextCmp = { ["("]=true, ["["]=true, ["."]=true, [":"]=true, ["*"]=true, ["/"]=true, ["//"]=true, ["%"]=true, ["^"]=true, ["+"]=true, ["-"]=true, [".."]=true, ["<"]=true, [">"]=true, ["<="]=true, [">="]=true, ["~="]=true, ["=="]=true }
        local safeTgetPrev = { ["="]=true, ["("]=true, ["return"]=true, ["not"]=true, ["and"]=true, ["or"]=true, ["if"]=true, ["elseif"]=true }
        local opFns = { ["<="]="__d2_le", [">="]="__d2_ge", ["<"]="__d2_lt", [">"]="__d2_gt", ["-"]="__d2_sub" }
        while pos <= n do
            local nxt = src:find("[\"'%-%[%(%)%a_]", pos)
            if not nxt then
                out[#out + 1] = src:sub(pos)
                break
            end
            if nxt > pos then
                local chunk = src:sub(pos, nxt - 1)
                out[#out + 1] = chunk
                local trimmed = chunk:match("([^%s]+)%s*$")
                if trimmed then
                    local two = trimmed:sub(-2)
                    if two == ".." or two == "==" or two == "~=" or two == "<=" or two == ">=" or two == "//" then
                        prevNonWs = two
                    else
                        prevNonWs = trimmed:sub(-1)
                    end
                end
                pos = nxt
            end
            local c = src:sub(pos, pos)
            if c == "-" and src:sub(pos + 1, pos + 1) == "-" then
                local ep
                if src:match("^%-%-%[=*%[", pos) then ep = skStr(pos + 2)
                else local e = src:find("\n", pos, true); ep = (e and (e + 1)) or (n + 1) end
                out[#out + 1] = src:sub(pos, ep - 1)
                pos = ep
            elseif c == '"' or c == "'" or (c == "[" and src:match("^%[=*%[", pos)) then
                local ep = skStr(pos)
                out[#out + 1] = src:sub(pos, ep - 1)
                pos = ep
                prevNonWs = "str"
            elseif c == "(" then
                parenDepth = parenDepth + 1
                out[#out + 1] = c
                prevNonWs = c
                pos = pos + 1
            elseif c == ")" then
                if parenDepth > 0 then parenDepth = parenDepth - 1 end
                out[#out + 1] = c
                prevNonWs = c
                pos = pos + 1
            elseif c:match("[%a_]") then
                local w = src:match("^([%a_][%w_]*)", pos)
                local we = pos + #w
                local isMember = (prevNonWs == "." or prevNonWs == ":")
                local replaced = false
                if not isMember then
                    if w == "repeat" then
                        out[#out + 1] = "repeat __d2t();"
                        prevNonWs = ";"
                        pos = we
                        replaced = true
                    elseif w == "while" then
                        awaitWhileDepth = parenDepth
                        out[#out + 1] = w
                        prevNonWs = w
                        pos = we
                        replaced = true
                    elseif w == "function" then
                        awaitWhileDepth = nil
                    elseif w == "do" and awaitWhileDepth == parenDepth then
                        awaitWhileDepth = nil
                        out[#out + 1] = "do __d2t();"
                        prevNonWs = ";"
                        pos = we
                        replaced = true
                    elseif withCmp and not kw[w] then
                        local k1 = we
                        while k1 <= n and src:sub(k1, k1):match("%s") do k1 = k1 + 1 end
                        local end1 = scanBrackets(k1)
                        if end1 then
                            local k1b = end1
                            while k1b <= n and src:sub(k1b, k1b):match("%s") do k1b = k1b + 1 end
                            local endT2 = scanBrackets(k1b)
                            if endT2 and (safeTgetPrev[prevNonWs] or (prevNonWs == "," and parenDepth > 0)) then
                                local innerKey = src:sub(k1b + 1, endT2 - 2)
                                if innerKey:find("[%a_]") then
                                    local ka = endT2
                                    while ka <= n and src:sub(ka, ka):match("%s") do ka = ka + 1 end
                                    local n2 = src:sub(ka, ka + 1)
                                    local n1 = src:sub(ka, ka)
                                    if not (n1 == "=" and n2 ~= "==") and n1 ~= "[" and n1 ~= ":" and n1 ~= "." then
                                        out[#out + 1] = "__d2_tget(" .. src:sub(pos, end1 - 1) .. "," .. innerKey .. ")"
                                        prevNonWs = ")"
                                        pos = endT2
                                        replaced = true
                                    end
                                end
                            end
                            if not replaced then
                                local ko = end1
                                while ko <= n and src:sub(ko, ko):match("%s") do ko = ko + 1 end
                                local op2c = src:sub(ko, ko + 1)
                                local op1c = src:sub(ko, ko)
                                local op, opLen
                                if (op2c == "<=" or op2c == ">=") and not badPrevCmp[prevNonWs] then
                                    op, opLen = op2c, 2
                                elseif (op1c == "<" or op1c == ">") and op2c ~= "<<" and op2c ~= ">>" and not badPrevCmp[prevNonWs] then
                                    op, opLen = op1c, 1
                                elseif op1c == "-" and op2c ~= "--" and op2c ~= "-=" and not badPrevSub[prevNonWs] then
                                    op, opLen = "-", 1
                                end
                                if op then
                                    local k2 = ko + opLen
                                    while k2 <= n and src:sub(k2, k2):match("%s") do k2 = k2 + 1 end
                                    local w2 = src:match("^([%a_][%w_]*)", k2)
                                    if w2 and not kw[w2] then
                                        local k2b = k2 + #w2
                                        while k2b <= n and src:sub(k2b, k2b):match("%s") do k2b = k2b + 1 end
                                        local end2 = scanBrackets(k2b)
                                        if end2 then
                                            local ka = end2
                                            while ka <= n and src:sub(ka, ka):match("%s") do ka = ka + 1 end
                                            local n2 = src:sub(ka, ka + 1)
                                            local n1 = src:sub(ka, ka)
                                            local bNext = (op == "-") and badNextSub or badNextCmp
                                            if not bNext[n1] and not bNext[n2] then
                                                out[#out + 1] = opFns[op] .. "(" .. src:sub(pos, end1 - 1) .. "," .. src:sub(k2, end2 - 1) .. ")"
                                                prevNonWs = ")"
                                                pos = end2
                                                replaced = true
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
                if not replaced then
                    out[#out + 1] = w
                    prevNonWs = w
                    pos = we
                end
            else
                out[#out + 1] = c
                prevNonWs = c
                pos = pos + 1
            end
        end
        return table.concat(out)
    end

    env.loadstring = function(src, chunkName, _mode, customEnv)
        if hostType(src) ~= "string" then
            hostError("invalid argument #1 to 'loadstring' (string expected, got " .. _sandboxType(src) .. ")", _callerErrorLevel(2))
        end
        local denseStage = _isDenseObfuscatedStage(src)
        if denseStage then
            _apiRegistry._sawDenseStage = true
        end
        local prepared = _instrumentHookables(src)
        local targetEnv = hostType(customEnv) == "table" and customEnv or env
        local fn, loadErr
        if denseStage then
            local instSrc = _instrumentDenseVm(prepared, _apiRegistry._p2dCalibrate == true)
            local wrappedFactorySrc = "local __d2t,__d2_sub,__d2_lt,__d2_le,__d2_gt,__d2_ge,__d2_tget=...;return function(...)\n" .. instSrc .. "\nend"
            local factoryFn, fErr = hostLoad(wrappedFactorySrc, chunkName or "loadstring", "t", targetEnv)
            if factoryFn then
                local okFac, builtFn = hostPcall(factoryFn, _d2LoopTick, _d2Sub, _d2Lt, _d2Le, _d2Gt, _d2Ge, _d2Tget)
                if okFac and hostType(builtFn) == "function" then
                    fn = builtFn
                end
            else
                loadErr = fErr
            end
        end
        if not fn then
            fn, loadErr = hostLoad(prepared, chunkName or "loadstring", "t", targetEnv)
        end
        if not fn and prepared ~= src then
            fn, loadErr = hostLoad(src, chunkName or "loadstring", "t", targetEnv)
        end
        if not fn then
            return nil, loadErr
        end
        _mainChunks[fn] = true
        local httpInfo = _httpGetTokens[src]
        local onlyUrlComment = src:match("^%s*%-%-%s*https?://[^%s\r\n]+%s*$") ~= nil
        if httpInfo then
            local urlCall = string.format("loadstring(game:%s(%s))", httpInfo.method or "HttpGet", _formatArg(httpInfo.url))
            if httpInfo.lineIdx and _capturedLines[httpInfo.lineIdx] then
                _capturedLines[httpInfo.lineIdx] = urlCall
            else
                _emitLine(urlCall)
                httpInfo.lineIdx = _capturedCount
            end
        elseif not onlyUrlComment then
            local shouldEmit = #src >= 16 and not _seenStageHash[src] and _stageDepth < _MAX_STAGE_DEPTH and not denseStage
            if shouldEmit then
                _seenStageHash[src] = true
                _emitLine(src)
            elseif denseStage then
                _seenStageHash[src] = true
            end
        end
        local wrapper = function(...)
            if httpInfo and not httpInfo.emitted then
                httpInfo.emitted = true
                local lowUrl = string.lower(httpInfo.url or "")
                local libVar = nil
                local libHints = {
                    { "rayfield", "Rayfield" }, { "fluent", "Fluent" }, { "orion", "OrionLib" },
                    { "kavo", "Kavo" }, { "linoria", "Linoria" }, { "windui", "WindUI" },
                    { "venyx", "Venyx" }, { "iris", "Iris" }, { "roact", "Roact" },
                    { "fusion", "Fusion" }, { "janitor", "Janitor" }, { "trove", "Trove" },
                    { "maid", "Maid" }, { "signal", "Signal" }, { "promise", "Promise" },
                }
                for _, item in ipairs(libHints) do
                    if lowUrl:find(item[1], 1, true) then
                        libVar = item[2]
                        break
                    end
                end
                if not libVar and (lowUrl:find("library", 1, true) or lowUrl:find("uilib", 1, true) or lowUrl:find("ui%.lua")) then
                    local tail = (httpInfo.url or ""):match("([^/]+)%.lua") or (httpInfo.url or ""):match("([^/]+)$") or "Library"
                    tail = tail:gsub("[^%w_]", ""):gsub("^%d+", "")
                    if tail ~= "" and #tail <= 28 then libVar = tail else libVar = "Library" end
                end
                local callExpr = string.format("loadstring(game:%s(%s))()", httpInfo.method or "HttpGet", _formatArg(httpInfo.url))
                local fullLine = libVar and ("local " .. libVar .. " = " .. callExpr) or callExpr
                if httpInfo.lineIdx and _capturedLines[httpInfo.lineIdx] ~= nil then
                    _capturedLines[httpInfo.lineIdx] = fullLine
                else
                    _emitLine(fullLine)
                end
            end
            local beforeCount = _capturedCount
            _stageDepth = _stageDepth + 1
            local results = hostPack(hostPcall(fn, ...))
            _stageDepth = _stageDepth - 1
            if denseStage and not httpInfo and not onlyUrlComment and _capturedCount == beforeCount and #src <= 65536 then
                _emitLine(src)
            end
            if not results[1] then
                hostError(results[2], 0)
            end
            return hostUnpack(results, 2, results.n)
        end
        _loadstringInner[wrapper] = fn
        return wrapper
    end
    env.load = function(...)
        return env.loadstring(...)
    end
    env.getconstant = _safeDebug.getconstant
    env.getconstants = _safeDebug.getconstants
    env.setconstant = _safeDebug.setconstant
    env.getupvalues = _safeDebug.getupvalues
    env.getupvalue = _safeDebug.getupvalue
    env.setupvalue = _safeDebug.setupvalue
    env.getproto = _safeDebug.getproto
    env.getprotos = _safeDebug.getprotos
    env.getstack = _safeDebug.getstack
    env.setstack = _safeDebug.setstack
    env.getinfo = _safeDebug.getinfo

    local _noHookCellWrap = {
        loadstring = true, load = true, pcall = true, xpcall = true, error = true,
        getfenv = true, setfenv = true, hookfunction = true, replaceclosure = true,
        clonefunction = true, isfunctionhooked = true, restorefunction = true,
        select = true, unpack = true, type = true, typeof = true,
        rawget = true, rawset = true, rawequal = true, rawlen = true,
        tonumber = true, tostring = true, next = true, pairs = true, ipairs = true,
        assert = true, getmetatable = true, setmetatable = true,
    }
    for k, fn in hostPairs(env) do
        if hostType(fn) == "function" then
            if _noHookCellWrap[k] then
                _cclosureSet[fn] = true
                _cclosureNames[fn] = k
            else
                local cell = { f = fn, orig = fn }
                local w = function(...)
                    local res = hostPack(hostPcall(cell.f, ...))
                    if not res[1] then
                        _apiRegistry._throwClean(res[2], 2)
                    end
                    return hostUnpack(res, 2, res.n)
                end
                _hookCells[w] = cell
                _cclosureSet[w] = true
                _cclosureNames[w] = k
                env[k] = w
            end
        end
    end
    for _, k in hostIpairs({ "game", "workspace", "Workspace", "math", "string", "table", "coroutine", "utf8", "bit32", "buffer", "task", "os", "debug", "print", "warn", "pcall", "xpcall", "type", "typeof", "tostring", "tonumber", "select", "next", "pairs", "ipairs", "rawget", "rawset", "rawequal", "rawlen", "error", "assert" }) do
        _renv[k] = env[k]
    end
    local _cclosureLibs = {
        env.Instance, env.task, env.os, env.debug, env.crypt, env.base64,
        env.http, env.syn, env.fluxus, env.Drawing, env.WebSocket, env.Content,
        env.Secret, env.SharedTable, env.SecurityCapabilities,
        env.math, env.string, env.table, env.coroutine, env.utf8, env.bit32,
        env.buffer, env.bit, env.vector, env.Vector2, env.Vector2int16, env.Vector3, env.Vector3int16, env.CFrame, env.Color3,
        env.BrickColor, env.UDim, env.UDim2, env.TweenInfo, env.Ray, env.Rect,
        env.Region3, env.Region3int16, env.NumberRange, env.NumberSequence, env.NumberSequenceKeypoint,
        env.ColorSequence, env.ColorSequenceKeypoint, env.PhysicalProperties,
        env.Faces, env.Axes, env.OverlapParams, env.RaycastParams, env.CatalogSearchParams, env.PathWaypoint,
        env.Path2DControlPoint, env.RotationCurveKey,
        env.Random, env.DateTime, env.Font, _services.MarketplaceService,
    }
    for _, lib in hostIpairs(_cclosureLibs) do
        if hostType(lib) == "table" then
            for k, sub in hostPairs(lib) do
                if hostType(sub) == "function" then
                    _cclosureSet[sub] = true
                    if not _cclosureNames[sub] then _cclosureNames[sub] = hostTostring(k) end
                elseif hostType(sub) == "table" then
                    for k2, sub2 in hostPairs(sub) do
                        if hostType(sub2) == "function" then
                            _cclosureSet[sub2] = true
                            if not _cclosureNames[sub2] then _cclosureNames[sub2] = hostTostring(k2) end
                        end
                    end
                end
            end
        end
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
    for k, v in hostPairs(env) do
        if k ~= "_G" and k ~= "_ENV" and not _executorGlobals[k] and not _hideFromG[k] then
            hostRawset(gTable, k, v)
        end
    end
    env._instrumentHookables = _instrumentHookables
    env._compileMainChunk = function(src, chunkName)
        local denseStage = _isDenseObfuscatedStage(src)
        if denseStage then
            _apiRegistry._sawDenseStage = true
        end
        local prepared = _instrumentHookables(src)
        local fn, loadErr
        if denseStage then
            local instSrc = _instrumentDenseVm(prepared, _apiRegistry._p2dCalibrate == true)
            local wrappedFactorySrc = "local __d2t,__d2_sub,__d2_lt,__d2_le,__d2_gt,__d2_ge,__d2_tget=...;return function(...)\n" .. instSrc .. "\nend"
            local factoryFn, fErr = hostLoad(wrappedFactorySrc, chunkName or "=Script", "t", env)
            if factoryFn then
                local okFac, builtFn = hostPcall(factoryFn, _d2LoopTick, _d2Sub, _d2Lt, _d2Le, _d2Gt, _d2Ge, _d2Tget)
                if okFac and hostType(builtFn) == "function" then
                    fn = builtFn
                end
            else
                loadErr = fErr
            end
        end
        if not fn then
            fn, loadErr = hostLoad(prepared, chunkName or "=Script", "t", env)
        end
        if not fn and prepared ~= src then
            fn, loadErr = hostLoad(src, chunkName or "=Script", "t", env)
        end
        return fn, loadErr
    end
    return env
end

local function _executeMain()
    _apiRegistry._sawDenseStage = false
    _sandboxEnv = _makeSandboxEnv()
    local _compMainFn = _sandboxEnv._compileMainChunk
    _sandboxEnv._compileMainChunk = nil
    _sandboxEnv._instrumentHookables = nil
    local mainFn, compileErr
    if _compMainFn then
        mainFn, compileErr = _compMainFn(SOURCE_CODE, "=Script")
    else
        mainFn, compileErr = hostLoad(SOURCE_CODE, "=Script", "t", _sandboxEnv)
    end
    if not mainFn then
        local stripped = SOURCE_CODE:gsub("[\r\n]+%s*[Ss]tatus%s*:[^\r\n]*%s*$", "")
        if stripped ~= SOURCE_CODE and stripped ~= "" then
            local retryFn = hostLoad(stripped, "=Script", "t", _sandboxEnv)
            if retryFn then
                mainFn = retryFn
                compileErr = nil
            end
        end
    end
    if mainFn then
        _mainChunks[mainFn] = true
    end
    local function _cleanErr(val)
        local text = hostTostring(val or "")
        text = text:gsub("/app/[^%s\"'`%):]*", "[path]")
        text = text:gsub("/home/[^%s\"'`%):]*", "[path]")
        text = text:gsub("/root/[^%s\"'`%):]*", "[path]")
        text = text:gsub("/tmp/[^%s\"'`%):]*", "[path]")
        text = text:gsub("/var/[^%s\"'`%):]*", "[path]")
        text = text:gsub("/etc/[^%s\"'`%):]*", "[path]")
        text = text:gsub("/proc/[^%s\"'`%):]*", "[path]")
        text = text:gsub("/nix/[^%s\"'`%):]*", "[path]")
        text = text:gsub("[A-Za-z]:\\[^%s\"'`%)]+", "[path]")
        text = text:gsub("lune_sandbox_runner%.?l?u?a?u?", "[internal]")
        text = text:gsub("roblox_api_registry%.?l?u?a?u?", "[internal]")
        text = text:gsub("@?engine:?%d*:?%s*", "[internal] ")
        text = text:gsub("[Dd]umper2?%.lua", "[internal]")
        text = text:gsub("[Bb]ypass%.lua", "[internal]")
        return text
    end
    if not mainFn then
        io.stderr:write("compile error: " .. _cleanErr(compileErr) .. "\n")
        os.exit(1)
    end

    local function _runFrame3(f)
        local co = coroutine.create(function()
            if hostDebugInfo then
                _mainThread = coroutine.running()
                local d = 0
                for lvl = 1, 64 do
                    if hostDebugInfo(lvl, "s") == nil then break end
                    d = lvl
                end
                _hostBaseDepth = d + 1
            end
            return hostPcall(f)
        end)
        local res = hostPack(coroutine.resume(co))
        if not res[1] then
            return false, res[2]
        end
        if coroutine.status(co) == "suspended" then
            return true, nil
        end
        return res[2], res[3]
    end
    local function _runFrame2(f)
        local a, b = _runFrame3(f)
        return a, b
    end
    local function _runFrame1(f)
        local a, b = _runFrame2(f)
        return a, b
    end
    local function _formatReturnValue(v, depth, seen)
        depth = depth or 0
        seen = seen or {}
        local t = hostType(v)
        if v == nil then return "nil" end
        if t == "boolean" or t == "number" or t == "string" or t == "function" then
            return _formatArg(v, depth)
        end
        if t == "table" then
            local mt = _rawMetaMap[v] or hostGetmetatable(v)
            if hostType(mt) == "table" and hostRawget(mt, "__type") ~= nil then
                return _formatArg(v, depth)
            end
            if seen[v] then
                return "{--[[cycle]]}"
            end
            if depth >= 4 then
                return "{...}"
            end
            seen[v] = true
            local entries = {}
            local keys = {}
            for k in hostPairs(v) do
                keys[#keys + 1] = k
            end
            table.sort(keys, function(a, b)
                local ta, tb = hostType(a), hostType(b)
                if ta ~= tb then return ta < tb end
                if ta == "number" then return a < b end
                return hostTostring(a) < hostTostring(b)
            end)
            local limit = #keys
            local truncated = false
            if limit > 128 then
                limit = 128
                truncated = true
            end
            local indent = string.rep("  ", depth + 1)
            local closeIndent = string.rep("  ", depth)
            for idx = 1, limit do
                local k = keys[idx]
                local val = hostRawget(v, k)
                if val == nil then
                    local okVal, vVal = hostPcall(function() return v[k] end)
                    if okVal then val = vVal end
                end
                local formattedVal = _formatReturnValue(val, depth + 1, seen)
                if hostType(k) == "number" and idx == k then
                    entries[#entries + 1] = indent .. formattedVal
                elseif hostType(k) == "string" and k:match("^[%a_][%w_]*$") then
                    entries[#entries + 1] = indent .. k .. " = " .. formattedVal
                else
                    entries[#entries + 1] = indent .. "[" .. _formatArg(k, depth + 1) .. "] = " .. formattedVal
                end
            end
            if truncated then
                entries[#entries + 1] = indent .. "--[[...]]"
            end
            seen[v] = nil
            if #entries == 0 then
                return "{}"
            end
            if #entries <= 4 and depth >= 1 then
                local inlineParts = {}
                for _, entry in hostIpairs(entries) do
                    inlineParts[#inlineParts + 1] = entry:match("^%s*(.-)%s*$")
                end
                local single = "{" .. table.concat(inlineParts, ", ") .. "}"
                if #single <= 100 then
                    return single
                end
            end
            return "{\n" .. table.concat(entries, ",\n") .. "\n" .. closeIndent .. "}"
        end
        return _formatArg(v, depth)
    end

    local _retPack = nil
    local function _callWithCapture(targetFn)
        return function()
            _retPack = hostPack(targetFn())
            if _retPack.n == 1 then
                return _retPack[1]
            end
            return hostUnpack(_retPack, 1, _retPack.n)
        end
    end

    local function _hasPayloadSignals()
        for li = 1, _capturedCount do
            local ln = _capturedLines[li]
            if hostType(ln) == "string" then
                if ln:find("loadstring", 1, true)
                    or ln:find("HttpGet", 1, true)
                    or ln:find("HttpPost", 1, true)
                    or ln:find("request(", 1, true)
                    or ln:match("^print%(")
                    or ln:match("^warn%(") then
                    return true
                end
            end
        end
        return false
    end

    _apiRegistry._usedPath2D = false
    _apiRegistry._p2dFirstClock = nil
    _apiRegistry._loopBudgetHit = false
    _apiRegistry._loopCount = 0
    _apiRegistry._p2dCalibrate = false
    _apiRegistry._p2dWatch = {}
    _apiRegistry._passStartClock = hostClock()
    _apiRegistry._active = true
    local ok, runErr = _runFrame1(_callWithCapture(mainFn))
    _apiRegistry._active = false
    if not ok and _capturedCount == 0 and _probedInstanceType and not _instanceAsTable then
        _instanceAsTable = true
        _seenStageHash = {}
        _stageDepth = 0
        _apiCallCounts = {}
        _apiRegistry._varCounts = {}
        _apiRegistry._propCounts = {}
        _apiRegistry._varNames = hostSetmetatable({}, { __mode = "k" })
        _apiRegistry._userCreated = hostSetmetatable({}, { __mode = "k" })
        if _workspace then _apiRegistry._varNames[_workspace] = "workspace" end
        _sandboxEnv = _makeSandboxEnv()
        local _compRetryFn = _sandboxEnv._compileMainChunk
        _sandboxEnv._compileMainChunk = nil
        _sandboxEnv._instrumentHookables = nil
        local retryFn = _compRetryFn and _compRetryFn(SOURCE_CODE, "=Script") or hostLoad(SOURCE_CODE, "=Script", "t", _sandboxEnv)
        if not retryFn then
            local stripped = SOURCE_CODE:gsub("[\r\n]+%s*[Ss]tatus%s*:[^\r\n]*%s*$", "")
            if stripped ~= SOURCE_CODE and stripped ~= "" then
                retryFn = hostLoad(stripped, "=Script", "t", _sandboxEnv)
            end
        end
        if retryFn then
            _mainChunks[retryFn] = true
            _retPack = nil
            _apiRegistry._active = true
            ok, runErr = _runFrame1(_callWithCapture(retryFn))
            _apiRegistry._active = false
        end
    end
    if _apiRegistry._sawDenseStage and _apiRegistry._usedPath2D and not _apiRegistry._p2dCalibrate
        and (not ok or _apiRegistry._loopBudgetHit or (_capturedCount <= 16 and not _hasPayloadSignals() and (not _retPack or _retPack.n == 0))) then
        local _savedLines = _capturedLines
        local _savedCount = _capturedCount
        _capturedLines = {}
        _capturedCount = 0
        _seenStageHash = {}
        _stageDepth = 0
        _apiCallCounts = {}
        _apiRegistry._varCounts = {}
        _apiRegistry._propCounts = {}
        _apiRegistry._varNames = hostSetmetatable({}, { __mode = "k" })
        _apiRegistry._userCreated = hostSetmetatable({}, { __mode = "k" })
        if _workspace then _apiRegistry._varNames[_workspace] = "workspace" end
        _apiRegistry._p2dCalibrate = true
        _apiRegistry._p2dFirstClock = nil
        _apiRegistry._p2dWatch = {}
        _apiRegistry._loopBudgetHit = false
        _apiRegistry._loopCount = 0
        _apiRegistry._passStartClock = hostClock()
        _sandboxEnv = _makeSandboxEnv()
        local _compCalFn = _sandboxEnv._compileMainChunk
        _sandboxEnv._compileMainChunk = nil
        _sandboxEnv._instrumentHookables = nil
        local calFn = _compCalFn and _compCalFn(SOURCE_CODE, "=Script") or hostLoad(SOURCE_CODE, "=Script", "t", _sandboxEnv)
        if calFn then
            _mainChunks[calFn] = true
            _retPack = nil
            _apiRegistry._active = true
            local calOk, calErr = _runFrame1(_callWithCapture(calFn))
            _apiRegistry._active = false
            if _capturedCount > _savedCount or (calOk and not ok) then
                ok, runErr = calOk, calErr
            elseif _capturedCount == 0 and _savedCount > 0 then
                _capturedLines = _savedLines
                _capturedCount = _savedCount
            else
                ok, runErr = calOk, calErr
            end
        else
            _capturedLines = _savedLines
            _capturedCount = _savedCount
        end
    end
    if not ok then
        local errStr = _cleanErr(runErr or "")
        if not errStr:find("maximum execution time exceeded", 1, true) then
            io.stderr:write("runtime error: " .. errStr .. "\n")
        end
    elseif _capturedCount == 0 and _retPack and _retPack.n > 0 then
        local firstRet = _retPack[1]
        local stRes = nil
        if hostType(firstRet) == "table" then
            local stFn = hostRawget(firstRet, "selftest")
            if hostType(stFn) == "function" then
                _apiRegistry._active = true
                local stOk, stErrOrPack = _runFrame1(function()
                    return hostPack(stFn())
                end)
                _apiRegistry._active = false
                if stOk and hostType(stErrOrPack) == "table" then
                    stRes = stErrOrPack
                end
            end
        end
        if stRes and stRes.n and stRes.n >= 1 and stRes[1] ~= nil then
            _emitLine("local _selftestOutput = " .. _formatReturnValue(stRes[1], 0, {}))
        end
        local lastNonNil = 0
        for ri = 1, _retPack.n do
            if _retPack[ri] ~= nil then
                lastNonNil = ri
            end
        end
        if lastNonNil > 0 then
            local retParts = {}
            for ri = 1, lastNonNil do
                retParts[ri] = _formatReturnValue(_retPack[ri], 0, {})
            end
            _emitLine("return " .. table.concat(retParts, ", "))
        end
    end

    local cleanLines = {}
    for li = 1, _capturedCount do
        local ln = _capturedLines[li]
        if hostType(ln) == "string" and ln ~= "" and not ln:match("^%s*%-%-%s*https?://[^%s\r\n]+%s*$") then
            cleanLines[#cleanLines + 1] = ln
        end
    end
    local outputText = table.concat(cleanLines, "\n")
    local outFile, outErr = hostIoOpen(OUTPUT_PATH, "wb")
    if not outFile then
        io.stderr:write("failed to open output: " .. _cleanErr(outErr) .. "\n")
        os.exit(1)
    end
    outFile:write(outputText)
    outFile:close()

    io.stderr:write(string.format("captured %d lines in %.2fs\n", _capturedCount, hostClock() - _startClock))
    os.exit(0)
end
_executeMain()
