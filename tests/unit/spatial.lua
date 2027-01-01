Package.Require("init.lua")
local ORM = NanosORM
local Expr = ORM.Expr
local Geometry = ORM.Geometry
local function sync(fn)
  local results
  fn(function(...) results = table.pack(...) end)
  if results == nil then return nil end
  return table.unpack(results, 1, results.n)
end

print("-- geometry")
local point = Geometry.point(1, 2, 4326)
check("point wkt", point:toWkt(), "POINT(1 2)")
check("point ewkt", point:toEwkt(), "SRID=4326;POINT(1 2)")
check("point class", point:getType(), "Point")
check("point srid", point:getSrid(), 4326)
local parsed = Geometry.fromWkt("SRID=3857;POINT(3.5 -4.25)")
check("wkt parsed", parsed ~= nil and parsed:getType(), "Point")
check("wkt coordinates", parsed ~= nil and parsed.coordinates[1] == 3.5 and parsed.coordinates[2] == -4.25, true)
check("wkt srid", parsed ~= nil and parsed:getSrid(), 3857)
check("wkt round trip", parsed ~= nil and parsed:toWkt(), "POINT(3.5 -4.25)")
local line = Geometry.fromWkt("LINESTRING(0 0, 1 1)")
check("linestring", line ~= nil and line:toWkt(), "LINESTRING(0 0, 1 1)")
local polygon = Geometry.fromWkt("POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))")
check("polygon", polygon ~= nil and polygon:toWkt(), "POLYGON((0 0, 10 0, 10 10, 0 10, 0 0))")
local multi = Geometry.fromWkt("MULTIPOINT((1 2), (3 4))")
check("multipoint", multi ~= nil and multi:toWkt(), "MULTIPOINT((1 2), (3 4))")
local multiLine = Geometry.fromWkt("MULTILINESTRING((0 0, 1 1), (2 2, 3 3))")
check("multilinestring", multiLine ~= nil and multiLine:toWkt(), "MULTILINESTRING((0 0, 1 1), (2 2, 3 3))")
local multiPolygon = Geometry.fromWkt("MULTIPOLYGON(((0 0, 1 0, 1 1, 0 0)))")
check("multipolygon", multiPolygon ~= nil and multiPolygon:toWkt(), "MULTIPOLYGON(((0 0, 1 0, 1 1, 0 0)))")
local collection = Geometry.fromWkt("GEOMETRYCOLLECTION(POINT(1 2), LINESTRING(0 0, 1 1))")
check("collection", collection ~= nil and collection:toWkt(), "GEOMETRYCOLLECTION(POINT(1 2), LINESTRING(0 0, 1 1))")
local point3d = Geometry.fromWkt("POINT Z (1 2 3)")
check("point z", point3d ~= nil and point3d.hasZ and point3d:toWkt(), "POINT Z(1 2 3)")
check("invalid wkt", Geometry.fromWkt("NOT A GEOMETRY") == nil, true)
local fromHex = Geometry.fromHex("0101000020e6100000000000000000f03f0000000000000040")
check("ewkb point", fromHex ~= nil and fromHex:getType(), "Point")
check("ewkb coordinates", fromHex ~= nil and fromHex.coordinates[1] == 1 and fromHex.coordinates[2] == 2, true)
check("ewkb srid", fromHex ~= nil and fromHex.srid, 4326)
check("ewkt parsed from database", Geometry.fromDatabase("SRID=4326;POINT(5 6)"):toWkt(), "POINT(5 6)")
local vector = Vector(7, 8, 9)
check("geometry from vector", Geometry.fromVector(vector):toWkt(), "POINT(7 8)")
check("geometry from vector 3d", Geometry.fromVector3D(vector):toWkt(), "POINT Z(7 8 9)")
local converted = Geometry.fromVector3D(vector):toVector()
check("geometry to vector", converted ~= nil and converted.X == 7 and converted.Y == 8 and converted.Z == 9, true)

print("-- sqlite storage")
local Place = ORM.entity("Place")
  :column("id", "integer"):id()
  :column("name", "string")
  :column("location", "Point"):srid(4326)
  :column("area", "Geometry"):spatial("Polygon", 4326)
  :spatialIndex({ "location" })
  :build()

os.remove("spatial.db")
local em = ORM.connect(DatabaseEngine.SQLite, "spatial.db")
check("sqlite schema", sync(function(cb) em:createSchema(cb) end), true)
local place = Place.new()
place.name = "home"
place.location = Geometry.point(10, 20, 4326)
place.area = Geometry.polygon({ { { 0, 0 }, { 5, 0 }, { 5, 5 }, { 0, 0 } } }, 4326)
em:persist(place)
local vectorPlace = Place.new()
vectorPlace.name = "vector"
vectorPlace.location = Vector(30, 40, 0)
vectorPlace.area = place.area
em:persist(vectorPlace)
check("sqlite flush", sync(function(cb) em:flush(cb) end), true)
local fresh = ORM.connect(DatabaseEngine.SQLite, "spatial.db")
local loaded = sync(function(cb) fresh:getRepository(Place):findOneBy({ name = "home" }, cb) end)
check("loaded spatial row", loaded ~= nil and loaded.name, "home")
check("loaded geometry type", loaded ~= nil and loaded.location ~= nil and loaded.location:getType(), "Point")
check("loaded geometry coordinates", loaded ~= nil and loaded.location.coordinates[1] == 10 and loaded.location.coordinates[2] == 20, true)
check("loaded geometry ewkt", loaded ~= nil and loaded.location:toEwkt(), "SRID=4326;POINT(10 20)")
check("loaded area geometry", loaded ~= nil and loaded.area ~= nil and loaded.area:getType(), "Polygon")
local loadedVector = sync(function(cb) fresh:getRepository(Place):findOneBy({ name = "vector" }, cb) end)
check("loaded vector point", loadedVector ~= nil and loadedVector.location ~= nil and loadedVector.location:toWkt(), "POINT(30 40)")

print("-- postgis sql")
local PostgreSQLPlatform = ORM.createPlatform(DatabaseEngine.PostgreSQL)
local sqlitePlatform = ORM.createPlatform(DatabaseEngine.SQLite)
check("postgres spatial type", PostgreSQLPlatform:getSpatialType("Point", 4326, false), "geometry(Point, 4326)")
check("postgres geography type", PostgreSQLPlatform:getSpatialType("Point", 4326, true), "geography(Point, 4326)")
check("postgres untyped spatial", PostgreSQLPlatform:getSpatialType(nil, 4326, false), "geometry")
check("postgres spatial param", PostgreSQLPlatform:getSpatialParameterSql("?", false), "ST_GeomFromEWKT(?)")
check("postgres geography param", PostgreSQLPlatform:getSpatialParameterSql("?", true), "ST_GeogFromText(?)")
check("postgres extension", PostgreSQLPlatform:getSpatialExtensionSql(), "CREATE EXTENSION IF NOT EXISTS postgis")
check("postgres supports spatial", PostgreSQLPlatform:supportsSpatial(), true)
check("sqlite spatial type", sqlitePlatform:getSpatialType("Point", 4326, false), "TEXT")
check("sqlite supports spatial", sqlitePlatform:supportsSpatial(), false)

local driver = {
  lastSql = nil,
  lastParams = nil
}
function driver:getPlaceholder(index) return "?" end
function driver:select(sql, params, callback)
  self.lastSql = sql
  self.lastParams = params
  callback({}, nil)
end
function driver:execute(sql, params, callback)
  self.lastSql = sql
  self.lastParams = params
  callback(0, nil)
end
function driver:supportsTransactions() return true end
function driver:close() end
local pgEm = ORM.connectWith(driver, PostgreSQLPlatform)
local statements = pgEm:getSchemaTool():getCreateSchemaSql()
local joined = table.concat(statements, "\n")
check("postgres schema extension", string.find(joined, "CREATE EXTENSION IF NOT EXISTS postgis", 1, true) ~= nil, true)
check("postgres schema geometry column", string.find(joined, "geometry(Point, 4326)", 1, true) ~= nil, true)
check("postgres schema gist index", string.find(joined, "USING GIST", 1, true) ~= nil, true)
local area = Geometry.polygon({ { { 0, 0 }, { 10, 0 }, { 10, 10 }, { 0, 0 } } }, 4326)
local found, queryErr = sync(function(cb) pgEm:getRepository(Place):findBy({ location = Expr.intersects(area) }, cb) end)
check("postgres query returns", found ~= nil, true)
if found == nil then print(queryErr) end
check("postgres intersects sql", driver.lastSql ~= nil and string.find(driver.lastSql, "ST_Intersects", 1, true) ~= nil, true)
check("postgres intersects parameter sql", driver.lastSql ~= nil and string.find(driver.lastSql, "ST_GeomFromEWKT(?)", 1, true) ~= nil, true)
check("postgres intersects ewkt param", driver.lastParams ~= nil and driver.lastParams[1], "SRID=4326;POLYGON((0 0, 10 0, 10 10, 0 0))")
sync(function(cb) pgEm:getRepository(Place):findBy({ location = Expr.dwithin(area, 100) }, cb) end)
check("postgres dwithin sql", driver.lastSql ~= nil and string.find(driver.lastSql, "ST_DWithin", 1, true) ~= nil, true)
check("postgres dwithin distance param", driver.lastParams ~= nil and driver.lastParams[2], 100)
sync(function(cb) pgEm:getRepository(Place):findBy({ location = Expr.dwithin3D(Geometry.pointZ(1, 2, 3, 4326), 100) }, cb) end)
check("postgres dwithin3D sql", driver.lastSql ~= nil and string.find(driver.lastSql, "ST_3DDWithin(", 1, true) ~= nil, true)
check("postgres dwithin3D point param", driver.lastParams ~= nil and driver.lastParams[1], "SRID=4326;POINT Z(1 2 3)")
check("postgres dwithin3D distance param", driver.lastParams ~= nil and driver.lastParams[2], 100)
check("dwithin3D refuses flat geometry", pcall(Expr.dwithin3D, Geometry.point(1, 2, 4326), 100), false)
sync(function(cb) pgEm:getRepository(Place):findBy({ location = Expr.distanceLt(area, 100) }, cb) end)
check("postgres distance sql", driver.lastSql ~= nil and string.find(driver.lastSql, "ST_Distance", 1, true) ~= nil and string.find(driver.lastSql, " < ?", 1, true) ~= nil, true)
