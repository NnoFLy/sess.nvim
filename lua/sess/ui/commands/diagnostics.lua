return function()
    local entries = require("sess.log").recent_diagnostics()
    local lines = { "Sess diagnostics (most recent first)", "" }
    if #entries == 0 then
        lines[#lines + 1] = "No diagnostics recorded."
    else
        for _, entry in ipairs(entries) do
            vim.list_extend(lines, vim.split("- " .. entry, "\n", { plain = true }))
        end
    end

    local buf = vim.api.nvim_create_buf(false, true)
    vim.b[buf].sess_transient_ui = true
    vim.bo[buf].bufhidden = "wipe"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_open_win(buf, true, { split = "below" })
end
