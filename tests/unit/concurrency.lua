local statements, nestedBegins, transactionOpen = {}, 0, false
local openDatabase = Database
function Database(...)
  local database = openDatabase(...)
  local function defer(method)
    return function(_, sql, callback, ...)
      local parameters = table.pack(...)
      statements[#statements + 1] = {
        sql = sql,
        run = function()
          if sql == "BEGIN" then
            if transactionOpen then nestedBegins = nestedBegins + 1 end
            transactionOpen = true
          elseif sql == "COMMIT" or sql == "ROLLBACK" then
            transactionOpen = false
          end
          database[method](database, sql, callback, table.unpack(parameters, 1, parameters.n))
        end
      }
    end
  end
  return { SelectAsync = defer("SelectAsync"), ExecuteAsync = defer("ExecuteAsync"), Close = function() end }
end
local function step() table.remove(statements, 1).run() end
local function settle() while #statements > 0 do step() end end
local function runUntil(pattern)
  while #statements > 0 and not statements[1].sql:find(pattern) do step() end
  return #statements > 0
end

Package.Require("init.lua")
local ORM = NanosORM
local function start(fn)
  local result = {}
  fn(function(...) result.done = true result.ok, result.value = ... end)
  return result
end
local function sync(fn)
  local result = start(fn)
  settle()
  return result.ok, result.value
end
local function raw(sql)
  local process = io.popen("sqlite3 concurrency.db \"" .. sql .. "\" 2>&1")
  local output = process:read("a"):gsub("%s+$", "")
  process:close()
  return output
end

local Point = ORM.embeddable("Point"):column("x", "integer"):column("y", "integer"):build()
local Tag = ORM.entity("Tag"):column("id", "integer"):id("none"):column("name", "string"):build()
local Hero = ORM.entity("Hero")
  :column("id", "integer"):id()
  :column("name", "string"):unique()
  :column("gold", "integer")
  :column("bag", "Json"):nullable()
  :embedded("position", "Point")
  :manyToMany("tags", "Tag")
  :build()

local function newHero(name, amount)
  local hero = Hero.new()
  hero.name, hero.gold = name, amount
  hero.position = Point.new()
  hero.position.x, hero.position.y = 1, 1
  return hero
end

local em, alice, bob
local function reset()
  settle()
  statements, nestedBegins, transactionOpen, Timers = {}, 0, false, {}
  os.remove("concurrency.db")
  em = ORM.connect(DatabaseEngine.SQLite, "concurrency.db")
  assert(sync(function(cb) em:createSchema(cb) end))
  local function create(name)
    local hero = newHero(name, 100)
    hero.bag = ORM.Json.new({ rings = 0 })
    em:persist(hero)
    return hero
  end
  alice, bob = create("alice"), create("bob")
  for id = 1, 2 do
    local tag = Tag.new()
    tag.id, tag.name = id, "tag" .. id
    em:persist(tag)
  end
  assert(sync(function(cb) em:flush(cb) end))
end
local function gold(name) return raw("select gold from hero where name = '" .. name .. "'") end
local function flush(manager) return start(function(cb) (manager or em):flush(cb) end) end
local function scenario(name, body)
  print("-- " .. name)
  local ok, failure = pcall(function() reset() body() end)
  if not ok then check(name .. " ran", tostring(failure), true) end
end

scenario("parallel flushes", function()
  alice.gold = 90
  local first = flush()
  bob.gold = 80
  local second = flush()
  settle()
  check("first flush", first.ok, true)
  check("second flush", second.ok, true)
  check("first value stored", gold("alice"), "90")
  check("second value stored", gold("bob"), "80")
end)

scenario("changes during a flush", function()
  alice.gold = 90
  flush()
  runUntil("COMMIT")
  alice.gold = 70
  settle()
  check("change during flush stays dirty", ORM.isDirty(alice), true)
  check("old value of the new change", ORM.getChanges(alice).gold and ORM.getChanges(alice).gold.old, 90)
  sync(function(cb) em:flush(cb) end)
  check("change during flush stored", gold("alice"), "70")

  alice.gold = 60
  flush()
  runUntil("COMMIT")
  alice.gold = 70
  settle()
  sync(function(cb) em:flush(cb) end)
  check("change back during flush stored", gold("alice"), "70")

  alice.bag:get().rings = 1
  alice.position.x = 5
  flush()
  runUntil("COMMIT")
  alice.bag:get().rings = 2
  alice.position.x = 6
  settle()
  sync(function(cb) em:flush(cb) end)
  check("json change during flush stored", raw("select bag from hero where name = 'alice'"), '{"rings":2}')
  check("embedded change during flush stored", raw("select position_x from hero where name = 'alice'"), "6")
  check("clean afterwards", ORM.isDirty(alice), false)
end)

scenario("a flush writes a consistent state", function()
  alice.gold, bob.gold = 50, 150
  flush()
  runUntil("UPDATE")
  step()
  alice.gold, bob.gold = 0, 200
  runUntil("COMMIT")
  step()
  check("sum is unchanged", tonumber(gold("alice")) + tonumber(gold("bob")), 200)
  settle()
  sync(function(cb) em:flush(cb) end)
  check("later state stored", gold("alice") .. "/" .. gold("bob"), "0/200")
end)

scenario("changes of a new entity during its insert", function()
  local hero = newHero("carol", 1)
  em:persist(hero)
  flush()
  runUntil("COMMIT")
  hero.gold = 2
  settle()
  hero = nil
  collectgarbage() collectgarbage()
  sync(function(cb) em:flush(cb) end)
  check("change during insert stored", gold("carol"), "2")
end)

scenario("removing a new entity during its insert", function()
  local hero = newHero("dave", 1)
  em:persist(hero)
  local inserted = flush()
  runUntil("COMMIT")
  em:remove(hero)
  settle()
  check("insert reported", inserted.ok, true)
  sync(function(cb) em:flush(cb) end)
  check("removed after its insert", raw("select count(*) from hero where name = 'dave'"), "0")
end)

local joinTable = ORM.getMetadata(Hero).relations[1]:getJoinTableName()
scenario("collection changes during a flush", function()
  local first = em:getReference(Tag, 1)
  local second = em:getReference(Tag, 2)
  alice.tags:add(first)
  flush()
  runUntil("COMMIT")
  alice.tags:add(second)
  alice.tags:remove(first)
  settle()
  sync(function(cb) em:flush(cb) end)
  check("join rows match the collection", raw("select group_concat(tag_id) from " .. joinTable), "2")
  alice.tags:remove(second)
  flush()
  runUntil("COMMIT")
  alice.tags:add(second)
  settle()
  sync(function(cb) em:flush(cb) end)
  check("readded row stored", raw("select group_concat(tag_id) from " .. joinTable), "2")
end)

scenario("other statements stay out of a failing flush", function()
  local duplicate = newHero("alice", 1)
  em:persist(duplicate)
  local failing = flush()
  runUntil("INSERT")
  local other = start(function(cb) em:nativeExecute("UPDATE hero SET gold = 1 WHERE name = 'bob'", cb) end)
  settle()
  check("flush failed", failing.ok, false)
  check("other statement reported", other.ok, 1)
  check("other statement kept", gold("bob"), "1")
end)

scenario("a transaction requested during a flush", function()
  alice.gold = 90
  local flushed = flush()
  local begun = start(function(cb) em:beginTransaction(cb) end)
  settle()
  check("flush done", flushed.ok, true)
  check("transaction started", begun.ok and begun.ok:isActive(), true)
  check("no nested begin", nestedBegins, 0)
  bob.gold = 80
  check("transaction rolled back", sync(function(cb) begun.ok:rollback(cb) end), true)
  check("flush not rolled back", gold("alice"), "90")
end)

scenario("a commit during a flush of the same transaction", function()
  local transaction = sync(function(cb) em:beginTransaction(cb) end)
  alice.gold = 90
  local flushed = flush()
  bob.gold = 80
  local committed = start(function(cb) transaction:commit(cb) end)
  settle()
  check("flush inside done", flushed.ok, true)
  check("commit done", committed.ok, true)
  check("both stored", gold("alice") .. "/" .. gold("bob"), "90/80")
end)

scenario("a timeout during a flush", function()
  local transaction = sync(function(cb) em:beginTransaction({ timeout = 1 }, cb) end)
  alice.gold = 90
  flush()
  local late = flush()
  fireTimers()
  check("transaction ended", transaction:isActive(), false)
  settle()
  check("waiting flush reports the end", late.ok, false)
  check("nothing stored", gold("alice"), "100")
  check("written entity detached", em:contains(alice), false)
  bob.gold = 80
  check("next flush works", sync(function(cb) em:flush(cb) end), true)
  check("next flush stored", gold("bob"), "80")
end)

scenario("many waiting flushes", function()
  alice.gold = 90
  local results = {}
  for index = 1, 2000 do results[index] = flush() end
  settle()
  local succeeded = 0
  for _, result in ipairs(results) do if result.ok then succeeded = succeeded + 1 end end
  check("all flushes succeeded", succeeded, 2000)
end)

scenario("an error in a callback of one caller", function()
  local other
  alice.gold = 90
  em:flush(function() error("caller failed") end)
  bob.gold = 80
  other = flush()
  while #statements > 0 do pcall(step) end
  check("other caller continues", other.ok, true)
  check("other value stored", gold("bob"), "80")
end)

scenario("isolated transactions with fork", function()
  local function transfer(name, amount, result)
    local fork = em:fork()
    return start(function(cb)
      fork:transactional(function(manager, done)
        manager:getRepository(Hero):findOneBy({ name = name }, function(hero)
          hero.gold = hero.gold + amount
          manager:flush(function() done(result) end)
        end)
      end, cb)
    end), fork
  end
  local cancelled, aliceFork = transfer("alice", -10, "not enough gold")
  local committed = transfer("bob", -20, true)
  local outer = start(function(cb) em:nativeQuery("SELECT gold FROM hero WHERE name = 'alice'", cb) end)
  check("other fork waits", #statements, 1)
  settle()
  check("rolled back", cancelled.ok == false and cancelled.value, "not enough gold")
  check("other transaction committed", committed.ok, true)
  check("no nested begin", nestedBegins, 0)
  check("only one stored", gold("alice") .. "/" .. gold("bob"), "100/80")
  check("query outside sees committed data", outer.ok and outer.ok[1].gold, 100)
  check("own identity map", sync(function(cb) aliceFork:find(Hero, alice.id, cb) end) ~= alice, true)
  check("outer entity untouched", alice.gold, 100)
end)

scenario("an error inside of a transaction of a fork", function()
  local failed = start(function(cb)
    em:fork():transactional(function(manager)
      manager:getRepository(Hero):findOneBy({ name = "alice" }, function() error("spell failed") end)
    end, cb)
  end)
  alice.gold = 90
  local flushed = flush()
  local raised = 0
  while #statements > 0 do if not pcall(step) then raised = raised + 1 end end
  check("error raised", raised, 1)
  check("rolled back without timeout", failed.ok == false and failed.value:find("spell failed") ~= nil, true)
  check("other caller continues", flushed.ok and gold("alice"), "90")
end)

scenario("a flush next to a transaction of a fork", function()
  local fork = em:fork()
  local transaction = sync(function(cb) fork:beginTransaction(cb) end)
  alice.gold = 90
  local flushed = flush()
  settle()
  check("flush waits for the transaction", flushed.done, nil)
  check("fork is in transaction, em is not", fork:isTransactionActive() and not em:isTransactionActive(), true)
  transaction:rollback()
  settle()
  check("flush done after the rollback", flushed.ok, true)
  check("flush not rolled back", gold("alice"), "90")
end)

scenario("forks share listeners and mapping", function()
  local seen
  em:on("postPersist", function(entity, manager) seen = { entity, manager } end, Hero)
  local fork = em:fork()
  local hero = newHero("erin", 1)
  fork:persist(hero)
  check("fork flush", sync(function(cb) fork:flush(cb) end), true)
  check("listener got the fork", seen and seen[1] == hero and seen[2] == fork, true)
  check("em does not manage it", em:contains(hero), false)
end)

scenario("migrations next to a transaction", function()
  local transaction = sync(function(cb) em:fork():beginTransaction(cb) end)
  local migrator = ORM.createMigrator(em)
  migrator:register({ version = "1", up = { "CREATE TABLE extra (id INTEGER)" }, down = { "DROP TABLE extra" } })
  local migrated = start(function(cb) migrator:migrate(cb) end)
  settle()
  check("migration waits", migrated.done, nil)
  transaction:rollback()
  settle()
  check("migrated", migrated.ok, true)
  check("no nested begin", nestedBegins, 0)
end)
