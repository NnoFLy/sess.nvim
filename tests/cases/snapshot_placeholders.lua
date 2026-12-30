fixture.setup()
local api = vim.api
local snapshot = require("sess.snapshot")

for _, kind in ipairs({ "empty", "terminal" }) do
    local record = {
        version = 1,
        cwd = fixture.root,
        selected = 1,
        buffers = {
            { kind = kind, listed = false, id = kind == "terminal" and string.rep("a", 32) or nil },
        },
        tabs = {
            {
                selected = 1,
                layout = { "leaf", 1 },
                windows = { { buffer = 1, view = vim.fn.winsaveview() } },
            },
        },
    }
    assert(snapshot.validate(record))
    local function placeholder()
        local scratch = {}
        local view = snapshot.materialize(record, "owner", scratch)
        return view.tabs[1].windows[1].buf, scratch
    end

    local function check_preserved(change)
        local buf, scratch = placeholder()
        change(buf)
        local diagnostics = {}
        snapshot.discard_unused_scratch(scratch, diagnostics)
        assert(api.nvim_buf_is_valid(buf), "discarded a protected " .. kind .. " placeholder")
        fixture.equal({}, diagnostics)
    end

    local untouched, scratch = placeholder()
    local diagnostics = {}
    snapshot.discard_unused_scratch(scratch, diagnostics)
    assert(not api.nvim_buf_is_valid(untouched), "left an untouched " .. kind .. " placeholder")
    snapshot.discard_unused_scratch(scratch, diagnostics) -- already gone
    fixture.equal({}, diagnostics)

    check_preserved(function(buf)
        local tick = api.nvim_buf_get_changedtick(buf)
        api.nvim_buf_call(buf, function()
            api.nvim_buf_set_lines(buf, 0, -1, false, { "then undone" })
            vim.cmd.undo({ mods = { silent = true } })
        end)
        fixture.equal({ "" }, api.nvim_buf_get_lines(buf, 0, -1, false))
        fixture.equal(false, vim.bo[buf].modified)
        assert(api.nvim_buf_get_changedtick(buf) > tick)
    end)
    check_preserved(function(buf)
        api.nvim_buf_set_name(buf, fixture.root .. "/repurposed-" .. kind)
    end)
    check_preserved(function(buf)
        vim.bo[buf].bufhidden = kind == "terminal" and "" or "hide"
    end)
    check_preserved(function(buf)
        vim.bo[buf].buftype = kind == "terminal" and "" or "nofile"
    end)
    check_preserved(function(buf)
        vim.bo[buf].filetype = "text"
    end)
    if kind == "empty" then
        check_preserved(function(buf)
            vim.bo[buf].modified = true
        end)
    end
    check_preserved(function(buf)
        api.nvim_buf_set_lines(buf, 0, -1, false, { "keep this content" })
        vim.bo[buf].modified = false
    end)
    check_preserved(function(buf)
        vim.bo[buf].buflisted = true
    end)
    local original = api.nvim_get_current_buf()
    check_preserved(function(buf)
        api.nvim_set_current_buf(buf)
    end)
    api.nvim_set_current_buf(original)

    local refused, failed_scratch = placeholder()
    local delete = api.nvim_buf_delete
    api.nvim_buf_delete = function(buf, opts)
        if buf == refused then
            fixture.equal({}, opts)
            error("injected snapshot placeholder deletion failure", 0)
        end
        return delete(buf, opts)
    end
    diagnostics = {}
    local ok, err = pcall(snapshot.discard_unused_scratch, failed_scratch, diagnostics)
    api.nvim_buf_delete = delete
    assert(ok, err)
    assert(api.nvim_buf_is_valid(refused))
    fixture.equal({
        "failed to remove temporary snapshot buffer: injected snapshot placeholder deletion failure",
    }, diagnostics)
end
