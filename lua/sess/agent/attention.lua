-- Memory-only attention for verified workload runs. Discovery owns verification:
-- use the same opaque key and source/reset discriminator in every view of a run.
local M = {}
local known = { idle = true, working = true, blocked = true, done = true }
local serial = 0

local function next_token()
    serial = serial + 1
    return serial
end

function M.new(options)
    local clock = options and options.clock
        or function()
            return vim.uv.hrtime() / 1e6
        end
    local last_time = 0
    local runs, aliases = {}, {}
    local instance = {}

    -- Monotonic whole milliseconds, including for a substituted clock.
    function instance.now()
        last_time = math.max(last_time, math.floor(clock()))
        return last_time
    end

    -- Retire a verified run everywhere, or detach only one view. The last
    -- tracked view retires its run; owners without views call retire directly.
    function instance.retire(key)
        local run = runs[key]
        if run then
            for alias in pairs(run.aliases) do
                aliases[alias] = nil
            end
            runs[key] = nil
        end
    end

    function instance.retire_alias(alias)
        local key = aliases[alias]
        if key then
            aliases[alias] = nil
            local run = runs[key]
            run.aliases[alias] = nil
            if next(run.aliases) == nil then
                runs[key] = nil
            end
        end
    end

    function instance.project(key)
        local run = runs[key]
        if not run then
            return nil
        end
        local result = { attention_key = key }
        if run.current then
            result.state_since = run.since
            result.attention_token = run.token
            result.seen = run.seen
        end
        return result
    end

    -- With a token, revalidate that exact occurrence (not just the run).
    -- `eligible` includes baseline blockers; `notify` is for queued events only.
    function instance.query(key, token)
        local run = runs[key]
        if not run or (token ~= nil and (not run.current or run.token ~= token)) then
            return nil
        end
        local result = instance.project(key)
        result.focused = run.focused == true
        result.state = run.current and run.state or nil
        result.eligible = result.state == "blocked" or result.seen == false
        result.notify = result.eligible and run.notifiable == true and not result.focused
        return result
    end

    -- Focus events between polls change delivery eligibility immediately. A
    -- successful visit can mark the exact completion seen separately.
    function instance.set_focused(key, focused)
        local run = runs[key]
        if run then
            run.focused = focused == true
        end
    end

    -- Conditional local dismissal only; explicit program acknowledgement is
    -- a separate side effect owned by the caller.
    function instance.mark_seen(key, token)
        local run = runs[key]
        if not token or not run or not run.current or run.token ~= token or run.state ~= "done" then
            return false
        end
        run.seen = true
        if run.done_token == token then
            run.done_seen = true
        end
        return true
    end

    -- Input: verified run key, optional view alias, shared `source` reset
    -- discriminator, effective `state`, authoritative run-wide `focused`
    -- (aggregated across aliases by the caller), and optional monotonic native
    -- completion `revision` (even while a blocker masks native done).
    -- Lower revisions from the same source are ignored. Other stale/ambiguous
    -- observations suspend eligibility without replacing history. Only use a
    -- changed source when its discriminator is verified.
    -- Returns the projection and, only on creation, a token to enqueue.
    function instance.observe(key, observation)
        if type(key) ~= "string" or key == "" then
            return nil
        end
        local state, source, revision = observation.state, observation.source, observation.revision
        local accepted = runs[key]
        if
            accepted
            and accepted.source == source
            and revision
            and accepted.revision
            and revision < accepted.revision
        then
            return instance.project(key)
        end
        local alias = observation.alias
        if alias ~= nil and aliases[alias] ~= key then
            -- A late snapshot for a former binding must not detach the live view.
            if observation.stale then
                return nil
            end
            instance.retire_alias(alias)
        end
        local run = runs[key] or { aliases = {} }
        runs[key] = run
        if alias ~= nil then
            run.aliases[alias], aliases[alias] = true, key
        end

        if not observation.stale and run.source ~= source and (source ~= nil or known[state]) then
            run = { aliases = run.aliases, source = source }
            runs[key] = run
        end
        if observation.stale or observation.ambiguous or not known[state] then
            run.current = false
            return instance.project(key)
        end

        run.current = true
        run.focused = observation.focused == true
        run.revision = revision or run.revision
        local baseline = run.state == nil
        local new_revision = state == "done"
            and revision ~= nil
            and (run.done_revision == nil or revision > run.done_revision)
        local notice
        if state ~= run.state or new_revision then
            -- Baseline revisions already existed when observed, including
            -- those initially hidden by a blocker. An old revision resurfacing
            -- is a new selection identity, but not a new completion event.
            local transition = not baseline
                and state ~= "idle"
                and (state ~= "done" or revision == nil or new_revision)
            run.state = state
            run.token = state ~= "idle" and next_token() or nil
            run.since = transition and instance.now() or nil
            run.seen = nil
            if state == "done" then
                if revision ~= nil and not new_revision then
                    run.since = run.done_since
                    run.seen = run.focused or run.done_seen
                else
                    run.seen = not transition or run.focused
                end
            end
            run.notifiable = transition
                and not run.focused
                and (state == "done" or state == "blocked")
            notice = run.notifiable and run.token or nil
        elseif state == "done" and run.focused then
            run.seen = true
        end
        if revision ~= nil then
            if state == "done" then
                run.done_revision, run.done_since = revision, run.since
                run.done_token, run.done_seen = run.token, run.seen
            elseif baseline then
                -- A first snapshot can seed a revision without exposing done.
                run.done_revision, run.done_seen = revision, true
            end
        end
        return instance.project(key), notice
    end

    return instance
end

M.default = M.new()
return M
