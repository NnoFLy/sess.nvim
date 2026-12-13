local M = {}

-- OSC 7501 uses the same bounded token syntax for app names and dialog path segments.
function M.valid(value)
    return type(value) == "string" and #value <= 32 and value:match("^[A-Za-z0-9_.+-]+$") ~= nil
end

return M
