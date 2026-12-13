local actions = require("telescope.actions")
local action_state = require("telescope.actions.state")
local finders = require("telescope.finders")
local pickers = require("telescope.pickers")
local conf = require("telescope.config").values

return function(items, prompt, format, open, stop_and_remove)
    local opts = {}
    pickers
        .new(opts, {
            prompt_title = prompt,
            finder = finders.new_table({
                results = items,
                entry_maker = function(item)
                    local label = format(item)
                    return { value = item, display = label, ordinal = label }
                end,
            }),
            sorter = conf.generic_sorter(opts),
            attach_mappings = function(prompt_bufnr, map)
                actions.select_default:replace(function()
                    local entry = action_state.get_selected_entry()
                    actions.close(prompt_bufnr)
                    if entry then
                        open(entry.value)
                    end
                end)
                if stop_and_remove then
                    map({ "i", "n" }, "<C-d>", function()
                        local entry = action_state.get_selected_entry()
                        if entry and entry.value.kind == "persistent" then
                            actions.close(prompt_bufnr)
                            stop_and_remove(entry.value)
                        end
                    end)
                end
                return true
            end,
        })
        :find()
end
