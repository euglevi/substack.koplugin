--[[
Runs a job in a separate process, so KOReader stays usable meanwhile.

The job can't touch the screen or KOReader's settings: it only downloads and
writes files, and reports what it did by appending records to a journal file.
KOReader reads the journal about once a second and applies the records. If
KOReader is closed (or killed by Android) halfway, the journal is still there
and gets applied at the next start.

Journal format: 8 hex digits (length), the record (string.buffer), a newline.
The length makes a half-written last record easy to recognise.
]]

local ffi = require("ffi")
local ffiutil = require("ffi/util")
local logger = require("logger")
local buffer = require("string.buffer")

pcall(ffi.cdef, "int getppid(void);")
pcall(ffi.cdef, "void _exit(int);")

local Worker = {}
Worker.__index = Worker

---------------------------------------------------------------------------
-- Journal
---------------------------------------------------------------------------

function Worker.pack(record)
    local data = buffer.encode(record)
    return string.format("%08x", #data) .. data .. "\n"
end

--- Reads complete records from byte offset `pos` (0-based).
-- Returns the records and the offset of the first byte not consumed.
function Worker.readJournal(path, pos)
    pos = pos or 0
    local out = {}
    local fh = io.open(path, "rb")
    if not fh then return out, pos end
    fh:seek("set", pos)
    local s = fh:read("*a") or ""
    fh:close()
    local i = 1
    while true do
        local len = tonumber(s:sub(i, i + 7), 16)
        if not len or i + 8 + len > #s then break end -- incomplete: wait for the rest
        if s:sub(i + 8 + len, i + 8 + len) ~= "\n" then
            logger.warn("Substack: damaged journal record in", path)
            break
        end
        local ok, record = pcall(buffer.decode, s:sub(i + 8, i + 7 + len))
        if ok and type(record) == "table" then out[#out + 1] = record end
        i = i + 9 + len
    end
    return out, pos + i - 1
end

---------------------------------------------------------------------------
-- Running
---------------------------------------------------------------------------

--- opts: {
--   journal = file path,
--   task = function(emit): the work; runs in the other process,
--   on_record = function(record), on_done = function(completed),
--   scheduler = UIManager-like { scheduleIn, unschedule }, interval = seconds }
-- Returns a handle with :stop(), or nil, err if no process could be started.
function Worker.start(opts)
    local self = setmetatable(opts, Worker)
    self.pos, self.interval = 0, opts.interval or 1
    os.remove(self.journal)
    local fh, err = io.open(self.journal, "wb")
    if not fh then return nil, err end
    fh:close()

    local pid, ferr = ffiutil.runInSubProcess(function()
        local out = io.open(self.journal, "ab")
        if not out then return end
        local parent = ffi.C.getppid()
        local function emit(record)
            -- KOReader is gone: nobody will read this, so stop using the network.
            if ffi.C.getppid() ~= parent then out:close() ffi.C._exit(0) end
            local ok, data = pcall(Worker.pack, record)
            if ok then
                out:write(data)
                out:flush()
            else
                logger.warn("Substack: record not written", record.t, data)
            end
            return true
        end
        local ok, terr = xpcall(self.task, debug.traceback, emit)
        if not ok then
            logger.warn("Substack: background job failed", terr)
            emit({ t = "error", err = tostring(terr) })
        end
        emit({ t = "end", ok = ok })
        out:close()
    end)
    if not pid then
        os.remove(self.journal)
        return nil, ferr
    end
    self.pid = pid
    self.poll_fn = function() self:poll() end
    self.scheduler:scheduleIn(math.min(self.interval, 0.5), self.poll_fn)
    return self
end

function Worker:drain()
    local records
    records, self.pos = Worker.readJournal(self.journal, self.pos)
    for _i, r in ipairs(records) do
        if r.t == "end" then
            self.completed = r.ok
        else
            local ok, err = xpcall(self.on_record, debug.traceback, r)
            if not ok then logger.warn("Substack: could not apply", r.t, err) end
        end
    end
end

function Worker:finish()
    self.finished = true
    os.remove(self.journal)
    if self.on_done then self.on_done(self.completed and true or false) end
end

function Worker:poll()
    if self.finished then return end
    -- Ask first, read second: anything written before it exited is then in the file.
    local exited = ffiutil.isSubProcessDone(self.pid)
    self:drain()
    if exited then
        self:finish()
    else
        self.scheduler:scheduleIn(self.interval, self.poll_fn)
    end
end

--- Stops the job now, keeping everything it had finished.
function Worker:stop()
    if self.finished then return end
    self.scheduler:unschedule(self.poll_fn)
    ffiutil.terminateSubProcess(self.pid)
    -- Reap it when it's gone, so no zombie is left behind.
    local pid, scheduler, collect = self.pid, self.scheduler, nil
    collect = function()
        if not ffiutil.isSubProcessDone(pid) then scheduler:scheduleIn(1, collect) end
    end
    scheduler:scheduleIn(0.5, collect)
    self:drain()
    self.stopped = true
    self:finish()
end

--- Applies what an interrupted run left behind. Returns the number of records.
function Worker.recover(journal, on_record)
    local records = Worker.readJournal(journal, 0)
    for _i, r in ipairs(records) do
        if r.t ~= "end" then
            local ok, err = pcall(on_record, r)
            if not ok then logger.warn("Substack: could not recover", r.t, err) end
        end
    end
    os.remove(journal)
    return #records
end

return Worker
