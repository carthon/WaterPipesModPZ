WaterPipes = WaterPipes or {}
WaterPipes.System = WaterPipes.System or {}

require "WaterPipes/Invalidate"
require "WaterPipes/Constants"
require "WaterPipes/Logger"
require "WaterPipes/State"
require "WaterPipes/ContainerAdapter"
require "WaterPipes/EndpointAdapterSource"
require "WaterPipes/EndpointFluidSource"
require "WaterPipes/EndpointPlumbing"
require "WaterPipes/EndpointObjects"
require "WaterPipes/GeneratorFuel"
require "WaterPipes/PipeObjectUtils"
require "WaterPipes/Purifier"
require "WaterPipes/GravityFlow"
require "WaterPipes/Router"
require "WaterPipes/Valve"
require "WaterPipes/BuildingPlumbing"
require "WaterPipes/NetworkAccess"
require "WaterPipes/Mains"
require "WaterPipes/Pressure"
require "WaterPipes/Pump"
require "WaterPipes/Hydrant"
require "WaterPipes/Stagnation"
require "WaterPipes/Hydraulics"
require "WaterPipes/Irrigation"
require "WaterPipes/Profiler"
require "WaterPipes/API"
require "WaterPipes/PipeAutotile"
require "WaterPipes/World"
require "WaterPipes/ActionWatch"
require "WaterPipes/Sledgehammer"

local Invalidate = WaterPipes.Invalidate
local Adapter = WaterPipes.ContainerAdapter
local Constants = WaterPipes.Constants
local AdapterSource = WaterPipes.EndpointAdapterSource
local FluidSource = WaterPipes.EndpointFluidSource
local EndpointPlumbing = WaterPipes.EndpointPlumbing
local EndpointObjects = WaterPipes.EndpointObjects
local GeneratorFuel = WaterPipes.GeneratorFuel
local Logger = WaterPipes.Logger
local PipeObjectUtils = WaterPipes.PipeObjectUtils
local Sledgehammer = WaterPipes.Sledgehammer
local Profiler = WaterPipes.Profiler
local PipeAutotile = WaterPipes.PipeAutotile
local Purifier = WaterPipes.Purifier
local GravityFlow = WaterPipes.GravityFlow
local Router = WaterPipes.Router
local Valve = WaterPipes.Valve
local BuildingPlumbing = WaterPipes.BuildingPlumbing
local NetworkAccess = WaterPipes.NetworkAccess
local Mains = WaterPipes.Mains
local Pressure = WaterPipes.Pressure
local Pump = WaterPipes.Pump
local Hydrant = WaterPipes.Hydrant
local Stagnation = WaterPipes.Stagnation
local Hydraulics = WaterPipes.Hydraulics
local Irrigation = WaterPipes.Irrigation
local State = WaterPipes.State
local System = WaterPipes.System

-- Single-player has no client/server split. PipeAutotile is driven by client-side events that do not
-- reliably fire on a freshly-built entity in SP, so the build path repaints directly -- ONLY in SP.
-- A dedicated/host server must never change and sync the sprite.
local function isSinglePlayer()
    return not (isClient and isClient()) and not (isServer and isServer())
end

local function mergeInto(target, source)
    for key, value in pairs(source) do
        target[key] = value
    end
end

local getSquare = WaterPipes.World.squareAt

-- Returns how many plumbed fixtures it refreshed, which is what says whether a targeted refresh
-- reached anything at all.
local function refreshPlumbedEndpointsNearCoordinates(coordinates)
    local visited = {}
    local refreshed = 0

    for _, position in ipairs(coordinates or {}) do
        local square = getSquare(position.x, position.y, position.z)
        if square then
            for _, endpointObject in ipairs(EndpointObjects.collectOnSquare(square)) do
                local key = tostring(square:getX()) .. ":" .. tostring(square:getY()) .. ":" .. tostring(square:getZ()) .. ":" .. tostring(endpointObject:getObjectIndex())
                if not visited[key] and EndpointPlumbing.isPlumbed(endpointObject) then
                    visited[key] = true
                    -- Every path that finds a plumbed fixture feeds the index, so a save made before the index existed
                    -- gets picked up the first time anything is built near one of its sinks.
                    State.registerEndpoint(position.x, position.y, position.z)
                    EndpointPlumbing.refreshEndpointSource(endpointObject)
                    refreshed = refreshed + 1
                end
            end
        end
    end

    return refreshed
end

local function refreshPlumbedGeneratorsNearCoordinates(coordinates)
    local visited = {}

    for _, position in ipairs(coordinates or {}) do
        local square = getSquare(position.x, position.y, position.z)
        if square and square.getObjects then
            local objects = square:getObjects()
            for i = 0, objects:size() - 1 do
                local worldObject = objects:get(i)
                if GeneratorFuel.isGenerator(worldObject) and GeneratorFuel.isPlumbed(worldObject) then
                    local key = tostring(square:getX()) .. ":" .. tostring(square:getY()) .. ":" .. tostring(square:getZ()) .. ":" .. tostring(worldObject:getObjectIndex())
                    if not visited[key] then
                        visited[key] = true
                        State.registerEndpoint(position.x, position.y, position.z)
                        GeneratorFuel.refresh(worldObject)
                    end
                end
            end
        end
    end
end

local function releasePlumbedEndpointReservationsNearCoordinates(coordinates)
    local visited = {}

    for _, position in ipairs(coordinates or {}) do
        local square = getSquare(position.x, position.y, position.z)
        if square then
            for _, endpointObject in ipairs(EndpointObjects.collectOnSquare(square)) do
                local key = tostring(square:getX()) .. ":" .. tostring(square:getY()) .. ":" .. tostring(square:getZ()) .. ":" .. tostring(endpointObject:getObjectIndex())
                if not visited[key] and EndpointPlumbing.isPlumbed(endpointObject) then
                    visited[key] = true
                    EndpointPlumbing.releaseReservation(endpointObject)
                end
            end
        end
    end
end

function System.scanContainersAroundPipes()
    local state = State.ensure()
    local found = {}
    -- MIGRATION(0.10.0-thumpable), see PipeObjectUtils.clearThumpable; every sweepThumpable/checkThumpable
    -- line below goes with it. Each pipe is checked once, on the first pass its square is loaded. Once no
    -- registered pipe is left unchecked the whole sweep is off for good. Server-side only: an MP client
    -- has no registry, and would mark its empty one as swept.
    local sweepThumpable = not state.thumpableSwept and not (isClient and isClient())
    local unchecked = 0
    local cleared = {}

    -- A container connects only when a (horizontal) pipe sits on its OWN tile -- not by adjacency.
    for _, pipeData in pairs(state.pipes) do
        local square = getSquare(pipeData.x, pipeData.y, pipeData.z)
        if not square then
            if sweepThumpable and not (pipeData.metadata and pipeData.metadata.thumpChecked) then
                unchecked = unchecked + 1
            end
        else
            mergeInto(found, Adapter.collectSquareContainers(square))

            -- Reconcile the purifier registry and fill in a missing `kind` while standing on the tile anyway: a
            -- save made before either existed carries devices nobody recorded, and the answer is on the object.
            --
            -- DERIVED EVERY PASS, AND ONLY EVER ADDED TO. It used to stamp `kinds` once and never look again,
            -- and every one of these predicates reads MODDATA -- which in MP arrives after the square does.
            -- A scan that landed in that window recorded "not a router" permanently. Pumps and emitters
            -- survived it, because they are only skipped on a POSITIVE "not a pump"; routers were iterated on
            -- `metadata.router == true` with no world probe behind it, so a router caught by that window was
            -- dead until the player dismantled and rebuilt it. Which is what was reported.
            --
            -- Re-deriving is what makes the stamp self-healing: the flag appears on the first pass that can
            -- actually read it, so an existing save repairs itself without a migration. Never cleared, so a
            -- momentarily unreadable modData cannot switch a working router off for a tick either. A flag left
            -- on a tile that is no longer a router costs one findOnSquare a minute and nothing else.
            -- The four keys read off ONE modData fetch rather than through the four module predicates, which
            -- would each fetch it again. Same test each of them makes (`modData[KEY] == true`); four bridge
            -- calls per object become one, which is what makes re-deriving every pass affordable.
            --
            -- AUTHORITY IS THE POINT HERE, in both directions. `metadata.router` is not a hint: State
            -- .rebuildGraph reads it to decide where a network ENDS -- routers are flow boundaries -- and it
            -- is the only place that asks the registry rather than the world. So a flag left behind on a
            -- tile whose router has been dismantled cuts the base in two at a tile that conducts perfectly
            -- well, which is what a player rebuilding routers hits. Deriving these monotonically, as this
            -- did for one commit, cannot repair that.
            --
            -- What makes clearing safe is knowing when the reading is worth trusting. getPipeObjectsOnSquare
            -- accepts an object by NAME as well as by modData, so the list alone proves nothing -- but an
            -- object carrying our own PIPE key has had its modData delivered, and the kind keys are written
            -- on that same object in the same breath. One such object makes the whole square's answer
            -- authoritative; none makes it silence, and silence must not overwrite anything. That is the
            -- MP window the old one-shot stamp fell into, from the other side.
            local metadata = pipeData.metadata or {}
            local derived = nil
            local checkThumpable = sweepThumpable and not metadata.thumpChecked
            for _, worldObject in ipairs(PipeObjectUtils.getPipeObjectsOnSquare(square)) do
                if checkThumpable and PipeObjectUtils.clearThumpable(worldObject) then
                    PipeObjectUtils.noteCleared(cleared, pipeData.x, pipeData.y, pipeData.z)
                end
                local okMod, modData = pcall(worldObject.getModData, worldObject)
                if okMod and modData and modData[Constants.PIPE_MODDATA_KEY] then
                    derived = derived or {}
                    if modData[Constants.ROUTER_MODDATA_KEY] == true then derived.router = true end
                    if modData[Constants.PUMP_MODDATA_KEY] == true then derived.pump = true end
                    if modData[Constants.DRIP_MODDATA_KEY] == true then derived.drip = true end
                    if modData[Constants.SPRINKLER_MODDATA_KEY] == true then derived.sprinkler = true end
                end
            end

            -- The valve is not a pipe object, but a pipe carrying our key proves this square's modData has arrived.
            -- A valve whose modData has not landed reads as absent, so the tile conducts.
            if derived then
                -- a sensor that turned this valve while its tile was away has the last word until the bus
                -- turns the valve itself
                local Bus = WaterPipes.SignalBus
                local Signals = WaterPipes.Signals
                local decided = nil
                if Bus and Bus.pendingState and Signals then
                    decided = Bus.pendingState(Signals.ValveReceiver.kind, pipeData.x, pipeData.y, pipeData.z)
                end
                if decided ~= nil then
                    derived.valveClosed = (not decided) or nil
                else
                    derived.valveClosed = Valve.isClosedOnSquare(square) or nil
                end
            end

            if derived then
                if metadata.kinds and (metadata.router or false) ~= (derived.router or false) then
                    Logger.warn(string.format(
                        "ROUTER REGISTRY WRONG at %d:%d:%d: recorded as %s, the world says %s. Repaired -- "
                        .. "a stale flag here splits the network at a tile that conducts.",
                        pipeData.x, pipeData.y, pipeData.z,
                        metadata.router and "a router" or "not a router",
                        derived.router and "a router" or "not a router"))
                end
                metadata.router = derived.router
                metadata.pump = derived.pump
                metadata.drip = derived.drip
                metadata.sprinkler = derived.sprinkler
                metadata.valveClosed = derived.valveClosed
                metadata.kinds = true
            end
            -- A generated pipe is found by its name, which loads with the flag, so a loaded square is a
            -- complete answer for it. A tile whose pipe is gone has nothing left to clear.
            if checkThumpable then
                metadata.thumpChecked = true
            end
            pipeData.metadata = metadata

            if pipeData.metadata and pipeData.metadata.router == true then
                local purifier = Purifier.findForRouterSquare(square)
                if purifier then
                    local ok, purifierSquare = pcall(purifier.getSquare, purifier)
                    if not ok or not purifierSquare then
                        purifierSquare = square
                    end
                    State.registerPurifier(purifierSquare:getX(), purifierSquare:getY(),
                        purifierSquare:getZ())
                end
            end
        end
    end

    if cleared.count then
        Logger.log(string.format("Thumpable sweep cleared %s; %d registered pipe(s) still unchecked",
            PipeObjectUtils.describeCleared(cleared), unchecked))
    end
    if sweepThumpable and unchecked == 0 then
        state.thumpableSwept = true
        Logger.log("Thumpable sweep finished: every registered pipe checked, the sweep is off for this save")
    end

    State.replaceContainers(found)
    return found
end

-- ===== Conservation accounting =====
-- Every litre the mod is holding anywhere, counted by reading the WORLD rather than any summary, cache
-- or graph. That independence is the point: a check that asked NetworkAccess would be grading the
-- network's arithmetic against itself and would pass however broken the writes were.
-- Counted: every fluid vessel sharing a tile with a registered pipe, plus the IN and OUT buffers of any
-- purifier, which are modData numbers no container scan would see. Returns (litres, vesselCount).
function System.totalNetworkWater()
    local state = State.ensure()
    local total = 0
    local vessels = 0

    -- Vessels keyed by descriptor key, purifiers by object, so a device reachable from two registered tiles
    -- is still counted once.
    local seenVessels = {}
    local seenPurifiers = {}

    for _, pipeData in pairs(state.pipes) do
        local square = getSquare(pipeData.x, pipeData.y, pipeData.z)
        if square then
            for key, descriptor in pairs(Adapter.collectSquareContainers(square)) do
                if not seenVessels[key] then
                    seenVessels[key] = true
                    total = total + math.max(descriptor.waterAmount or 0, 0)
                    vessels = vessels + 1
                end
            end

            -- findForRouterSquare scans a 2x2 footprint, so it is only worth asking on tiles that carry a router.
            local purifier
            if pipeData.metadata and pipeData.metadata.router == true then
                purifier = Purifier.findForRouterSquare(square)
            else
                purifier = Purifier.findOnSquare(square)
            end
            if purifier and not seenPurifiers[tostring(purifier)] then
                seenPurifiers[tostring(purifier)] = true
                total = total + math.max(Purifier.getInAmount(purifier) or 0, 0)
                    + math.max(Purifier.getOutAmount(purifier) or 0, 0)
                vessels = vessels + 1
            end
        end
    end

    return total, vessels
end

-- Run one irrigation pass and check the books: the litres the emitters report spending must equal the
-- litres the world is missing afterwards.
-- The accounting is spread across five places -- the epsilon guard that may decline a write, the carry
-- that re-homes what it declined, the nearest-vessel draw, the summary write-back and the emitters' own
-- bookkeeping -- and any of them could conjure or destroy a litre with nothing looking wrong on screen.
-- `error` is (missing - spent): positive means water was destroyed, negative means it was conjured.
function System.checkIrrigationConservation(dtHours)
    dtHours = dtHours or 1.0

    -- Read the world cold: neither measurement may be served from something built earlier by whatever
    -- triggered the check, and none of these caches is frame-scoped any more.
    Invalidate.layoutChanged()

    local before, vessels = System.totalNetworkWater()
    local spent = Irrigation.run(dtHours) or 0

    -- Deliberately NOT an Invalidate verb, and deliberately narrower than the drop above. Nothing about
    -- the world changed between the two measurements -- the audit is forcing one cache to be re-read so
    -- the second reading cannot be served from something built for the first. Naming an event for that
    -- would be inventing one that never happens.
    Adapter.invalidateVesselCache()
    local after = System.totalNetworkWater()

    local missing = before - after
    local report = {
        dtHours = dtHours,
        before = before,
        after = after,
        missing = missing,
        spent = spent,
        error = missing - spent,
        vessels = vessels,
    }
    -- One hundredth of a litre is the write guard's own threshold, so anything under it is the rounding the
    -- design allows. Above it, something is genuinely losing or inventing water.
    report.ok = math.abs(report.error) <= Constants.FLUID_WRITE_EPSILON

    Logger.log(string.format(
        "[conservation] dt=%.2fh vessels=%d | before %.4f L -> after %.4f L | missing %.4f L, emitters spent %.4f L | error %+.4f L -> %s",
        report.dtHours, report.vessels, report.before, report.after,
        report.missing, report.spent, report.error, report.ok and "OK" or "MISMATCH"))

    return report
end

-- "The vessels are not sharing water" has exactly two causes and they look identical in game: the
-- vessels are in different COMPONENTS (something is acting as a flow boundary between them -- a router,
-- or a tile the registry still thinks holds one), or they are in one component holding TWO FLUIDS, which
-- the settle refuses. Reported on change rather than every pass, so a working base stays quiet.
local lastShapeReport = nil

-- Same rule for the mixed-fluid refusal below. A group holding two fluids stays that way until the
-- player empties a vessel, and saying so on every pass -- eight times a real minute -- buries
-- everything else in the log.
local lastMixedReport = nil

-- What each vessel held when this pass last looked, by OBJECT: a vessel set down where another stood is
-- a new one. Transfer Fluids, rain and other mods fill a vessel with no event; this pass reads every
-- vessel anyway, so a change it did not make is noticed here, whatever the size of the save.
local censusSeen = {}

local function censusKey(descriptor)
    return descriptor.object and tostring(descriptor.object) or descriptor.key
end

local function noticeUnannounced(descriptor, square)
    -- Never seen before counts as empty: a vessel hung and filled before this pass first looked has
    -- to be noticed too, and its zone may well have been priced without it.
    local key = censusKey(descriptor)
    local firstLook = censusSeen[key] == nil
    local seen = censusSeen[key] or 0
    local now = math.max(descriptor.waterAmount or 0, 0)
    if math.abs(now - seen) <= Constants.FLUID_WRITE_EPSILON then
        return
    end
    -- Still where this mod last left it: its own write has already told the network.
    local left = descriptor.object and Adapter.lastLeftAt(descriptor.object)
    if left and math.abs(now - left) <= Constants.FLUID_WRITE_EPSILON then
        return
    end
    -- Crossing empty is what the zone's pressure is priced on; any change is due to the taps.
    if (seen > 0) ~= (now > 0) then
        pcall(Invalidate.supplyChangedAt, square)
        -- Not said on the first look: after a restart every vessel holding water is one.
        if not firstLook then
            Logger.log(string.format("Vessel at %d:%d:%d went from %.0f to %.0f L with no event -- its "
                .. "network was told", square:getX(), square:getY(), square:getZ(), seen, now))
        end
    end
    pcall(Invalidate.vesselWaterChanged, square)
end

function System.redistributeWater()
    local components = State.getComponents()
    local mixed = {}
    -- Rebuilt every pass, so a vessel that is gone is forgotten with it.
    local seenThisPass = {}

    local shape = {}
    for _, component in ipairs(components) do
        local vessels = 0
        for _, node in pairs(component.nodes) do
            if node.kind == Constants.NODE_KIND_CONTAINER then
                vessels = vessels + 1
            end
        end
        if vessels > 0 then
            shape[#shape + 1] = vessels
        end
    end
    table.sort(shape)
    local signature = table.concat(shape, "+")
    if signature ~= lastShapeReport then
        lastShapeReport = signature
        Logger.log(string.format(
            "vessel groups that share water: %s (%d group(s) holding vessels, out of %d network(s)). "
            .. "Vessels in different groups never level against each other.",
            signature ~= "" and signature or "none", #shape, #components))
    end

    for _, component in ipairs(components) do
        local containers = {}
        local totalCapacity = 0
        local totalWater = 0
        local totalByFluidType = {}
        local fluidTypeCount = 0
        local networkFluidType = nil

        for _, node in pairs(component.nodes) do
            if node.kind == Constants.NODE_KIND_CONTAINER then
                local square = getSquare(node.x, node.y, node.z)
                if square and square.getObjects then
                    local squareContainers = Adapter.collectSquareContainers(square)
                    local containerKey = node.key
                    local descriptor = squareContainers[containerKey]

                    if descriptor and descriptor.container then
                        containers[#containers + 1] = descriptor
                        totalCapacity = totalCapacity + math.max(descriptor.capacity or 0, 0)
                        totalWater = totalWater + math.max(descriptor.waterAmount or 0, 0)
                    elseif descriptor and descriptor.object then
                        containers[#containers + 1] = descriptor
                        totalCapacity = totalCapacity + math.max(descriptor.capacity or 0, 0)
                        totalWater = totalWater + math.max(descriptor.waterAmount or 0, 0)
                    end

                    if descriptor then
                        noticeUnannounced(descriptor, square)
                    end

                    if descriptor and descriptor.fluidType and (descriptor.waterAmount or 0) > 0 then
                        totalByFluidType[descriptor.fluidType] = (totalByFluidType[descriptor.fluidType] or 0) + descriptor.waterAmount
                    end
                end
            end
        end

        for fluidTypeName in pairs(totalByFluidType) do
            fluidTypeCount = fluidTypeCount + 1
            networkFluidType = fluidTypeName
        end

        if fluidTypeCount <= 1 and #containers > 1 and totalCapacity > 0 then
            -- Gravity settle: water pools to the lowest floors first. A single-floor component reduces to the
            -- classic per-pool equalization, so one floor is unchanged.
            GravityFlow.settle(containers, totalWater, networkFluidType)
        elseif fluidTypeCount > 1 then
            -- Naming the fluids and one tile of the group, because the count alone cannot be acted on: the
            -- player has to know WHICH vessel is holding the odd fluid before they can empty it.
            local names = {}
            for fluidTypeName in pairs(totalByFluidType) do
                names[#names + 1] = tostring(fluidTypeName)
            end
            table.sort(names)
            -- The lowest tile key in the group, not whichever `pairs` handed over first: it has to name
            -- the same tile every pass or "unchanged" could never be told from "changed".
            local anchor = nil
            for _, descriptor in ipairs(containers) do
                local key = string.format("%d:%d:%d",
                    descriptor.x or 0, descriptor.y or 0, descriptor.z or 0)
                if not anchor or key < anchor then
                    anchor = key
                end
            end
            mixed[#mixed + 1] = string.format(
                "NOT LEVELLING a group of %d vessel(s) near %s: it holds %d fluids (%s). A group has to be "
                .. "of one mind about what it contains before water will move inside it.",
                #containers, anchor or "?", fluidTypeCount, table.concat(names, ", "))
        end

        -- After the settle, so this pass's own levelling is not taken for somebody else's.
        for _, descriptor in ipairs(containers) do
            seenThisPass[censusKey(descriptor)] = math.max(descriptor.waterAmount or 0, 0)
        end
    end
    censusSeen = seenThisPass

    table.sort(mixed)
    local mixedSignature = table.concat(mixed, " | ")
    if mixedSignature ~= lastMixedReport then
        for _, message in ipairs(mixed) do
            Logger.warn(message)
        end
        -- Said once when it clears, or the player who emptied the odd vessel never learns that it worked.
        if mixedSignature == "" and lastMixedReport then
            Logger.log("Every group holding vessels is of one mind about its fluid again -- levelling "
                .. "resumed.")
        end
        lastMixedReport = mixedSignature
    end
end

-- `dt` = elapsed in-game minutes since routers were last processed (defaults to a 1-minute step).
function System.processRouters(dt)
    dt = dt or 1.0
    if dt <= 0 then
        return
    end
    local state = State.ensure()

    -- Sorted, because the order decides who fills first and `pairs` does not have one. Two routers off the
    -- same tank must not swap places between ticks.
    local candidates = {}
    for _, pipeData in pairs(state.pipes) do
        -- Skip only what we KNOW is not a router, which is the rule the pump pass already follows. Requiring
        -- `router == true` made the registry the sole authority on a flag derived from modData that can be
        -- read too early, and a tile it got wrong stayed switched off for the life of the save.
        local metadata = pipeData.metadata
        if not (metadata and metadata.kinds and not metadata.router) then
            candidates[#candidates + 1] = pipeData
        end
    end
    table.sort(candidates, function(left, right)
        if left.z ~= right.z then return left.z < right.z end
        if left.x ~= right.x then return left.x < right.x end
        return left.y < right.y
    end)

    -- ONE router per source network per tick, in that order. A router is one-way, so several off the same
    -- tank are not parallel taps on it -- they are a queue: the first fills its network, and only when that
    -- network refuses more does the next one get a turn. Draining a source through all of them at once is
    -- what levelling looked like from the outside, and it is not what a valve does.
    -- Note the cost of the rule: the source now empties at ONE router's rate rather than the sum of them.
    local servedSource = {}
    for _, pipeData in ipairs(candidates) do
        local square = getSquare(pipeData.x, pipeData.y, pipeData.z)
        local router = square and Router.findOnSquare(square)
        if router then
            local out = Router.getOutOffset(router)
            local inSquare = out and getSquare(pipeData.x - out.dx, pipeData.y - out.dy, pipeData.z)
            local sourceId = Constants.ROUTER_FILL_SEQUENTIAL
                and inSquare and NetworkAccess.getDrawSourceId(inSquare) or nil
            if not sourceId or not servedSource[sourceId] then
                if Router.step(router, pipeData.x, pipeData.y, pipeData.z, dt) and sourceId then
                    servedSource[sourceId] = true
                end
            end
        end
    end
end

-- A powered pump next to a well or open water injects fluid into its network. It is NOT a container: a
-- well holds 10 000 L and open water is infinite, so letting either join as storage would leave
-- rebalanceSummary smearing them across every pipe and the network permanently full.

function System.processPumps(dt)
    dt = dt or 1.0
    if dt <= 0 then
        return
    end
    local state = State.ensure()
    for _, pipeData in pairs(state.pipes) do
        -- Skip only what we KNOW is not a pump. An entry without `kinds` predates the registry recording it, so
        -- it is still probed rather than silently switched off in an existing save.
        local metadata = pipeData.metadata
        if not (metadata and metadata.kinds and not metadata.pump) then
            local square = getSquare(pipeData.x, pipeData.y, pipeData.z)
            local pump = square and Pump.findOnSquare(square)
            if pump and Pump.isPowered(pump) then
                Pump.step(pump, square, dt)
            end
        end
    end
end

-- Driven by the ENDPOINT index, not the pipe list. An inlet is a plumbed fixture by definition --
-- Mains.isLiveAt refuses anything without PLUMBED_ENDPOINT_MODDATA_KEY -- so every one of them is
-- already recorded on the tile registry that refreshPlumbedEndpoints reads, and walking every pipe tile
-- to rediscover them cost a getSquare and a full object scan each, per minute: 588 ms of a 1451 ms
-- per-minute pass, 40 % of it, to find at most a handful of fixtures.
-- The same move the hydrant pass and the endpoint refresh already made; this pass was missed by it.
function System.processAllMains(dt)
    dt = dt or 1.0
    if dt <= 0 or not Mains.isEnabled() then
        return
    end

    -- The index is this pass's input now, and the per-minute order runs mains BEFORE the endpoint
    -- refresh that builds it. Without this a save made before the index existed would skip its inlets
    -- for the first minute after loading. Guarded by the same flag, so it is built once either way.
    if not State.endpointsIndexed() then
        System.reindexEndpoints()
    end

    for _, position in pairs(State.getEndpoints()) do
        local square = getSquare(position.x, position.y, position.z)
        if square and Mains.findOnSquare(square) then
            Mains.step(square, dt)
        end
    end
end

-- Driven by the open-hydrant registry rather than the pipe list, so a hydrant opened with no pipe on its
-- tile still wastes water. Self-cleaning: an entry whose hydrant is gone or closed is dropped here.
function System.processHydrants(dt)
    dt = dt or 1.0
    if dt <= 0 then
        return
    end
    for key, coord in pairs(State.getOpenHydrants()) do
        local square = getSquare(coord.x, coord.y, coord.z)
        if square then
            local hydrant = Hydrant.findOnSquare(square)
            if hydrant and Hydrant.isOpen(hydrant) then
                Hydrant.step(hydrant, square, dt)
            else
                State.setHydrantOpen(coord.x, coord.y, coord.z, false)
            end
        end
    end
end

-- ===== Water stagnation =====

-- The live water vessels of one network component: descriptor + its square + its FluidContainer,
-- gathered the same way redistributeWater does. Only actual containers holding fluid are returned.
local function collectComponentVessels(component)
    local vessels = {}
    for _, node in pairs(component.nodes) do
        if node.kind == Constants.NODE_KIND_CONTAINER then
            local square = getSquare(node.x, node.y, node.z)
            if square then
                local descriptor = Adapter.collectSquareContainers(square)[node.key]
                if descriptor and descriptor.object then
                    vessels[#vessels + 1] = { descriptor = descriptor, square = square,
                        object = descriptor.object }
                end
            end
        end
    end
    return vessels
end

local function fluidContainerOf(object)
    if not object or not object.getFluidContainer then
        return nil
    end
    local ok, fc = pcall(object.getFluidContainer, object)
    return ok and fc or nil
end

-- A component taints as one body of water, so this acts per component: the first vessel that says yes
-- taints the whole network through it. Fresh clean vessels are stamped now, so their clock starts from
-- first sight rather than turning the instant the feature is switched on.
local function taintComponentsWhere(predicate)
    for _, component in ipairs(State.getComponents()) do
        local vessels = collectComponentVessels(component)
        local taint = false
        for _, vessel in ipairs(vessels) do
            local d = vessel.descriptor
            if (d.waterAmount or 0) > 0 and d.fluidType == "Water" then
                if predicate(vessel) then
                    taint = true
                    break
                end
            end
        end
        if taint and vessels[1] then
            local turned = NetworkAccess.taintNetworkAt(vessels[1].square)
            if turned > 0 then
                Logger.log(string.format("[stagnation] tainted %.0f L across a network", turned))
            end
        end
    end
end

-- Hourly: water that has sat still past its limit turns. Open vessels (rain-catchers) spoil faster
-- than sealed ones; a network that is being drawn from keeps stamping itself and never gets here.
function System.processStagnation()
    if not Stagnation.isEnabled() then
        return
    end
    local nowHours = Stagnation.nowHours()
    if not nowHours then
        return
    end
    taintComponentsWhere(function(vessel)
        local open = Stagnation.isOpenContainer(fluidContainerOf(vessel.object))
        local stamp = Stagnation.readStamp(vessel.object)
        if not stamp then
            -- First time we have seen it: start its clock, do not taint yet.
            Stagnation.stamp(vessel.object, nowHours)
            return false
        end
        return Stagnation.hasStagnated(stamp, open, nowHours)
    end)
end

-- Every ten minutes while it rains: an OPEN vessel that is also OUTSIDE contaminates its whole network.
-- The same gamble vanilla already takes with its rain barrels, extended to the plumbed system.
function System.processRainTaint()
    if not Stagnation.isEnabled() or not Stagnation.rainTaints() then
        return
    end
    if not RainManager or not RainManager.isRaining or not RainManager.isRaining() then
        return
    end
    taintComponentsWhere(function(vessel)
        if not Stagnation.isOpenContainer(fluidContainerOf(vessel.object)) then
            return false
        end
        local square = vessel.square
        if not square.isOutside then
            return false
        end
        local ok, outside = pcall(square.isOutside, square)
        return ok and outside or false
    end)
end

-- Every pipe tile and its six neighbours, DEDUPLICATED.
-- A pipe contributes itself plus six neighbours, and on a dense grid almost every one of those is
-- another pipe: a 192-tile farm produced 1 344 positions covering barely 250 distinct tiles, and each
-- pass turned every one into a getGridSquare and a full object scan. The passes' own `visited` sets
-- spared only the ENDPOINT work -- the lookup and the scan had already been paid.
local function collectPipeNeighbourhood(state)
    local seen = {}
    local coordinates = {}

    local function add(x, y, z)
        local key = tostring(x) .. ":" .. tostring(y) .. ":" .. tostring(z)
        if seen[key] then
            return
        end
        seen[key] = true
        coordinates[#coordinates + 1] = { x = x, y = y, z = z }
    end

    for _, pipeData in pairs(state.pipes) do
        add(pipeData.x, pipeData.y, pipeData.z)
        for _, offset in ipairs(Constants.NETWORK_NEIGHBOR_OFFSETS) do
            add(pipeData.x + offset.x, pipeData.y + offset.y, pipeData.z + offset.z)
        end
    end

    return coordinates
end

-- Rebuild the endpoint index from the world, and say what it found that nobody had recorded.
-- The old per-minute behaviour, kept as a ten-minute BACKSTOP rather than the working path, and made to
-- report: a tile it discovers that the registry did not claim means a fixture became plumbed without
-- EndpointPlumbing.plumb hearing about it. A silent backstop could never answer that; if this one stays
-- quiet across enough sessions it can be deleted.
function System.reindexEndpoints()
    local coordinates = collectPipeNeighbourhood(State.ensure())
    local known = State.getEndpoints()
    local discovered = 0

    -- The FIRST index of a save is a migration, not a finding: a save made before the registry existed has
    -- every plumbed fixture unrecorded, and reporting each as an escape would bury the real case.
    local migrating = not State.endpointsIndexed()

    for _, position in ipairs(coordinates) do
        local square = getSquare(position.x, position.y, position.z)
        if square then
            local plumbed = false
            for _, endpointObject in ipairs(EndpointObjects.collectOnSquare(square)) do
                if EndpointPlumbing.isPlumbed(endpointObject) then
                    plumbed = true
                    break
                end
            end
            if not plumbed and square.getObjects then
                local objects = square:getObjects()
                for i = 0, objects:size() - 1 do
                    local worldObject = objects:get(i)
                    if GeneratorFuel.isGenerator(worldObject)
                        and GeneratorFuel.isPlumbed(worldObject) then
                        plumbed = true
                        break
                    end
                end
            end
            if plumbed and not known[State.squareKey(position.x, position.y, position.z)] then
                discovered = discovered + 1
                if not migrating then
                    Logger.warn(string.format(
                        "ENDPOINT NOT INDEXED: a plumbed fixture at %d:%d:%d was found by the sweep, "
                        .. "not by an event. The per-minute refresh would have missed it.",
                        position.x, position.y, position.z))
                end
                State.registerEndpoint(position.x, position.y, position.z)
            end
        end
    end

    if migrating then
        Logger.log(string.format(
            "Endpoint index built for this save: %d plumbed tile(s) recorded. From here they are "
            .. "recorded as they are plumbed, and this sweep is only a backstop.", discovered))
    end

    State.markEndpointsIndexed()
    return discovered
end

-- The per-minute refresh, reading the index instead of searching for its work.
-- Each entry is a CLAIM, settled here: a tile whose square is loaded and holds nothing plumbed is
-- dropped, while a tile whose square is NOT loaded is left alone -- walking away from your base must
-- not erase its plumbing.
-- Drop the old external-water stamp from plumbed fixtures, once per save. Nothing reads it any more (the
-- classification comes off the sprite, Take A Bath And Shower only), so a save that already ran this
-- pass for the old re-derivation keeps its stamps harmlessly; plumb and unplumb clear them too.
function System.reclassifyExternalFixtures()
    if State.externalFixturesReclassified() then
        return 0
    end

    local changed = 0
    for _, position in pairs(State.getEndpoints()) do
        local square = getSquare(position.x, position.y, position.z)
        if square then
            for _, endpointObject in ipairs(EndpointObjects.collectOnSquare(square)) do
                if EndpointPlumbing.isPlumbed(endpointObject)
                    and EndpointPlumbing.reclassifyExternalFixture(endpointObject) then
                    changed = changed + 1
                end
            end
        end
    end

    -- Marked whatever the count: this is a one-off correction for saves that predate it, not a sweep to
    -- repeat. A tile whose square was not loaded keeps its stamp, and re-plumbing still corrects it.
    State.markExternalFixturesReclassified()
    if changed > 0 then
        Logger.log(string.format(
            "Endpoint classification migrated for this save: dropped the old external-water stamp from "
            .. "%d fixture(s).", changed))
    end
    return changed
end

-- One fixture tile, refreshed. Returns (found, fixtures): `found` counts everything plumbed on the
-- tile and decides whether the index entry still earns its place, `fixtures` counts only the fixtures
-- and is what the profile reads. A square that is not loaded returns nil, which says neither.
local function refreshEndpointsAt(position)
    local square = getSquare(position.x, position.y, position.z)
    if not square then
        return nil
    end

    local found, fixtures = 0, 0
    for _, endpointObject in ipairs(EndpointObjects.collectOnSquare(square)) do
        if EndpointPlumbing.isPlumbed(endpointObject) then
            found = found + 1
            fixtures = fixtures + 1
            EndpointPlumbing.refreshEndpointSource(endpointObject)
        end
    end

    if square.getObjects then
        local objects = square:getObjects()
        for i = 0, objects:size() - 1 do
            local worldObject = objects:get(i)
            if GeneratorFuel.isGenerator(worldObject) and GeneratorFuel.isPlumbed(worldObject) then
                found = found + 1
                GeneratorFuel.refresh(worldObject)
            end
        end
    end

    return found, fixtures
end

-- A fixture sits beside the line as often as on it, so its own tile and its four cardinal neighbours
-- all count -- the same rule the plumbing itself uses to decide a fixture is connected.
local function withinReach(reach, position)
    if reach[State.squareKey(position.x, position.y, position.z)] then
        return true
    end
    for _, offset in ipairs(Constants.CARDINAL_OFFSETS) do
        if reach[State.squareKey(position.x + offset.x, position.y + offset.y,
            position.z + offset.z)] then
            return true
        end
    end
    return false
end

function System.refreshPlumbedEndpoints()
    -- A save made before the index existed has plumbed fixtures and no record of them. Find them once, on
    -- the first pass after loading, and never again.
    if not State.endpointsIndexed() then
        System.reindexEndpoints()
    end

    -- After the index, because it walks what the index holds.
    local okReclass, errReclass = pcall(System.reclassifyExternalFixtures)
    if not okReclass then
        Logger.error("Endpoint classification migration failed: " .. tostring(errReclass))
    end

    local stale = nil
    local visited = 0

    for key, position in pairs(State.getEndpoints()) do
        local found, fixtures = refreshEndpointsAt(position)
        if found then
            visited = visited + fixtures
            if found == 0 then
                stale = stale or {}
                stale[#stale + 1] = key
            end
        end
    end

    for _, key in ipairs(stale or {}) do
        State.getEndpoints()[key] = nil
    end

    -- Visited here against written in EndpointFluidSource: the gap is what this pass costs for nothing.
    Profiler.count("endpoints: fixtures visited", visited)
end

-- The same refresh, narrowed to the networks something actually moved on. The marks are raised in
-- ContainerAdapter.writeDescriptorWaterAmount, the one place every litre of this mod passes through.
--
-- Expanded by HYDRAULIC ZONE and deliberately NOT by NetworkAccess.getNetworkSquares: that one keeps
-- routers solid, while a draw crosses a bare one (Hydraulics.drawReachableFrom follows viaRouter
-- transitively). Expanding with it would leave every fixture downstream of a router reading a stale
-- number after the tile upstream filled. A zone covers bare routers, so it is a SUPERSET of the real
-- reach: it refreshes too much, which is the failure worth having.
-- Returns true when the marks had gone global and this WAS the full sweep.
function System.refreshDirtyEndpoints()
    local marks, wholeMap = Invalidate.takeDirtyTiles()
    if wholeMap then
        Profiler.count("endpoints: dirty passes gone global", 1)
        System.refreshPlumbedEndpoints()
        return true
    end

    local reach, seenZone, marked = {}, {}, 0

    for key, position in pairs(marks) do
        marked = marked + 1
        -- The marked tile is always in reach, even when its network has gone: refreshEndpointSource is
        -- what disconnects a fixture whose pipe was removed, and it has to be reached to do it.
        reach[key] = true

        local square = getSquare(position.x, position.y, position.z)
        local solution = square and Hydraulics.solveAt(square) or nil
        local zoneId = solution and Hydraulics.zoneIdOf(solution) or nil
        -- Memoised for THIS pass and no longer. A zone id lives as long as one solve and does not
        -- survive an invalidation, so it is a memo here and worthless as anything kept.
        if solution and not (zoneId and seenZone[zoneId]) then
            if zoneId then
                seenZone[zoneId] = true
            end
            for _, pipeSquare in ipairs(Hydraulics.pipeSquares(solution)) do
                reach[State.squareKey(pipeSquare:getX(), pipeSquare:getY(), pipeSquare:getZ())] = true
            end
        end
    end

    Profiler.count("endpoints: dirty tiles taken", marked)
    if marked == 0 then
        return
    end

    local visited = 0
    for _, position in pairs(State.getEndpoints()) do
        if withinReach(reach, position) then
            local _, fixtures = refreshEndpointsAt(position)
            visited = visited + (fixtures or 0)
        end
    end
    -- No index pruning here. This pass looks at a subset, and a tile it did not visit is not evidence
    -- of anything; the sweep is what decides an entry has stopped earning its place.
    Profiler.count("endpoints: dirty fixtures visited", visited)
end

-- `afterLayoutChange` defaults to true: a build or a removal really has changed the shape.
-- The ten-minute pass passes FALSE. It calls this to re-read containers and rebuild the graph, not
-- because anything changed, and dropping the head field on that timer cost a full cold solve -- 141 ms,
-- arriving every seven real seconds at x3 speed -- for a shape that was almost always identical.
-- Nothing is lost by not dropping: every way the layout can actually change fires an object event that
-- drops by tile, and the one path known to fire none (fire) is caught by verifyCachesAgainstTheWorld,
-- which reports the drift AND falls back to the wholesale drop. Dropping because something IS wrong,
-- rather than in case it might be.
function System.rebuild(afterLayoutChange)
    if afterLayoutChange ~= false then
        -- Both caches invalidate by tile on object events, but a build and the rebuild it triggers happen in the
        -- same frame -- so without this the refresh that follows would still see the pre-build shape.
        Invalidate.registryRebuilt()
    end

    System.scanContainersAroundPipes()
    State.rebuildGraph()
end

function System.tick()
    local ok, err = pcall(function()
        -- Broken out because 10min measured 26 ms a pass and nothing said which third that was. A rebuild drops
        -- the traversal cache and the head field, so it is also what makes the NEXT cold solve happen.
        Profiler.time("10min/rebuild", System.rebuild, false)
        -- Levelling runs on its own two-minute cadence now (see onEveryOneMinute). Kept here as well so a
        -- rebuild -- and the debug "force network tick" that calls this -- still leaves the water settled;
        -- a settle that has nothing to move writes nothing, so the overlap costs a walk and no packets.
        Profiler.time("10min/redist", System.redistributeWater)
        Profiler.time("10min/endpoints", System.refreshPlumbedEndpoints)
    end)

    if not ok then
        Logger.error("Tick failed: " .. tostring(err))
    end
end

function System.registerPipeAt(x, y, z, metadata)
    State.registerPipe(x, y, z, metadata)
    System.rebuild()
    System.refreshPlumbedEndpoints()
    if isSinglePlayer() then
        PipeAutotile.refreshAround(x, y, z)
    end
end

function System.unregisterPipeAt(x, y, z)
    local coordinates = {
        { x = x, y = y, z = z },
    }

    for _, offset in ipairs(Constants.NETWORK_NEIGHBOR_OFFSETS) do
        coordinates[#coordinates + 1] = {
            x = x + offset.x,
            y = y + offset.y,
            z = z + offset.z,
        }
    end

    releasePlumbedEndpointReservationsNearCoordinates(coordinates)
    State.unregisterPipe(x, y, z)
    System.rebuild()

    -- Catch the object that just lost the pipe on its OWN square (it is no longer adjacent to any
    -- remaining pipe, so the full scan below would miss it)...
    refreshPlumbedEndpointsNearCoordinates(coordinates)
    refreshPlumbedGeneratorsNearCoordinates(coordinates)
    -- ...and immediately refresh every object still attached anywhere in the (now smaller) network,
    -- so a break far down a long pipe chain is reflected at once (no stale "phantom water").
    System.refreshPlumbedEndpoints()
    if isSinglePlayer() then
        PipeAutotile.refreshAround(x, y, z)
    end
end

function System.forceGlobalWaterShutoff()
    local sandboxOptions = getSandboxOptions and getSandboxOptions() or nil
    if sandboxOptions and sandboxOptions.set then
        sandboxOptions:set("WaterShut", 1)
        sandboxOptions:set("WaterShutModifier", 0)
        if sandboxOptions.toLua then
            sandboxOptions:toLua()
        end
    end

    if SandboxVars then
        SandboxVars.WaterShut = 1
        SandboxVars.WaterShutModifier = 0
    end

    Logger.warn("Debug forced global water shutoff")
end

local function onInitGlobalModData()
    -- Nothing was ever marked for a world that has only just been read: the first pass covers all of it.
    Invalidate.everythingChanged()
    State.ensure()
    System.rebuild()
    System.refreshPlumbedEndpoints()
    Logger.log("Server state initialized")
end

-- Pipe removal is processed ONE TICK later: some removal events (notably OnObjectAboutToBeRemoved, used
-- by the moveable pickup) fire BEFORE the object leaves the square, so a synchronous re-check would
-- still see the pipe. The next-tick guard also covers multi-pipe squares and cancelled removals.
local pendingPipeRemovals = {}
local pendingMaterialDrops = {}
-- Valves taken off their pipe: the registry's closed flag on that tile is cleared once they are gone.
local pendingValveRemovals = {}
local pendingRemovalScheduled = false

-- Chance a dismantled pipe hands its build material back. The scrap table cannot know what the pipe was
-- built FROM; this code can (see WaterPipeScrap.lua).
local DISMANTLE_RETURN_CHANCE = 90

-- Diagnostics for the build-material stamp, logged once per outcome (see schedulePipeRemoval).
local loggedDismantleMaterial = {}

-- Every key a pipe's modData carries, sorted: a pipe that lost all its modData is a different bug from
-- one that only lost the material stamp.
local function describeModDataKeys(modData)
    if not modData then
        return "<no modData>"
    end
    local keys = {}
    local ok = pcall(function()
        for key in pairs(modData) do
            keys[#keys + 1] = tostring(key)
        end
    end)
    if not ok then
        return "<unreadable>"
    end
    table.sort(keys)
    return "{" .. table.concat(keys, ",") .. "}"
end

-- Fittings a pipe carries (valve, gauge) come down with it: neither is valid without a pipe, and a valve
-- left behind would keep its state. Called only once the pipe is confirmed gone.
local FITTING_RETURNS = {
    [Constants.VALVE_MODDATA_KEY] = { "Base.MetalPipe", "Base.IronBarHalf" },
    [Constants.GAUGE_MODDATA_KEY] = { "Base.MetalPipe", "Base.ElectronicsScrap" },
}

-- Fittings being taken down right now. RemoveTileObject raises the event that pays for a dismantled
-- fitting, so this stops a valve removed with its pipe from being paid twice.
local fittingsComingDown = {}

local function fittingReturnsFor(object)
    local ok, modData = pcall(object.getModData, object)
    if not ok or not modData then
        return nil
    end
    for key, returns in pairs(FITTING_RETURNS) do
        if modData[key] == true then
            return returns
        end
    end
    return nil
end

local function takeDownFittingsOn(square, returnsMaterial)
    -- The server removes and tells the clients. A client removing too makes the server's packet,
    -- which names the object by index, take whatever slid into that index.
    if isClient and isClient() then
        return
    end
    if not square or not square.getObjects then
        return
    end
    local objects = square:getObjects()
    local doomed = {}
    for index = 0, objects:size() - 1 do
        local object = objects:get(index)
        local returns = fittingReturnsFor(object)
        if returns then
            doomed[#doomed + 1] = { object = object, returns = returns }
        end
    end
    if #doomed == 0 then
        return
    end

    for _, entry in ipairs(doomed) do
        fittingsComingDown[entry.object] = true
        if isServer and isServer() then
            pcall(square.transmitRemoveItemFromSquareOnClients, square, entry.object)
        end
        pcall(square.RemoveTileObject, square, entry.object)
        fittingsComingDown[entry.object] = nil

        if returnsMaterial then
            for _, itemType in ipairs(entry.returns) do
                if ZombRand and ZombRand(100) < DISMANTLE_RETURN_CHANCE then
                    pcall(square.AddWorldInventoryItem, square, itemType, 0.5, 0.5, 0.0)
                end
            end
        end
    end

    pcall(square.RecalcProperties, square)
    pcall(square.RecalcAllWithNeighbours, square, true)
end

local function squareHoldsObject(square, object)
    local objects = square and square.getObjects and square:getObjects() or nil
    if not objects then
        return false
    end
    for index = 0, objects:size() - 1 do
        if objects:get(index) == object then
            return true
        end
    end
    return false
end

local function processPendingPipeRemovals()
    pendingRemovalScheduled = false
    if Events and Events.OnTick then
        Events.OnTick.Remove(processPendingPipeRemovals)
    end

    local toProcess = pendingPipeRemovals
    pendingPipeRemovals = {}
    local drops = pendingMaterialDrops
    pendingMaterialDrops = {}

    -- Material returns first, one per dismantled OBJECT: a cancelled removal drops nothing, and a
    -- multi-pipe square pays for exactly the pipe that was taken down.
    --
    -- ONE side pays. lua/server is loaded on multiplayer clients too, so every client saw the removal and
    -- would spawn its own pipe. The server side pays; SP is neither client nor server and pays as before.
    if isClient and isClient() then
        drops = {}
    end

    -- A valve that really left stops splitting the network now, not at the ten-minute scan.
    local valves = pendingValveRemovals
    pendingValveRemovals = {}
    local reopened = false
    for _, entry in ipairs(valves) do
        local square = getSquare(entry.x, entry.y, entry.z)
        if square and not squareHoldsObject(square, entry.object) then
            Invalidate.squareChanged(square)
            -- Only a valve the registry held closed splits anything; an open one has nothing to rejoin.
            local pipe = State.ensure().pipes[State.squareKey(entry.x, entry.y, entry.z)]
            local wasClosed = pipe and pipe.metadata and pipe.metadata.valveClosed == true
            if wasClosed and not (isClient and isClient()) then
                reopened = State.setPipeValveClosed(entry.x, entry.y, entry.z, false) or reopened
            end
        end
    end
    if reopened then
        Invalidate.layoutChanged()
        System.rebuild()
        System.refreshPlumbedEndpoints()
    end

    for _, drop in ipairs(drops) do
        local square = getSquare(drop.x, drop.y, drop.z)
        if square and square.getObjects then
            local stillThere = false
            local objects = square:getObjects()
            for index = 0, objects:size() - 1 do
                if objects:get(index) == drop.object then
                    stillThere = true
                    break
                end
            end
            if not stillThere and ZombRand and ZombRand(100) < DISMANTLE_RETURN_CHANCE then
                pcall(square.AddWorldInventoryItem, square, drop.itemType, 0.5, 0.5, 0.0)
            end
        end
    end

    for _, position in pairs(toProcess) do
        local square = getSquare(position.x, position.y, position.z)
        -- Only unregister once the square is loaded and no pipe remains there.
        if square and PipeObjectUtils.getPipeOnSquare(square) == nil then
            System.unregisterPipeAt(position.x, position.y, position.z)
            takeDownFittingsOn(square, position.fittingsReturn)
        end
    end
end

-- `fittingsReturn`: what stands on the pipe pays for itself, even when the pipe does not (a sledgehammer).
local function schedulePipeRemoval(object, returnsMaterial, fittingsReturn)
    if not object or not PipeObjectUtils.isPipeObject(object) then
        return
    end

    local square = object.getSquare and object:getSquare() or nil
    if not square then
        return
    end

    local x, y, z = square:getX(), square:getY(), square:getZ()
    local key = tostring(x) .. ":" .. tostring(y) .. ":" .. tostring(z)
    local queued = pendingPipeRemovals[key]
    -- OR-ed: a square whose pipe was DISMANTLED pays for its fittings even if a second event for the
    -- same tile (a destroyed neighbour object) arrives claiming nothing comes back.
    pendingPipeRemovals[key] = { x = x, y = y, z = z,
        returnsMaterial = (queued and queued.returnsMaterial) or (returnsMaterial and true or false),
        fittingsReturn = (queued and queued.fittingsReturn) or (fittingsReturn and true or false) }

    -- The material has to be read NOW: by the time the removal is confirmed next tick the object and its
    -- modData are gone.
    -- CLAY GIVES NOTHING BACK. A fired clay segment cannot be unfired, so it is spent the moment it is
    -- laid. That is the trade against metal: clay is cheap and needs no forge, but it is one-way, while a
    -- metal pipe is salvage. Without this, clay would be strictly better and nobody would forge one.
    -- Pipe a building pass laid gives nothing back either: the pass is priced per fixture, not per tile.
    if returnsMaterial then
        local material, source = PipeObjectUtils.getBuildMaterial(object)
        material = material or "metal"
        local spent = material == Constants.PIPE_MATERIAL_CLAY or material == Constants.PIPE_MATERIAL_GENERATED

        -- Once per outcome per session. The build side logs what it stamped; this logs what the other end
        -- concluded, which is the only way to tell "never stamped" from "stamped and lost".
        if not loggedDismantleMaterial[material] then
            loggedDismantleMaterial[material] = true
            local okMod, modData = pcall(object.getModData, object)
            Logger.log(string.format(
                "dismantle at %d:%d:%d -> %s (via %s, modData keys=%s)",
                x, y, z, spent and (material:upper() .. ", returns nothing") or "metal, returns a pipe",
                source, describeModDataKeys(okMod and modData or nil)))
        end

        if not spent then
            pendingMaterialDrops[#pendingMaterialDrops + 1] = {
                x = x, y = y, z = z, object = object,
                itemType = "Base.MetalPipe",
            }
        end
    end

    if not pendingRemovalScheduled and Events and Events.OnTick then
        pendingRemovalScheduled = true
        Events.OnTick.Add(processPendingPipeRemovals)
    elseif not (Events and Events.OnTick) then
        -- Fallback (no OnTick): process immediately.
        processPendingPipeRemovals()
    end
end

-- ===== Purifier removal =====
--
-- The tank is a 2x2 entity whose four quadrants are four separate objects, and only ONE of them carries
-- the purifier modData. Whichever quadrant a removal takes, the other three would be left standing:
-- a tank that draws nothing, cleans nothing and cannot be rebuilt because its own footprint is still
-- occupied. So a removal anywhere on the footprint takes the whole footprint down.
--
-- Same next-tick shape as the pipe path above, and for the same reason: OnObjectAboutToBeRemoved fires
-- BEFORE the object leaves, so whether it really went is a question that can only be answered later.
local pendingPurifierRemovals = {}
local pendingPurifierScheduled = false
-- Anchors whose footprint we are dismantling RIGHT NOW. Removing the other three quadrants raises the
-- very events that brought us here; without this the tank would re-queue itself and pay out again.
local purifiersComingDown = {}

-- Take every tank quadrant off a square. Returns how many went.
local function removeTankPartsOn(square)
    -- Server-side only, for the same reason as takeDownFittingsOn.
    if isClient and isClient() then
        return 0
    end
    if not square or not square.getObjects then
        return 0
    end
    local objects = square:getObjects()
    local doomed = {}
    for index = 0, objects:size() - 1 do
        local object = objects:get(index)
        if Purifier.isTankPart(object) then
            doomed[#doomed + 1] = object
        end
    end
    for _, object in ipairs(doomed) do
        if isServer and isServer() then
            pcall(square.transmitRemoveItemFromSquareOnClients, square, object)
        end
        pcall(square.RemoveTileObject, square, object)
    end
    if #doomed > 0 then
        pcall(square.RecalcProperties, square)
        pcall(square.RecalcAllWithNeighbours, square, true)
    end
    return #doomed
end

-- How much of a tank is still standing on the footprint anchored here. Asked at SCHEDULE time, while
-- the object being removed is still on its square: a second event for a tank that already came down
-- answers 0, and that is what stops a broken tank from being paid for as a dismantle when the two events
-- it raises land in different ticks.
local function tankPartsStandingAt(x, y, z)
    local standing = 0
    for _, offset in ipairs(Purifier.FOOTPRINT_OFFSETS) do
        local square = getSquare(x + offset[1], y + offset[2], z)
        local objects = square and square.getObjects and square:getObjects() or nil
        for index = 0, (objects and objects:size() or 0) - 1 do
            if Purifier.isTankPart(objects:get(index)) then
                standing = standing + 1
            end
        end
    end
    return standing
end

local function dropDismantleReturns(square)
    if not square or not square.AddWorldInventoryItem or not ZombRand then
        return
    end
    -- Same one-side rule as the pipe payout above: a co-op host would otherwise salvage the tank twice.
    if isClient and isClient() then
        return
    end
    for _, entry in ipairs(Constants.PURIFIER_DISMANTLE_RETURNS) do
        for _ = 1, (entry.count or 1) do
            if ZombRand(100) < (entry.chance or 100) then
                pcall(square.AddWorldInventoryItem, square, entry.itemType, 0.5, 0.5, 0.0)
            end
        end
    end
end

local function processPendingPurifierRemovals()
    pendingPurifierScheduled = false
    if Events and Events.OnTick then
        Events.OnTick.Remove(processPendingPurifierRemovals)
    end

    local toProcess = pendingPurifierRemovals
    pendingPurifierRemovals = {}

    for key, entry in pairs(toProcess) do
        local origin = getSquare(entry.ox, entry.oy, entry.oz)
        -- A removal event is not proof the object left: a cancelled dismantle raises it too, and taking
        -- the rest of the tank down over one would destroy a purifier nobody removed.
        if origin and not squareHoldsObject(origin, entry.object) then
            purifiersComingDown[key] = true
            local removed = 0
            for _, offset in ipairs(Purifier.FOOTPRINT_OFFSETS) do
                local square = getSquare(entry.x + offset[1], entry.y + offset[2], entry.z)
                if square then
                    removed = removed + removeTankPartsOn(square)
                    State.unregisterPurifier(square:getX(), square:getY(), square:getZ())
                end
            end
            purifiersComingDown[key] = nil

            if entry.returnsMaterial then
                dropDismantleReturns(getSquare(entry.x, entry.y, entry.z) or origin)
            end
            Logger.log(string.format("purifier removed at %d:%d:%d -> %d leftover quadrant(s) cleared, %s",
                entry.x, entry.y, entry.z, removed,
                entry.returnsMaterial and "dismantled (returns paid)" or "destroyed (returns nothing)"))
        end
    end
end

-- `returnsMaterial` is false for destruction and true for a dismantle, and once one path has said false
-- for a tank the other cannot talk it back up: something broken raises BOTH events for the same object.
local function schedulePurifierRemoval(object, returnsMaterial)
    if not object or not Purifier.isTankPart(object) then
        return
    end
    local square = object.getSquare and object:getSquare() or nil
    if not square then
        return
    end

    local x, y, z = Purifier.anchorCoordsForPart(object)
    if not x then
        -- A purifier with no tank sprite: pre-2x2 save, or art another mod replaced. It is its own
        -- footprint, and the sweep below simply finds nothing at the other three offsets.
        x, y, z = square:getX(), square:getY(), square:getZ()
    end

    local key = tostring(x) .. ":" .. tostring(y) .. ":" .. tostring(z)
    if purifiersComingDown[key] then
        return   -- our own sweep, raising the events it was triggered by
    end
    if tankPartsStandingAt(x, y, z) == 0 then
        return   -- this tank is already down: a late second event for it, not a removal
    end

    local existing = pendingPurifierRemovals[key]
    if existing then
        existing.returnsMaterial = existing.returnsMaterial and returnsMaterial
        return
    end
    pendingPurifierRemovals[key] = {
        x = x, y = y, z = z,
        ox = square:getX(), oy = square:getY(), oz = square:getZ(),
        object = object, returnsMaterial = returnsMaterial and true or false,
    }

    if not pendingPurifierScheduled and Events and Events.OnTick then
        pendingPurifierScheduled = true
        Events.OnTick.Add(processPendingPurifierRemovals)
    elseif not (Events and Events.OnTick) then
        processPendingPurifierRemovals()
    end
end

-- Exposed for tools/conservation/test_purifier_removal.lua. The sweep is the only thing standing
-- between one removed quadrant and three orphans, and no other seam reaches it.
System.schedulePurifierRemoval = schedulePurifierRemoval
System.processPurifierRemovals = processPendingPurifierRemovals

-- A fitting dismantled by itself pays its materials back (vanilla's scrap pays nothing for it). Confirmed
-- on the next tick, as for pipes, so a cancelled removal pays nothing.
local function scheduleFittingRemoval(object)
    if not object or fittingsComingDown[object] then
        return
    end
    if Valve.isValve(object) and object.getSquare then
        local square = object:getSquare()
        if square then
            pendingValveRemovals[#pendingValveRemovals + 1] = {
                x = square:getX(), y = square:getY(), z = square:getZ(), object = object,
            }
        end
    end
    local returns = fittingReturnsFor(object)
    if not returns then
        return
    end
    local square = object.getSquare and object:getSquare() or nil
    if not square then
        return
    end

    -- Hit by the sledgehammer itself it gives nothing. The tick below still settles a valve that left.
    if not Sledgehammer.isSwinging() then
        local x, y, z = square:getX(), square:getY(), square:getZ()
        for _, itemType in ipairs(returns) do
            pendingMaterialDrops[#pendingMaterialDrops + 1] = {
                x = x, y = y, z = z, object = object, itemType = itemType,
            }
        end
    end

    if not pendingRemovalScheduled and Events and Events.OnTick then
        pendingRemovalScheduled = true
        Events.OnTick.Add(processPendingPipeRemovals)
    elseif not (Events and Events.OnTick) then
        processPendingPipeRemovals()
    end
end

local function onDestroyIsoThumpable(thump, player)
    -- Broken by a zombie or a weapon -- nothing comes back. The sledgehammer never comes this way.
    schedulePipeRemoval(thump, false, false)
    schedulePurifierRemoval(thump, false)
end

-- A vessel joining or leaving the line changes what every fixture on it can serve, and until now that
-- only reached them on the next minute's pass -- two of them, in fact: one to notice the vessel and one
-- to refresh the fixtures. A barrel hung on a freshly plumbed house left its taps reading empty for
-- over a minute and a half. So the network is told at once.
--
-- Bounded by the network itself, and only for a vessel landing on a tile that carries pipe: the walk
-- and one refresh per fixture, on an event the player raises by hand.
local function refreshEndpointsOnNetworkAt(square)
    if not square then
        return
    end
    local squares = NetworkAccess.getNetworkSquares(square)
    if not squares or #squares == 0 then
        Logger.warn(("Vessel refresh at %d:%d:%d reached no network squares -- nothing refreshed")
            :format(square:getX(), square:getY(), square:getZ()))
        return 0
    end
    local coordinates = {}
    for _, pipeSquare in ipairs(squares) do
        coordinates[#coordinates + 1] =
            { x = pipeSquare:getX(), y = pipeSquare:getY(), z = pipeSquare:getZ() }
    end
    return refreshPlumbedEndpointsNearCoordinates(coordinates), #squares
end

-- Runs a tick after the event, once the object has really arrived or left: re-reading the tile inside
-- OnObjectAboutToBeRemoved put the leaving vessel straight back into the classification.
local function refreshAfterVesselChange(square)
    local refreshed, reach = refreshEndpointsOnNetworkAt(square)
    Logger.log(("Vessel on a piped tile at %d:%d:%d -- refreshed %d fixture(s) over %d network tile(s)")
        :format(square:getX(), square:getY(), square:getZ(), refreshed or 0, reach or 0))
end

local pendingVesselSquares = {}
local vesselChangeScheduled = false

local function processPendingVesselChanges()
    vesselChangeScheduled = false
    if Events and Events.OnTick then
        Events.OnTick.Remove(processPendingVesselChanges)
    end
    local squares = pendingVesselSquares
    pendingVesselSquares = {}

    local changed = {}
    for _, position in pairs(squares) do
        local square = getSquare(position.x, position.y, position.z)
        if square and PipeObjectUtils.getPipeOnSquare(square) then
            Invalidate.squareChanged(square)
            changed[#changed + 1] = square
        end
    end
    -- lua/server runs on clients too: there, only the local caches. The registry and the fixtures are
    -- the server's.
    if #changed == 0 or (isClient and isClient()) then
        return
    end

    -- The levelling reads the registry of containers: rebuilt once for the batch, the vessels join the
    -- next pass.
    local okRebuild, errRebuild = pcall(System.rebuild, false)
    if not okRebuild then
        Logger.error("Vessel change failed: " .. tostring(errRebuild))
        return
    end
    for _, square in ipairs(changed) do
        local ok, err = pcall(refreshAfterVesselChange, square)
        if not ok then
            Logger.error("Vessel change failed: " .. tostring(err))
        end
    end
end

-- By tile, because the client's notice names a tile and the object may be gone when it is handled.
local function scheduleVesselChange(square)
    if not square then
        return
    end
    local x, y, z = square:getX(), square:getY(), square:getZ()
    pendingVesselSquares[State.squareKey(x, y, z)] = { x = x, y = y, z = z }
    if vesselChangeScheduled then
        return
    end
    if Events and Events.OnTick then
        vesselChangeScheduled = true
        Events.OnTick.Add(processPendingVesselChanges)
    else
        processPendingVesselChanges()
    end
end

-- A timed action finished on this tile. If it changed which objects there hold fluid -- an object made
-- a vessel in place raises no event at all -- the network hears it as it would a vessel set down.
function System.recheckVesselsAt(square)
    if not (square and PipeObjectUtils.getPipeOnSquare(square) and Adapter.reclassifySquare(square)) then
        return
    end
    -- An action finished on a client changes the server's world without any event the server hears.
    if isClient and isClient() then
        Invalidate.squareChanged(square)
        local player = getPlayer and getPlayer() or nil
        if player and sendClientCommand then
            sendClientCommand(player, "WaterPipes", "vesselChanged",
                { x = square:getX(), y = square:getY(), z = square:getZ() })
        end
        return
    end
    scheduleVesselChange(square)
end

-- Asked while the object still exists: on a removal there is nothing left to ask a tick later.
-- A pipe is never a vessel, and is turned away before the tile's pipe scan is read: reading it while
-- a leaving pipe is still there caches it, and its removal is then taken for a cancelled one.
local function noteVesselEvent(object)
    if not object or not object.getSquare or PipeObjectUtils.isPipeObject(object) then
        return
    end
    local ok, square = pcall(object.getSquare, object)
    if not ok or not square then
        return
    end
    if not PipeObjectUtils.getPipeOnSquare(square) or not Adapter.getWorldFluidKind(object) then
        return
    end
    scheduleVesselChange(square)
end

local function onObjectAdded(object)
    local ok, err = pcall(noteVesselEvent, object)
    if not ok then
        Logger.error("Vessel added handler failed: " .. tostring(err))
    end
end

-- Fires for moveable "Pick Up" and other lua-driven removals; without it a removed pipe would stay
-- registered and its endpoints would still read as connected. Dismantling comes through here, so this
-- path hands the build material back. So does the sledgehammer, which gets nothing: only its action tells.
local function onObjectAboutToBeRemoved(object)
    local returnsMaterial = not Sledgehammer.isSwinging()
    schedulePipeRemoval(object, returnsMaterial, true)
    schedulePurifierRemoval(object, returnsMaterial)
    scheduleFittingRemoval(object)
    local ok, err = pcall(noteVesselEvent, object)
    if not ok then
        Logger.error("Vessel removed handler failed: " .. tostring(err))
    end
end

-- Rotates through state.pipes a few tiles at a time, so every tile is checked eventually and no
-- single pass costs anything measurable.
local verifyCursor = 0
local VERIFY_TILES_PER_PASS = 12

local function verifyCachesAgainstTheWorld()
    local state = State.ensure()

    local coords = {}
    for _, pipeData in pairs(state.pipes) do
        coords[#coords + 1] = pipeData
    end
    if #coords == 0 then
        return
    end

    local disagreed = 0
    for step = 1, math.min(VERIFY_TILES_PER_PASS, #coords) do
        verifyCursor = (verifyCursor % #coords) + 1
        local pipeData = coords[verifyCursor]
        local square = getSquare(pipeData.x, pipeData.y, pipeData.z)
        if square then
            if Adapter.verifySquareVessels and not Adapter.verifySquareVessels(square) then
                disagreed = disagreed + 1
                Logger.warn(string.format(
                    "CACHE DRIFT: vessel classification at %d:%d:%d disagreed with the world. An "
                        .. "object arrived on or left that tile without either object event reaching "
                        .. "this side. See dev-notes/removal-events.md -- please report what was there.",
                    pipeData.x, pipeData.y, pipeData.z))
            end
            if PipeObjectUtils.verifySquareScan and not PipeObjectUtils.verifySquareScan(square) then
                disagreed = disagreed + 1
                Logger.warn(string.format(
                    "CACHE DRIFT: pipe scan at %d:%d:%d disagreed with the world. See "
                        .. "dev-notes/removal-events.md.",
                    pipeData.x, pipeData.y, pipeData.z))
            end
            -- Not drift and not a reason for the wholesale drop: a re-pricing repairs it, without a walk.
            if Hydraulics.verifySupplyAt and not Hydraulics.verifySupplyAt(square) then
                Logger.warn(string.format(
                    "SUPPLY DRIFT: the zone at %d:%d:%d was priced with no supply and its storage now "
                        .. "holds water -- filled without an event (rain, Transfer Fluids, another mod). "
                        .. "Re-priced.",
                    pipeData.x, pipeData.y, pipeData.z))
            end
        end
    end

    -- A disagreement means something else may be stale too, and the verifier only repaired the tiles it
    -- looked at. Falling back to the wholesale drop is the safe response to being wrong about the premise.
    if disagreed > 0 then
        Invalidate.worldVerified()
    end
end

-- Emitters are charged on a multiple of the ten-minute tick (Constants.IRRIGATION_STEP_MINUTES).
-- `dtHours` is the time that ACTUALLY elapsed since the last pass, so the water delivered per game-hour
-- is the same whatever the step -- six passes of 1/6 h spend exactly what one pass of 1 h does.
-- Only the queueing happens here; the emitters drain a few per frame under a millisecond budget.
local minutesSinceIrrigation = 0

local function stepIrrigation()
    minutesSinceIrrigation = minutesSinceIrrigation + 10
    if minutesSinceIrrigation < math.max(Constants.IRRIGATION_STEP_MINUTES or 60, 10) then
        return
    end

    local dtHours = minutesSinceIrrigation / 60
    minutesSinceIrrigation = 0

    Profiler.count("irrigation: passes started", 1)
    local ok, err = pcall(Irrigation.beginPass, dtHours)
    if not ok then
        Logger.error("Irrigation pass failed: " .. tostring(err))
    end
end

local function onEveryTenMinutes()
    System.tick()

    -- Rain contaminates uncovered water at the same ten-minute cadence the vanilla rain barrel fills
    -- on, so a passing shower is caught within one step.
    local okRain, errRain = pcall(System.processRainTaint)
    if not okRain then
        Logger.error("Rain contamination pass failed: " .. tostring(errRain))
    end

    stepIrrigation()
end

-- The endpoint index's backstop, deliberately NOT on the same frame as the pass above: it costs 13.5 ms
-- and System.tick costs 26, and landing both together made a 40 ms frame for no reason. It is a
-- backstop for a case that has never fired, so it runs every third ten-minute pass on a frame of its
-- own. If it ever does report something, that is the moment to make it more frequent.
local REINDEX_EVERY = 3
local reindexCountdown = 1
local reindexDue = false

-- Asked for on the ten-minute boundary, RUN on a later frame. The countdown is decided here so the
-- cadence stays tied to game time rather than to how many frames happen to pass.
local function requestEndpointReindex()
    reindexCountdown = reindexCountdown - 1
    if reindexCountdown > 0 then
        return
    end
    reindexCountdown = REINDEX_EVERY
    reindexDue = true
end

-- One flag, checked per frame: on a frame with nothing due the cost is a nil test. Work with a deadline
-- measured in minutes has no business insisting on a particular frame.
local function drainEndpointReindex()
    if not reindexDue then
        return
    end
    reindexDue = false

    local okIndex, errIndex = pcall(Profiler.time, "10min/reindex", System.reindexEndpoints)
    if not okIndex then
        Logger.error("Endpoint re-index failed: " .. tostring(errIndex))
    end
end

-- The last input to the head field with no event behind it: whether a pump has power. That is
-- square:haveElectricity(), which changes when a generator starts, stops or runs dry, and the game
-- announces none of it. So it is WATCHED rather than assumed stale -- one lookup per pump, against a
-- full re-solve every minute on the chance that it moved.
-- The first pass after a load finds no remembered state and invalidates once, which is correct: the
-- field was solved before any of this was known.
local pumpPowerState = {}

local function checkPumpPower()
    local state = State.ensure()
    local changed = false


    for key, pipeData in pairs(state.pipes) do
        local metadata = pipeData.metadata
        if not (metadata and metadata.kinds and not metadata.pump) then
            local square = getSquare(pipeData.x, pipeData.y, pipeData.z)
            local pump = square and Pump.findOnSquare(square)
            if pump then
                local powered = Pump.isPowered(pump) and true or false
                if pumpPowerState[key] ~= powered then
                    pumpPowerState[key] = powered
                    changed = true
                end
            elseif pumpPowerState[key] ~= nil then
                pumpPowerState[key] = nil        -- the pump left; the layout event already fired
            end
        end
    end

    return changed
end

-- The two watchers, and ONE drop between them. Both used to invalidate on their own, and both
-- invalidate on their first look of a session, so loading a game cost two full re-solves back to back.
-- They still want DIFFERENT drops, which is why this is not simply an `or`: pump power feeds the head
-- field and nothing else, while the mains shutoff is baked into a cached walk's supply floor.
local function checkWatchedInputs()
    -- Both, before either drop: a watcher skipped because an earlier one already decided to invalidate
    -- would never record its own state, and would then report a change every single minute.
    local pumpChanged = checkPumpPower()
    local supplyChanged = Invalidate.supplyClockChanged()

    if supplyChanged then
        Invalidate.flowPathChanged()                  -- the walks, and the field with them
    elseif pumpChanged then
        Invalidate.pumpStateChanged()                 -- the field only
    end

    -- The irrigation hold crosses frames; one that outlives its pass would freeze the head field. Same
    -- contract as System.reindexEndpoints: fix it, and say so.
    if Irrigation and Irrigation.releaseStrandedHold then
        local ok, released = pcall(Irrigation.releaseStrandedHold)
        if ok and released then
            Logger.warn("Irrigation: hold outlived its pass -- released by the per-minute backstop")
        end
    end
end

-- Minutes between levelling passes. See the call site at the end of onEveryOneMinute.
local REDIST_EVERY_MINUTES = 2
local redistCounter = 0

local function onEveryOneMinute()
    -- The head field is no longer dropped per frame, so this is what bounds how stale it can get. A minute
    -- is the cadence the water itself moves on, so the field is never reasoning about a supply that has
    -- since run dry, at one solve a minute instead of one a frame.
    -- The other un-evented input is the day the town water is cut: it is read live inside Mains.isLiveAt,
    -- so a cached walk would keep counting a dead main as a supply floor.
    Profiler.time("1min/invalidate", checkWatchedInputs)

    -- The vessel classification and the pipe-object scan used to be dropped here too, wholesale: measured at
    -- ~190 ms of client work in the frame that followed, protecting against nothing anyone has observed.
    -- Both are invalidated by tile on object add/remove and on LoadGridsquare, and pipes cannot be
    -- destroyed by anything but a player. What is left of the doubt is a VERIFICATION on the ten-minute
    -- pass, which is cheap and says out loud when it disagrees.

    -- Routers process once per in-game minute (rates are per-minute; dt defaults to 1.0). This is the
    -- cheap cadence -- no per-frame OnTick work -- at the cost of the readout updating once a minute.
    local okRouters, errRouters = pcall(Profiler.time, "1min/routers", System.processRouters)
    if not okRouters then
        Logger.error("Router processing failed: " .. tostring(errRouters))
    end

    local okPumps, errPumps = pcall(Profiler.time, "1min/pumps", System.processPumps)
    if not okPumps then
        Logger.error("Pump processing failed: " .. tostring(errPumps))
    end

    local okMains, errMains = pcall(Profiler.time, "1min/mains", System.processAllMains)
    if not okMains then
        Logger.error("Mains supply processing failed: " .. tostring(errMains))
    end

    local okHydrants, errHydrants = pcall(Profiler.time, "1min/hydrants", System.processHydrants)
    if not okHydrants then
        Logger.error("Hydrant processing failed: " .. tostring(errHydrants))
    end

    -- First, so the sweep behind it finds the marked networks already settled -- which is the reading
    -- needed before the sweep can go. The sweep is still here on purpose: it carries the consumption
    -- reconciliation and the disconnection check for every fixture, marked or not, and delaying the
    -- charge lets two fixtures draw the same litres. Splitting those off is its own step.
    local okDirty, sweptAll = pcall(Profiler.time, "1min/dirty-endpoints", System.refreshDirtyEndpoints)
    if not okDirty then
        Logger.error("Marked endpoint refresh failed: " .. tostring(sweptAll))
        sweptAll = false
    end

    -- Marks gone global already ran the full sweep this minute.
    if sweptAll ~= true then
        local ok, err = pcall(Profiler.time, "1min/endpoints", System.refreshPlumbedEndpoints)
        if not ok then
            Logger.error("Endpoint plumbing refresh failed: " .. tostring(err))
        end
    end

    -- Levelling between vessels used to ride the ten-minute tick, which is why a barrel took ten in-game
    -- minutes to answer for water that had already arrived. GravityFlow.settle is not rate-limited -- one
    -- pass equalises the whole component -- so the wait was cadence, not flow. Every two minutes instead:
    -- the pass is the cheapest the mod has (it walks the built component graph, not the world) at ~2.4%
    -- of a minute's work on a full base, and halving it again would only buy writes nobody can see.
    redistCounter = redistCounter + 1
    if redistCounter >= REDIST_EVERY_MINUTES then
        redistCounter = 0
        local okRedist, errRedist = pcall(Profiler.time, "2min/redist", System.redistributeWater)
        if not okRedist then
            Logger.error("Water redistribution failed: " .. tostring(errRedist))
        end
    end
end

-- Irrigation moved to stepIrrigation, on the ten-minute tick. What is left here is stagnation, which is
-- a days-scale process and has no reason to run faster.
local function onEveryHours()
    -- Stagnation is a days-scale process, so the hourly cadence keeps its network walk off the hot path.
    local okStag, errStag = pcall(System.processStagnation)
    if not okStag then
        Logger.error("Stagnation pass failed: " .. tostring(errStag))
    end
end

-- The only per-frame work the system does, and it costs one nil check on the frames where there is
-- no pass draining -- which is all but a handful an hour.
local function drainIrrigationPass()
    if not Irrigation.hasPendingPass() then
        return
    end

    -- Timed, because it was not and that hid a quarter of everything the mod does: the bucket table adds up
    -- only its TOP-LEVEL rows, and solve/search was happening underneath an untimed pass.
    local ok, err = pcall(Profiler.time, "irrigation/step",
        Irrigation.stepPass, Constants.IRRIGATION_EMITTERS_PER_TICK)
    if not ok then
        Logger.error("Irrigation step failed: " .. tostring(err))
        -- Drop the pass rather than retry the same failing emitter every frame from here to eternity.
        pcall(Irrigation.cancelPass)
    end
end

local function onWaterAmountChange(object, prevAmount)
    -- Ignore our OWN network writes -- the whole write, not just the event we fire at the end of one.
    -- Adapter.writeWorldFluidAmount holds this flag across the empty-then-refill, because those two calls
    -- raise the event from the engine as well and this handler used to run twice per write on the way
    -- past. Our writes report their own emptiness crossing, from the true before and after.
    if WaterPipes._suppressWaterEvent then
        return
    end

    if not object then
        return
    end

    -- A vessel made in place raised no add event, so it joins the network the way one set down does.
    -- Not asked off the pipes, nor for a fixture, which drinking raises this for constantly. The pipe
    -- test first: it is memoised, and the fixture test reads the object several times.
    if Adapter.isUnclassifiedVessel and object.getSquare and PipeObjectUtils.getPipeOnSquare(object:getSquare())
        and not EndpointObjects.isEndpointCandidate(object) then
        local okVessel, unclassified = pcall(Adapter.isUnclassifiedVessel, object)
        if okVessel and unclassified then
            pcall(noteVesselEvent, object)
        end
    end

    -- Its network's taps are due a refresh: this change did not go through the adapter's marks.
    if object.getSquare then
        local okSquare, square = pcall(object.getSquare, object)
        if okSquare and square then
            pcall(Invalidate.vesselWaterChanged, square)
        end
    end

    -- Somebody else moved this vessel's water. The head field cares only WHETHER a vessel holds water, so
    -- it has to hear about a crossing whoever caused it -- and an external writer is the only one left
    -- that will not report its own.
    if Adapter.noteEmptinessCrossing then
        local ok, amount = pcall(Adapter.readWorldFluidAmount, object)
        pcall(Adapter.noteEmptinessCrossing, object, prevAmount, ok and amount or 0)
    end

    -- Legacy hidden adapter objects from older saves (handled until cleaned up).
    if AdapterSource.isAdapterObject(object) then
        local ok, err = pcall(AdapterSource.onAdapterWaterAmountChange, object, prevAmount)
        if not ok then
            Logger.error("Adapter water change handler failed: " .. tostring(err))
        end
        return
    end

    -- A plumbed endpoint's own FluidContainer changed: reconcile consumption to the network.
    if EndpointPlumbing.isPlumbed(object) then
        local ok, err = pcall(FluidSource.onEndpointWaterAmountChange, object, prevAmount)
        if not ok then
            Logger.error("Endpoint water change handler failed: " .. tostring(err))
        end
    end

    -- Any change to a water vessel counts as movement and resets its stagnation clock. Reading the fluid
    -- type off the object leaves tainted water untouched, so tainting a vessel never resets its own clock.
    if Stagnation.isEnabled() and object.getModData then
        local ok, fluidType = pcall(function()
            local descriptors = Adapter.collectSquareContainers(object:getSquare())
            for _, descriptor in pairs(descriptors) do
                if descriptor.object == object then
                    return descriptor.fluidType
                end
            end
            return nil
        end)
        if ok and fluidType then
            Stagnation.noteMovement(object, fluidType)
        end
    end
end

local function findGeneratorOnSquare(square)
    if not square or not square.getObjects then
        return nil
    end
    local objects = square:getObjects()
    for index = 0, objects:size() - 1 do
        local candidate = objects:get(index)
        if GeneratorFuel.isGenerator(candidate) then
            return candidate
        end
    end
    return nil
end

local function resolveCommandSquare(args)
    if not args or args.x == nil or args.y == nil or args.z == nil then
        return nil
    end
    return getSquare(args.x, args.y, args.z)
end

-- When each tile last answered a client's syncFixture.
local fixtureSyncAt = {}

local function onClientCommand(module, command, player, args)
    if module ~= "WaterPipes" then
        return
    end

    -- Endpoint plumb/unplumb runs authoritatively on the server (clients only request it).
    -- Plumbing is per SQUARE, never per object. The client sends coordinates, so the server would
    -- otherwise pick the first endpoint it finds there while the player worked on another: a tile
    -- carrying a sink and a washer ended up half connected, and the menu then offered both a plumb and
    -- an unplumb for what looks like one fixture. Every endpoint on the tile moves together.
    if command == "plumbEndpoint" or command == "unplumbEndpoint"
        or command == "plumbEndpointsOnSquare" then
        local square = resolveCommandSquare(args)
        local endpoints = square and EndpointObjects.collectOnSquare(square) or {}
        if #endpoints == 0 then
            Logger.warn("Endpoint plumb command: no endpoint at "
                .. tostring(args and args.x) .. ":" .. tostring(args and args.y) .. ":" .. tostring(args and args.z))
            return
        end
        local wanted = command ~= "unplumbEndpoint"
        local landed = false
        for _, endpoint in ipairs(endpoints) do
            if EndpointPlumbing.isPlumbed(endpoint) ~= wanted then
                if wanted then
                    landed = EndpointPlumbing.plumb(endpoint) == true or landed
                else
                    EndpointPlumbing.unplumb(endpoint)
                end
            end
        end
        -- Booked only when something connected: a refused fixture is refunded when the pass closes.
        if command == "plumbEndpointsOnSquare" and landed then
            BuildingPlumbing.notePaidFixture(player, args.x, args.y, args.z)
        end
        return
    end

    -- Generator plumb/unplumb runs authoritatively on the server as well.
    if command == "plumbGenerator" or command == "unplumbGenerator" then
        local square = resolveCommandSquare(args)
        local generator = square and findGeneratorOnSquare(square)
        if not generator then
            Logger.warn("Generator plumb command: no generator at "
                .. tostring(args and args.x) .. ":" .. tostring(args and args.y) .. ":" .. tostring(args and args.z))
            return
        end
        if command == "plumbGenerator" then
            GeneratorFuel.plumb(generator)
        else
            GeneratorFuel.unplumb(generator)
        end
        return
    end

    -- Filter repair: the client's timed action has already consumed the repair kit from its inventory;
    -- the server just resets the (authoritative) filter condition on the purifier and re-syncs it.
    if command == "repairPurifier" then
        local square = resolveCommandSquare(args)
        local purifier = square and Purifier.findOnSquare(square)
        if not purifier then
            Logger.warn("Repair purifier command: no purifier at "
                .. tostring(args and args.x) .. ":" .. tostring(args and args.y) .. ":" .. tostring(args and args.z))
            return
        end
        Purifier.repairFilter(purifier)
        return
    end

    -- Same contract as repairPurifier: the client already spent the kit, the server owns the state.
    if command == "repairDrip" then
        local square = resolveCommandSquare(args)
        local drip = square and Irrigation.findDripOnSquare(square)
        if not drip then
            Logger.warn("Repair drip command: no drip emitter at "
                .. tostring(args and args.x) .. ":" .. tostring(args and args.y) .. ":" .. tostring(args and args.z))
            return
        end
        Irrigation.repairDrip(drip)
        return
    end

    -- Router pressure ceiling: server-authoritative so every client sees the same regulated zone.
    if command == "setRouterPressure" then
        local square = resolveCommandSquare(args)
        local router = square and Router.findOnSquare(square)
        if not router then
            Logger.warn("Set router pressure command: no router at "
                .. tostring(args and args.x) .. ":" .. tostring(args and args.y) .. ":" .. tostring(args and args.z))
            return
        end
        Router.setPressureCeiling(router, args and args.pressure)
        -- The replicated modData raises nothing on a client, so its caches would keep the old limit.
        sendServerCommand("WaterPipes", "routerPressureChanged", {
            x = square:getX(), y = square:getY(), z = square:getZ(),
            pressure = Router.getPressureCeiling(router) or Constants.ROUTER_PRESSURE_UNSET,
        })
        return
    end

    -- Hydrant open/close: server-authoritative so every client agrees on which hydrants are flowing.
    if command == "setHydrantOpen" then
        local square = resolveCommandSquare(args)
        local hydrant = square and Hydrant.findOnSquare(square)
        if not hydrant then
            Logger.warn("Set hydrant command: no hydrant at "
                .. tostring(args and args.x) .. ":" .. tostring(args and args.y) .. ":" .. tostring(args and args.z))
            return
        end
        Hydrant.setOpen(hydrant, args and args.open)
        -- The replicated modData raises nothing on a client, so its caches would keep the old position.
        sendServerCommand("WaterPipes", "hydrantOpenChanged", {
            x = square:getX(), y = square:getY(), z = square:getZ(), open = Hydrant.isOpen(hydrant),
        })
        return
    end

    -- Building plumbing lays world objects, and creating those belongs to the server -- vanilla's own
    -- map-object scripts bail on isClient() for the same reason. One command per tile, spread over the
    -- pass by its millisecond budget and bounded by BUILDING_PLUMB_MAX_TILES.
    -- The whole price of a pass, taken against a fixture list this side counts for itself.
    if command == "beginBuildingPlumbing" then
        local charged, reason = BuildingPlumbing.beginPaidPass(args, player)
        -- Answered either way: the client connects nothing until it hears which.
        if not charged then
            Logger.warn("Begin building plumbing: refused (" .. tostring(reason) .. ")")
            sendServerCommand(player, "WaterPipes", "buildingPlumbingRefused",
                { reason = tostring(reason), who = BuildingPlumbing.playerKey(player) })
        else
            sendServerCommand(player, "WaterPipes", "buildingPlumbingAccepted",
                { charged = charged, who = BuildingPlumbing.playerKey(player) })
        end
        return
    end

    if command == "placeBuildingPipe" then
        local placed, reason = BuildingPlumbing.placePaid(args, player)
        if not placed then
            Logger.warn("Place building pipe: refused at "
                .. tostring(args and args.x) .. ":" .. tostring(args and args.y) .. ":"
                .. tostring(args and args.z) .. " (" .. tostring(reason) .. ")")
            -- A tile that already has its pipe still serves the fixture behind it.
            if reason ~= "alreadyPiped" and type(args) == "table" then
                sendServerCommand(player, "WaterPipes", "buildingPipeRefused",
                    { x = args.x, y = args.y, z = args.z, kind = args.kind, edge = args.edge,
                      reason = tostring(reason), who = BuildingPlumbing.playerKey(player) })
            end
        end
        return
    end

    if command == "endBuildingPlumbing" then
        BuildingPlumbing.endPaidPass(player)
        return
    end

    -- ...and the single settle the whole pass owes, once it is done. The pass itself is closed later,
    -- by endBuildingPlumbing: the fixtures are connected after this, and it is those that were paid for.
    if command == "finishBuildingPlumbing" then
        BuildingPlumbing.finish({})
        return
    end

    -- Valve open/close: server-authoritative because it changes the SHAPE of the network. A client
    -- deciding this for itself would leave two clients disagreeing about where the base is split.
    if command == "setValveOpen" then
        local square = resolveCommandSquare(args)
        local valve = square and Valve.findOnSquare(square)
        if not valve then
            Logger.warn("Set valve command: no valve at "
                .. tostring(args and args.x) .. ":" .. tostring(args and args.y) .. ":" .. tostring(args and args.z))
            return
        end
        -- A valve linked to a humidity sensor only moves its switch; the sensors decide the rest.
        local SignalBus = WaterPipes.SignalBus
        local Signals = WaterPipes.Signals
        if SignalBus and SignalBus.setReceiverSwitch and Signals then
            SignalBus.setReceiverSwitch(Signals.ValveReceiver:new(valve), args and args.open)
        else
            Valve.setOpen(valve, args and args.open)
        end
        return
    end

    -- Pump switch: server-authoritative so every client agrees on which pumps are running. A switched-off
    -- pump reads as unpowered everywhere, so it stops both boosting pressure and drawing from its source.
    if command == "setPumpEnabled" then
        local square = resolveCommandSquare(args)
        local pump = square and Pump.findOnSquare(square)
        if not pump then
            Logger.warn("Set pump command: no pump at "
                .. tostring(args and args.x) .. ":" .. tostring(args and args.y) .. ":" .. tostring(args and args.z))
            return
        end
        Pump.setEnabled(pump, args and args.enabled)
        return
    end

    -- Debug: run a pass and balance the books (see System.checkIrrigationConservation). The result
    -- goes back to the caller so it can be read in-game, and to console.txt either way.
    if command == "checkIrrigationConservation" then
        local dt = args and tonumber(args.dt) or 1.0
        local ok, report = pcall(System.checkIrrigationConservation, dt)
        if not ok then
            Logger.error("Conservation check failed: " .. tostring(report))
            return
        end
        if player and sendServerCommand then
            sendServerCommand(player, "WaterPipes", "debugIrrigationConservation", report)
        end
        return
    end

    -- Debug: force an irrigation pass immediately, so a tester can watch crops fill without waiting
    -- for the hourly tick. dt comes from the client (hours of watering to apply in one shot).
    if command == "runIrrigation" then
        local dt = args and tonumber(args.dt) or 1.0
        local ok, err = pcall(Irrigation.run, dt)
        if not ok then
            Logger.error("Manual irrigation pass failed: " .. tostring(err))
        end
        return
    end

    -- A client gave a fixture its own copy of the tank (the litres travel with sync()), or took a leftover
    -- one off an unplumbed fixture. Near the sender only, and at most once every two seconds per tile.
    if command == "syncFixture" then
        local reach = Constants.VESSEL_NOTICE_REACH
        if not player or type(args) ~= "table" or type(args.x) ~= "number" or type(args.y) ~= "number"
            or math.abs(args.x - player:getX()) > reach or math.abs(args.y - player:getY()) > reach then
            return
        end
        local square = resolveCommandSquare(args)
        if not square then
            return
        end
        local key = State.squareKey(square:getX(), square:getY(), square:getZ())
        local now = getTimestampMs and getTimestampMs() or 0
        if fixtureSyncAt[key] and now - fixtureSyncAt[key] < 2000 then
            return
        end
        fixtureSyncAt[key] = now
        for _, endpoint in ipairs(EndpointObjects.collectOnSquare(square)) do
            if EndpointPlumbing.isPlumbed(endpoint) then
                if endpoint.sync then
                    pcall(endpoint.sync, endpoint)
                end
            else
                WaterPipes.EndpointFluidSource.removeLeftoverTank(endpoint)
            end
        end
        return
    end

    if command == "vesselChanged" then
        -- A client only sees vessels near it; a notice for a tile far from the sender is not one it saw.
        local reach = Constants.VESSEL_NOTICE_REACH
        if not player or type(args) ~= "table" or type(args.x) ~= "number" or type(args.y) ~= "number"
            or math.abs(args.x - player:getX()) > reach or math.abs(args.y - player:getY()) > reach then
            return
        end
        local ok, err = pcall(scheduleVesselChange, resolveCommandSquare(args))
        if not ok then
            Logger.error("Vessel notice failed: " .. tostring(err))
        end
        return
    end

    -- The profiler measures the SERVER's periodic work, which is the only place it happens on a
    -- dedicated server. Admin only: it is a debug tool that costs time in every pass it measures.
    if command == "toggleProfiler" or command == "dumpProfile" then
        local level = player and player.getAccessLevel and player:getAccessLevel() or "None"
        if level == "None" or level == "" then
            Logger.warn("Profiler command refused: " .. tostring(command) .. " needs an admin.")
            return
        end
        if command == "dumpProfile" then
            Profiler.dump()
            return
        end
        local on = args and args.on
        if on == nil then
            Profiler.toggle()
        else
            Profiler.setEnabled(on)
        end
        Logger.log("Profiler on the server is now " .. (Profiler.isEnabled() and "ON" or "OFF"))
        return
    end

    if command == "forceGlobalWaterShutoff" then
        System.forceGlobalWaterShutoff()
        System.tick()
        sendServerCommand(player, "WaterPipes", "debugWaterShutoffApplied", {})
        return
    end

    if command == "forceNetworkTick" then
        -- Force means force. The tick's own rebuild passes afterLayoutChange=false and so keeps the
        -- vessel memo, which made this debug tool unable to see a vessel the player had just hung.
        Invalidate.layoutChanged()
        System.tick()
        sendServerCommand(player, "WaterPipes", "debugNetworkTickApplied", {})
    end
end

if Events then
    if Events.OnInitGlobalModData then
        Events.OnInitGlobalModData.Add(onInitGlobalModData)
    end

    if Events.EveryTenMinutes then
        Events.EveryTenMinutes.Add(function()
            WaterPipes.Profiler.time("system/10min", onEveryTenMinutes)
            WaterPipes.Profiler.time("10min/verify", verifyCachesAgainstTheWorld)
            requestEndpointReindex()
        end)
    end

    if Events.EveryOneMinute then
        Events.EveryOneMinute.Add(function()
            WaterPipes.Profiler.time("system/1min", onEveryOneMinute)
        end)
    end

    if Events.EveryHours then
        Events.EveryHours.Add(function()
            WaterPipes.Profiler.time("system/1h", onEveryHours)
        end)
    end

    if Events.OnTick then
        Events.OnTick.Add(drainIrrigationPass)
        Events.OnTick.Add(drainEndpointReindex)
    end

    if Events.OnDestroyIsoThumpable then
        Events.OnDestroyIsoThumpable.Add(onDestroyIsoThumpable)
    end

    if Events.OnObjectAboutToBeRemoved then
        Events.OnObjectAboutToBeRemoved.Add(onObjectAboutToBeRemoved)
    end

    if Events.OnObjectAdded then
        Events.OnObjectAdded.Add(onObjectAdded)
    end

    if Events.OnWaterAmountChange then
        Events.OnWaterAmountChange.Add(onWaterAmountChange)
    end

    if Events.OnClientCommand then
        Events.OnClientCommand.Add(onClientCommand)
    end
end
