local unloadHandlers = {}
Server.Subscribe = function(name, callback) if name == "PackageUnload" then table.insert(unloadHandlers, callback) end end
Package.GetName = function() return "nanos-orm" end
Package.Require("init.lua")
local function sync(fn) local r fn(function(...) r = table.pack(...) end) if r == nil then return nil end return table.unpack(r, 1, r.n) end
local function runAs(packageName, code) return assert(load(code, "@" .. packageName .. "/Server/Index.lua"))() end
local function unload(packageName) for _, handler in ipairs(unloadHandlers) do handler(packageName) end end
local function names() local r = {} for _, m in ipairs(NanosORM.getAllMetadata()) do if m.packageName ~= nil then table.insert(r, m.packageName .. ":" .. m.tableName) end end table.sort(r) return table.concat(r, " ") end

for _, db in ipairs({ "reload.db", "reload-old.db" }) do os.remove(db) end
local first = runAs("game", [[
  local Account = NanosORM.entity("Account"):column("id", "integer"):id():column("name", "string"):column("obsolete", "string", true):build()
  NanosORM.entity("Removed"):column("id", "integer"):id():build()
  local em = NanosORM.connect(DatabaseEngine.SQLite, "reload-old.db")
  return { Account = Account, em = em }
]])
runAs("other", [[ NanosORM.entity("Account", "other_account"):column("id", "integer"):id():build() ]])
check("before the unload", names(), "game:account game:removed other:other_account")

check("schema of the old mapping", sync(function(cb) first.em:createSchema(cb) end), true)

unload("game")
check("unloaded entities are not managed", names(), "other:other_account")
check("metadata of a class stays available", NanosORM.getMetadata(first.Account).tableName, "account")

local second = runAs("game", [[
  local Account = NanosORM.entity("Account"):column("id", "integer"):id():column("name", "string"):build()
  local em = NanosORM.connect(DatabaseEngine.SQLite, "reload.db")
  return { Account = Account, em = em, removed = NanosORM.getMetadata("Removed"), account = NanosORM.getMetadata("Account") }
]])
check("after the reload", names(), "game:account other:other_account")
check("removed entity is unknown by name", second.removed, nil)
check("name resolves to the new class", second.account == NanosORM.getMetadata(second.Account), true)

local diff = sync(function(cb) second.em:getSchemaTool():getMigrationSql(cb) end)
check("one statement for one table", #diff.up, 1)
check("the statement uses the new mapping", diff.up[1]:find("obsolete") == nil and diff.up[1]:find("name") ~= nil, true)

first.em:persist(first.Account.new({ name = "late" }))
check("saving with the old class still works", sync(function(cb) first.em:flush(cb) end), true)
for _, db in ipairs({ "reload.db", "reload-old.db" }) do os.remove(db) end
