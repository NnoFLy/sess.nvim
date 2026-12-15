local resume = require("sess.api.resume")
local log = require("sess.log")

local M = {}

function M.switch(directory)
    local ok, err, _, diagnostics = resume.switch(directory)
    log.diagnostics(diagnostics)
    if not ok then
        log.error(err)
    end
    return ok
end

function M.pick()
    if not pcall(require, "telescope") then
        log.error("Install telescope.nvim for :Sess ws: or use :Sess workspace {dir}")
        return false
    end

    local ok, err, anchors, diagnostics = resume.list()
    log.diagnostics(diagnostics)
    if not ok then
        log.error(err)
        return false
    end
    if #anchors == 0 then
        log.info("No saved workspaces; use :Sess workspace {dir} to open one")
        return true
    end

    local actions = require("telescope.actions")
    local action_state = require("telescope.actions.state")
    require("telescope.pickers")
        .new({}, {
            prompt_title = "Sess Workspaces",
            finder = require("telescope.finders").new_table({
                results = anchors,
                entry_maker = function(anchor)
                    local label = vim.fn.fnamemodify(anchor, ":~")
                    return { value = anchor, display = label, ordinal = label }
                end,
            }),
            sorter = require("telescope.config").values.generic_sorter({}),
            attach_mappings = function(prompt)
                actions.select_default:replace(function()
                    local entry = action_state.get_selected_entry()
                    if entry then
                        actions.close(prompt)
                        M.switch(entry.value)
                    end
                end)
                return true
            end,
        })
        :find()
    return true
end

return M
