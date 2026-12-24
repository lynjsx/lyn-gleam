//// Studio's Activity tab: live channels, scheduled tasks and mail. What is kept, for how
//// long and where nothing is; and Run now, which starts the app in an Erlang of its own.

import bench.{type Bench}
import gleam/int
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import gleeunit/should
import lyn/activity
import lyn/app
import lyn/auth
import lyn/batteries
import lyn/config
import lyn/db
import lyn/env
import lyn/ffi
import lyn/json.{type JVal, JArr, JBool, JInt, JNull, JObj, JStr}
import lyn/server
import tasks_app

@external(erlang, "lyn_test_ffi", "in_parallel")
fn in_parallel(n: Int, run: fn(Int) -> a) -> List(a)

@external(erlang, "lyn_test_ffi", "bytes")
fn bytes(byte: Int, times: Int) -> String

@external(erlang, "lyn_test_ffi", "local")
fn local(unix: Int) -> #(Int, Int, Int, Int, Int)

@external(erlang, "lyn_test_ffi", "chmod")
fn chmod(file: String, mode: Int) -> Nil

fn with(
  files: List(#(String, String)),
  prepare: fn(Bench) -> Nil,
  test_it: fn(Bench) -> Nil,
) -> Nil {
  use b <- bench.with("activity é", files, fn(b) {
    app.enable_studio(b.app) |> should.be_ok
    prepare(b)
  })
  test_it(b)
}

fn read(b: Bench, action: String) -> JVal {
  let answer = bench.studio(b, action, JNull)
  #(action, answer.0, bench.error_of(answer))
  |> should.equal(#(action, 200, ""))
  answer.1
}

fn post(
  b: Bench,
  action: String,
  fields: List(#(String, JVal)),
) -> #(Int, JVal) {
  bench.studio(b, action, JObj(fields))
}

fn refused(answer: #(Int, JVal), status: Int, says: String) -> Nil {
  #(answer.0, bench.error_of(answer)) |> should.equal(#(status, says))
}

fn sql(text: String) -> Nil {
  db.execute(text, []) |> should.be_ok
  Nil
}

fn first(v: JVal, key: String) -> JVal {
  json.get_arr(v, key) |> list.first |> result.unwrap(JNull)
}

fn memory(_: Bench) -> Nil {
  db.connect("sqlite::memory:") |> should.be_ok
}

/// With a database, whose table all servers share, and without, in this program's memory.
fn in_both(run: fn(Bench, String) -> Nil) -> Nil {
  {
    use b <- with([], fn(_) { Nil })
    run(b, "memory")
  }
  use b <- with([], memory)
  run(b, "database")
}

// --- Live channels ---

pub fn an_event_from_studio_test() {
  use b, transport <- in_both
  batteries.live_channel("news", fn(_, _) { True })
  batteries.live_channel("orders:{id}", fn(_, _) { True })
  let before = read(b, "live")
  json.get(before, "events") |> should.equal(JArr([]))
  json.get_str(before, "transport", "") |> should.equal(transport)
  json.get_str(before, "scope", "")
  |> should.equal(case transport {
    "database" -> "shared"
    _ -> "process"
  })
  // (looking made no table)
  db.has_table("_lyn_live_events") |> should.be_false

  let send = fn(channel, payload) {
    let answer =
      post(b, "live/send", [
        #("channel", JStr(channel)),
        #("payload", payload),
      ])
    #(channel, answer.0) |> should.equal(#(channel, 200))
    json.get(answer.1, "registered")
  }
  let last = fn(key) { json.get(first(read(b, "live"), "events"), key) }

  send(" news\n", JStr("{\"n\": 9007199254740993, \"b\": 1, \"a\": 2}"))
  |> should.equal(JBool(True))
  last("payload")
  |> should.equal(JStr("{\"n\":9007199254740993,\"b\":1,\"a\":2}"))
  last("channel") |> should.equal(JStr("news"))
  last("event") |> should.equal(JStr("update"))
  { int.absolute_value(json.as_int(last("createdAt"), 0) - ffi.now_sec()) < 5 }
  |> should.be_true
  send("orders:7", JNull) |> should.equal(JBool(True))
  last("payload") |> should.equal(JStr("null"))
  send("orders:7", JStr(" \r\n\t ")) |> should.equal(JBool(True))
  last("payload") |> should.equal(JStr("null"))
  send("orders:7:8", JStr("[]")) |> should.equal(JBool(False))
  send("</script>", JStr("\"</script>\\u0000é😀\""))
  |> should.equal(JBool(False))
  json.parse(json.as_str(last("payload")))
  |> should.equal(Ok(JStr("</script>\u{0000}é😀")))

  // (the app's own, then the others by their last event)
  let channels = json.get_arr(read(b, "live"), "channels")
  list.map(channels, fn(c) { #(json.get(c, "name"), json.get(c, "pattern")) })
  |> should.equal([
    #(JStr("news"), JBool(False)),
    #(JStr("orders:{id}"), JBool(True)),
    #(JStr("</script>"), JBool(False)),
    #(JStr("orders:7:8"), JBool(False)),
    #(JStr("orders:7"), JBool(False)),
  ])
  list.all(channels, fn(c) { json.get(c, "subscribers") == JNull })
  |> should.be_true

  // (half an emoji, as a page sends it that cut a text)
  send("news", JStr("\"a\\ud83d b\\udc00\"")) |> should.equal(JBool(True))
  last("payload") |> should.equal(JStr("\"a\u{FFFD} b\u{FFFD}\""))

  // Long ones are cut, between characters
  send("news", JStr("\"" <> string.repeat("é", 4600) <> "\""))
  let cut = json.as_str(last("payload"))
  string.ends_with(cut, "é…") |> should.be_true
  { ffi.bin_size(<<cut:utf8>>) <= 8192 + 3 } |> should.be_true
  let whole = "\"" <> string.repeat("a", 8190) <> "\""
  send("news", JStr(whole))
  last("payload") |> should.equal(JStr(whole))

  // Many: the newest 50
  list.each(list.repeat(Nil, 60), fn(_) { send("news", JStr("1")) })
  let ids =
    json.get_arr(read(b, "live"), "events")
    |> list.map(json.get_int(_, "id", 0))
  list.length(ids) |> should.equal(50)
  list.sort(ids, fn(x, y) { int.compare(y, x) }) |> should.equal(ids)
}

pub fn an_event_that_is_refused_test() {
  use b, _ <- in_both
  batteries.live_channel("orders:{id}", fn(_, _) { True })
  let send = fn(channel, payload) {
    post(b, "live/send", [#("channel", channel), #("payload", payload)])
  }
  let ok = JStr("{}")
  refused(send(JNull, ok), 400, "A channel is required")
  refused(send(JStr(" \n"), ok), 400, "A channel is required")
  refused(send(JArr([]), ok), 422, "\"channel\" must be text")
  refused(send(JStr("a"), JObj([])), 422, "\"payload\" must be text")
  refused(
    send(JStr("orders:{id}"), ok),
    422,
    "\"orders:{id}\" stands for many channels: write the name of one",
  )
  list.each(
    [
      "{",
      "nope",
      "{'a':1}",
      "1 2",
      "1e400",
      "\"\\ud800\"\"",
      string.repeat("[", 60_000),
    ],
    fn(text) {
      refused(send(JStr("a"), JStr(text)), 422, "\"payload\" isn't valid JSON")
    },
  )
  let sized = fn(n) { JStr("\"" <> string.repeat("a", n - 2) <> "\"") }
  send(JStr("a"), sized(65_536)).0 |> should.equal(200)
  refused(
    send(JStr("a"), sized(65_537)),
    422,
    "\"payload\" is longer than 64 KiB",
  )
  // (counted in bytes)
  let wide = JStr("\"" <> string.repeat("é", 32_768) <> "\"")
  refused(send(JStr("a"), wide), 422, "\"payload\" is longer than 64 KiB")
  list.length(json.get_arr(read(b, "live"), "events")) |> should.equal(1)
}

/// None is lost when many come at once, and each has a number of its own.
pub fn events_at_once_test() {
  use b, _ <- in_both
  let ids =
    in_parallel(8, fn(n) {
      list.map([1, 2, 3, 4, 5], fn(i) {
        batteries.live_publish("c" <> int.to_string(n), "e", JInt(i))
      })
    })
    |> list.flatten
  list.length(list.unique(ids)) |> should.equal(40)
  let found = json.get_arr(read(b, "live"), "events")
  list.length(found) |> should.equal(40)
  json.get_arr(read(b, "live"), "channels") |> list.length |> should.equal(8)
}

/// In memory that takes many of them: two at once are rare.
pub fn many_events_in_memory_test() {
  use _ <- with([], fn(_) { Nil })
  let ids =
    in_parallel(8, fn(_) {
      list.map(list.repeat(JNull, 100), batteries.live_publish("c", "e", _))
    })
    |> list.flatten
  list.length(list.unique(ids)) |> should.equal(800)
}

/// A database that is there and can't be read, in a folder whose name has a password: no
/// answer has a part of it.
pub fn a_broken_store_test() {
  use b <- with(
    [#("app:S3cr/et@1@host/app.sqlite", "not a database at all, really not")],
    fn(b) {
      db.set_default("sqlite:" <> b.dir <> "/app:S3cr/et@1@host/app.sqlite")
    },
  )
  batteries.live_channel("news", fn(_, _) { True })
  batteries.schedule_call("t", "* * * * *", "", fn() { Nil })
  let clean = fn(v: JVal) {
    let text = json.encode(v)
    #(text, string.contains(text, "S3cr"), string.contains(text, "et@1"))
    |> should.equal(#(text, False, False))
  }
  let #(status, live) = bench.studio(b, "live", JNull)
  status |> should.equal(200)
  json.get(live, "events") |> should.equal(JNull)
  json.get_str(live, "error", "") |> should.not_equal("")
  json.get_str(first(live, "channels"), "name", "") |> should.equal("news")
  clean(live)

  // The first thing the page asks for is always answered
  let o = read(b, "overview")
  json.get(o, "dbConnected") |> should.equal(JBool(False))
  json.get(o, "dbDriver") |> should.equal(JStr("sqlite"))
  json.get(o, "tablesCount") |> should.equal(JInt(0))
  list.each(["db/tables", "migrations", "queue", "db/rows?table=t"], fn(a) {
    let answer = bench.studio(b, a, JNull)
    #(a, answer.0) |> should.equal(#(a, 500))
    clean(answer.1)
  })
  list.each(
    [
      #("live/send", [#("channel", JStr("news"))]),
      #("db/query", [#("sql", JStr("SELECT 1"))]),
      #("migrations/run", []),
      #("migrations/rollback", []),
      #("queue/work", []),
      #("queue/work", [#("queue", JStr("default"))]),
      #("queue/retry", [#("id", JInt(1))]),
      #("queue/forget", [#("all", JBool(True))]),
    ],
    fn(a) {
      let answer = post(b, a.0, a.1)
      #(a.0, answer.0) |> should.equal(#(a.0, 500))
      clean(answer.1)
    },
  )
  // It is tried again at each request: this one works
  ffi.delete_file(b.dir <> "/app:S3cr/et@1@host/app.sqlite") |> should.be_ok
  json.get(read(b, "overview"), "dbConnected") |> should.equal(JBool(True))
  post(b, "live/send", [#("channel", JStr("news"))]).0 |> should.equal(200)
}

pub fn a_connection_by_name_test() {
  use b <- with([], memory)
  sql("CREATE TABLE t (id INTEGER)")
  let none = "No connection is called \"reports\""
  list.each(["db/tables", "db/rows?table=t", "migrations"], fn(a) {
    let ask = fn(name) {
      let sign = case string.contains(a, "?") {
        True -> "&"
        False -> "?"
      }
      bench.studio(b, a <> sign <> "connection=" <> name, JNull)
    }
    ask("").0 |> should.equal(200)
    ask("default").0 |> should.equal(200)
    refused(ask("reports"), 404, none)
    ask("Default").0 |> should.equal(404)
  })
  list.each(
    [
      #("db/query", [#("sql", JStr("SELECT 1"))]),
      #("migrations/run", []),
      #("migrations/rollback", []),
    ],
    fn(a) {
      let ask = fn(v) { post(b, a.0, [#("connection", v), ..a.1]) }
      list.each([JNull, JStr(""), JStr("default")], fn(v) {
        ask(v).0 |> should.equal(200)
      })
      refused(ask(JStr("reports")), 404, none)
      refused(ask(JArr([JStr("default")])), 422, "\"connection\" must be text")
    },
  )
  // (before what else is wrong, and only its beginning)
  refused(
    post(b, "db/query", [#("connection", JStr(string.repeat("é", 101)))]),
    404,
    "No connection is called \"" <> string.repeat("é", 100) <> "\"",
  )
}

// --- Scheduled tasks ---

fn at(text: String) -> Int {
  let assert Ok(unix) = parse_local(text)
  unix
}

@external(erlang, "lyn_test_ffi", "parse_local")
fn parse_local(text: String) -> Result(Int, Nil)

pub fn the_next_time_test() {
  let next = fn(cron, from) {
    batteries.cron_next(cron, at(from)) |> result.map(local)
  }
  let day = "2026-03-02 10:20:30"
  next("* * * * *", day) |> should.equal(Ok(#(2026, 3, 2, 10, 21)))
  next("20 10 * * *", day) |> should.equal(Ok(#(2026, 3, 3, 10, 20)))
  // (a minute that begins just now is over)
  next("20 10 * * *", "2026-03-02 10:20:00")
  |> should.equal(Ok(#(2026, 3, 3, 10, 20)))
  next("20 10 * * *", "2026-03-02 10:19:59")
  |> should.equal(Ok(#(2026, 3, 2, 10, 20)))
  next("*/15 9-10 * * mon", day) |> should.equal(Ok(#(2026, 3, 2, 10, 30)))
  next("0 0 1 1 *", day) |> should.equal(Ok(#(2027, 1, 1, 0, 0)))
  next("@yearly", "2026-12-31 23:59:59")
  |> should.equal(Ok(#(2027, 1, 1, 0, 0)))
  next("30 4 * * sun", day) |> should.equal(Ok(#(2026, 3, 8, 4, 30)))
  next("30 4 * * 7", day) |> should.equal(Ok(#(2026, 3, 8, 4, 30)))
  // (a day of the month or a weekday)
  next("0 0 13 * fri", day) |> should.equal(Ok(#(2026, 3, 6, 0, 0)))
  next("0 12 29 2 *", day) |> should.equal(Ok(#(2028, 2, 29, 12, 0)))
  next("0 0 31 2 *", day) |> should.equal(Error(Nil))
  next("nope", day) |> should.equal(Error(Nil))
}

/// What the scheduler would run at that minute is what Studio says.
pub fn the_next_time_is_the_schedulers_test() {
  use cron <- list.each([
    "7 * * * *", "*/20 3,4 * * *", "0 0 15 * mon", "59 23 28-31 * *",
    "1-3 12 * jan-mar sat,sun",
  ])
  let from = at("2026-01-30 11:59:59")
  let assert Ok(next) = batteries.cron_next(cron, from)
  let matches = fn(unix) {
    let #(_, mo, d, h, mi, dow) = local_at(unix)
    batteries.cron_matches(cron, mi, h, d, mo, dow)
  }
  first_minute(from + 1, matches) |> should.equal(next)
}

@external(erlang, "lyn_test_ffi", "local_at")
fn local_at(unix: Int) -> #(Int, Int, Int, Int, Int, Int)

fn first_minute(unix: Int, matches: fn(Int) -> Bool) -> Int {
  case matches(unix) {
    True -> unix
    False -> first_minute(unix + 60, matches)
  }
}

type Change {
  /// The clock of a place: seconds ahead of UTC before and after this moment.
  Change(place: String, at: Int, before: Int, after: Int)
}

const changes = [
  Change("New York, forward", 1_772_953_200, -18_000, -14_400),
  Change("New York, back", 1_793_512_800, -14_400, -18_000),
  Change("Lord Howe, back", 1_775_314_800, 39_600, 37_800),
  Change("Lord Howe, forward", 1_791_041_400, 37_800, 39_600),
  Change("Santiago, forward at midnight", 1_788_667_200, -14_400, -10_800),
  Change("Kathmandu", 0, 20_700, 20_700),
]

fn clock(c: Change) -> fn(Int) -> Int {
  fn(unix) {
    case unix < c.at {
      True -> c.before
      False -> c.after
    }
  }
}

fn around(c: Change) -> Int {
  case c.at {
    0 -> 1_777_000_000
    at -> at
  }
}

/// On the nights when the clocks change: the next time is the first minute that the scheduler finds.
pub fn the_next_time_when_the_clocks_change_test() {
  use c <- list.each(changes)
  let offset = clock(c)
  use cron <- list.each([
    "0 0 * * *", "45 1 * * *", "30 2 * * *", "*/7 * * * *", "15 */2 * * *",
    "10-20 1,2 * * 0", "@hourly", "5 1 * * *",
  ])
  use n <- list.each(list.index_map(list.repeat(Nil, 9), fn(_, i) { i }))
  let from = around(c) - 4 * 3600 + 17 + n * 41 * 60
  let first =
    first_minute(from - from % 60 + 60, fn(unix) {
      batteries.cron_due_at(cron, unix, offset)
    })
  #(c.place, cron, n, batteries.cron_next_at(cron, from, offset))
  |> should.equal(#(c.place, cron, n, Ok(first)))
}

/// How often tasks run in the six hours around a change of the clocks.
pub fn runs_when_the_clocks_change_test() {
  let runs = fn(cron, c: Change) {
    list.index_map(list.repeat(Nil, 360), fn(_, i) {
      around(c) - 3 * 3600 + i * 60
    })
    |> list.filter(batteries.cron_due_at(cron, _, clock(c)))
  }
  let assert [forward, back, half, ..] = changes
  // what follows the real time never stops
  list.each([forward, back, half], fn(c) {
    list.length(runs("* * * * *", c)) |> should.equal(360)
    list.length(runs("*/5 * * * *", c)) |> should.equal(72)
  })
  // a fixed time: once, the first time it is there
  runs("30 1 * * *", back) |> should.equal([back.at - 1800])
  runs("45 1 * * *", half) |> should.equal([half.at - 900])
  // and in the first minute afterwards when it was left out
  runs("30 2 * * *", forward) |> should.equal([forward.at])
  runs("0-59 2 * * *", forward) |> should.equal([forward.at])
  runs("0 3 * * *", forward) |> should.equal([forward.at])
  // (not one of another day)
  runs("30 2 1 1 *", forward) |> should.equal([])
  // the clock of this computer
  batteries.cron_due("* * * * *", ffi.now_sec()) |> should.be_true
  batteries.cron_due("nope", ffi.now_sec()) |> should.be_false
}

/// One task whose time can't be read: the app starts, and the others run.
pub fn a_time_that_cannot_be_read_test() {
  use b <- in_both_kept
  batteries.schedule_reset()
  batteries.schedule_call("odd", "wat", "", fn() { panic as "it ran" })
  batteries.schedule_call("good", "* * * * *", "", fn() { Nil })
  let task = fn(name) {
    let assert Ok(t) =
      json.get_arr(read(b, "schedules"), "tasks")
      |> list.find(fn(t) { json.get(t, "id") == JStr(name) })
    t
  }
  bench.contains(
    json.get_str(task("odd"), "problem", ""),
    "\"wat\" isn't a cron time",
  )
  json.get(task("odd"), "nextRun") |> should.equal(JNull)
  json.get(task("good"), "problem") |> should.equal(JNull)
  let runs = batteries.schedule_runs_due()
  list.map(runs, fn(r) { #(r.0, { r.1 }.ran) })
  |> should.equal([#("odd", False), #("good", True)])
  bench.contains(
    json.get_str(json.get(task("odd"), "lastRun"), "error", ""),
    "isn't a cron time",
  )
  // each once a minute
  batteries.schedule_runs_due()
  |> list.length
  |> fn(n) { n == 0 || n == 2 }
  |> should.be_true
  batteries.schedule_reset()
}

fn in_both_kept(run: fn(Bench) -> Nil) -> Nil {
  keeping([], fn(_) { Nil }, run)
  keeping([], memory, run)
}

/// Without a database, what ran is noted once for a task, not once a minute.
pub fn runs_do_not_pile_up_test() {
  use _ <- with([], fn(_) { Nil })
  batteries.schedule_reset()
  batteries.schedule_call("t", "* * * * *", "", fn() { Nil })
  ffi.kv_clear_prefix("schedule:ran:")
  batteries.schedule_run_due() |> should.equal(["t"])
  ffi.kv_keys_prefix("schedule:ran:") |> should.equal(["schedule:ran:t"])
  batteries.schedule_reset()
}

pub fn tasks_are_listed_test() {
  use b <- with([], fn(_) { Nil })
  json.get(read(b, "schedules"), "tasks") |> should.equal(JArr([]))
  batteries.schedule_call("b", "0 3 * * *", "", fn() { Nil })
  batteries.schedule_call("a <b>", "0 0 31 2 *", "Never", fn() { Nil })
  let answer = read(b, "schedules")
  let assert [one, two] = json.get_arr(answer, "tasks")
  json.get(one, "id") |> should.equal(JStr("b"))
  json.get(one, "description") |> should.equal(JNull)
  { json.get_int(one, "nextRun", 0) > ffi.now_sec() } |> should.be_true
  json.get(one, "timezone") |> should.equal(JNull)
  json.get(one, "running") |> should.equal(JBool(False))
  json.get(one, "lastRun") |> should.equal(JNull)
  json.get(two, "description") |> should.equal(JStr("Never"))
  json.get(two, "nextRun") |> should.equal(JNull)
  // Nobody knows what runs on a server
  app.guard_studio(b.app, fn(_) { True }, True)
  env.set_var("APP_ENV", "production")
  let there = read(b, "schedules")
  json.get(first(there, "tasks"), "running") |> should.equal(JNull)
  json.get_str(there, "scope", "") |> should.equal("process")
}

/// The scheduler and Studio are other programs: what one does, the other knows from files.
pub fn runs_are_kept_test() {
  use b <- keeping([], fn(_) { Nil })
  batteries.schedule_reset()
  batteries.schedule_call("good", "* * * * *", "", fn() { Nil })
  batteries.schedule_call("bad", "* * * * *", "", fn() {
    panic as { "no: password=hunter2 " <> string.repeat("x", 2000) }
  })
  batteries.schedule_call("dies", "* * * * *", "", fn() { kill_me() })
  batteries.schedule_call("never", "0 0 31 2 *", "", fn() { Nil })
  batteries.schedule_run_due() |> should.equal(["good", "bad", "dies"])
  let run = fn(name) {
    let assert Ok(t) =
      json.get_arr(read(b, "schedules"), "tasks")
      |> list.find(fn(t) { json.get(t, "id") == JStr(name) })
    json.get(t, "running") |> should.equal(JBool(False))
    json.get(t, "lastRun")
  }
  json.get(run("good"), "status") |> should.equal(JStr("ran"))
  json.get(run("good"), "error") |> should.equal(JNull)
  { json.get_float(run("good"), "durationMs", -1.0) >=. 0.0 } |> should.be_true
  let why = json.get_str(run("bad"), "error", "")
  bench.contains(why, "no: password=••••••••")
  { string.length(why) <= 1001 } |> should.be_true
  json.get(run("dies"), "status") |> should.equal(JStr("failed"))
  run("never") |> should.equal(JNull)

  // One that runs now, and one whose program is gone
  in_parallel(2, fn(n) {
    case n {
      1 -> {
        batteries.schedule_call("slow", "0 0 1 1 *", "", fn() {
          ffi.sleep_ms(1200)
        })
        let _ = batteries.schedule_run_one("slow")
        Nil
      }
      _ -> {
        ffi.sleep_ms(600)
        let assert Ok(t) =
          json.get_arr(read(b, "schedules"), "tasks") |> list.last
        json.get(t, "running") |> should.equal(JBool(True))
        Nil
      }
    }
  })
  json.get(run("slow"), "status") |> should.equal(JStr("ran"))
  let runs = b.dir <> "/.lyn-cache/studio/runs/"
  let key = activity_key("never")
  ffi.write_file_utf8(
    runs <> "1766400000000000-0a0b0c0d-" <> key <> ".run",
    "run",
  )
  |> should.be_ok
  json.get(run("never"), "error")
  |> should.equal(JStr("The task's process ended before it finished"))
  json.get(run("never"), "durationMs") |> should.equal(JNull)
  json.get(run("never"), "startedAt") |> should.equal(JInt(1_766_400_000))
  // The next one that ends writes it down, and forgets tasks that aren't there any more
  batteries.schedule_reset()
  batteries.schedule_call("never", "0 0 31 2 *", "", fn() { Nil })
  batteries.schedule_call("last", "0 0 31 2 *", "", fn() { Nil })
  let _ = batteries.schedule_run_one("last")
  ffi.list_dir(runs)
  |> result.unwrap([])
  |> list.filter(string.ends_with(_, ".run"))
  |> should.equal([])
  json.get(run("never"), "status") |> should.equal(JStr("failed"))
  let assert Ok(kept) =
    ffi.read_file_utf8(b.dir <> "/.lyn-cache/studio/schedule.json")
  string.contains(kept, activity_key("good")) |> should.be_false
}

@external(erlang, "lyn_activity_ffi", "task_key")
fn activity_key(name: String) -> String

@external(erlang, "lyn_test_ffi", "kill_me")
fn kill_me() -> Nil

/// A task whose claim can't be made has failed; one that needs none, and what the page
/// asks for, still work.
pub fn a_claim_that_fails_test() {
  use b <- keeping([], memory)
  batteries.schedule_reset()
  batteries.schedule_call("one", "* * * * *", "", fn() { Nil })
  batteries.schedule_call("two", "* * * * *", "", fn() { Nil })
  // (a view has the table's name: nothing can be stored)
  sql(
    "CREATE VIEW _lyn_schedule_runs AS SELECT 'x' AS name, 'y' AS minute, 1 AS ran_at",
  )
  batteries.schedule_run_due() |> should.equal([])
  let tasks = json.get_arr(read(b, "schedules"), "tasks")
  list.each(tasks, fn(t) {
    let run = json.get(t, "lastRun")
    json.get(run, "status") |> should.equal(JStr("failed"))
    json.get(run, "durationMs") |> should.equal(JNull)
    bench.contains(json.get_str(run, "error", ""), "another server")
  })
  sql("DROP VIEW _lyn_schedule_runs")
  batteries.schedule_run_due() |> should.equal(["one", "two"])
  batteries.schedule_run_due() |> should.equal([])
}

/// An app that Run now can start: tasks_app is its bootstrap.
fn with_tasks(
  files: List(#(String, String)),
  test_it: fn(Bench) -> Nil,
) -> Nil {
  use b <- keeping(
    [
      #(
        "lyn.json",
        "{\"bootstrap\": \"src/tasks_app.gleam\", \"database\": \"database/app.sqlite\"}",
      ),
      ..files
    ],
    fn(b) { tasks_app.install(b.dir) },
  )
  test_it(b)
}

/// With mails and runs kept, as the dev server does.
fn keeping(
  files: List(#(String, String)),
  prepare: fn(Bench) -> Nil,
  test_it: fn(Bench) -> Nil,
) -> Nil {
  use b <- with(files, prepare)
  activity.for_test(True)
  activity.start(app.config(b.app))
  test_it(b)
}

fn now(b: Bench, id: String) -> #(String, String) {
  let answer = post(b, "schedules/run", [#("id", JStr(id))])
  answer.0 |> should.equal(200)
  let status = json.get_str(answer.1, "status", "")
  json.get(answer.1, "ok")
  |> should.equal(JBool(status == "ran" || status == "running"))
  #(status, json.get_str(answer.1, "error", ""))
}

fn last_run(b: Bench, id: String) -> JVal {
  json.get_arr(read(b, "schedules"), "tasks")
  |> list.find(fn(t) { json.get(t, "id") == JStr(id) })
  |> result.unwrap(JNull)
  |> json.get("lastRun")
}

pub fn run_now_test() {
  use b <- with_tasks([])
  let ask = fn(id) { post(b, "schedules/run", [#("id", id)]) }
  refused(ask(JNull), 400, "An id is required")
  refused(ask(JStr(" ")), 400, "An id is required")
  refused(ask(JObj([])), 422, "\"id\" must be an id: a whole number or text")
  refused(ask(JInt(0)), 404, "No task has this id")
  refused(ask(JStr("works ")), 404, "No task has this id")

  // Also right after the scheduler ran it, and again
  now(b, "works") |> should.equal(#("ran", ""))
  now(b, "works") |> should.equal(#("ran", ""))
  tasks_app.times(b.dir, "works.txt", "development") |> should.equal(2)
  json.get(last_run(b, "works"), "status") |> should.equal(JStr("ran"))
  // (it wasn't this minute's run of the scheduler)
  db.has_table("_lyn_schedule_runs") |> should.be_false

  now(b, "fails")
  |> should.equal(#("failed", "it broke: redis://••••••••@host"))
  now(b, "exits")
  |> should.equal(#("failed", "The task ended its process (exit code 3)"))
  json.get(last_run(b, "exits"), "error")
  |> should.equal(JStr("The task's process ended before it finished"))
  // (the program it started goes on, and holds nothing)
  now(b, "exits").0 |> should.equal("failed")
  let killed = now(b, "is killed")
  killed.0 |> should.equal("failed")
  bench.contains(killed.1, "killed")

  // (what it had to say was in one)
  now(b, "clears the temporary files")
  |> should.equal(#("failed", "The task ended its process (exit code 0)"))

  // Nobody is signed in there
  auth.set_user(JObj([#("id", JInt(1))]))
  now(b, "who") |> should.equal(#("ran", ""))
  auth.set_user(JNull)
  tasks_app.times(b.dir, "who.txt", "null") |> should.equal(1)

  // What it began in the database is undone
  sql("CREATE TABLE marks (name TEXT)")
  now(b, "leaves a transaction").0 |> should.equal("failed")
  db.scalar_int("SELECT COUNT(*) FROM marks", [], -1) |> should.equal(0)
  sql("INSERT INTO marks VALUES ('free')")

  // Its mails are Studio's too
  now(b, "mails") |> should.equal(#("ran", ""))
  json.get_str(first(read(b, "mail"), "messages"), "subject", "")
  |> should.equal("From a task")
}

pub fn run_now_one_at_a_time_test() {
  use b <- with_tasks([])
  // Twice at once, and another task meanwhile
  let answers =
    in_parallel(3, fn(n) {
      case n {
        1 -> now(b, "waits")
        2 -> {
          wait_until(fn() { tasks_app.times(b.dir, "waits.txt", "began") == 1 })
          let answer = now(b, "waits")
          now(b, "works") |> should.equal(#("ran", ""))
          ffi.write_file_utf8(b.dir <> "/go", "") |> should.be_ok
          answer
        }
        _ -> #("", "")
      }
    })
  answers
  |> should.equal([
    #("ran", ""),
    #("skipped", "Not run: it is still running"),
    #("", ""),
  ])
  tasks_app.times(b.dir, "waits.txt", "ended") |> should.equal(1)
  // The other one's run is what is remembered, and the lock is free
  json.get(last_run(b, "waits"), "status") |> should.equal(JStr("ran"))
  now(b, "waits").0 |> should.equal("ran")
}

type Charlist

@external(erlang, "lyn_temp_ffi", "folder")
fn new_folder(kind: Charlist) -> Result(Charlist, String)

@external(erlang, "lyn_temp_ffi", "sweep")
fn sweep_older(seconds: Int) -> Nil

@external(erlang, "lyn_test_ffi", "ended_pid")
fn ended_pid() -> String

@external(erlang, "unicode", "characters_to_binary")
fn text_of(path: Charlist) -> String

@external(erlang, "unicode", "characters_to_list")
fn charlist(text: String) -> Charlist

/// The program that starts others for this one
@external(erlang, "lyn_test_ffi", "helper_pid")
fn helper_pid() -> String

@external(erlang, "lyn_test_ffi", "make_old")
fn make_old(path: String) -> Nil

@external(erlang, "lyn_test_ffi", "own_vm")
fn own_vm() -> String

fn in_tmpdir(dir: String, body: fn() -> Nil) -> Nil {
  let before = ffi.env_get("TMPDIR")
  ffi.env_set("TMPDIR", dir)
  use <- bench.after_all(fn() {
    case before {
      Ok(old) -> ffi.env_set("TMPDIR", old)
      Error(_) -> ffi.env_unset("TMPDIR")
    }
  })
  body()
}

/// A server that is killed leaves the folder of a task that it was running, or of a demo.
/// Whoever starts next removes it.
pub fn folders_of_a_killed_server_go_test() {
  use b <- with_tasks([])
  let base = b.dir <> "/temporary"
  ffi.mkdir_p(base) |> should.be_ok
  use <- in_tmpdir(base)
  let hex = string.repeat("ab", 12)
  let folder = fn(kind, pid, server) {
    let dir =
      base <> "/lyn-" <> kind <> "-" <> pid <> "-" <> server <> "-" <> hex
    ffi.mkdir_p(dir) |> should.be_ok
    ffi.write_file_utf8(dir <> "/run.json", "{}") |> should.be_ok
    dir
  }
  let gone = ended_pid()
  let dead = [
    folder("run-now", gone, "00000000"),
    folder("demo", gone, "00000001"),
    // (as in a container, where every server has the same number)
    folder("run-now", own_vm(), "00000000"),
  ]
  chmod(result.unwrap(list.last(dead), ""), 0o500)
  let kept = [
    // another program that runs
    folder("run-now", helper_pid(), "00000000"),
    // not of Lyn
    folder("other", gone, "00000000"),
    folder("run-now", "x" <> gone, "00000000"),
  ]
  let own = text_of(should.be_ok(new_folder(charlist("run-now"))))
  // A program that was just started may still have to read its own
  sweep_older(60)
  list.each(dead, fn(dir) { ffi.is_dir(dir) |> should.be_true })
  sweep_older(-1)
  list.each(dead, fn(dir) {
    #(dir, ffi.is_dir(dir)) |> should.equal(#(dir, False))
  })
  list.each([own, ..kept], fn(dir) {
    #(dir, ffi.is_dir(dir)) |> should.equal(#(dir, True))
  })
  // A run leaves nothing, and removes what is old
  let old = folder("run-now", gone, "00000000")
  make_old(old)
  let count = fn() { list.length(result.unwrap(ffi.list_dir(base), [])) }
  let before = count()
  now(b, "works") |> should.equal(#("ran", ""))
  count() |> should.equal(before - 1)
  // The same when a server starts
  make_old(folder("run-now", gone, "00000000"))
  let assert Ok(server) = app.serve(b.app, "127.0.0.1", 0)
  server.stop(server)
  count() |> should.equal(before - 1)
}

/// A server in another container may have the same folder for temporary files, and this
/// one's process number: the folder of a run stays young until the run is over.
pub fn the_folder_of_a_long_run_stays_test() {
  use b <- with_tasks([])
  let base = b.dir <> "/temporary"
  ffi.mkdir_p(base) |> should.be_ok
  use <- in_tmpdir(base)
  folders_in_use_every(50)
  use <- bench.after_all(fn() { folders_in_use_every(20_000) })
  let #(status, _, _) = run_for(b.dir, "waits", 0)
  status |> should.equal("running")
  wait_until(fn() { ffi.is_file(b.dir <> "/waits.txt") })
  let assert Ok([folder]) = ffi.list_dir(base)
  let dir = base <> "/" <> folder
  let now = ffi.now_sec()
  make_old(dir)
  wait_until(fn() { ffi.file_mtime(dir) >= now - 5 })
  // (not because the task has ended)
  ffi.read_file_utf8(b.dir <> "/waits.txt") |> should.equal(Ok("began\n"))
  bench.write(b.dir, [#("go", "")])
  wait_until(fn() { ffi.list_dir(base) == Ok([]) })
}

/// Without a folder for temporary files a run fails with the reason, and the task isn't
/// taken for running afterwards.
pub fn a_run_without_a_temporary_folder_test() {
  use b <- with_tasks([])
  {
    use <- in_tmpdir(b.dir <> "/not there")
    list.each([1, 2], fn(_) {
      now(b, "works")
      |> should.equal(#(
        "failed",
        "The folder for temporary files can't be written: no such file or directory",
      ))
    })
  }
  now(b, "works") |> should.equal(#("ran", ""))
}

fn wait_until(done: fn() -> Bool) -> Nil {
  case done() {
    True -> Nil
    False -> {
      ffi.sleep_ms(50)
      wait_until(done)
    }
  }
}

@external(erlang, "lyn_test_ffi", "folders_in_use_every")
fn folders_in_use_every(milliseconds: Int) -> Nil

@external(erlang, "lyn_run_now_ffi", "run")
fn run_for(root: String, task: String, wait_ms: Int) -> #(String, a, String)

fn run_when_free(root: String, task: String) -> #(String, a, String) {
  case run_for(root, task, 20_000) {
    #("skipped", _, _) -> {
      ffi.sleep_ms(20)
      run_when_free(root, task)
    }
    ran -> ran
  }
}

/// An app that needs longer to start than anybody waits: its task runs, once.
pub fn an_app_that_starts_slowly_test() {
  use b <- with_tasks([])
  ffi.write_file_utf8(b.dir <> "/slow-start", "") |> should.be_ok
  run_for(b.dir, "works", 300).0 |> should.equal("running")
  // (its place is taken from the beginning)
  run_for(b.dir, "works", 300).0 |> should.equal("skipped")
  wait_until(fn() { json.get(last_run(b, "works"), "status") == JStr("ran") })
  tasks_app.times(b.dir, "works.txt", "development") |> should.equal(1)
  ffi.delete_file(b.dir <> "/slow-start") |> should.be_ok

  ffi.write_file_utf8(b.dir <> "/no-tasks", "") |> should.be_ok
  // (the program of the one before is gone a moment after its task)
  let #(status, _, why) = run_when_free(b.dir, "works")
  status |> should.equal("failed")
  bench.contains(why, "register it in the module")
  ffi.write_file_utf8(b.dir <> "/no-start", "") |> should.be_ok
  let #(status, _, why) = run_for(b.dir, "works", 20_000)
  status |> should.equal("failed")
  bench.contains(why, "The app doesn't start")
  bench.contains(why, "password=••••••••")
  tasks_app.times(b.dir, "works.txt", "development") |> should.equal(1)
}

/// What the other Erlang does, here: with a lock that another program holds.
pub fn another_servers_run_test() {
  use b <- with_tasks([])
  outcome(b.dir, "works") |> should.equal("ran")
  let assert Ok(free) = once(activity.dir(app.config(b.app)), "works")
  outcome(b.dir, "works") |> should.equal("skipped")
  free()
  outcome(b.dir, "works") |> should.equal("ran")
  outcome(b.dir, "fails") |> should.equal("failed")
  outcome(b.dir, "nobody") |> should.equal("failed")
}

/// Another program has the list for a moment, as on a busy computer.
pub fn the_end_of_a_run_waits_for_the_list_test() {
  use b <- with_tasks([])
  outcome(b.dir, "works") |> should.equal("ran")
  json.get(last_run(b, "works"), "status") |> should.equal(JStr("ran"))
  let run = activity.run_started("works")
  hold_for(activity.dir(app.config(b.app)) <> "/schedule.lock", 200)
  activity.run_ended(run, False, Some(1.0), "it waited", ["works"])
  json.get(last_run(b, "works"), "error") |> should.equal(JStr("it waited"))
}

@external(erlang, "lyn_test_ffi", "hold_for")
fn hold_for(file: String, ms: Int) -> Nil

@external(erlang, "lyn_test_ffi", "outcome")
fn outcome(root: String, task: String) -> String

@external(erlang, "lyn_activity_ffi", "once")
fn once(dir: String, task: String) -> Result(fn() -> Nil, Nil)

// --- Mail ---

fn messages(b: Bench) -> List(JVal) {
  json.get_arr(read(b, "mail"), "messages")
}

pub fn a_mail_is_kept_test() {
  use b <- keeping([], fn(_) { Nil })
  messages(b) |> should.equal([])
  batteries.mail_default_from("shop@example.com", "Shop é") |> should.be_ok
  batteries.mail_send(
    "Bo <bo@example.com>",
    "Grüße <b>",
    "Hi password=x\n<script>",
  )
  |> should.be_ok
  let assert [m] = messages(b)
  json.get(m, "to") |> should.equal(JArr([JStr("Bo <bo@example.com>")]))
  json.get(m, "recipients") |> should.equal(JInt(1))
  json.get(m, "subject") |> should.equal(JStr("Grüße <b>"))
  json.get(m, "transport") |> should.equal(JStr("memory"))
  json.get(m, "status") |> should.equal(JStr("logged"))
  json.get(m, "error") |> should.equal(JNull)
  let id = json.get_str(m, "id", "")
  let whole = read(b, "mail/message?id=" <> id)
  json.get(whole, "from") |> should.equal(JStr("Shop é <shop@example.com>"))
  json.get(whole, "text") |> should.equal(JStr("Hi password=x\n<script>"))
  json.get(whole, "html") |> should.equal(JNull)
  json.get(whole, "cut") |> should.equal(JBool(False))
  let names =
    json.get_arr(whole, "headers") |> list.map(json.get_str(_, "name", ""))
  names
  |> should.equal([
    "Date", "Message-ID", "MIME-Version", "Content-Type",
    "Content-Transfer-Encoding",
  ])

  // Written down, and to a server that isn't there
  let log = b.dir <> "/mail.log"
  batteries.mail_use_log(log)
  batteries.mail_send("a@example.com", "In a file", "") |> should.be_ok
  let assert [m, ..] = messages(b)
  json.get(m, "transport") |> should.equal(JStr("log"))
  json.get(read(b, "mail/message?id=" <> json.get_str(m, "id", "")), "text")
  |> should.equal(JNull)
  batteries.mail_use_smtp(batteries.Smtp("127.0.0.1", 1, "none", "", "", ""))
  batteries.mail_send("a@example.com", "Lost", "x") |> should.be_error
  let assert [m, ..] = messages(b)
  json.get(m, "transport") |> should.equal(JStr("smtp"))
  json.get(m, "status") |> should.equal(JStr("failed"))
  json.get_str(m, "error", "") |> should.not_equal("")

  // None of these was handed over
  batteries.mail_send("a@example.com\nBcc: b@example.com", "x", "x")
  |> should.be_error
  batteries.mail_fake()
  batteries.mail_send("a@example.com", "x", "x") |> should.be_ok
  list.length(messages(b)) |> should.equal(3)

  // The id is one of the list's, never a file's name
  let ask = fn(id) { bench.studio(b, "mail/message?id=" <> id, JNull) }
  refused(ask(""), 400, "An id is required")
  list.each(
    ["../../.env", "..%2Fon", id <> ".json", "mail/" <> id, "*", "%00"],
    fn(id) { refused(ask(id), 404, "This mail is no longer kept") },
  )

  // Only this user can read them, and an empty list is only Studio's
  let studio = b.dir <> "/.lyn-cache/studio"
  ffi.file_mode(studio) |> should.equal(Ok(0o700))
  ffi.file_mode(studio <> "/mail") |> should.equal(Ok(0o700))
  ffi.file_mode(studio <> "/on.json") |> should.equal(Ok(0o600))
  ffi.file_mode(studio <> "/mail/" <> id <> ".json") |> should.equal(Ok(0o600))
  post(b, "mail/clear", []).0 |> should.equal(200)
  messages(b) |> should.equal([])
  ffi.list_dir(studio <> "/mail") |> should.equal(Ok([]))
  ffi.is_file(log) |> should.be_true
}

/// A queue's worker sends most mail: each try is one.
pub fn a_job_that_sends_mail_test() {
  use b <- keeping([], memory)
  batteries.mail_use_smtp(batteries.Smtp("127.0.0.1", 1, "none", "", "", ""))
  batteries.mail_queue("a@example.com", "Later", "x") |> should.be_ok
  messages(b) |> should.equal([])
  batteries.queue_work("mail", 0) |> should.equal(1)
  sql("UPDATE _lyn_jobs SET available_at = 0")
  batteries.queue_work("mail", 0) |> should.equal(1)
  list.map(messages(b), json.get_str(_, "status", ""))
  |> should.equal(["failed", "failed"])
}

pub fn many_and_large_mails_test() {
  use b <- keeping([], fn(_) { Nil })
  list.each(list.repeat(Nil, 60), fn(_) {
    batteries.mail_send("a@example.com", "one of many", "x")
  })
  list.length(messages(b)) |> should.equal(50)
  // 300 KiB: the start of it, and the page says so
  batteries.mail_send(
    "a@example.com",
    "long " <> string.repeat("s", 2000),
    string.repeat("é", 150 * 1024),
  )
  |> should.be_ok
  let assert [m, ..] = messages(b)
  string.length(json.get_str(m, "subject", "")) |> should.equal(1001)
  let whole = read(b, "mail/message?id=" <> json.get_str(m, "id", ""))
  json.get(whole, "cut") |> should.equal(JBool(True))
  let text = json.get_str(whole, "text", "")
  string.ends_with(text, "é…") |> should.be_true
  { ffi.bin_size(<<text:utf8>>) <= 256 * 1024 + 3 } |> should.be_true
  // 12 MB that are no text: sent, and kept in part
  let answer =
    batteries.mail_send("a@example.com", "bytes", bytes(255, 12_000_000))
  answer |> result.is_ok |> should.be_true
  let assert [m, ..] = messages(b)
  json.get(m, "subject") |> should.equal(JStr("bytes"))
  // 8 MiB in all: the oldest go first
  list.each(list.repeat(Nil, 40), fn(_) {
    batteries.mail_send("a@example.com", "big", string.repeat("x", 300_000))
  })
  let left = list.length(messages(b))
  { left >= 30 && left <= 32 } |> should.be_true
}

/// Where nothing may be kept, nothing is; the mail goes out all the same.
pub fn nothing_is_kept_test() {
  let file = fn(b: Bench) { b.dir <> "/.lyn-cache/studio/on.json" }
  let folder = fn(b: Bench) { b.dir <> "/.lyn-cache/studio/mail" }
  let send = fn() {
    batteries.mail_send("a@example.com", "s", "x") |> should.be_ok
    Nil
  }
  let kept = fn(b: Bench) {
    result.unwrap(ffi.list_dir(folder(b)), []) |> list.length
  }
  // A test run
  {
    use b <- with([], fn(_) { Nil })
    activity.start(app.config(b.app))
    send()
    ffi.is_dir(b.dir <> "/.lyn-cache/studio") |> should.be_false
  }
  // Production, also with a folder from development
  {
    use b <- keeping([], fn(_) { Nil })
    send()
    kept(b) |> should.equal(1)
    env.set_var("APP_ENV", "production")
    batteries.mail_use_log(b.dir <> "/mail.log")
    send()
    kept(b) |> should.equal(1)
    activity.keep_in(app.config(b.app))
    env.set_var("APP_ENV", "development")
    send()
    kept(b) |> should.equal(1)
  }
  // Nobody turned it on; another computer did; its time is over
  use b <- keeping([], fn(_) { Nil })
  send()
  let machine = fn(name, until) {
    ffi.write_file_utf8(
      file(b),
      json.encode(JObj([#("machine", JStr(name)), #("until", JInt(until))])),
    )
    |> should.be_ok
  }
  let assert Ok(on) = ffi.read_file_utf8(file(b)) |> result.try(json.parse)
  let here = json.get_str(on, "machine", "")
  { json.get_int(on, "until", 0) - ffi.now_sec() > 86_000 } |> should.be_true
  machine("elsewhere", ffi.now_sec() + 1000)
  send()
  kept(b) |> should.equal(1)
  ffi.write_file_utf8(file(b), "{\"machine\"") |> should.be_ok
  send()
  kept(b) |> should.equal(1)
  ffi.delete_file(file(b)) |> should.be_ok
  send()
  kept(b) |> should.equal(1)
  machine(here, ffi.now_sec() - 1)
  send()
  kept(b) |> should.equal(0)
  // The next request to Studio puts it right
  read(b, "mail")
  send()
  kept(b) |> should.equal(1)
  // A folder that can't be written to
  chmod(folder(b), 0o500)
  chmod(b.dir <> "/.lyn-cache/studio", 0o500)
  send()
  // (it is this user's folder, so its mode is put right)
  { kept(b) >= 1 } |> should.be_true
}

/// A file instead of the folder: the app doesn't notice.
pub fn a_folder_that_cannot_be_made_test() {
  use b <- with([#(".lyn-cache/studio", "a file")], fn(_) { Nil })
  activity.for_test(True)
  activity.start(app.config(b.app))
  batteries.mail_send("a@example.com", "s", "x") |> should.be_ok
  batteries.schedule_call("t", "* * * * *", "", fn() { Nil })
  batteries.schedule_run_due() |> should.equal(["t"])
  messages(b) |> should.equal([])
  read(b, "schedules")
  post(b, "mail/clear", []).0 |> should.equal(200)
}

/// Old ones go when the list is read; a file that isn't a mail is passed over.
pub fn old_and_odd_files_test() {
  use b <- keeping([], fn(_) { Nil })
  batteries.mail_send("a@example.com", "s", "x") |> should.be_ok
  let folder = b.dir <> "/.lyn-cache/studio/mail/"
  let assert Ok([name]) = ffi.list_dir(folder)
  let assert Ok(text) = ffi.read_file_utf8(folder <> name)
  let old = int.to_string({ ffi.now_sec() - 86_500 } * 1_000_000)
  let next = int.to_string({ ffi.now_sec() - 60 } * 1_000_000)
  let put = fn(name, text) {
    ffi.write_file_utf8(folder <> name <> ".json", text) |> should.be_ok
  }
  put(old <> "-00000000", text)
  put(next <> "-00000001", "{\"sentAt\": 1}")
  put(next <> "-00000002", "not JSON")
  put(next <> "-00000003", "[1, 2]")
  put(
    next <> "-00000004",
    string.replace(text, "\"to\":[\"a@example.com\"]", "\"to\":[5]"),
  )
  list.length(messages(b)) |> should.equal(1)
  ffi.is_file(folder <> old <> "-00000000.json") |> should.be_false
  // A file with another name isn't Lyn's: it stays, however old it is
  let others = ["1-report.json", "a.json", "notes.tmp", old <> "-x.json"]
  list.each(others, fn(name) {
    ffi.write_file_utf8(folder <> name, text) |> should.be_ok
    make_old(folder <> name)
  })
  messages(b)
  post(b, "mail/clear", []).0 |> should.equal(200)
  ffi.list_dir(folder)
  |> result.map(list.sort(_, string.compare))
  |> should.equal(Ok(list.sort(others, string.compare)))
}

pub fn no_mail_in_production_test() {
  use b <- with([], fn(b) { app.guard_studio(b.app, fn(_) { True }, True) })
  env.set_var("APP_ENV", "production")
  list.each(["mail", "mail/message?id=1"], fn(a) {
    refused(bench.studio(b, a, JNull), 404, "Unknown studio endpoint")
  })
  refused(post(b, "mail/clear", []), 404, "Unknown studio endpoint")
  let o = read(b, "overview")
  list.contains(json.get_arr(o, "features"), JStr("activity.mail"))
  |> should.be_false
  list.contains(json.get_arr(o, "features"), JStr("activity.live"))
  |> should.be_true
  ffi.is_dir(b.dir <> "/.lyn-cache/studio") |> should.be_false
}

// --- Reading makes nothing ---

/// The names of the tables, and every setting of the file that looking could change.
fn schema() -> String {
  let assert Ok(rows) = db.query("SELECT name, sql FROM sqlite_master", [])
  json.encode(JArr(rows))
  <> int.to_string(db.scalar_int("PRAGMA schema_version", [], -1))
}

pub fn reads_make_no_tables_test() {
  use b <- with([], fn(b) {
    app.enable_admin(b.app, "")
    memory(b)
  })
  batteries.live_channel("news", fn(_, _) { True })
  let before = schema()
  list.each(
    [
      "overview", "routes", "graph", "services", "middlewares", "impersonation",
      "db/tables", "migrations", "queue", "live", "schedules", "mail", "cache",
      "profiler", "ui/catalog", "diagnostics",
    ],
    fn(a) { read(b, a) },
  )
  list.each(["schema", "rbac", "docs"], fn(a) {
    #(a, bench.admin(b, a, JNull).0) |> should.equal(#(a, 200))
  })
  bench.admin(b, "rbac/inspect?userId=1", JNull)
  schema() |> should.equal(before)
}

/// Components can be added while the database can't be read: its tables are only suggestions.
pub fn the_ui_kit_without_a_database_test() {
  use b <- with([], fn(b) {
    ffi.write_file_utf8(b.dir <> "/no.db", string.repeat("no database ", 100))
    |> should.be_ok
    db.set_default("sqlite:" <> b.dir <> "/no.db")
  })
  bench.studio(b, "db/tables", JNull).0 |> should.equal(500)
  let kit = read(b, "ui/catalog")
  json.get_arr(kit, "tables") |> should.equal([])
  { json.get_arr(kit, "catalog") != [] } |> should.be_true
}

/// The settings of the project say where the cache is.
pub fn the_folder_test() {
  let cfg = config.load("/p")
  activity.dir(cfg) |> should.equal("/p/.lyn-cache/studio")
  activity.dir(config.ProjectConfig(..cfg, cache_dir: "/var/c"))
  |> should.equal("/var/c/studio")
}
