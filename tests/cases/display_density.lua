fixture.setup()

package.loaded["telescope.actions"] = { close = function() end }
package.loaded["telescope.actions.state"] = {}
package.loaded["telescope.finders"] = {
    new_table = function(options)
        return options
    end,
}
package.loaded["telescope.config"] = {
    values = { generic_sorter = function() end },
}

local config = require("telescope._extensions.sess.config")
local layout = require("telescope._extensions.sess.layout")
local finders = require("telescope._extensions.sess.finders")

assert(not pcall(config.setup, { display = { mode = "wide" } }))
assert(not pcall(config.setup, { display = { compact_width = 0 } }))
assert(not pcall(config.setup, { display = { icons = "yes" } }))
assert(not pcall(config.setup, { display = { ascii_fallback = "yes" } }))
assert(not pcall(config.setup, { display = { toggle_key = 1 } }))
assert(not pcall(config.setup, { display = { toggle_key = "" } }))
assert(layout.display_mode({ mode = "auto", compact_width = 100 }, 99) == "compact")
assert(layout.display_mode({ mode = "auto", compact_width = 100 }, 100) == "detailed")
vim.cmd("vnew")
local results_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_width(results_win, 37)
assert(layout.result_width({ results_win = results_win }) == 37)
vim.api.nvim_win_close(results_win, true)

local session = {
    id = "density",
    metadata = {
        name = "density-session",
        cwd = "/projects/density",
        pinned = true,
    },
}
local compact = finders.format_session_display(session, {
    mark = "@d",
    display = {
        mode = "compact",
        available_width = 80,
        path_style = "full",
        highlights = {},
    },
})
assert(compact:find("density%-session"))
assert(compact:find("/projects/density", 1, true))
assert(compact:find("@d", 1, true))
assert(compact:find("★", 1, true))

local home_session = vim.deepcopy(session)
home_session.metadata.cwd = vim.fs.joinpath(vim.uv.os_homedir(), "density")
fixture.equal("short", config.values.display.path_style)
local shortened =
    finders.format_session_display(home_session, { display = { available_width = 120 } })
assert(shortened:find("~/density", 1, true))
local full = finders.format_session_display(home_session, {
    display = { available_width = 120, path_style = "full" },
})
assert(full:find(home_session.metadata.cwd, 1, true))

local detailed = finders.format_session_display(session, {
    display = {
        mode = "detailed",
        available_width = 80,
        path_style = "full",
        highlights = {},
    },
})
assert(detailed:find("★", 1, true))

local ascii = finders.format_session_display(session, {
    display = {
        mode = "compact",
        icons = false,
        available_width = 80,
        path_style = "full",
        highlights = {},
    },
})
assert(not ascii:find("★", 1, true))
assert(ascii:find(".", 1, true))
