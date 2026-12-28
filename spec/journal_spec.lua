local Worker = require("substack_worker")
local function write(path, s) local fh = assert(io.open(path, "wb")) fh:write(s) fh:close() end
local A, B = Worker.pack({ t = "a", s = "line\nbreak \0 é" }), Worker.pack({ t = "b", list = { 1, 2 } })

return {
    ["reads records in order"] = function(t)
        local p = t.tmp .. "/j1" write(p, A .. B)
        local r, pos = Worker.readJournal(p, 0)
        t.eq(r, { { t = "a", s = "line\nbreak \0 é" }, { t = "b", list = { 1, 2 } } }) t.eq(pos, #A + #B)
        t.eq({ Worker.readJournal(p, pos) }, { {}, pos })
    end,
    ["waits for a half-written record, at every cut"] = function(t)
        local p = t.tmp .. "/j2"
        for cut = 0, #B - 1 do
            write(p, A .. B:sub(1, cut))
            local r, pos = Worker.readJournal(p, 0)
            t.eq(#r, 1, "cut " .. cut) t.eq(pos, #A)
            write(p, A .. B) t.eq((Worker.readJournal(p, pos)), { { t = "b", list = { 1, 2 } } })
        end
    end,
    ["recovery survives a bad record handler and removes the file"] = function(t)
        local p = t.tmp .. "/j3" write(p, A .. B .. Worker.pack({ t = "end" }) .. "0000")
        local seen = {}
        Worker.recover(p, function(r) seen[#seen + 1] = r.t if r.t == "a" then error("x") end end)
        t.eq(seen, { "a", "b" }) t.eq(io.open(p), nil)
    end,
    ["missing file"] = function(t) t.eq({ Worker.readJournal(t.tmp .. "/none", 0) }, { {}, 0 }) end,
}
