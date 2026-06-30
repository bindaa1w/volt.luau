-- Discord: bin.da | Roblox: @9binda
-- ─────────────────────────────────────────────
--  Volt — a lightweight service/controller framework for Roblox
--  Handles lifecycle (Init - Start - Heartbeat/Stepped/RenderStep),
--  client-server communication, state management, and more.
-- ─────────────────────────────────────────────

local RunService = game:GetService("RunService")
local Packages = game:GetService("ReplicatedStorage").Packages

-- Third-party utilities pulled from a shared Packages folder
local Promise = require(Packages.Promise) :: any
local Trove = require(Packages.Trove) :: any

-- Core Volt modules — each handles a distinct concern
local Signal = require((script :: any).Signal)
local Comm = require((script :: any).Comm)       -- unified remote event/function layer
local Class = require((script :: any).Class)
local State = require((script :: any).State)
local Store = require((script :: any).Store)
local SharedStore = require((script :: any).SharedStore)
local Bus = require((script :: any).Bus)
local Cutscene = require((script :: any).Cutscene)
local Timer = require(Packages.Timer) :: any
local Observe = require(Packages.Observers) :: any

-- Built-in service/controller classes that extend the framework
local PlayerService = require((script :: any).Classes.PlayerService)
local CharacterService = require((script :: any).Classes.CharacterService)
local Component = require((script :: any).Classes.Component)
local InputController = require((script :: any).Classes.InputController)

-- The main Volt table — everything lives here
local Volt = {}

-- Internal registries; keyed by name for O(1) lookup
Volt._services = {}
Volt._controllers = {}
Volt._started = false

-- Promise-based "ready" system: any module can await another finishing Start()
Volt._readyPromises = {} :: { [string]: any }
Volt._readyResolvers = {} :: { [string]: any }

-- Collects non-fatal Init/Start errors so they can be reviewed after startup
Volt._failures = {} :: { { module: string, phase: string, error: string } }

-- Expose everything publicly so consumers only need to require Volt
Volt.Signal = Signal
Volt.Comm = Comm
Volt.Class = Class
Volt.State = State
Volt.Store = Store
Volt.SharedStore = SharedStore
Volt.Bus = Bus
Volt.Cutscene = Cutscene
Volt.Promise = Promise
Volt.Trove = Trove
Volt.Timer = Timer
Volt.Observe = Observe

Volt.PlayerService = PlayerService
Volt.CharacterService = CharacterService
Volt.Component = Component
Volt.InputController = InputController

-- Cached once; avoids repeated API calls throughout the module
local IS_SERVER = RunService:IsServer()

-- Creates (or returns) a pending Promise for a given module name.
-- Other modules can call Volt.OnReady(name) before that module has even started.
local function ensureReadyPromise(name: string)
	if Volt._readyPromises[name] then
		return Volt._readyPromises[name]
	end
	local promise = Promise.new(function(resolve)
		Volt._readyResolvers[name] = resolve
	end)
	Volt._readyPromises[name] = promise
	return promise
end

-- Lazily attach a Trove to a module so we have a clean way to
-- disconnect any connections the module registers during its lifetime
local function attachTrove(module)
	if not module._trove then
		module._trove = Trove.new()
	end
end

-- Wire up RunService hooks if the module defines them.
-- Each connection is tracked by the module's own Trove so it can be cleaned up later.
local function connectLifecycleHooks(module)
	if type(module.Heartbeat) == "function" then
		local conn = RunService.Heartbeat:Connect(function(dt)
			local ok, err = pcall(module.Heartbeat, module, dt)
			if not ok then
				warn(`[Volt] Heartbeat error in "{module.Name}": {err}`)
			end
		end)
		module._trove:Add(conn)
	end

	if type(module.Stepped) == "function" then
		local conn = RunService.Stepped:Connect(function(t, dt)
			local ok, err = pcall(module.Stepped, module, t, dt)
			if not ok then
				warn(`[Volt] Stepped error in "{module.Name}": {err}`)
			end
		end)
		module._trove:Add(conn)
	end

	-- RenderStepped only makes sense on the client (no renderer on the server)
	if not IS_SERVER and type(module.RenderStep) == "function" then
		local conn = RunService.RenderStepped:Connect(function(dt)
			local ok, err = pcall(module.RenderStep, module, dt)
			if not ok then
				warn(`[Volt] RenderStep error in "{module.Name}": {err}`)
			end
		end)
		module._trove:Add(conn)
	end
end

-- Register a new service (server-side only).
-- Services expose an optional Client table for methods callable from the client.
function Volt.CreateService(config: { Name: string, Client: { [string]: any }? })
	assert(IS_SERVER, "[Volt] CreateService can only be called from the server")
	assert(not Volt._started, "[Volt] Cannot create services after Volt.Start()")
	assert(config.Name, "[Volt] Service must have a Name")
	assert(not Volt._services[config.Name], `[Volt] Service "{config.Name}" already exists`)

	local service = config
	service._type = "Service"

	-- Default to an empty Client table so callers never have to nil-check it
	if not service.Client then
		service.Client = {}
	end

	attachTrove(service)
	Volt._services[config.Name] = service
	ensureReadyPromise(config.Name)
	return service
end

-- Register a new controller (client-side only).
-- Controllers mirror services but live on the client and have no Client table.
function Volt.CreateController(config: { Name: string })
	assert(not IS_SERVER, "[Volt] CreateController can only be called from the client")
	assert(not Volt._started, "[Volt] Cannot create controllers after Volt.Start()")
	assert(config.Name, "[Volt] Controller must have a Name")
	assert(not Volt._controllers[config.Name], `[Volt] Controller "{config.Name}" already exists`)

	local controller = config
	controller._type = "Controller"

	attachTrove(controller)
	Volt._controllers[config.Name] = controller
	ensureReadyPromise(config.Name)
	return controller
end

-- Retrieve a registered service by name; errors early if it doesn't exist
function Volt.GetService(name: string)
	local service = Volt._services[name]
	assert(service, `[Volt] Service "{name}" not found. Was it created?`)
	return service
end

function Volt.GetController(name: string)
	local controller = Volt._controllers[name]
	assert(controller, `[Volt] Controller "{name}" not found. Was it created?`)
	return controller
end

-- Returns a Promise that resolves once the named module completes Start()
function Volt.OnReady(name: string)
	return ensureReadyPromise(name)
end

local function recordFailure(label: string, phase: string, err: string)
	table.insert(Volt._failures, { module = label, phase = phase, error = err })
end

-- Calls Init on a module inside a Promise so all inits can run concurrently.
-- Errors are caught and recorded rather than bubbled — startup always continues.
local function initModule(module, label: string)
	return Promise.new(function(resolve, _reject)
		if type(module.Init) ~= "function" then
			resolve()
			return
		end
		local success, err = pcall(module.Init, module)
		if success then
			resolve()
		else
			warn(`[Volt] Failed to init {label} "{module.Name}": {err}`)
			recordFailure(module.Name, "Init", tostring(err))
			resolve() -- non-fatal: keep going
		end
	end)
end

-- Same pattern as initModule but for Start().
-- After Start() finishes (or fails), lifecycle hooks are connected and the
-- ready Promise is resolved so any Volt.OnReady() waiters are unblocked.
local function startModule(module, label: string)
	return Promise.new(function(resolve, _reject)
		if type(module.Start) ~= "function" then
			connectLifecycleHooks(module)
			local resolver = Volt._readyResolvers[module.Name]
			if resolver then resolver(module) end
			resolve()
			return
		end
		local success, err = pcall(module.Start, module)
		if success then
			connectLifecycleHooks(module)
			local resolver = Volt._readyResolvers[module.Name]
			if resolver then resolver(module) end
			resolve()
		else
			warn(`[Volt] Failed to start {label} "{module.Name}": {err}`)
			recordFailure(module.Name, "Start", tostring(err))
			-- Still hook lifecycle and resolve — a broken Start shouldn't kill other modules
			connectLifecycleHooks(module)
			local resolver = Volt._readyResolvers[module.Name]
			if resolver then resolver(module) end
			resolve()
		end
	end)
end

-- Iterates every service's Client table and registers each function as a
-- remote-invokable action via Comm. The action name is "ServiceName.MethodName".
local function setupServerClientMethods(services)
	for _, service in services do
		if service.Client then
			for methodName, method in service.Client do
				if type(method) == "function" then
					local action = `{service.Name}.{methodName}`
					Comm:OnInvoke(action, function(player, ...)
						return method(service.Client, player, ...)
					end)
				end
			end
		end
	end
end

-- Boot the framework. Must be called exactly once after all modules are registered.
-- On the server: Init all services → Start all services.
-- On the client: Init all controllers → Start all controllers.
-- Both phases run with Promise.all so modules within each phase are concurrent.
function Volt.Start()
	assert(not Volt._started, "[Volt] Already started!")
	Volt._started = true

	if IS_SERVER then
		setupServerClientMethods(Volt._services)

		local initPromises = {}
		for _, service in Volt._services do
			table.insert(initPromises, initModule(service, "Service"))
		end
		Promise.all(initPromises):await()

		local startPromises = {}
		for _, service in Volt._services do
			table.insert(startPromises, startModule(service, "Service"))
		end
		Promise.all(startPromises):await()

		print("[Volt] Server started")
	else
		local initPromises = {}
		for _, controller in Volt._controllers do
			table.insert(initPromises, initModule(controller, "Controller"))
		end
		Promise.all(initPromises):await()

		local startPromises = {}
		for _, controller in Volt._controllers do
			table.insert(startPromises, startModule(controller, "Controller"))
		end
		Promise.all(startPromises):await()

		print("[Volt] Client started")
	end

	-- Print a summary of anything that went wrong — handy during development
	if #Volt._failures > 0 then
		warn(`[Volt] Started with {#Volt._failures} failure(s):`)
		for _, f in Volt._failures do
			warn(`  - [{f.phase}] {f.module}: {f.error}`)
		end
	end
end

-- -Comm convenience wrappers-
-- These just delegate to Comm so callers only need to reference Volt.

function Volt.OnEvent(action: string, handler: (...any) -> ())
	return Comm:OnEvent(action, handler)
end

function Volt.OnEventOnce(action: string, handler: (...any) -> ())
	return Comm:OnEventOnce(action, handler)
end

function Volt.WaitForEvent(action: string, timeout: number?)
	return Comm:WaitForEvent(action, timeout)
end

function Volt.FireServer(action: string, ...)
	Comm:FireServer(action, ...)
end

function Volt.FireClient(player: Player, action: string, ...)
	Comm:FireClient(player, action, ...)
end

function Volt.FireAllClients(action: string, ...)
	Comm:FireAllClients(action, ...)
end

function Volt.FireAllExcept(excludePlayer: Player, action: string, ...)
	Comm:FireAllExcept(excludePlayer, action, ...)
end

function Volt.FireList(players: { Player }, action: string, ...)
	Comm:FireList(players, action, ...)
end

function Volt.InvokeServerAsync(action: string, ...)
	return Comm:InvokeServerAsync(action, ...)
end

-- Convenience wrapper that builds the "ServiceName.MethodName" action string for you
function Volt.InvokeServiceAsync(serviceName: string, methodName: string, ...: any)
	local action = `{serviceName}.{methodName}`
	return Comm:InvokeServerAsync(action, ...)
end

function Volt.InvokeService(serviceName: string, methodName: string, ...: any)
	local action = `{serviceName}.{methodName}`
	return Comm:InvokeServer(action, ...)
end

-- -Security / validation helpers-

-- Apply a per-action rate limit (e.g. max 10 calls per 1 second)
function Volt.SetRateLimit(action: string, maxCalls: number, interval: number)
	Comm:SetRateLimit(action, maxCalls, interval)
end

-- Attach a validator function to an action; Comm will reject malformed payloads
function Volt.SetSchema(action: string, validator: (...any) -> (boolean, string?))
	Comm:SetSchema(action, validator)
end

function Volt.UseMiddleware(middleware: { before: ((...any) -> ...any)?, after: ((...any) -> ())? })
	Comm:Use(middleware)
end

function Volt.SetDenyUnregistered(enabled: boolean)
	Comm:SetDenyUnregistered(enabled)
end

function Volt.SetBatching(enabled: boolean)
	Comm:SetBatching(enabled)
end

function Volt.SetDebug(enabled: boolean)
	Comm:SetDebug(enabled)
end

-- -Observer helpers-

function Volt.ObserveAttribute(instance: Instance, name: string, callback: (value: any) -> ())
	return Observe.observeAttribute(instance, name, callback)
end

function Volt.ObserveProperty(instance: Instance, name: string, callback: (value: any) -> ())
	return Observe.observeProperty(instance, name, callback)
end

function Volt.ObserveCharacter(callback: (player: Player, character: Model) -> (), allowedPlayers: { Player }?)
	return Observe.observeCharacter(callback, allowedPlayers)
end

--  -DefineNetwork-
-- Declarative way to set up a system's network actions in one place.
-- Automatically registers schemas and rate limits on the server side.
function Volt.DefineNetwork(systemName: string, definitions: { [string]: any })
	assert(type(systemName) == "string" and systemName ~= "", "[Volt] DefineNetwork requires a system name")
	assert(type(definitions) == "table", "[Volt] DefineNetwork requires a definitions table")

	local Actions = {}
	local meta = {}

	for name, def in definitions do
		local action = `{systemName}.{name}`
		Actions[name] = action -- expose as Actions.MethodName → "System.MethodName"

		if type(def) == "table" then
			meta[name] = {
				Direction = def.Direction,
				Schema = def.Schema,
				RateLimit = def.RateLimit,
			}

			if IS_SERVER and def.Schema then
				Comm:SetSchema(action, def.Schema)
			end
			if IS_SERVER and def.RateLimit then
				local maxCalls, interval = def.RateLimit[1], def.RateLimit[2]
				if type(maxCalls) == "number" and type(interval) == "number" then
					Comm:SetRateLimit(action, maxCalls, interval)
				end
			end
		end
	end

	return {
		System = systemName,
		Actions = Actions,
		Meta = meta,
	}
end

-- -Inspect-
-- Returns a snapshot of the framework's current state — useful for debugging
-- or building a dev console that lists all registered services and controllers.
function Volt.Inspect()
	local services = {}
	for name, service in Volt._services do
		table.insert(services, {
			Name = name,
			HasInit = type(service.Init) == "function",
			HasStart = type(service.Start) == "function",
			HasHeartbeat = type(service.Heartbeat) == "function",
			HasStepped = type(service.Stepped) == "function",
			ClientMethods = (function()
				local list = {}
				for k, v in (service.Client or {}) do
					if type(v) == "function" then table.insert(list, k) end
				end
				return list
			end)(),
		})
	end

	local controllers = {}
	for name, ctrl in Volt._controllers do
		table.insert(controllers, {
			Name = name,
			HasInit = type(ctrl.Init) == "function",
			HasStart = type(ctrl.Start) == "function",
			HasHeartbeat = type(ctrl.Heartbeat) == "function",
			HasRenderStep = type(ctrl.RenderStep) == "function",
		})
	end

	-- Count active listeners per action for quick health-checking
	local handlers = {}
	for action, signal in Comm._signalHandlers do
		local count = 0
		for _ in (signal._listeners or {}) do count += 1 end
		handlers[action] = count
	end

	local rateLimits = {}
	for action, limit in Comm._rateLimits do
		rateLimits[action] = limit
	end

	return {
		Started = Volt._started,
		Services = services,
		Controllers = controllers,
		Handlers = handlers,
		RateLimits = rateLimits,
		Failures = Volt._failures,
	}
end

return Volt
