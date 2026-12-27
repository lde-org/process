local ffi    = require("ffi")
local buffer = require("string.buffer")

ffi.cdef([[
	typedef void*    HANDLE;
	typedef uint32_t DWORD;
	typedef int      BOOL;
	typedef uint16_t WORD;
	typedef char*    LPSTR;

	typedef struct {
		DWORD  nLength;
		void*  lpSecurityDescriptor;
		BOOL   bInheritHandle;
	} SECURITY_ATTRIBUTES;

	typedef struct {
		DWORD  cb;
		LPSTR  lpReserved;
		LPSTR  lpDesktop;
		LPSTR  lpTitle;
		DWORD  dwX, dwY, dwXSize, dwYSize;
		DWORD  dwXCountChars, dwYCountChars;
		DWORD  dwFillAttribute;
		DWORD  dwFlags;
		WORD   wShowWindow;
		WORD   cbReserved2;
		void*  lpReserved2;
		HANDLE hStdInput;
		HANDLE hStdOutput;
		HANDLE hStdError;
	} STARTUPINFOA;

	typedef struct {
		HANDLE hProcess;
		HANDLE hThread;
		DWORD  dwProcessId;
		DWORD  dwThreadId;
	} PROCESS_INFORMATION;

	typedef struct {
		STARTUPINFOA StartupInfo;
		void* lpAttributeList;
	} STARTUPINFOEXA;

	BOOL InitializeProcThreadAttributeList(void* list, DWORD count, DWORD flags, size_t* size);
	BOOL UpdateProcThreadAttribute(void* list, DWORD flags, size_t attribute, void* value, size_t size, void* previous, size_t* returned);
	void DeleteProcThreadAttributeList(void* list);
	BOOL GetHandleInformation(HANDLE hObject, DWORD* lpdwFlags);

	BOOL CreateProcessA(
		const char* lpApplicationName,
		char*       lpCommandLine,
		void*       lpProcessAttributes,
		void*       lpThreadAttributes,
		BOOL        bInheritHandles,
		DWORD       dwCreationFlags,
		void*       lpEnvironment,
		const char* lpCurrentDirectory,
		STARTUPINFOA*        lpStartupInfo,
		PROCESS_INFORMATION* lpProcessInformation
	);

	BOOL   CreatePipe(HANDLE* hReadPipe, HANDLE* hWritePipe, SECURITY_ATTRIBUTES* lpPipeAttributes, DWORD nSize);
	BOOL   SetHandleInformation(HANDLE hObject, DWORD dwMask, DWORD dwFlags);
	BOOL   ReadFile(HANDLE hFile, void* lpBuffer, DWORD nNumberOfBytesToRead, DWORD* lpNumberOfBytesRead, void* lpOverlapped);
	BOOL   WriteFile(HANDLE hFile, const void* lpBuffer, DWORD nNumberOfBytesToWrite, DWORD* lpNumberOfBytesWritten, void* lpOverlapped);
	BOOL   PeekNamedPipe(HANDLE hNamedPipe, void* lpBuffer, DWORD nBufferSize, DWORD* lpBytesRead, DWORD* lpTotalBytesAvail, DWORD* lpBytesLeftThisMessage);
	DWORD  WaitForSingleObject(HANDLE hHandle, DWORD dwMilliseconds);
	BOOL   GetExitCodeProcess(HANDLE hProcess, DWORD* lpExitCode);
	BOOL   TerminateProcess(HANDLE hProcess, DWORD uExitCode);
	BOOL   CloseHandle(HANDLE hObject);
	HANDLE GetStdHandle(DWORD nStdHandle);
	HANDLE CreateFileA(const char*, DWORD, DWORD, void*, DWORD, DWORD, HANDLE);
	char*  GetEnvironmentStringsA(void);
	BOOL   FreeEnvironmentStringsA(char* penv);
]])

local kernel32               = ffi.load("kernel32")

local STARTF_USESTDHANDLES   = 0x00000100
local HANDLE_FLAG_INHERIT    = 0x00000001
local INFINITE               = 0xFFFFFFFF
local STILL_ACTIVE           = 259
local CREATE_NO_WINDOW       = 0x08000000
local EXTENDED_STARTUPINFO   = 0x00080000
local HANDLE_LIST            = 0x00020002
local STD_INPUT_HANDLE       = ffi.cast("DWORD", -10)
local STD_OUTPUT_HANDLE      = ffi.cast("DWORD", -11)
local STD_ERROR_HANDLE       = ffi.cast("DWORD", -12)
local INVALID_HANDLE_VALUE   = ffi.cast("HANDLE", -1)
local GENERIC_READ           = 0x80000000
local GENERIC_WRITE          = 0x40000000
local OPEN_EXISTING          = 3
local FILE_ATTRIBUTE_NORMAL  = 0x80

---@class process.ffi.SecurityAttributes: ffi.cdata*
---@field nLength number
---@field lpSecurityDescriptor ffi.cdata*
---@field bInheritHandle number

---@diagnostic disable: assign-type-mismatch # Ignore incessant ffi type cast annoyance

---@type fun(): process.ffi.SecurityAttributes
local SecurityAttributes     = ffi.typeof("SECURITY_ATTRIBUTES")

---@type number
local SecurityAttributesSize = ffi.sizeof("SECURITY_ATTRIBUTES")

---@class process.ffi.StartupInfoA: ffi.cdata*
---@field cb number
---@field dwFlags number
---@field hStdInput ffi.cdata*
---@field hStdOutput ffi.cdata*
---@field hStdError ffi.cdata*

---@class process.ffi.StartupInfoExA: ffi.cdata*
---@field StartupInfo process.ffi.StartupInfoA
---@field lpAttributeList ffi.cdata*

---@type fun(): process.ffi.StartupInfoExA
local StartupInfoExA         = ffi.typeof("STARTUPINFOEXA")

---@type number
local StartupInfoExASize     = ffi.sizeof("STARTUPINFOEXA")

---@class process.ffi.ProcessInformation: ffi.cdata*
---@field hProcess ffi.cdata*
---@field hThread ffi.cdata*
---@field dwProcessId number
---@field dwThreadId number

---@type fun(): process.ffi.ProcessInformation
local ProcessInformation     = ffi.typeof("PROCESS_INFORMATION")

---@class process.ffi.HandleBox: ffi.cdata*
---@field [0] ffi.cdata*

---@type fun(): process.ffi.HandleBox
local HandleBox              = ffi.typeof("HANDLE[1]")

---@class process.ffi.DwordBox: ffi.cdata*
---@field [0] number

---@type fun(): process.ffi.DwordBox
local DwordBox               = ffi.typeof("DWORD[1]")

---@class process.ffi.CharBuf: ffi.cdata*

---@type fun(size: number, s: string?): process.ffi.CharBuf
local CharBuf                = ffi.typeof("char[?]")

---@class process.raw.windows
local M                      = {}

---@param s string
local function escapeArg(s)
	if not s:find('[ \t\n\v"\\]') and s ~= "" then return s end
	local out, i = { '"' }, 1
	while i <= #s do
		local c = s:sub(i, i)
		if c == "\\" then
			local j = i
			while j <= #s and s:sub(j, j) == "\\" do j = j + 1 end
			local nbs = j - i
			if j > #s or s:sub(j, j) == '"' then nbs = nbs * 2 end
			out[#out + 1] = string.rep("\\", nbs)
			i = j
		elseif c == '"' then
			out[#out + 1] = '\\"'; i = i + 1
		else
			out[#out + 1] = c; i = i + 1
		end
	end
	out[#out + 1] = '"'
	return table.concat(out)
end

---@param name string
---@param args string[]
---@param unsafe boolean? # true: join name and args with spaces verbatim (no quoting/escaping); the caller must pre-quote (e.g. a fully-quoted command string handed to cmd /c)
local function buildCmdLine(name, args, unsafe)
	if unsafe then
		local parts = { name }
		for _, a in ipairs(args) do parts[#parts + 1] = a end
		return table.concat(parts, " ")
	end

	local parts = { escapeArg(name) }
	for _, a in ipairs(args) do parts[#parts + 1] = escapeArg(a) end
	return table.concat(parts, " ")
end

---@param inheritRead boolean
---@param inheritWrite boolean
---@return ffi.cdata*?, ffi.cdata*?
local function makePipe(inheritRead, inheritWrite)
	local sa = SecurityAttributes()
	sa.nLength = SecurityAttributesSize
	sa.bInheritHandle = 1

	local r, w = HandleBox(), HandleBox()
	if kernel32.CreatePipe(r, w, sa, 0) == 0 then return nil, nil end
	if not inheritRead then kernel32.SetHandleInformation(r[0], HANDLE_FLAG_INHERIT, 0) end
	if not inheritWrite then kernel32.SetHandleInformation(w[0], HANDLE_FLAG_INHERIT, 0) end

	return r[0], w[0]
end

---@param write boolean
---@return ffi.cdata*?
local function nullHandle(write)
	local sa = SecurityAttributes()
	sa.nLength = SecurityAttributesSize
	sa.bInheritHandle = 1
	local h = kernel32.CreateFileA("nul", write and GENERIC_WRITE or GENERIC_READ, 0, sa, OPEN_EXISTING,
		FILE_ATTRIBUTE_NORMAL, nil)
	return h ~= INVALID_HANDLE_VALUE and h or nil
end

--- Which handles a program gets: only its own. Without a list it gets all which are open, and a file that is downloaded
--- meanwhile cannot be renamed until the program has ended.
---@param handles ffi.cdata*[]
---@return ffi.cdata*? list # nil if there is nothing to hand over.
---@return ffi.cdata*? values # Has to live as long as the list.
local function makeHandleList(handles)
	local count, found = 0, ffi.new("HANDLE[3]")
	local flags = DwordBox()
	for _, handle in ipairs(handles) do
		local isKnown = false
		for index = 0, count - 1 do isKnown = isKnown or found[index] == handle end
		-- The streams of a program without a console are not open, or not for others.
		if not isKnown and kernel32.GetHandleInformation(handle, flags) ~= 0 then
			if bit.band(tonumber(flags[0]), HANDLE_FLAG_INHERIT) ~= 0 or kernel32.SetHandleInformation(handle, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT) ~= 0 then
				found[count] = handle
				count = count + 1
			end
		end
	end
	if count == 0 then return nil, nil end
	local size = ffi.new("size_t[1]")
	kernel32.InitializeProcThreadAttributeList(nil, 1, 0, size)
	local list = ffi.new("uint64_t[?]", math.ceil(tonumber(size[0]) / 8))
	if kernel32.InitializeProcThreadAttributeList(list, 1, 0, size) == 0 then return nil, nil end
	if kernel32.UpdateProcThreadAttribute(list, 0, HANDLE_LIST, found, count * ffi.sizeof("HANDLE"), nil, nil) == 0 then
		kernel32.DeleteProcThreadAttributeList(list)
		return nil, nil
	end
	return list, found
end

---@param overrides table<string, string>
local function buildEnvBlock(overrides)
	-- Start with current environment
	local env = {}
	local block = kernel32.GetEnvironmentStringsA()
	if block ~= nil then
		local i = 0
		while true do
			local s = ffi.string(block + i)
			if #s == 0 then break end
			local k, v = s:match("^([^=]+)=(.*)")
			if k then env[k:upper()] = { key = k, val = v } end
			i = i + #s + 1
		end
		kernel32.FreeEnvironmentStringsA(block)
	end
	-- Apply overrides
	for k, v in pairs(overrides) do env[k:upper()] = { key = k, val = v } end
	local buf = buffer.new()
	for _, entry in pairs(env) do buf:put(entry.key, "=", entry.val, "\0") end
	buf:put("\0")
	return buf:tostring()
end

---@param handle ffi.cdata*
---@param text string
---@return boolean isDone
function M.write(handle, text)
	local written = DwordBox()
	return kernel32.WriteFile(handle, text, #text, written, nil) ~= 0 and written[0] == #text
end

---@param handle ffi.cdata*
function M.close(handle) kernel32.CloseHandle(handle) end

---@param name string
---@param args string[]
---@param opts { cwd: string?, env: table<string,string>?, stdin: string?, keepsStdin: boolean?, stdout: "pipe"|"inherit"|"null"?, stderr: "pipe"|"inherit"|"null"?, unsafe: boolean? }?
---@return { handle: ffi.cdata*, pid: number, stdinHandle: ffi.cdata*?, stdoutHandle: ffi.cdata*?, stderrHandle: ffi.cdata*? }?, string?
function M.spawn(name, args, opts)
	opts             = opts or {}
	local stdoutMode = opts.stdout or "pipe"
	local stderrMode = opts.stderr or "pipe"
	local hasStdin   = opts.stdin ~= nil or opts.keepsStdin == true

	local extended   = StartupInfoExA()
	local si         = extended.StartupInfo
	si.cb            = StartupInfoExASize
	si.dwFlags       = STARTF_USESTDHANDLES

	local stdinR, stdinW, stdoutR, stdoutW, stderrR, stderrW
	local nullOut, nullErr

	if hasStdin then
		stdinR, stdinW = makePipe(true, false)
		if not stdinR then return nil, "CreatePipe failed" end
		si.hStdInput = stdinR
	else
		si.hStdInput = kernel32.GetStdHandle(STD_INPUT_HANDLE)
	end

	if stdoutMode == "pipe" then
		stdoutR, stdoutW = makePipe(false, true)
		if not stdoutR then return nil, "CreatePipe failed" end
		si.hStdOutput = stdoutW
	elseif stdoutMode == "null" then
		nullOut = nullHandle(true)
		si.hStdOutput = nullOut
	else
		si.hStdOutput = kernel32.GetStdHandle(STD_OUTPUT_HANDLE)
	end

	if stderrMode == "pipe" then
		stderrR, stderrW = makePipe(false, true)
		if not stderrR then return nil, "CreatePipe failed" end
		si.hStdError = stderrW
	elseif stderrMode == "null" then
		nullErr = nullHandle(true)
		si.hStdError = nullErr
	else
		si.hStdError = kernel32.GetStdHandle(STD_ERROR_HANDLE)
	end

	local cmdStr   = buildCmdLine(name, args, opts.unsafe)
	local cmdLine  = CharBuf(#cmdStr + 1, cmdStr)
	local envStr   = opts.env and buildEnvBlock(opts.env) or nil
	local envBlock = envStr and ffi.cast("void*", envStr) or nil
	local pi       = ProcessInformation()

	local list, values = makeHandleList({ si.hStdInput, si.hStdOutput, si.hStdError })
	extended.lpAttributeList = list
	local ok       = kernel32.CreateProcessA(
		nil, cmdLine, nil, nil, list and 1 or 0,
		CREATE_NO_WINDOW + EXTENDED_STARTUPINFO, envBlock, opts.cwd or nil, si, pi
	)
	if list then kernel32.DeleteProcThreadAttributeList(list) end
	values = nil

	if stdinR then kernel32.CloseHandle(stdinR) end
	if stdoutW then kernel32.CloseHandle(stdoutW) end
	if stderrW then kernel32.CloseHandle(stderrW) end
	if nullOut then kernel32.CloseHandle(nullOut) end
	if nullErr then kernel32.CloseHandle(nullErr) end

	if ok == 0 then return nil, "CreateProcess failed" end

	kernel32.CloseHandle(pi.hThread)

	if hasStdin then
		if opts.stdin then M.write(stdinW --[[@as ffi.cdata*]], opts.stdin) end
		if not opts.keepsStdin then kernel32.CloseHandle(stdinW) end
	end

	return {
		handle       = pi.hProcess,
		pid          = tonumber(pi.dwProcessId),
		stdinHandle  = opts.keepsStdin and stdinW or nil,
		stdoutHandle = stdoutR,
		stderrHandle = stderrR
	}
end

--- Read whatever output is currently available from a pipe handle into buf
--- without blocking. Returns "eof" once the writer has closed (the handle is
--- closed by this call); "open" while more data may still arrive.
---@param handle ffi.cdata*
---@param buf string.buffer
---@return "eof"|"open"
function M.readAvailable(handle, buf)
	while true do
		-- PeekNamedPipe never blocks: with a NULL buffer it just reports how
		-- many bytes are queued, and returns FALSE (ERROR_BROKEN_PIPE) once
		-- the writer closed and nothing is left.
		local avail = DwordBox()
		if kernel32.PeekNamedPipe(handle, nil, 0, nil, avail, nil) == 0 then
			kernel32.CloseHandle(handle)
			return "eof"
		end
		if avail[0] == 0 then return "open" end
		local n = math.min(avail[0], 65536)
		local chunk = CharBuf(n)
		local read = DwordBox()
		if kernel32.ReadFile(handle, chunk, n, read, nil) ~= 0 and read[0] > 0 then
			buf:put(ffi.string(chunk, read[0]))
		else
			kernel32.CloseHandle(handle)
			return "eof"
		end
	end
end

--- Wait up to ms for the process to exit. Returns true once it has (or the
--- handle is no longer valid, e.g. closed by a prior poll()).
---@param handle ffi.cdata*
---@param ms number
---@return boolean exited
function M.waitTimeout(handle, ms)
	-- WAIT_OBJECT_0 == 0; WAIT_TIMEOUT == 0x102; WAIT_FAILED == 0xFFFFFFFF
	return kernel32.WaitForSingleObject(handle, ms) == 0
end

---@param handle ffi.cdata*
---@return number?
function M.wait(handle)
	kernel32.WaitForSingleObject(handle, INFINITE)
	local code = DwordBox()
	kernel32.GetExitCodeProcess(handle, code)
	kernel32.CloseHandle(handle)
	return tonumber(code[0])
end

---@param handle ffi.cdata*
---@return number?
function M.poll(handle)
	local code = DwordBox()
	kernel32.GetExitCodeProcess(handle, code)
	if tonumber(code[0]) == STILL_ACTIVE then return nil end
	kernel32.CloseHandle(handle)
	return tonumber(code[0])
end

---@param handle ffi.cdata*
function M.kill(handle)
	kernel32.TerminateProcess(handle, 1)
end

return M
