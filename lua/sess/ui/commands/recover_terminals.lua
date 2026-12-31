local terminal = require("sess.api.terminal")
local log = require("sess.log")
local confirm_entries = require("sess.ui.confirm_entries")

local function confirm(candidates)
    local entries = vim.tbl_map(function(record)
        return ("%s (%s) — %s"):format(
            vim.fn.strtrans(record.program or "Terminal"),
            vim.fn.strtrans(record.id),
            vim.fn.strtrans(record.cwd)
        )
    end, candidates)
    return confirm_entries(
        "Adopt these pre-upgrade terminal records and attempt reboot restoration now?",
        ("Terminal recovery records: %d"):format(#entries),
        entries,
        "&Recover\n&Cancel",
        2
    ) == 1
end

return function()
    local ok, err, count, diagnostics = terminal.recover(confirm)
    log.diagnostics(diagnostics)
    if not ok then
        log.error(err)
    elseif count > 0 then
        log.info(("Adopted %d terminal recovery record(s)"):format(count))
    end
    return ok
end
