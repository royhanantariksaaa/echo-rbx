--!native
--!optimize 2
--!strict

--[=[
	@module Echo
	@within Echo

	Ultra-lightweight Luau VM-optimized pure-Luau signal implementation.
	- Array-only Signal (`table.create(2)`, 0 hash nodes).
	- Array-only Connection (`self[1..5]` + single `connected` field, pooled freelist).
	- Packed 0x bitflags in `self[1]`:
	    0x01 (FLAG_ONCE)   : auto-disconnect before firing (0 wrapper closures on :once())
	    0x02 (FLAG_THREAD) : `self[3]` is a raw coroutine thread (0 closures on :wait())
	- Pre-warmed pooled runner thread for zero-yield, error-isolated execution.
]=]

export type Connection<T... = ...any> = {
	connected: boolean,
	disconnect: (self: Connection<T...>) -> (),
}

export type Signal<T... = ...any> = {
	connect: (self: Signal<T...>, fn: (T...) -> ()) -> Connection<T...>,
	once: (self: Signal<T...>, fn: (T...) -> ()) -> Connection<T...>,
	wait: (self: Signal<T...>) -> T...,
	fire: (self: Signal<T...>, T...) -> (),
	disconnectAll: (self: Signal<T...>) -> (),
	destroy: (self: Signal<T...>) -> (),
}

-- Signal array slots
local S_HEAD = 1
local S_TAIL = 2

-- Connection array slots
local C_FLAGS = 1
local C_SIGNAL = 2
local C_FN = 3
local C_PREV = 4
local C_NEXT = 5

local FLAG_ONCE = 0x01
local FLAG_THREAD = 0x02

local freeRunnerThread: thread? = nil
local freeConnection: any = nil

local function acquireRunnerThreadAndCallEventHandler(fn: (...any) -> (), ...)
	local acquiredRunnerThread = freeRunnerThread
	freeRunnerThread = nil
	fn(...)
	freeRunnerThread = acquiredRunnerThread
end

local function runEventHandlerInFreeThread(...)
	acquireRunnerThreadAndCallEventHandler(...)
	while true do
		acquireRunnerThreadAndCallEventHandler(coroutine.yield())
	end
end

local Connection = {}
Connection.__index = Connection

--[=[ Disconnect the connection from the signal. ]=]
function Connection:disconnect()
	if not self.connected then
		return
	end
	self.connected = false

	local signal = self[C_SIGNAL]
	if signal == nil then
		return
	end

	local prev = self[C_PREV]
	local nextNode = self[C_NEXT]

	if signal[S_HEAD] == self then
		signal[S_HEAD] = nextNode
	elseif prev ~= nil then
		prev[C_NEXT] = nextNode
	end

	if signal[S_TAIL] == self then
		signal[S_TAIL] = prev
	elseif nextNode ~= nil then
		nextNode[C_PREV] = prev
	end

	self[C_FLAGS] = 0
	self[C_SIGNAL] = nil
	self[C_FN] = nil
	self[C_PREV] = nil
	self[C_NEXT] = freeConnection
	freeConnection = self
end

local Signal = {}
Signal.__index = Signal

local function appendNode(self: any, fnOrThread: any, flags: number)
	local connection: any
	if freeConnection ~= nil then
		connection = freeConnection
		freeConnection = connection[C_NEXT]
		connection.connected = true
		connection[C_FLAGS] = flags
		connection[C_SIGNAL] = self
		connection[C_FN] = fnOrThread
		connection[C_PREV] = nil
		connection[C_NEXT] = nil
	else
		connection = table.create(5)
		connection[C_FLAGS] = flags
		connection[C_SIGNAL] = self
		connection[C_FN] = fnOrThread
		connection.connected = true
		setmetatable(connection, Connection)
	end

	local tail = self[S_TAIL]
	if tail ~= nil then
		tail[C_NEXT] = connection
		connection[C_PREV] = tail
		self[S_TAIL] = connection
	else
		self[S_HEAD] = connection
		self[S_TAIL] = connection
	end

	return connection
end

--[=[ Constructs a new Echo Signal. Public entry point: `Echo.new()`. ]=]
function Signal.new<T...>(): Signal<T...>
	return setmetatable(table.create(2), Signal) :: any
end

--[=[ Connects a handler function to this signal. ]=]
function Signal:connect(fn: (...any) -> ())
	return appendNode(self, fn, 0)
end

--[=[ Connects a handler function that auto-disconnects before its first invocation (0 wrapper closures). ]=]
function Signal:once(fn: (...any) -> ())
	return appendNode(self, fn, FLAG_ONCE)
end

--[=[ Yields the current thread until the next fire; returns the fire arguments (0 wrapper closures). ]=]
function Signal:wait()
	appendNode(self, coroutine.running(), bit32.bor(FLAG_ONCE, FLAG_THREAD))
	return coroutine.yield()
end

--[=[ Dispatches to all handlers. Each runs on a pooled task.spawn thread: non-yielding, error-isolated. ]=]
function Signal:fire(...)
	local item = self[S_HEAD]
	while item ~= nil do
		local nextItem = item[C_NEXT]
		if item.connected then
			local flags = item[C_FLAGS]
			local target = item[C_FN]
			if bit32.btest(flags, FLAG_ONCE) then
				item:disconnect()
			end
			if bit32.btest(flags, FLAG_THREAD) then
				task.spawn(target :: thread, ...)
			else
				if freeRunnerThread == nil then
					freeRunnerThread = coroutine.create(runEventHandlerInFreeThread)
				end
				task.spawn(freeRunnerThread :: thread, target, ...)
			end
		end
		item = nextItem
	end
end

--[=[ Disconnects all current connections. ]=]
function Signal:disconnectAll()
	local item = self[S_HEAD]
	while item ~= nil do
		item.connected = false
		local nextItem = item[C_NEXT]
		item[C_FLAGS] = 0
		item[C_SIGNAL] = nil
		item[C_FN] = nil
		item[C_PREV] = nil
		item[C_NEXT] = freeConnection
		freeConnection = item
		item = nextItem
	end
	self[S_HEAD] = nil
	self[S_TAIL] = nil
end

--[=[ Destroys the signal. Equivalent to :disconnectAll(); do not use afterward. ]=]
function Signal:destroy()
	self:disconnectAll()
end

Connection.Disconnect = Connection.disconnect
Signal.Connect = Signal.connect
Signal.Once = Signal.once
Signal.Wait = Signal.wait
Signal.Fire = Signal.fire
Signal.DisconnectAll = Signal.disconnectAll
Signal.Destroy = Signal.destroy

return {
	new = Signal.new,
}
