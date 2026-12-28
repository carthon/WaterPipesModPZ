-- WaterPipes/Tick.lua
--
-- The mod's one OnTick handler. A module with work to do every tick, or every N ticks, registers a
-- task here instead of adding its own handler to the event.
--
-- Not for work that exists only now and then (a pending removal, a highlight that fades): that adds
-- its handler to Events.OnTick while there is something to do and removes it after.
--
-- Requires nothing of the mod: every other module may require it.

WaterPipes = WaterPipes or {}
WaterPipes.Tick = WaterPipes.Tick or {}

local Tick = WaterPipes.Tick

-- Kept on the module so a reloaded file finds the tasks already registered.
Tick.tasks = Tick.tasks or {}       -- in registration order: { name, every, count }
Tick.byName = Tick.byName or {}

-- The task functions, by name, and called through this table every time. It sits two levels under
-- the global on purpose: that is where a profiler that wraps the functions of global tables finds
-- them, so each task can be timed apart although the event sees one handler.
WaterPipes.TickTask = WaterPipes.TickTask or {}

local tasks, byName, fns = Tick.tasks, Tick.byName, WaterPipes.TickTask

-- The name is the task's identity: registering it again replaces the function and keeps its place.
local function register(name, fn, every)
    local task = byName[name]
    if not task then
        task = { name = name }
        byName[name] = task
        tasks[#tasks + 1] = task
    end
    fns[name] = fn
    task.every = every
    task.count = 0
    task.failed = false
end

-- Run fn on every tick.
function Tick.each(name, fn)
    register(name, fn, nil)
end

-- Run fn on every `ticks`-th tick. Ticks, not time: a faster machine runs it more often.
function Tick.every(ticks, name, fn)
    register(name, fn, math.max(1, math.floor(ticks)))
end

-- Where a failed task is reported. A field, so the test harness can make it fatal.
function Tick.report(name, err)
    print("[WaterPipes] tick task '" .. tostring(name) .. "' failed: " .. tostring(err))
end

-- One tick: every task due, in registration order. A task that fails does not stop the others, and
-- is reported once.
function Tick.run()
    for index = 1, #tasks do
        local task = tasks[index]
        local due = true
        if task.every then
            task.count = task.count + 1
            if task.count < task.every then
                due = false
            else
                task.count = 0
            end
        end
        if due then
            local ok, err = pcall(fns[task.name])
            if not ok and not task.failed then
                task.failed = true
                Tick.report(task.name, err)
            end
        end
    end
end

-- Through the table, so a reloaded file's run is the one called. A local, not a field: a profiler may
-- replace a field with its own wrapper, and the event only removes the very function it was given.
local function handler() Tick.run() end

if Events and Events.OnTick and not Tick.installed then
    Tick.installed = true
    Events.OnTick.Add(handler)
end

-- Added again once every mod has loaded. A profiler that wraps Events.OnTick.Add after this file ran
-- never saw the handler, and the mod's whole tick time was missing from its report.
local function addAgain()
    if Tick.addedAgain or not (Events and Events.OnTick) then
        return
    end
    Tick.addedAgain = true
    Events.OnTick.Remove(handler)
    Events.OnTick.Add(handler)
end

if Events then
    if Events.OnGameBoot then
        Events.OnGameBoot.Add(addAgain)
    end
    if Events.OnServerStarted then
        Events.OnServerStarted.Add(addAgain)
    end
end

return Tick
