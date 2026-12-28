--[[
Unit tests, run with the LuaJIT that comes with KOReader:

    cd <KOReader folder>          # the one with reader.lua and luajit
    ./luajit <plugin folder>/spec/run.lua [name…]

Each spec/<name>_spec.lua returns a table of test name -> function(t).
]]

local here = arg[0]:match("^(.*)/[^/]*$") or "."
local plugin = here .. "/.."
require("setupkoenv")
package.path = plugin .. "/?.lua;" .. package.path

-- The tested modules never draw anything: stand-ins for KOReader's UI.
for _, name in ipairs({ "ui/widget/confirmbox", "ui/widget/infomessage", "ui/network/manager", "ui/widget/notification",
                        "ui/trapper", "ui/uimanager", "ui/renderimage", "device" }) do
    package.preload[name] = function() return {} end
end
local quiet = function() end
package.preload["logger"] = function() return { info = quiet, warn = quiet, err = quiet, dbg = quiet } end
package.preload["gettext"] = function() return function(s) return s end end
local tmp = os.tmpname()
os.remove(tmp)
package.preload["datastorage"] = function()
    return { getDataDir = function() return tmp end, getSettingsDir = function() return tmp end }
end
os.execute("mkdir -p '" .. tmp .. "'")

local function show(v)
    if type(v) ~= "table" then return string.format("%q", tostring(v)) end
    local p = {}
    for k, x in pairs(v) do p[#p + 1] = tostring(k) .. "=" .. show(x) end
    table.sort(p)
    return "{" .. table.concat(p, ", ") .. "}"
end

local t = { tmp = tmp }
function t.eq(got, want, what)
    if show(got) ~= show(want) then error((what and what .. ": " or "") .. "expected " .. show(want) .. ", got " .. show(got), 2) end
end
function t.has(s, part) if not tostring(s):find(part, 1, true) then error("missing " .. show(part) .. " in " .. show(s), 2) end end
function t.lacks(s, part) if tostring(s):find(part, 1, true) then error("unexpected " .. show(part) .. " in " .. show(s), 2) end end

--- Errors unless s is well-formed XML (tags balanced, attributes quoted).
function t.xml(s, what)
    local stack = {}
    local body = s:gsub("<%?.-%?>", ""):gsub("<!DOCTYPE[^>]*>", "")
    local pos = 1
    while true do
        local a, b, slash, name, rest = body:find("<(/?)([%a][%w:%-]*)(.-)>", pos)
        local text = body:sub(pos, (a or #body + 1) - 1)
        if text:find("[<>]") then error((what or "") .. " stray < or >: " .. text:sub(1, 120), 2) end
        if text:gsub("&#?%w+;", ""):find("&") then error((what or "") .. " bare &: " .. text:sub(1, 120), 2) end
        if not a then break end
        if slash == "/" then
            local open = table.remove(stack)
            if open ~= name then error((what or "") .. " </" .. name .. "> closes <" .. tostring(open) .. "> near " .. body:sub(math.max(1, a - 150), b), 2) end
        else
            local left = rest:gsub('%s[%w:%-_]+="[^"<]*"', ""):gsub("%s*/?%s*$", "")
            if left ~= "" then error((what or "") .. " bad attributes: <" .. name .. rest .. ">", 2) end
            if rest:sub(-1) ~= "/" then stack[#stack + 1] = name end
        end
        pos = b + 1
    end
    if #stack > 0 then error((what or "") .. " not closed: " .. table.concat(stack, " "), 2) end
end

local names = { unpack(arg) }
if #names == 0 then names = { "html", "epub", "journal", "sync", "library" } end
local failed, passed = 0, 0
for _, name in ipairs(names) do
    local tests = dofile(here .. "/" .. name .. "_spec.lua")
    local order = {}
    for k in pairs(tests) do order[#order + 1] = k end
    table.sort(order)
    for _, k in ipairs(order) do
        local ok, err = xpcall(function() tests[k](t) end, function(e) return tostring(e) end)
        if ok then passed = passed + 1 else
            failed = failed + 1
            print("FAIL " .. name .. ": " .. k .. "\n     " .. err)
        end
    end
end
os.execute("rm -r '" .. tmp .. "'")
print(string.format("%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
