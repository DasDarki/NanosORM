Package.Require("init.lua")
local ORM = NanosORM
local Platform = Package.Require("Server/dbal/Platform.lua")
local waiting, active, holder, blocked, sent, failNext, commits = {}, 0, nil, {}, {}, {}, 0
local mostActive = 0
os.remove("pool.db")
local shared = Database(DatabaseEngine.SQLite, "pool.db", 1)

local function newDriver(name)
  local driver, transactionOpen = {}, false
  local function release()
    if holder == driver then
      holder = nil
      local next = blocked
      blocked = {}
      for _, statement in ipairs(next) do waiting[#waiting + 1] = statement end
    end
  end
  local function run(method, sql, params, callback)
    sent[#sent + 1] = name .. ": " .. sql
    local function execute()
      for index, failure in ipairs(failNext) do
        if sql:find(failure.pattern) then
          table.remove(failNext, index)
          return callback(nil, failure.message)
        end
      end
      if sql:find("^BEGIN") then transactionOpen = true active = active + 1 mostActive = math.max(mostActive, active) return callback(0, nil) end
      if sql == "COMMIT" or sql == "ROLLBACK" then
        if sql == "COMMIT" then commits = commits + 1 end
        if transactionOpen then active = active - 1 end
        transactionOpen = false
        release()
        return callback(0, nil)
      end
      if sql:find("^SET ") then return callback(0, nil) end
      if transactionOpen and (sql:find("FOR UPDATE") or not sql:find("^SELECT")) then
        if holder ~= nil and holder ~= driver then blocked[#blocked + 1] = execute return end
        holder = driver
      end
      local plain = sql:gsub(" FOR UPDATE OF t0", "")
      shared[method](shared, plain, function(result, err) callback(result, err ~= "" and err or nil) end, table.unpack(params, 1, #params))
    end
    waiting[#waiting + 1] = execute
  end
  function driver:getPlaceholder(index) return ":" .. index end
  function driver:select(sql, params, callback) run("SelectAsync", sql, params, callback) end
  function driver:execute(sql, params, callback) run("ExecuteAsync", sql, params, callback) end
  function driver:supportsTransactions() return true end
  function driver:close() sent[#sent + 1] = name .. ": closed" end
  return driver
end

local function settle() while #waiting > 0 do table.remove(waiting, 1)() end end
local function start(run)
  local result = {}
  run(function(...) result.done = (result.done or 0) + 1 result.ok, result.value, result.extra = ... end)
  return result
end
local function sync(run) local result = start(run) settle() return result.ok, result.value, result.extra end
local function countSent(pattern) local count = 0 for _, sql in ipairs(sent) do if sql:find(pattern) then count = count + 1 end end return count end

local Clan = ORM.entity("Clan"):column("id", "integer"):id("none"):column("treasure", "integer"):build()
local Hero = ORM.entity("Hero"):column("id", "integer"):id("none"):column("gold", "integer"):column("title", "string")
  :manyToOne("clan", "Clan"):nullable():build()

local em = ORM.connectWith(newDriver("main"), Platform.createPlatform(DatabaseEngine.PostgreSQL),
  { transactionDrivers = { newDriver("first"), newDriver("second"), newDriver("third") } })
local function raw(sql) local result shared:SelectAsync(sql, function(rows, err) result = rows and rows[1] and rows[1].value or err end) return result end
local function gold(id) return raw("SELECT gold AS value FROM hero WHERE id = " .. id) end
local function scenario(name, body)
  print("-- " .. name)
  waiting, active, mostActive, holder, blocked, failNext, commits = {}, 0, 0, nil, {}, {}, 0
  shared:ExecuteAsync("DELETE FROM hero", function() end)
  shared:ExecuteAsync("DELETE FROM clan", function() end)
  shared:ExecuteAsync("INSERT INTO clan (id, treasure) VALUES (1, 500)", function() end)
  shared:ExecuteAsync("INSERT INTO hero (id, gold, title, clan_id) VALUES (1, 100, 'a', 1), (2, 100, 'b', 1)", function() end)
  em:clear()
  sent = {}
  local ok, failure = pcall(body)
  if not ok then check(name .. " ran", tostring(failure), true) end
  settle()
  check(name .. ": no transaction left open", active, 0)
end
shared:ExecuteAsync("CREATE TABLE clan (id integer primary key, treasure integer)", function() end)
shared:ExecuteAsync("CREATE TABLE hero (id integer primary key, gold integer, title text, clan_id integer)", function() end)

local function change(amount, hero, manager)
  return start(function(cb)
    (manager or em:fork()):transactional(function(tx, done)
      tx:find(Hero, hero or 1, function(found, err)
        if not found then return done(err or "missing") end
        found.gold = found.gold + amount
        done(true)
      end)
    end, cb)
  end)
end

scenario("parallel transactions on one row", function()
  local results = {}
  for index = 1, 8 do results[index] = change(-10) end
  settle()
  for index = 1, 8 do check("transaction " .. index, results[index].ok and results[index].done, 1) end
  check("no change lost", gold(1), 20)
  check("ran next to each other", mostActive, 3)
  check("main connection stays out", countSent("^main: BEGIN"), 0)
  check("connection prepared once", countSent("^first: SET lock_timeout"), 1)
end)

scenario("the main connection does not wait", function()
  local fork = em:fork()
  local transaction = sync(function(cb) fork:beginTransaction(cb) end)
  sync(function(cb) fork:find(Hero, 1, cb) end)
  local read = start(function(cb) em:nativeQuery("SELECT gold FROM hero WHERE id = 1", cb) end)
  settle()
  check("read done during the transaction", read.ok and read.ok[1].gold, 100)
  check("transaction still active", transaction:isActive(), true)
  sync(function(cb) transaction:rollback(cb) end)
end)

scenario("known entities are read again with the lock", function()
  local fork = em:fork()
  local hero = sync(function(cb) fork:find(Hero, 1, cb) end)
  check("no lock outside of transactions", countSent("FOR UPDATE"), 0)
  hero.title = "changed"
  shared:ExecuteAsync("UPDATE hero SET gold = 40, title = 'other' WHERE id = 1", function() end)
  local transaction = sync(function(cb) fork:beginTransaction(cb) end)
  local again = sync(function(cb) fork:find(Hero, 1, cb) end)
  check("same entity", again, hero)
  check("gets the stored value", hero.gold, 40)
  check("keeps the pending change", hero.title, "changed")
  local before = #sent
  sync(function(cb) fork:find(Hero, 1, cb) end)
  check("locked entity is not read twice", #sent, before)
  sync(function(cb) transaction:commit(cb) end)
  check("change stored", raw("SELECT title AS value FROM hero WHERE id = 1"), "changed")
  check("value of the others kept", gold(1), 40)
end)

scenario("relations and the lock option", function()
  local fork = em:fork()
  local transaction = sync(function(cb) fork:beginTransaction(cb) end)
  local heroes = sync(function(cb) fork:getRepository(Hero):query({ clan = 1 }, { with = { "clan" } }, cb) end)
  check("relation loaded", heroes and heroes[1].clan.treasure, 500)
  check("both tables locked", countSent("FOR UPDATE OF t0"), 2)
  check("no join", countSent("LEFT JOIN"), 0)
  check("locked in id order", countSent('ORDER BY t0."id" FOR UPDATE OF t0'), 2)
  sync(function(cb) transaction:rollback(cb) end)
  sent = {}
  fork = em:fork()
  transaction = sync(function(cb) fork:beginTransaction(cb) end)
  heroes = sync(function(cb) fork:getRepository(Hero):createQueryBuilder():with("clan"):lock(false):getResult(cb) end)
  check("loaded without lock", heroes and #heroes == 2 and heroes[1].clan.treasure, 500)
  check("nothing locked", countSent("FOR UPDATE"), 0)
  sync(function(cb) transaction:rollback(cb) end)
end)

local DEADLOCK = "PostgreSQL Error: (40P01) - deadlock detected"
scenario("a deadlock is run again", function()
  failNext = { { pattern = "FOR UPDATE", message = DEADLOCK }, { pattern = "^UPDATE", message = DEADLOCK } }
  local result = change(-10)
  settle()
  check("succeeded", result.ok, true)
  check("reported once", result.done, 1)
  check("changed once", gold(1), 90)
  check("three attempts", countSent("BEGIN"), 3)
end)

scenario("an error raised because of a deadlock", function()
  failNext = { { pattern = "FOR UPDATE", message = DEADLOCK } }
  local result = start(function(cb)
    em:fork():transactional(function(tx, done)
      tx:find(Hero, 1, function(hero) hero.gold = hero.gold - 10 done(true) end)
    end, cb)
  end)
  while #waiting > 0 do pcall(table.remove(waiting, 1)) end
  check("succeeded", result.ok and gold(1), 90)
end)

scenario("running again is done alone", function()
  failNext = { { pattern = "FOR UPDATE", message = DEADLOCK } }
  local results = {}
  for index = 1, 6 do results[index] = change(-10, index % 2 + 1) end
  settle()
  local succeeded = 0
  for _, result in ipairs(results) do if result.ok and result.done == 1 then succeeded = succeeded + 1 end end
  check("all succeeded", succeeded, 6)
  check("no change lost", gold(1) + gold(2), 140)

  failNext = { { pattern = "FOR UPDATE", message = DEADLOCK } }
  local inner
  local outer = start(function(cb)
    em:fork():transactional(function(tx, done)
      tx:find(Hero, 1, function(hero, err)
        if not hero then return done(err) end
        inner = start(function(innerDone) em:fork():transactional(function(_, finish) finish(true) end, innerDone) end)
        local watch
        watch = function() if inner.done then done(true) else waiting[#waiting + 1] = watch end end
        watch()
      end)
    end, cb)
  end)
  for _ = 1, 200 do if #waiting > 0 then table.remove(waiting, 1)() end end
  check("a nested transaction waits at first", inner.done, nil)
  for _, timer in ipairs(Timers) do
    if timer.ms <= 5000 and not timer.fired and not timer.cleared then timer.fired = true timer.callback() end
  end
  settle()
  check("but not forever", inner.ok and outer.ok, true)
end)

scenario("limits of running again", function()
  failNext = {}
  for index = 1, 9 do failNext[index] = { pattern = "FOR UPDATE", message = DEADLOCK } end
  local result = change(-10)
  settle()
  check("gives up", result.ok == false and result.value:find("40P01") ~= nil, true)
  check("four attempts", countSent("BEGIN"), 4)
  local fork = em:fork()
  failNext = {}
  local hero = sync(function(cb) fork:find(Hero, 2, cb) end)
  failNext = { { pattern = "FOR UPDATE", message = DEADLOCK } }
  sent = {}
  result = change(-10, 1, fork)
  settle()
  check("not with entities from before", result.ok == false and countSent("BEGIN"), 1)
  check("nothing changed", gold(1) + gold(2), 200)
  check("entity still usable", hero.gold, 100)
end)

scenario("an ignored error cannot be committed", function()
  failNext = { { pattern = "broken", message = "PostgreSQL Error: (42601) - syntax error" } }
  local second
  local result = start(function(cb)
    em:fork():transactional(function(tx, done)
      tx:nativeExecute("broken", function()
        tx:nativeExecute("UPDATE hero SET gold = 0", function(_, err) second = err done(true) end)
      end)
    end, cb)
  end)
  settle()
  check("commit fails with the error", result.ok == false and result.value:find("42601") ~= nil, true)
  check("later statement refused", second and second:find("42601") ~= nil, true)
  check("not committed", commits, 0)
  check("not run again", countSent("BEGIN"), 1)
  check("nothing written", gold(1), 100)
  failNext = { { pattern = "broken", message = "PostgreSQL Error: (42601) - syntax error" } }
  local saved = start(function(cb)
    em:fork():transactional(function(tx, done)
      tx:nativeExecute("SAVEPOINT here", function() tx:nativeExecute("broken", function()
        tx:nativeExecute("ROLLBACK TO SAVEPOINT here", function(_, err) done(err or true) end)
      end) end)
    end, cb)
  end)
  shared:ExecuteAsync("SELECT 1", function() end)
  settle()
  check("savepoint reached the database", countSent("ROLLBACK TO SAVEPOINT"), 1)
  check("savepoint handled", saved.done, 1)
end)

scenario("statements around the start of a transaction", function()
  local fork = em:fork()
  local before = start(function(cb) fork:nativeQuery("SELECT 1 AS before", cb) end)
  local transaction = start(function(cb) fork:beginTransaction(cb) end)
  local after = start(function(cb) fork:nativeQuery("SELECT 2 AS after", cb) end)
  settle()
  check("all done", before.done == 1 and transaction.done == 1 and after.done == 1, true)
  check("earlier statement on the main connection", countSent("^main: SELECT 1 AS before"), 1)
  check("later statement inside", countSent("^main: SELECT 2 AS after"), 0)
  sync(function(cb) transaction.ok:rollback(cb) end)
end)

scenario("flushes of a fork and nested forks", function()
  local fork = em:fork()
  local hero = sync(function(cb) fork:find(Hero, 1, cb) end)
  hero.gold = 70
  check("flushed", sync(function(cb) fork:flush(cb) end), true)
  check("stored", gold(1), 70)
  check("not on the main connection", countSent("^main: BEGIN") + countSent("^main: UPDATE"), 0)
  local inner
  local outer = start(function(cb)
    em:fork():transactional(function(tx, done)
      tx:find(Hero, 1, function()
        tx:fork():nativeQuery("SELECT 1 AS one", function(rows) inner = rows done(true) end)
      end)
    end, cb)
  end)
  settle()
  check("fork of a transaction uses the main connection", outer.ok and inner ~= nil and countSent("^main: SELECT 1 AS one"), 1)
end)

scenario("a timeout is not run again", function()
  local result = start(function(cb) em:fork():transactional(function() end, { timeout = 1 }, cb) end)
  settle()
  fireTimers()
  settle()
  check("reported", result.ok == false and result.value:find("timed out") ~= nil, true)
  check("one attempt", countSent("BEGIN"), 1)
end)

check("invalid option", pcall(ORM.connect, DatabaseEngine.PostgreSQL, "", 1, { transactionConnections = 1.5 }), false)
local lite = ORM.connect(DatabaseEngine.SQLite, "pool.db", 1, { transactionConnections = 4 })
check("sqlite ignores the option", lite:fork():getConnection():isPooled(), false)
em:getConnection():close()
check("all connections closed", countSent(": closed"), 4)
