require "WaterPipes/Constants"
require "WaterPipes/World"

WaterPipes = WaterPipes or {}
WaterPipes.PipeObjectUtils = WaterPipes.PipeObjectUtils or {}

local Constants = WaterPipes.Constants
local PipeObjectUtils = WaterPipes.PipeObjectUtils

local function getPipeModData(worldObject)
    if not worldObject or not worldObject.getModData then
        return nil
    end

    return worldObject:getModData()
end

function PipeObjectUtils.isPipeObject(worldObject)
    if not worldObject or not instanceof or not instanceof(worldObject, "IsoThumpable") then
        return false
    end

    local modData = getPipeModData(worldObject)
    if modData and modData[Constants.PIPE_MODDATA_KEY] then
        return true
    end

    return worldObject.getName and worldObject:getName() == Constants.PIPE_OBJECT_NAME
end

-- MIGRATION(0.10.0-thumpable). Temporary: repairs saves from 0.10.0, whose building pipes were laid
-- thumpable (the engine collides with a thumpable as a wall on its edge; the flag is saved with the
-- object and the setter is not synced, so each side clears its own copy). Since 0.10.1 pipes are born
-- non-thumpable, so this can go once 0.10.0 saves no longer matter: a pipe in a chunk nobody loaded since
-- would then keep blocking. To remove it, grep the tag and delete every site:
--   clearThumpable/noteCleared/describeCleared here, the call and its log in PipeAutotile
--   (refreshStreamedSquare/onTickProcessPending), the sweep in WaterPipeSystem.scanContainersAroundPipes.
-- KEEP setIsThumpable(false) in BuildingPlumbing.place: that is the fix itself. The saved keys
-- metadata.thumpChecked and state.thumpableSwept may stay in old saves; nothing else reads them.
-- Takes a pipe object; true when it cleared one.
function PipeObjectUtils.clearThumpable(pipe)
    if pipe:isThumpable() then
        pipe:setIsThumpable(false)
        return true
    end
    return false
end

-- MIGRATION(0.10.0-thumpable): count and bounds of the pipes a sweep cleared, for its log line.
function PipeObjectUtils.noteCleared(area, x, y, z)
    area.count = (area.count or 0) + 1
    area.minX = math.min(area.minX or x, x)
    area.maxX = math.max(area.maxX or x, x)
    area.minY = math.min(area.minY or y, y)
    area.maxY = math.max(area.maxY or y, y)
    area.minZ = math.min(area.minZ or z, z)
    area.maxZ = math.max(area.maxZ or z, z)
end

function PipeObjectUtils.describeCleared(area)
    return string.format("%d pipe(s) in x %d..%d, y %d..%d, z %d..%d", area.count,
        area.minX, area.maxX, area.minY, area.maxY, area.minZ, area.maxZ)
end

function PipeObjectUtils.getPipePlacement(worldObject)
    local modData = getPipeModData(worldObject) or {}
    local axis = modData[Constants.PIPE_AXIS_MODDATA_KEY]
    if not axis then
        axis = worldObject and worldObject.getNorth and worldObject:getNorth()
            and Constants.PIPE_AXIS_NS
            or Constants.PIPE_AXIS_EW
    end

    return {
        surface = modData[Constants.PIPE_SURFACE_MODDATA_KEY] or Constants.PIPE_SURFACE_FLOOR,
        axis = axis,
    }
end

function PipeObjectUtils.isWallCover(worldObject)
    if not PipeObjectUtils.isPipeObject(worldObject) then
        return false
    end
    local modData = getPipeModData(worldObject)
    return modData and modData[Constants.PIPE_RISER_MODDATA_KEY] == true or false
end

-- A vertical pipe (wall cover) on the square authorises a vertical network link upward.
function PipeObjectUtils.hasWallCoverOnSquare(square)
    if not square or not square.getObjects then
        return false
    end

    local objects = square:getObjects()
    for index = 0, objects:size() - 1 do
        if PipeObjectUtils.isWallCover(objects:get(index)) then
            return true
        end
    end

    return false
end

-- What a pipe was built from: Constants.PIPE_MATERIAL_CLAY or nil for the metal default. Also returns
-- a short string naming where the answer came from, for the dismantle log.
-- The build-time stamp is the only source, and a pipe without one reads as metal. The clay recipe has
-- never shipped, so the only pipes predating the stamp are on a developer's test save.
-- A fallback did live here, reading the item the IsoThumpable was built from. getFullType() is not how
-- you reach it: in game it returned nothing usable and every pre-stamp pipe came back "unknown". It is
-- gone rather than left in place -- a fallback that silently does not work makes the log claim a source
-- it never used.
-- The modData read is pcall'd here specifically: this runs against an object the engine is in the
-- middle of REMOVING, and the cost of it throwing is a dismantle that errors out instead of handing
-- the player their pipe back.
function PipeObjectUtils.getBuildMaterial(worldObject)
    if not worldObject then
        return nil, "no object"
    end

    local ok, modData = pcall(getPipeModData, worldObject)
    local stamped = ok and modData and modData[Constants.PIPE_MATERIAL_MODDATA_KEY] or nil
    if stamped then
        return stamped, "modData=" .. tostring(stamped)
    end

    return nil, "no material stamp, which is metal: only clay is stamped"
end

function PipeObjectUtils.isClayBuilt(worldObject)
    local material, source = PipeObjectUtils.getBuildMaterial(worldObject)
    return material == Constants.PIPE_MATERIAL_CLAY, source
end

-- ===== Per-frame scan memo =====
-- getPipeObjectsOnSquare is the most-called world accessor in the mod by a wide margin: a single network
-- walk asks it about thirteen times per pipe tile, and every call walks the square's entire object list
-- and allocates a fresh table.
-- The answer cannot change unless an object joins or leaves the square, or streaming rebuilds the square
-- itself. All three raise events, so it is memoised and dropped on those events -- by TILE.
-- It used to be dropped once per frame as well, and that clear undid the invalidation above it: this
-- scan is what classify() calls for every one of the 1 681 tiles the client registry sweeps.
local scanMemo = {}
-- Tiles the same scan found no valve on, for the closed-valve check every walk asks. Only the ABSENCE
-- is kept: a removal event fires while the object is still on the tile, so a remembered valve could be
-- a dead one. A valve the scan did not see reads as open, which is what a new one is.
local valveFree = {}

local function memoKey(square)
    return tostring(square:getX()) .. ":" .. tostring(square:getY()) .. ":" .. tostring(square:getZ())
end

function PipeObjectUtils.invalidateScanCache()
    scanMemo = {}
    valveFree = {}
end

-- Recompute ONE tile and compare it against what was remembered. True when they agree.
-- This replaces the periodic wholesale drop, which assumed the memo was wrong and paid to rebuild every
-- tile of every network -- ~190 ms of client work per in-game minute, in one frame. This assumes the
-- memo is RIGHT, checks a few tiles, and says so when it is not. The memo is left holding the fresh
-- answer either way, so a disagreement is also a repair.
-- A disagreement means an object left a tile without OnObjectAboutToBeRemoved firing, which nobody has
-- ever observed. Evidence instead of nerve -- see dev-notes/removal-events.md.
function PipeObjectUtils.verifySquareScan(square)
    if not square or not square.getObjects then
        return true
    end

    local key = memoKey(square)
    local remembered = scanMemo[key]
    if not remembered then
        return true
    end

    scanMemo[key] = nil
    local fresh = PipeObjectUtils.getPipeObjectsOnSquare(square)

    if #fresh ~= #remembered then
        return false
    end
    for index = 1, #fresh do
        if fresh[index] ~= remembered[index] then
            return false
        end
    end
    return true
end

function PipeObjectUtils.invalidateSquareScan(square)
    if square and square.getX then
        local key = memoKey(square)
        scanMemo[key] = nil
        valveFree[key] = nil
    end
end

-- Same, from a key already built ("x:y:z"), for the streaming path that reads each square once.
function PipeObjectUtils.invalidateScanAtKey(key)
    scanMemo[key] = nil
    valveFree[key] = nil
end

-- False only when the square cannot hold a pipe: every pipe is a special IsoThumpable. Safe as early as
-- LoadGridsquare, where modData is missing; the name is no test either, as a hand-built pipe carries its
-- entity's name. On almost every square this is a size check.
function PipeObjectUtils.squareMayHavePipe(square)
    local specials = square:getSpecialObjects()
    for index = 0, specials:size() - 1 do
        if instanceof(specials:get(index), "IsoThumpable") then
            return true
        end
    end
    return false
end

-- The tile's pipe objects, from the memo or one scan of its object list. `key` is passed in, already
-- built: building it reads the square's coordinates, three engine calls.
local function scanTile(square, key)
    local cached = scanMemo[key]
    if cached then
        return cached
    end
    cached = {}
    local sawValve, unstamped = false, false
    local objects = square:getObjects()
    for index = 0, objects:size() - 1 do
        local worldObject = objects:get(index)
        -- isPipeObject inlined, so the valve test reuses its one modData read.
        if instanceof and instanceof(worldObject, "IsoThumpable") then
            local modData = getPipeModData(worldObject)
            if modData and modData[Constants.PIPE_MODDATA_KEY] then
                cached[#cached + 1] = worldObject
            elseif worldObject.getName and worldObject:getName() == Constants.PIPE_OBJECT_NAME then
                cached[#cached + 1] = worldObject
                unstamped = true
            elseif modData and modData[Constants.VALVE_MODDATA_KEY] == true then
                sawValve = true
            end
        end
    end
    scanMemo[key] = cached
    -- A pipe known only by its name means the tile's modData has not arrived yet: a valve would not
    -- show either, so its absence is not remembered.
    valveFree[key] = not (sawValve or unstamped) or nil
    return cached
end

-- True only when the memoised scan saw no valve on the tile. `peek` answers from the memo alone.
function PipeObjectUtils.squareHasNoValve(square, peek)
    if not square or not square.getObjects then
        return false
    end
    local key = memoKey(square)
    if not peek then
        scanTile(square, key)
    end
    return valveFree[key] == true
end

-- The returned table is SHARED between callers and must be treated as READ-ONLY. Not returning a
-- private copy is half the point: the allocation it avoids is as costly as the scan it avoids.
-- The excludeObject form is the one exception -- it has to filter, so it builds its own table.
function PipeObjectUtils.getPipeObjectsOnSquare(square, excludeObject)
    if not square or not square.getObjects then
        return {}
    end

    local cached = scanTile(square, memoKey(square))

    if not excludeObject then
        return cached
    end

    local results = {}
    for _, worldObject in ipairs(cached) do
        if worldObject ~= excludeObject then
            results[#results + 1] = worldObject
        end
    end
    return results
end

-- Same shared, read-only table, for a caller that already holds the tile's "x:y:z": building the key
-- reads the square's coordinates, three engine calls a tile.
function PipeObjectUtils.getPipeObjectsAtKey(square, key)
    if not square or not square.getObjects then
        return {}
    end
    return scanTile(square, key)
end

function PipeObjectUtils.findPipeOnSquare(square, surface, axis, excludeObject)
    for _, worldObject in ipairs(PipeObjectUtils.getPipeObjectsOnSquare(square, excludeObject)) do
        local placement = PipeObjectUtils.getPipePlacement(worldObject)
        if placement.surface == surface and placement.axis == axis then
            return worldObject
        end
    end

    return nil
end

function PipeObjectUtils.getPipeOnSquare(square)
    return PipeObjectUtils.getPipeObjectsOnSquare(square)[1]
end

local squareAt = WaterPipes.World.squareAt

-- Which wall edges have a riser (vertical pipe) on square (x,y,z).
local function riserEdgesAt(x, y, z)
    local edges = { N = false, W = false }
    local square = squareAt(x, y, z)
    if not square then
        return edges
    end
    for _, worldObject in ipairs(PipeObjectUtils.getPipeObjectsOnSquare(square)) do
        if PipeObjectUtils.isWallCover(worldObject) then
            local modData = getPipeModData(worldObject)
            local edge = modData and modData[Constants.PIPE_RISER_EDGE_MODDATA_KEY]
            if edge == "W" then
                edges.W = true
            else
                edges.N = true
            end
        end
    end
    return edges
end

-- Coordinates connected to (x,y,z) through a vertical pipe (wall riser). A riser sits on the LOWER
-- floor and climbs its wall to the floor above on BOTH sides of that wall:
--   N riser at (rx,ry,rz) links (rx,ry,rz) <-> (rx,ry,rz+1) and (rx,ry-1,rz+1)
--   W riser at (rx,ry,rz) links (rx,ry,rz) <-> (rx,ry,rz+1) and (rx-1,ry,rz+1)
-- Returns both the upward links (risers on this square) and the downward links (risers on the
-- floor below whose climb reaches this square), so traversal works in both directions.
function PipeObjectUtils.getRiserVerticalNeighborCoords(x, y, z)
    local coords = {}
    local function add(nx, ny, nz)
        coords[#coords + 1] = { x = nx, y = ny, z = nz }
    end

    local here = riserEdgesAt(x, y, z)
    if here.N then
        add(x, y, z + 1)
        add(x, y - 1, z + 1)
    end
    if here.W then
        add(x, y, z + 1)
        add(x - 1, y, z + 1)
    end

    if riserEdgesAt(x, y, z - 1).N or riserEdgesAt(x, y, z - 1).W then
        add(x, y, z - 1)
    end
    if riserEdgesAt(x, y + 1, z - 1).N then
        add(x, y + 1, z - 1)
    end
    if riserEdgesAt(x + 1, y, z - 1).W then
        add(x + 1, y, z - 1)
    end

    return coords
end

-- The scan memo's invalidation. Object add/remove clears the square it happened on; LoadGridsquare
-- clears a square the world has just rebuilt underneath us, which is the case the per-frame clear was
-- really guarding and the only one it caught that these do not. The per-minute pass drops the lot as a
-- backstop for anything not thought of here.
-- The world events that drop this memo are registered in Invalidate, with the other three caches.

function PipeObjectUtils.getSquareFromWorldObjects(worldobjects)
    if not worldobjects then
        return nil
    end

    for _, worldObject in ipairs(worldobjects) do
        if worldObject and worldObject.getSquare and worldObject:getSquare() then
            return worldObject:getSquare()
        end
    end

    return nil
end
