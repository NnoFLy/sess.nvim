local log = require("sess.log")

return function(query_or_opts)
    if not pcall(require, "telescope") then
        log.error(
            "The Sess picker requires telescope.nvim; non-picker :Sess commands and the sidebar do not"
        )
        return false
    end
    local ok, picker = pcall(require, "telescope._extensions.sess.pickers")
    if not ok then
        log.error(
            "Could not load the Sess Telescope picker (requires telescope.nvim and plenary.nvim): "
                .. tostring(picker)
        )
        return false
    end
    local opts = type(query_or_opts) == "table" and query_or_opts
        or { default_text = query_or_opts }
    picker.sess(opts)
    return true
end
