local module = require("sess.ui.attention_clock")
local equal = fixture.equal
local timers, queue = {}, {}
local timestamp = 42
local clock = module.new({
    now = function()
        return timestamp
    end,
    schedule = function(callback)
        queue[#queue + 1] = callback
    end,
    new_timer = function()
        local timer = {
            start = function(self, delay, repeat_ms, tick)
                equal({ 10000, 10000 }, { delay, repeat_ms })
                self.tick = tick
            end,
            stop = function(self)
                assert(not self.stopped)
                self.stopped = true
            end,
            close = function(self)
                assert(self.stopped and not self.closed)
                self.closed = true
            end,
        }
        timers[#timers + 1] = timer
        return timer
    end,
})

local function drain()
    equal(1, #queue)
    table.remove(queue, 1)()
end

local calls = {}
local function callback(now)
    calls[#calls + 1] = now
end

local function fail()
    error("subscriber error")
end

local stop = clock.subscribe(callback)
assert(stop == clock.subscribe(callback))
local stop_fail = clock.subscribe(fail)
equal(1, #timers)
local first = timers[1]
first.tick()
first.tick()
equal({}, calls)
equal(42, clock.now())
timestamp = 43
drain()
equal({ 43 }, calls)
stop()
stop()
assert(not first.stopped)
first.tick()
stop_fail()
assert(first.closed)

local added
local function reentrant()
    added = clock.subscribe(callback)
    stop()
    timers[2].tick()
end
local stop_reentrant = clock.subscribe(reentrant)
equal(2, #timers)
local second = timers[2]
first.tick()
second.tick()
equal(2, #queue)
table.remove(queue, 1)()
assert(not added)
equal({ 43 }, calls)
drain()
assert(added)
equal({}, queue)
equal({ 43 }, calls)
stop_reentrant()
second.tick()
drain()
equal({ 43, 43 }, calls)
added()
assert(second.closed)

-- A queued tick from a closed timer must not swallow a replacement's first tick.
local stop_third = clock.subscribe(callback)
local third = timers[3]
third.tick()
stop_third()
local stop_fourth = clock.subscribe(callback)
local fourth = timers[4]
fourth.tick()
equal(2, #queue)
table.remove(queue, 1)()
fourth.tick()
equal({ 43, 43 }, calls)
timestamp = 44
drain()
equal({ 43, 43, 44 }, calls)
stop_fourth()
assert(third.closed and fourth.closed)

local live = {}
local live_stop = module.new({ interval_ms = 10 }).subscribe(function(now)
    assert(not vim.in_fast_event())
    live[#live + 1] = now
end)
assert(vim.wait(1000, function()
    return #live > 0
end))
live_stop()
assert(live[1] <= module.now())
