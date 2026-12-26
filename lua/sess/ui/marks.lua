local log = require("sess.log")
local mark_rules = require("sess.mark")

local M = {}

local function session_api()
    return require("sess.api.session")
end

-- Command syntax requires @; Lua navigation and picker input may omit it.
function M.parse(value, require_prefix)
    if type(value) ~= "string" then
        return nil, "mark is required"
    end
    if value:sub(1, 1) == "@" then
        value = value:sub(2)
    elseif require_prefix then
        return nil, "mark must use @ followed by one lowercase ASCII letter or digit"
    end
    local valid, err = mark_rules.validate(value)
    return valid and value or nil, err
end

local function check_identity(api, session)
    local found, err, current = api.get(session)
    if not found then
        return false, err
    end
    if
        current.metadata.created_at ~= session.metadata.created_at
        or current.metadata.cwd ~= session.metadata.cwd
    then
        return false, "session changed: " .. session.metadata.name
    end
    return true
end

-- Confirmation belongs here, never in the prompt-free lifecycle.
function M.assign(target, mark, before_assign)
    local valid, validation_err = mark_rules.validate(mark)
    if not valid then
        return false, validation_err
    end
    local api = session_api()
    local resolved, resolve_err, destination, _, resolve_diagnostics = api.resolve(target)
    if not resolved then
        return false, resolve_err
    end
    local ok, err, entries, diagnostics = api.list_marks()
    if not ok then
        return false, err
    end
    local expected
    for _, entry in ipairs(entries) do
        if entry.mark == mark then
            local owner = entry.session and entry.session.metadata.name or (entry.id .. " (stale)")
            if
                vim.fn.confirm("Replace mark @" .. mark .. " on " .. owner .. "?", "&Yes\n&No", 2)
                ~= 1
            then
                return false, "mark cancelled"
            end
            expected = entry
            break
        end
    end
    -- Native UI owners may have closed while the replacement prompt ran.
    if before_assign and not before_assign() then
        return false, "mark cancelled"
    end
    if expected then
        local unchanged, identity_err = check_identity(api, destination)
        if not unchanged then
            return false, identity_err
        end
        if expected.session and expected.session.id ~= destination.id then
            unchanged, identity_err = check_identity(api, expected.session)
            if not unchanged then
                return false, identity_err
            end
        end
    end
    local assigned, assign_err, item, result_diagnostics = api.set_mark(
        destination,
        mark,
        { replace = expected ~= nil, expected_id = expected and expected.id }
    )
    if assigned then
        vim.list_extend(result_diagnostics, resolve_diagnostics or {})
        vim.list_extend(result_diagnostics, diagnostics or {})
    end
    return assigned, assign_err, item, result_diagnostics
end

function M.report(ok, err, diagnostics)
    if ok then
        log.diagnostics(diagnostics)
    elseif err == "mark cancelled" then
        log.info("Mark cancelled")
    else
        log.error(err)
    end
    return ok
end

function M.map_keys(keymaps)
    local mapped = {}
    for _, mapping in ipairs(vim.api.nvim_get_keymap("n")) do
        mapped[mapping.lhsraw] = true
        if mapping.lhsrawalt then
            mapped[mapping.lhsrawalt] = true
        end
    end
    -- Map whole chords so we don't open a popup or consume an arbitrary next key.
    local function map_chords(prefix, description, action)
        for mark in ("abcdefghijklmnopqrstuvwxyz0123456789"):gmatch(".") do
            local lhs = prefix .. mark
            local key = vim.keycode(lhs)
            if not mapped[key] then
                vim.keymap.set("n", lhs, function()
                    action(mark)
                end, { desc = "Sess: " .. description .. " @" .. mark })
                mapped[key] = true
            end
        end
    end
    map_chords(keymaps.prefix, "jump to mark", function(mark)
        local ok, err, _, diagnostics = session_api()._jump_mark(mark)
        M.report(ok, err, diagnostics)
    end)
    map_chords(keymaps.set_prefix, "set mark", function(mark)
        local ok, err, _, diagnostics = M.assign(nil, mark)
        if M.report(ok, err, diagnostics) then
            log.info("Set mark @" .. mark)
        end
    end)
end

return M
