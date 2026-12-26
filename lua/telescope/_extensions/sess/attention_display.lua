local clock = require("sess.ui.attention_clock")
local api = vim.api
local empty_ns = api.nvim_create_namespace("sess_telescope_attention_empty")
local matching_ns = api.nvim_create_namespace("telescope_matching")

local M = {}

function M.attach(picker, alive)
    local unsubscribe
    local function stop()
        if unsubscribe then
            unsubscribe()
            unsubscribe = nil
        end
    end

    local function picker_visible()
        local win = picker.results_win
        return alive()
            and type(win) == "number"
            and api.nvim_win_is_valid(win)
            and api.nvim_win_get_tabpage(win) == api.nvim_get_current_tabpage()
    end

    local function redraw(now)
        local finder, manager = picker.finder, picker.manager
        if not (picker_visible() and finder and finder._sess_attention_render and manager) then
            return false
        end
        if not (picker.entry_adder and picker.get_index and manager.get_entry) then
            return false
        end
        finder._sess_attention_render(now)
        local visible = false
        local buf, win = picker.results_bufnr, picker.results_win
        local first, last = vim.fn.line("w0", win) - 1, vim.fn.line("w$", win) - 1
        for row = 0, api.nvim_buf_line_count(buf) - 1 do
            local index = picker:get_index(row)
            local entry = manager:get_entry(index)
            if entry then
                local age, previous = finder._sess_attention_age(entry)
                visible = visible or (age ~= nil and row >= first and row <= last)
                if age ~= previous then
                    api.nvim_buf_clear_namespace(buf, matching_ns, row, row + 1)
                    picker:entry_adder(index, entry, nil, false)
                end
            end
        end
        if picker._sess_attention_preview then
            visible = picker._sess_attention_preview(now) or visible
        end
        return visible
    end

    local function tick(now)
        if not redraw(now) then
            stop()
        end
    end

    local function update()
        if not picker_visible() then
            stop()
            return
        end
        local buf = picker.results_bufnr
        if buf and api.nvim_buf_is_valid(buf) then
            api.nvim_buf_clear_namespace(buf, empty_ns, 0, -1)
            if picker.finder and picker.finder._sess_attention_empty then
                api.nvim_buf_set_extmark(buf, empty_ns, picker:get_reset_row(), 0, {
                    virt_text = { { "No agents need attention", "Comment" } },
                    virt_text_pos = "overlay",
                })
            end
        end
        if redraw(clock.now()) then
            unsubscribe = unsubscribe or clock.subscribe(tick)
        else
            stop()
        end
    end

    return update, stop
end

return M
