if vim.fn.executable("tmux") ~= 1 or not vim.uv.getuid then
    return
end
fixture.setup()
local tmux = require("sess.terminal.tmux")
local original_system = vim.system
local cwd = fixture.directory("directory with | spaces")
local launch = fixture.directory("launch")
local marker = launch .. "/ready"
local function query(expected)
    local done, path
    tmux.directory_async(expected, function(result)
        done, path = true, result
    end)
    assert(vim.wait(1000, function()
        return done
    end))
    return path
end
local ok, failure = xpcall(function()
    local _, err = tmux.create(
        "owner",
        launch,
        "/bin/sh",
        "cd "
            .. vim.fn.shellescape(cwd)
            .. " && touch "
            .. vim.fn.shellescape(marker)
            .. "; exec sleep 60"
    )
    assert(not err, err)
    assert(vim.wait(1000, function()
        return vim.uv.fs_stat(marker)
    end))
    local expected = assert(tmux.discover("owner"))[1]
    local valid_stdout
    vim.system = function(args, options, done)
        assert(
            type(done) == "function",
            "the directory query must never block on a tmux subprocess"
        )
        fixture.equal("list-panes", args[6])
        fixture.equal("#{==:#{pane_id}," .. expected.pane .. "}", args[11])
        fixture.equal(3000, options.timeout)
        return original_system(args, options, function(result)
            valid_stdout = result.stdout
            done(result)
        end)
    end
    fixture.equal(cwd, query(expected))
    fixture.equal(launch, expected.start_cwd)
    fixture.equal(nil, expected.cwd)

    local canned
    vim.system = function(_, _, done)
        assert(type(done) == "function")
        done(canned)
        return { kill = function() end }
    end
    local header = assert(valid_stdout:match("^([^\n]+\n[^\n]*\n)"))
    local fields = vim.split(assert(header:match("^[^\n]+")), "|", { plain = true })
    fields[8] = tostring(expected.pid + 1)
    local replaced = table.concat(fields, "|") .. "\nreplacement\n" .. cwd .. "\n"
    fields[9], fields[12] = "1", "1"
    local exited = table.concat(fields, "|") .. "\nexited\n" .. cwd .. "\n"
    for _, result in ipairs({
        { code = 124, stdout = valid_stdout },
        { code = 1, stderr = "failed", stdout = valid_stdout },
        { code = 0, stdout = "" },
        { code = 0, stdout = header .. "\n" },
        { code = 0, stdout = header .. "relative\n" },
        { code = 0, stdout = replaced },
        { code = 0, stdout = exited },
    }) do
        canned = result
        fixture.equal(nil, query(expected))
    end
end, debug.traceback)
vim.system = original_system
vim.system({ "tmux", "-L", "default", "kill-server" }):wait(1000)
assert(ok, failure)
