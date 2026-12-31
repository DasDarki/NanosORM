# NanosORM

An object-relational mapper for [nanos world](https://nanos.world) servers, inspired by Doctrine. Map your classes to tables once and
work with objects: NanosORM tracks your changes, writes them in one transaction and loads related objects for you.

It is written in [Nebra](https://nebra-lang.github.io) and usable from Nebra with annotations and from plain Lua with a builder API.
It works with the nanos world `Database` class and is tested on SQLite and PostgreSQL. MySQL support is implemented but not tested yet.

```nebra
@Entity
class PlayerModel extends Model
  @Id
  @Column(type = "integer")
  playerID: number? = nil

  @Column(unique = true)
  steamId: SteamId? = nil

  @Column(currency = "EUR")
  bank: Money = Money.of(0)

  @OneToMany(mappedBy = "owner", cascade = "persist")
  vehicles: Collection<VehicleModel> = new Collection()
end

local player = await em:getRepository(PlayerModel):findOneBy({ steamId = steamId })
player.bank = player.bank:plus(Money.of(100))
await em:flush()
```

```lua
local Player = NanosORM.entity("Player")
    :column("id", "integer"):id()
    :column("name", "string"):length(32):unique()
    :column("level", "integer")
    :build()

em:getRepository(Player):findBy({ level = NanosORM.Expr.gte(10) }, function(players, err)
    for _, player in ipairs(players) do
        player.level = player.level + 1
    end

    em:flush()
end)
```

## Features

- Entities with annotations (Nebra) or a builder (Lua), mapped superclasses, embeddables and single table inheritance
- Change tracking through metatables, identity map, unit of work with batched inserts
- ManyToOne, OneToMany, OneToOne and ManyToMany relations with cascade, orphan removal, lazy and eager loading
- Criteria with operators and relation paths, a query builder, aggregates and native SQL
- Transactions like Doctrine, nested and with a timeout, optimistic locking and soft delete
- Value types for nanos world servers: `DateTime`, `Duration`, `Decimal`, `Money`, `Uuid`, `SteamId`, `Json`, `Vector`, `Rotator`, `Color`
- PostGIS spatial support with `Geometry`, `Point`, `LineString`, `Polygon`, multi geometries and `GeometryCollection`, geometry and
  geography columns with SRID, spatial predicates and distance conditions in `Expr`, and GiST indexes via `spatialIndex`
- Schema creation, automatic migration and versioned migrations with a server console command
- Lifecycle events and per package scoping when several packages use the ORM on one server

### Spatial fields

```nebra
@Entity
class PlaceModel extends Model
  @Id
  placeID: Uuid? = nil

  @Column(type = "Point", srid = 4326)
  location: Geometry = Geometry.point(0, 0)

  @Column(type = "Geometry", srid = 4326, geometryType = "Polygon")
  area: Geometry? = nil
end

local nearby = await em:getRepository(PlaceModel):findBy({
  location = Expr.dwithin(Geometry.point(playerX, playerY), 50)
})
```

On PostgreSQL the columns become `geometry(Point, 4326)` and use PostGIS functions and GiST indexes, on SQLite they store EWKT as text.
Use `geography = true` or `Geography` for PostGIS geography columns. `Geometry.fromWkt`, `Geometry.fromEwkt` and `Geometry.fromHex`
parse geometry values, and `toWkt` and `toEwkt` serialize them. `Geometry.fromVector` and `Geometry.fromVector3D` create a Point
from a nanos world `Vector`, `toVector` converts a Point back, and geometry columns also accept a `Vector` when writing.

### Concurrent work

Queries are asynchronous, so the code of several players runs interleaved. Start transactions on a fork, which has its own entities and
transaction. Otherwise a transaction of another player on the same `EntityManager` is nested into the active one and shares its rollback.

```nebra
local ok, err = await em:fork():transactional(async function(tx: any): any
  local player = await tx:find(PlayerModel, playerId)
  if player.bank:compareTo(price) < 0 then
    return "not enough money"
  end

  player.bank = player.bank:minus(price)
  return true
end)
```

- By default, transactions and flushes run one after another on the connection, statements of other callers wait meanwhile. Every statement in them
  takes about one server tick, so keep them short and do not wait for players in them.
- Use only the fork inside of its transaction. Awaiting a query of the original `EntityManager` there waits until the timeout.
- Entities belong to the `EntityManager` that loaded them. After a fork changed a row, call `refresh` on an entity the original one holds,
  and use `@Version` to detect conflicting changes.
- Changes of entities that stay loaded, like those of online players, need no transaction: change them without awaiting in between and
  call `flush`, which writes them together.

#### Transactions at the same time

A result arrives with the next server tick, so one connection only manages a few transactions per second. On PostgreSQL and MySQL the
option `transactionConnections` opens more connections for the transactions and flushes of forks:

```nebra
local em = NanosORM.connect(DatabaseEngine.PostgreSQL, connectionString, 1, { transactionConnections = 8 })
```

- Load everything a transaction changes inside of it. Entities loaded there are locked until it ends, so another transaction loading the
  same row waits and then sees the change. Pass `lock = false` to `query`, or call `lock(false)` on the query builder, for rows you only read.
- Load several rows of one table with one query, for example `{ id = Expr.isIn({ from, to }) }`. They are locked in the order of their
  ids. Loading them one by one in different orders can end in a deadlock.
- After a deadlock the function given to `transactional` runs again, up to 3 times or as often as the option `retries` says. Send messages
  or spawn things after the transaction, not in it. A fork that already had entities before the transaction gets the error instead.
- Waiting for a lock ends with an error after 10 seconds. `count`, `aggregate` and native SQL do not lock.
- SQLite ignores the option, so the same code works with it.

## Documentation

Everything is documented in the [wiki](https://github.com/DasDarki/NanosORM/wiki), with every topic shown for Nebra and for Lua.

## Installation

NanosORM runs as its own nanos world package named `nanos-orm`, which exports the global `NanosORM`.

1. Build it with `nebra build` and copy the `out` folder to `Packages/nanos-orm` of your server.
2. Add `"nanos-orm"` to `packages_requirements` in the `Package.toml` of your package.
3. For a Nebra package, also add the dependency for the types and annotations from the Nebra package registry:
   `nebra add @dasdarki/nanos-orm`.

See [Getting Started](https://github.com/DasDarki/NanosORM/wiki/Getting-Started) for the details.

## Examples

- [examples/nebra-gamemode](examples/nebra-gamemode): a game mode in Nebra with accounts, characters, jobs and an item inheritance
- [examples/lua-script](examples/lua-script): a plain Lua script package with houses, furniture and vehicles

## Development

```bash
nebra build          # compiles the ORM to out/
tests/run.sh         # runs all tests against SQLite, needs lua5.4 and the sqlite3 command line tool
tests/run.sh queries # runs the suites whose name contains "queries"
```

`tests/unit` holds the test suites, which run the compiled ORM with a mocked nanos world API. `tests/nebra` checks the annotations and
`defer` from Nebra code. `tests/smoke` is a package for a real nanos world server: build it, put it next to `nanos-orm` in `Packages`
and set the custom settings `engine` (`sqlite`, `postgresql` or `mysql`) and `connection` in the `Config.toml` of the server.

## License

[MIT](LICENSE)
