local log = require("sess.log")

return function(query)
    if not pcall(require, "telescope") then
        log.error(
            "The Sess picker requires telescope.nvim; direct :Sess commands and the sidebar do not"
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
    picker.sess({ default_text = query })
    return true
end
