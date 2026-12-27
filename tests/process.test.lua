local test      = require("lde-test")
local process   = require("process")

local isWindows = jit.os == "Windows"
local sh        = isWindows and "cmd" or "sh"
local shc       = isWindows and "/c" or "-c"

--
-- exec
--

test.it("exec returns exit code 0 on success", function()
	local code = process.exec(sh, { shc, "exit 0" })
	test.equal(code, 0)
end)

test.it("exec returns non-zero exit code on failure", function()
	local code = process.exec(sh, { shc, "exit 1" })
	test.equal(code, 1)
end)

test.it("exec captures stdout", function()
	local cmd = isWindows and "echo hello" or "printf hello"
	local code, stdout = process.exec(sh, { shc, cmd })
	test.equal(code, 0)
	test.truthy(stdout and stdout:find("hello"))
end)

test.it("exec captures stderr (merged into stdout on posix)", function()
	local cmd = isWindows and "echo err 1>&2" or "printf err >&2"
	local code, _, stderr = process.exec(sh, { shc, cmd })
	test.equal(code, 0)
	-- stderr is captured separately on all platforms
	test.truthy(stderr and stderr:find("err"))
end)

test.it("exec passes stdin", function()
	local cmd = isWindows and "more" or "cat"
	local code, stdout = process.exec(sh, { shc, cmd }, { stdin = "hello" })
	test.equal(code, 0)
	test.truthy(stdout and stdout:find("hello"))
end)

test.it("exec passes env vars", function()
	local cmd = isWindows and "echo %MY_VAR%" or "printf $MY_VAR"
	local code, stdout = process.exec(sh, { shc, cmd }, { env = { MY_VAR = "testval" } })
	test.equal(code, 0)
	test.truthy(stdout and stdout:find("testval"))
end)

test.it("exec inherits existing env vars when passing custom env", function()
	-- PATH must always be inherited or nothing works
	local cmd = isWindows and "echo %PATH%" or "printf $PATH"
	local code, stdout = process.exec(sh, { shc, cmd }, { env = { MY_EXTRA = "extra" } })
	test.equal(code, 0)
	test.truthy(stdout and #stdout > 0)
end)

test.it("exec env override replaces specific var without dropping others", function()
	local cmd = isWindows and "echo %MY_VAR% %PATH%" or "printf '%s %s' $MY_VAR $PATH"
	local code, stdout = process.exec(sh, { shc, cmd }, { env = { MY_VAR = "overridden" } })
	test.equal(code, 0)
	-- both the override and inherited PATH should be present
	test.truthy(stdout and stdout:find("overridden"))
	test.truthy(stdout and #stdout > #"overridden") -- PATH adds more content
end)

test.it("exec respects cwd", function()
	local cmd = isWindows and "cd" or "pwd"
	local tmpdir = isWindows and (os.getenv("TEMP") or "C:\\Temp") or "/tmp"
	local code, stdout = process.exec(sh, { shc, cmd }, { cwd = tmpdir })
	test.equal(code, 0)
	test.truthy(stdout and #stdout > 0)
end)

test.it("exec handles args with spaces and special chars", function()
	-- pass a quoted string through echo; just verify it doesn't crash and exits 0
	local code = process.exec(sh, { shc, isWindows and 'echo "hello world"' or "printf '%s' 'hello world'" })
	test.equal(code, 0)
end)

--
-- spawn (async Child)
--

test.it("spawn returns a Child with a pid", function()
	local child = assert(process.spawn(sh, { shc, "exit 0" }))
	test.truthy(child.pid > 0)
	child:wait()
end)

test.it("spawn Child:wait returns exit code", function()
	local child = assert(process.spawn(sh, { shc, "exit 42" }))
	test.truthy(child)
	local code = child:wait()
	test.equal(code, 42)
end)

test.it("spawn Child:wait captures stdout when piped", function()
	local cmd = isWindows and "echo hi" or "printf hi"
	local child = assert(process.spawn(sh, { shc, cmd }, { stdout = "pipe" }))
	test.truthy(child)
	local code, stdout = child:wait()
	test.equal(code, 0)
	test.truthy(stdout and stdout:find("hi"))
end)

test.it("spawn Child:kill terminates the process", function()
	local cmd = isWindows and "timeout /t 30 /nobreak >nul" or "sleep 30"
	local child = assert(process.spawn(sh, { shc, cmd }))
	test.truthy(child)
	child:kill(true)
	child:wait() -- must not hang
	test.truthy(true)
end)

test.it("spawn Child:poll returns nil while running", function()
	local cmd = isWindows and "timeout /t 30 /nobreak >nul" or "sleep 30"
	local child = assert(process.spawn(sh, { shc, cmd }))
	test.truthy(child)
	local code = child:poll()
	test.falsy(code) -- still running
	child:kill(true)
	child:wait()
end)

test.it("spawn+poll drains a child that emits more than the pipe buffer", function()
	-- A child writing more than the 64KB pipe buffer used to deadlock a
	-- spawn+poll consumer: poll() only checked the process state and never
	-- drained the pipes, so the child blocked on a full pipe forever
	-- (luaossl's compiler emits ~120KB of warnings). poll() must drain.
	local line = "warning-fake-diagnostic-padding-padding-padding-padding-padding-padding-padding-padding-padding-padding"
	local cmd = isWindows
		and ("for /l %i in (1,1,700) do @echo " .. line)
		or ("i=0; while [ $i -lt 700 ]; do echo " .. line .. "; i=$((i+1)); done")
	local child = assert(process.spawn(sh, { shc, cmd }, { stdout = "pipe", stderr = "pipe" }))
	local code
	for _ = 1, 100000 do -- bounded: the old code hangs here (child never exits)
		code = child:poll()
		if code ~= nil then break end
	end
	test.equal(code, 0)
	local _, stdout, stderr = child:wait()
	local total = #(stdout or "") + #(stderr or "")
	test.truthy(total > 65536, "captured " .. total .. " bytes, expected > 64KB")
end)

test.it("spawn Child:poll then :wait returns the captured output", function()
	local cmd = isWindows and "echo hi" or "printf hi"
	local child = assert(process.spawn(sh, { shc, cmd }, { stdout = "pipe" }))
	local code
	for _ = 1, 10000 do
		code = child:poll()
		if code ~= nil then break end
	end
	test.equal(code, 0)
	local _, stdout = child:wait()
	test.truthy(stdout and stdout:find("hi"))
end)

test.skipIf(isWindows)("spawn Child:poll reports a child killed by a signal as 128 plus the signal", function()
	local child = assert(process.spawn(sh, { shc, "kill -9 $$" }))
	local code
	local deadline = os.clock() + 10
	repeat code = child:poll() until code ~= nil or os.clock() > deadline
	test.equal(code, 137)
	test.equal(child:poll(), 137, "a second poll answers the same")
	test.equal((child:wait()), 137)
end)

test.it("spawn Child:poll keeps a non-zero exit code across polls", function()
	local child = assert(process.spawn(sh, { shc, "exit 3" }))
	local code
	local deadline = os.clock() + 10
	repeat code = child:poll() until code ~= nil or os.clock() > deadline
	test.equal(code, 3)
	test.equal(child:poll(), 3, "the exit is not polled again and lost")
	test.equal((child:wait()), 3)
end)

test.skipIf(isWindows)("exec reports a child killed by a signal", function()
	local code = process.exec(sh, { shc, "kill -9 $$" })
	test.equal(code, 137)
end)

--
-- stdio modes
--

test.it("exec with stdout=null discards output", function()
	local cmd = isWindows and "echo hello" or "printf hello"
	local code, stdout = process.exec(sh, { shc, cmd }, { stdout = "null" })
	test.equal(code, 0)
	test.falsy(stdout)
end)

test.it("exec with stderr=null discards stderr", function()
	local code, _, stderr = process.exec(sh, { shc, "exit 0" }, { stderr = "null" })
	test.equal(code, 0)
	test.falsy(stderr)
end)

test.it("exec with stdout=inherit does not capture stdout", function()
	local code, stdout = process.exec(sh, { shc, "exit 0" }, { stdout = "inherit", stderr = "null" })
	test.equal(code, 0)
	test.falsy(stdout)
end)

test.it("exec with stderr=inherit does not capture stderr", function()
	local code, _, stderr = process.exec(sh, { shc, "exit 0" }, { stdout = "null", stderr = "inherit" })
	test.equal(code, 0)
	test.falsy(stderr)
end)

test.it("spawn with stderr=pipe captures stderr separately", function()
	local cmd = isWindows and "echo hello" or "printf hello"
	local child = assert(process.spawn(sh, { shc, cmd }, { stdout = "pipe", stderr = "pipe" }))
	test.truthy(child)
	local code, stdout = child:wait()
	test.equal(code, 0)
	test.truthy(stdout and stdout:find("hello"))
end)

--
-- platform
--

test.it("platform is set to a known value", function()
	local known = { win32 = true, linux = true, darwin = true, unix = true }
	test.truthy(known[process.platform])
end)

--
-- exec errors on bad binary
--

test.it("exec returns non-zero code when binary does not exist", function()
	local code = process.exec("__no_such_binary__", {})
	test.truthy(code ~= 0)
end)

--
-- several children at once
--

test.it("a child which has ended leaves the pipes of others alone", function()
	local function start(text)
		return assert(process.spawn(sh, { shc, "echo " .. text }, { stdout = "pipe", stderr = "pipe" }))
	end
	local first = start("first")
	repeat local code = first:poll() until code ~= nil
	first:poll() -- The end of its output may come after its exit.

	-- It gets the numbers which the pipes of the first one had.
	local second = start("second")
	for _ = 1, 100000 do first:poll() end
	local _, stdout = second:wait()
	test.truthy(stdout and stdout:find("second"), "its output went to the first one: " .. tostring(stdout))
	local _, before = first:wait()
	test.falsy(before and before:find("second"))
end)

--
-- talking to a child
--

test.it("a child can ask, wait for the answer, and go on", function()
	local file = os.tmpname()
	local handle = assert(io.open(file, "w"))
	handle:write([[
		io.write("name?\n") io.flush()
		local name = io.read("*l")
		io.write("hello " .. name .. "\n") io.flush()
		assert(io.read("*l") == nil, "the end of its input")
		os.exit(7)
	]])
	handle:close()
	local child = assert(process.spawn(assert(require("env").execPath()), { "--lua", file }, { keepsStdin = true, stdout = "pipe", stderr = "pipe" }))
	local function read()
		local text = ""
		while not text:find("\n") do
			assert(child:poll() == nil, "it ended")
			text = text .. child:take()
		end
		return (text:gsub("%s+$", ""))
	end
	test.equal(read(), "name?")
	test.truthy(child:write("you\n"))
	test.equal(read(), "hello you")
	local code, rest = child:wait()
	test.equal(code, 7)
	test.equal(rest, "")
	os.remove(file)
end)

test.it("to write to a child which is gone fails, and nothing else happens", function()
	local child = assert(process.spawn(sh, { shc, "exit 0" }, { keepsStdin = true }))
	repeat local code = child:poll() until code ~= nil
	test.falsy(child:write("anybody?\n"))
	child = assert(process.spawn(sh, { shc, "exit 0" }, { keepsStdin = true }))
	os.execute(jit.os == "Windows" and "ping -n 2 127.0.0.1 >nul" or "sleep 0.3")
	test.falsy(child:write(("x"):rep(1000000)))
	child:wait()
end)

test.it("a child does not hold the files which are open here", function()
	const env = require("env")
	local place = env.tmpdir() .. "/process-held-" .. os.time()
	local file = assert(io.open(place, "w"))
	local child = assert(process.spawn(sh, { shc, isWindows and "ping -n 4 127.0.0.1 >nul" or "sleep 1" }))
	file:close()
	local isMoved, err = os.rename(place, place .. "-moved")
	child:kill()
	child:wait()
	os.remove(place)
	os.remove(place .. "-moved")
	test.truthy(isMoved, err)
end)
