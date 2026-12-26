local uv = vim.uv or vim.loop

local function monotonic_ms()
    return math.floor(uv.hrtime() / 1e6)
end

local function new(opts)
    opts = opts or {}
    local now = opts.now or monotonic_ms
    local new_timer = opts.new_timer or uv.new_timer
    local schedule = opts.schedule or vim.schedule
    local interval = opts.interval_ms or 10000
    local subscribers = {}
    local timer, pending

    local function on_tick(source)
        if source ~= timer or source == pending then
            return
        end
        pending = source
        local _, err = schedule(function()
            if source == timer then
                local snapshot = {}
                for callback, unsubscribe in pairs(subscribers) do
                    snapshot[callback] = unsubscribe
                end
                local timestamp = now()
                for callback, unsubscribe in pairs(snapshot) do
                    if subscribers[callback] == unsubscribe then
                        pcall(callback, timestamp)
                    end
                end
            end
            if pending == source then
                pending = nil
            end
        end)
        if err and pending == source then
            pending = nil
        end
    end

    local function subscribe(callback)
        assert(type(callback) == "function", "attention clock callback must be a function")
        if subscribers[callback] then
            return subscribers[callback]
        end

        local function unsubscribe()
            -- An old handle must not remove a replacement subscription.
            if subscribers[callback] ~= unsubscribe then
                return
            end
            subscribers[callback] = nil
            if not next(subscribers) and timer then
                local previous = timer
                timer = nil
                previous:stop()
                previous:close()
            end
        end

        subscribers[callback] = unsubscribe
        if not timer then
            local ok, err = pcall(function()
                local source = assert(new_timer())
                timer = source
                local _, start_err = source:start(interval, interval, function()
                    on_tick(source)
                end)
                assert(not start_err, start_err)
            end)
            if not ok then
                unsubscribe()
                error(err, 0)
            end
        end
        return unsubscribe
    end

    return { now = now, subscribe = subscribe }
end

local clock = new()
clock.new = new
return clock
