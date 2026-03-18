-- myprofiler.lua  -- a wrapper around the Pepperfish Profiler, DFHack hack/lua/profiler.lua
--@module = no
--use: include this using `local myprofiler = dfhack.script_environment("myprofiler")`
-- then either `myprofiler.profile( function, args... )
-- or `myprofiler.start()`, run code, `myprofiler.stop()`
--
-- followed by `myprofiler.generate(dfhack.current_script_name(), "suffix_to_append")`
-- \s*--\s*\d+(\s\s\d+\.\d{3}s(\s\(self\s\d+\.\d{3}s\))?(\s\[anon\schild\s\d+\.\d{3}s\])?(\s\[child\s\d+\.\d{3}s\])?)?$

local SECONDS = 0.002
local HIT_COUNT = 25

if profiler then profiler:stop(); end
---@diagnostic disable-next-line: undefined-field
profiler = require("profiler").newProfiler("time", 250)

function start()
    profiler:start()
end

function stop()
    profiler:stop()
end

function profile(...)
    start()
    local rets = { dfhack.pcall(...) }
    stop()
    local ok = table.remove(rets, 1)
    if not ok then
        local err = table.remove(rets, 1)
        dfhack.printerr(err)
    end
    return table.unpack(rets)
end


-- these have to be global because profiler:lua_report() returns code that treats them as global.
--   that could probably be worked around by copying _ENV and massaging it, but this is easier.
funcnames, functimes, children, childcounts, childtimes = {}, {}, {}, {}, {}


---@param scriptname string
---@param suffix string?
function generate(scriptname, suffix)
    assert(type(scriptname) == "string")
    suffix = type(suffix) == "string" and suffix ~= "" and suffix or "--"

    scriptname = dfhack.findScript(scriptname)
    assert(type(scriptname) == "string" and scriptname ~= "")
    local outname = scriptname:match('^(.-)%.lua$') .. suffix
    assert(outname)

    local prof
    do  -- this is kind of shit.
        local prof_filename = outname .. ".profile.txt"
        --print("prof_filename is", prof_filename)
        local prof_file, err = io.open( prof_filename, "w+" )
        if not prof_file then dfhack.printerr("!!> prof_file", err); return; end
        profiler:report( prof_file )
        prof_file:close()
        local prof_file, err = io.open( prof_filename, "r" )
        if not prof_file then dfhack.printerr("!!< prof_file", err); return; end
        prof = prof_file:read("a")
        prof_file:close()
        prof = prof:split('\n')
    end

    local lprof
    do
        local lprof_filename = outname .. ".lprofile.txt"
        local lprof_file, err = io.open( lprof_filename, 'w+' )
        if not lprof_file then dfhack.printerr("!!> lua_lprofile", err); return; end
        profiler:lua_report( lprof_file )
        lprof_file:close()
        local lprof_file, err = io.open( lprof_filename, 'r')
        if not lprof_file then dfhack.printerr("!!< lua_lprofile", err); return; end
        lprof = lprof_file:read("a")
        lprof_file:close()
        -- prof = prof:split('\n')  -- no, we want to digest it as one string.
    end

    local this
    do
        local thisfilename = scriptname
        local thisfile, err = io.open( thisfilename, 'r')
        if not thisfile then dfhack.printerr("!! this", err); return; end
        this = thisfile:read('a')
        thisfile:close()
        this = this:split('\n')
    end
    --print('#this', #this)
    --print('#prof', #prof)
    --print('#lprof', #lprof:split('\n'))

    this[1] = 'do dfhack.printerr("\aattempt to run a profiled script!"); return; end; ' .. this[1]

    local funclines = {}
    do
        local function pad(s,n) return s .. string.rep(' ', n - #s); end
        --local funcnames, functimes, children, childcounts, childtimes     -- they need to be global I guess.
        local lprof_code, err = load(lprof, "lprof_code", nil, _ENV)
        if not lprof_code then print("!! load lprof_code",err); return; end
        lprof_code()
        --print("lprof_code>", funcnames, functimes, children, childcounts, childtimes)
        --print("lprof_code#", #funcnames, #functimes, #children, #childcounts, #childtimes)
        --print('---');printall(funcnames)
        --print('---');printall_recurse(functimes)
        --for _,t in ipairs({funcnames, functimes, children, childcounts, childtimes})do print('---'); printall(t);end

        for i,_ in ipairs(funcnames) do
            local funcline = funcnames[i]:match("/building%.lua:(%d+)$")
            if not funcline then goto continue; end
            funcline = math.tointeger(funcline) + 0
            ---@cast funcline -?
            if funcline == 0 or funcline > #this then goto continue; end
            --print(i, funcline, type(funcline), math.type(funcline))
            table.insert(funclines, funcline)
            local tot, achild, nchild, count = tonumber(functimes[i].tot), tonumber(functimes[i].achild),
                    tonumber(functimes[i].nchild), tonumber(functimes[i].count)
            --print('$', tot, achild, nchild, count)
            if tot < SECONDS then goto continue; end
            local tot2 = tot - nchild
            local s
            if tot - tot2 > 0.000001 then
                s = string.format(" --%4d  %0.3fs (self %0.3fs)", count, tot, tot2)
            else
                s = string.format(" --%4d  %0.3fs", count, tot)
            end
            if achild > 0.000001 then
                s = string.format("%s [anon child %0.3fs]", s, achild)
            end
            if nchild > 0.000001 then
                s = string.format("%s [child %0.3fs]", s, nchild)
            end
            --print(funcline, this[funcline], s)
            this[funcline] = pad(this[funcline], 90) .. s
            ::continue::
        end
    end

    do
        local function pad(s,n) return s .. string.rep(' ', n - #s); end
        for i,r in ipairs(prof) do
            local count, line = r:match('^%s*(%d+) sampled in line (%d+)$')
            if count and line then
                count = math.tointeger(count); assert(count)
                line = math.tointeger(line); assert(line)
                if count < HIT_COUNT then goto continue; end
                this[line] = string.format("%s --%4d", pad(this[line], 90), count)
            elseif false then
                -- other line processing here
            else
                --print("ignoring", r)
                goto continue
            end
            ::continue::
        end
    end

    do
        local this = table.concat(this, '\n')
        local thefilename = outname .. ".lua"
        assert(thefilename ~= scriptname)
        local thefile, err = io.open( thefilename, 'w+')
        if not thefile then dfhack.printerr("!!> applied", err); return; end
        thefile:write(this)
        thefile:close()
    end
end

