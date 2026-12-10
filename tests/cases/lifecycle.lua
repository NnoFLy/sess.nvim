fixture.setup()

local api = require("sess.api")

local ok, err, a = api.session.create(fixture.directory("a"), { name = "a" })
assert(ok, err)
assert(api.session.save())

local b
ok, err, b = api.session.create(fixture.directory("b"), { name = "b" })
assert(ok, err)
fixture.equal(b.id, api.state.current().id)
fixture.equal(a.id, api.state.prev().id)
fixture.equal(2, #api.state.active())
assert(api.session.load(a))
fixture.equal(a.id, api.state.current().id)
fixture.equal(b.id, api.state.prev().id)
assert(api.session.toggle_pin(a))
assert(api.session.get_by_id(a.id))
assert(api.session.rename(a, "new-a"))
assert(api.session.unload())
fixture.equal(b.id, api.state.current().id)
fixture.equal(nil, api.state.prev())
fixture.equal(1, #api.state.active())
assert(api.session.load(a))
local observed = {}
ok, err = api.session.delete(nil, {
    hooks = {
        after_operation = function(event)
            table.insert(observed, { event.operation, event.current.id, api.state.prev() })
        end,
    },
})
assert(ok, err)
fixture.equal({ { "load", b.id }, { "unload", b.id }, { "delete", b.id } }, observed)
fixture.equal(b.id, api.state.current().id)
fixture.equal(nil, api.state.prev())
fixture.equal({ api.state.current() }, api.state.active())

local listed, list_err, sessions = api.session.list()
assert(listed, list_err)
fixture.equal(1, #sessions)
fixture.equal(b.id, sessions[1].id)

-- A vetoed fallback leaves the completed unload detached and reports why.
assert(api.session.restore(a.id))
assert(api.session.load(a.id))
local unloaded, unload_err, _, diagnostics = api.session.unload(nil, {
    hooks = {
        before_transition = function(event)
            if event.operation == "load" then
                error("fallback veto")
            end
        end,
    },
})
assert(unloaded, unload_err)
assert(diagnostics[1]:match("fallback veto"))
fixture.equal(nil, api.state.current())
fixture.equal(nil, api.state.prev())
assert(api.session.unload(b))
fixture.equal({}, api.state.active())
