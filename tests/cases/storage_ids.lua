local storage = require("sess.storage")

-- The public ID guard must reject invalid input before initialization or I/O.
local function check_invalid_ids()
    for _, case in ipairs({
        { error = "session id must be a string" },
        { id = false, error = "session id must be a string" },
        { id = 1, error = "session id must be a string" },
        { id = "", error = "session id cannot be empty" },
        { id = "../outside", error = "invalid session id: ../outside" },
        { id = "nul\0id", error = "invalid session id: nul\0id" },
    }) do
        for _, name in ipairs({ "exists", "create", "read_metadata" }) do
            local result, err = storage[name](case.id)
            if name == "read_metadata" then
                fixture.equal(nil, result)
            else
                fixture.equal(false, result)
            end
            fixture.equal(case.error, err)
        end
    end
end

check_invalid_ids()
fixture.setup()
local sessions = vim.fn.readdir(fixture.root .. "/store/sessions")
check_invalid_ids()
fixture.equal(sessions, vim.fn.readdir(fixture.root .. "/store/sessions"))
assert(storage.create("valid_ID-1"))
fixture.equal(true, storage.exists("valid_ID-1"))
local metadata, err = storage.read_metadata("valid_ID-1")
fixture.equal(nil, metadata)
assert(type(err) == "string" and err ~= "")
