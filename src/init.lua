local isWindows = jit.os == "Windows"

--- A C number or a Lua one, as the Lua number a caller expects.
---@param value any
---@return number?
local function asNumber(value)
	return tonumber(value)
end

---@class process.raw.Spawned
---@field pid number
---@field handle ffi.cdata*
---@field stdinHandle ffi.cdata*?
---@field stdinFd number?
---@field stdoutHandle ffi.cdata*?
---@field stderrHandle ffi.cdata*?
---@field stdoutFd number?
---@field stderrFd number?

--- The platform implementation: a pid number on POSIX, a process handle on Windows.
---@type process.raw.windows|process.raw.posix
local raw = isWindows
	and require("process.raw.windows")
	or require("process.raw.posix")

local buffer = require("string.buffer")

---@alias process.Stdio "pipe" | "inherit" | "null"

---@class process.Options
---@field cwd string?
---@field env table<string, string>?
---@field stdin string?
---@field keepsStdin boolean? # For `child:write`. The child sees the end of its input when it is waited for.
---@field stdout process.Stdio?
---@field stderr process.Stdio?
---@field unsafe boolean? # Windows only: pass name and args through verbatim (space-joined, no quoting/escaping). Use when args already form a fully-quoted shell command string (e.g. { "/c", cmd } for cmd.exe, whose quote handling is incompatible with per-arg escaping); the caller owns quoting. No-op on POSIX, where args are passed to the child directly.

---@class process.Child
---@field pid number
---@field kill fun(self: process.Child, force: boolean?)
---@field wait fun(self: process.Child): number?, string?, string?
---@field poll fun(self: process.Child): number?
---@field write fun(self: process.Child, text: string): boolean # Needs `keepsStdin`. False if the child is gone.
---@field take fun(self: process.Child): string # What `poll` got from a piped stdout since the last call. `wait` returns only the rest.

---@class process
local process = {}

if jit.os == "Windows" then
	process.platform = "win32"
elseif jit.os == "Linux" then
	process.platform = "linux"
elseif jit.os == "OSX" then
	process.platform = "darwin"
else
	process.platform = "unix"
end


---@param r process.raw.Spawned
local function pollHandle(r)
	if isWindows then
		---@cast raw process.raw.windows
		return raw.poll(r.handle)
	end
	---@cast raw process.raw.posix
	return raw.poll(r.pid)
end

---@param r process.raw.Spawned
---@param force boolean?
local function killHandle(r, force)
	if isWindows then
		---@cast raw process.raw.windows
		raw.kill(r.handle)
	else
		---@cast raw process.raw.posix
		raw.kill(r.pid, force)
	end
end

--- Spawn a process asynchronously. Returns a Child handle.
---@param name string
---@param args string[]?
---@param opts process.Options?
---@return process.Child?, string?
function process.spawn(name, args, opts)
	opts = opts or {}
	local result, err = raw.spawn(name, args or {}, {
		cwd    = opts.cwd,
		env    = opts.env,
		stdin  = opts.stdin,
		keepsStdin = opts.keepsStdin,
		stdout = opts.stdout or "null",
		stderr = opts.stderr or "null",
		unsafe = opts.unsafe,
	})
	if not result then return nil, err end
	---@cast result process.raw.Spawned

	-- Piped output is drained incrementally into these buffers. poll() reads
	-- whatever is available before checking the process state, so a child that
	-- out-writes the pipe buffer (a compiler emitting ~120KB of warnings, say)
	-- can never block on a full pipe and deadlock a spawn+poll consumer.
	-- wait() returns the accumulated output; the exit code is cached at poll()
	-- time because poll() reaps the child (POSIX) / closes the process handle
	-- (Windows), so wait() must not touch the process state a second time.
	local outStream = isWindows and result.stdoutHandle or result.stdoutFd
	local errStream = isWindows and result.stderrHandle or result.stderrFd
	local stdoutBuf, stderrBuf = buffer.new(), buffer.new()
	local outDone, errDone = outStream == nil, errStream == nil
	---@type number?
	local exitCode = 0
	local hasExitCode = false

	--- Drain whatever output is currently available from one pipe; returns
	--- true once it hit EOF. The stream is closed then, and must not be drained again: its number may
	--- belong to another file by now.
	---@param stream number|ffi.cdata*?
	---@param buf string.buffer
	local function drain(stream, buf)
		if stream == nil then return true end
		if isWindows then
			---@cast raw process.raw.windows
			return raw.readAvailable(stream --[[@as ffi.cdata*]], buf) == "eof"
		end
		---@cast raw process.raw.posix
		return raw.readAvailable(stream --[[@as number]], buf) == "eof"
	end

	---@type process.Child
	local child = { pid = result.pid }

	function child:kill(force) killHandle(result, force) end

	local input = isWindows and result.stdinHandle or result.stdinFd

	---@param text string
	function child:write(text)
		if input == nil then return false end
		return raw.write(input --[[@as any]], text)
	end

	local function closeInput()
		if input ~= nil then raw.close(input --[[@as any]]) end
		input = nil
	end

	function child:take() return stdoutBuf:get() end

	function child:poll()
		outDone = outDone or drain(outStream, stdoutBuf)
		errDone = errDone or drain(errStream, stderrBuf)
		-- The poll that saw the exit reaped the child (POSIX) or closed its handle (Windows); asking
		-- again would read a process that is gone, and POSIX would answer 0 for it.
		if hasExitCode then return exitCode end
		local code = pollHandle(result)
		if code ~= nil then exitCode = code --[[@as number?]]; hasExitCode = true; closeInput() end
		return code
	end

	---@return number?, string?, string?
	function child:wait()
		closeInput()
		-- Block until both pipes are drained to EOF and the process exited.
		if isWindows then
			while not (outDone and errDone) do
				outDone = outDone or drain(outStream, stdoutBuf)
				errDone = errDone or drain(errStream, stderrBuf)
				if outDone and errDone then break end
				-- Poll the process with a short timeout while keeping the pipes
				-- flowing; WAIT_FAILED (handle closed by an earlier poll()) just
				-- loops until the broken-pipe EOFs show up.
				---@cast raw process.raw.windows
				if raw.waitTimeout(result.handle, 25) then break end
			end
		else
			while not (outDone and errDone) do
				outDone = outDone or drain(outStream, stdoutBuf)
				errDone = errDone or drain(errStream, stderrBuf)
				if outDone and errDone then break end
				-- POSIX-only branch: the streams are fds here, not handles.
				---@cast raw process.raw.posix
				raw.waitPipe(outDone and nil or outStream --[[@as number?]],
					errDone and nil or errStream --[[@as number?]])
			end
		end

		-- Final drain: pick up bytes written just before the child exited.
		outDone = outDone or drain(outStream, stdoutBuf)
		errDone = errDone or drain(errStream, stderrBuf)

		-- Non-piped streams (null/inherit) return nil output, matching the
		-- pre-buffering contract; piped streams return the captured bytes.
		---@type string?
		local stdout
		---@type string?
		local stderr
		if outStream ~= nil then stdout = stdoutBuf:tostring() end
		if errStream ~= nil then stderr = stderrBuf:tostring() end
		if hasExitCode then
			---@type number?
			local known = exitCode
			return known, stdout, stderr
		end
		---@type number?
		local status
		if isWindows then
			---@cast raw process.raw.windows
			status = asNumber(raw.wait(result.handle))
		else
			---@cast raw process.raw.posix
			status = asNumber(raw.wait(result.pid))
		end
		---@type number?
		local finished = status
		return finished, stdout, stderr
	end

	return child
end

--- Execute a process and block until it exits.
---@param name string
---@param args string[]?
---@param opts process.Options?
---@return number? exitCode
---@return string? stdout
---@return string? stderr
function process.exec(name, args, opts)
	opts = opts or {}
	local child, err = process.spawn(name, args or {}, {
		cwd    = opts.cwd,
		env    = opts.env,
		stdin  = opts.stdin,
		stdout = opts.stdout or "pipe",
		stderr = opts.stderr or "pipe",
		unsafe = opts.unsafe,
	})
	if not child then return nil, nil, err end
	return child:wait()
end

return process
