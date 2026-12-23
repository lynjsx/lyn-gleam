//// The numbers of live events: they never start over while pages are open, and a page misses no change.

import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/app
import lyn/batteries
import lyn/db
import lyn/ffi
import lyn/http
import lyn/json.{type JVal, JInt, JNull, JStr}
import lyn/ssr
import lyn/testing

fn database(run: fn() -> a) -> a {
  let file = ffi.cwd() <> "/build/live-" <> ffi.random_hex(4) <> ".sqlite"
  let assert Ok(_) = db.connect("sqlite:" <> file)
  ffi.ensure(run, fn() {
    db.disconnect()
    list.each(["", "-wal", "-shm"], fn(x) { ffi.rm_rf(file <> x) })
  })
}

fn ask(since: Int) -> #(Int, List(JVal)) {
  let res =
    batteries.live_handle(http.new_request(
      "GET",
      "/_lyn/live?channels=news,other&since=" <> int.to_string(since),
      [],
      <<>>,
      "127.0.0.1",
    ))
  let assert Ok(v) = json.parse(http.response_body_text(res))
  #(json.get_int(v, "cursor", 0), json.as_list(json.get(v, "events")))
}

fn fresh() -> Nil {
  batteries.live_reset()
  batteries.live_channel("news", fn(_, _) { True })
  batteries.live_channel("other", fn(_, _) { True })
}

fn send(n: Int) -> Int {
  batteries.live_publish("news", "n", JInt(n))
}

fn has(events: List(JVal), n: Int) -> Bool {
  list.any(events, fn(e) { json.get(e, "payload") == JInt(n) })
}

/// A page stays open while the server starts anew, or gets a new database.
pub fn numbers_never_start_over_test() {
  let old = fn() {
    fresh()
    list.each([1, 2, 3, 4, 5], send)
    ask(0).0
  }
  let new = fn(old) {
    // (another millisecond, as after any restart)
    wait_past(old)
    fresh()
    let id = send(6)
    let #(cursor, events) = ask(old)
    has(events, 6) |> should.be_true
    { cursor > old && cursor == id } |> should.be_true
    // and each is higher than the one before, within one millisecond too
    let ids = list.map(list.repeat(7, 50), send)
    list.unique([id, ..ids])
    |> list.sort(int.compare)
    |> should.equal([id, ..ids])
    ask(cursor).1 |> list.length |> should.equal(50)
  }
  new(old())
  let last = database(old)
  use <- database
  new(last)
}

/// In memory, a page from before a restart may have missed any change: it is told so, once.
pub fn a_page_from_before_a_restart_test() {
  fresh()
  let old = send(1)
  // (another millisecond, as after any restart)
  wait_past(old)
  fresh()
  let #(cursor, events) = ask(old)
  list.map(events, fn(e) { #(json.get(e, "channel"), json.get(e, "payload")) })
  |> should.equal([#(JStr("news"), JNull), #(JStr("other"), JNull)])
  { cursor > old } |> should.be_true
  ask(cursor) |> should.equal(#(cursor, []))
  // nor does one that is too far behind for what is kept
  send(2)
  list.each(list.repeat(3, 1000), send)
  let #(_, events) = ask(cursor)
  list.length(events) |> should.equal(1002)
  json.get(list.last(events) |> or_null, "payload") |> should.equal(JInt(3))
  let assert [first, ..] = events
  json.get(first, "payload") |> should.equal(JNull)
}

fn or_null(r: Result(JVal, a)) -> JVal {
  case r {
    Ok(v) -> v
    Error(_) -> JNull
  }
}

fn wait_past(ms: Int) -> Nil {
  case ffi.now_ms() > ms {
    True -> Nil
    False -> wait_past(ms)
  }
}

/// Events that can't be read now are given later.
pub fn a_database_that_cannot_be_read_skips_nothing_test() {
  use <- database
  fresh()
  let seen = send(1)
  send(2)
  let assert Ok(_) =
    db.execute(
      "ALTER TABLE _lyn_live_events RENAME COLUMN channel TO hidden",
      [],
    )
  ask(seen) |> should.equal(#(seen, []))
  let assert Ok(_) =
    db.execute(
      "ALTER TABLE _lyn_live_events RENAME COLUMN hidden TO channel",
      [],
    )
  let #(cursor, events) = ask(seen)
  #(cursor > seen, has(events, 2)) |> should.equal(#(True, True))
}

fn pages(run: fn(testing.TestClient) -> a) -> a {
  let dir = ffi.cwd() <> "/build/live-" <> ffi.random_hex(4)
  let shown =
    "\n/// @Server\npub fn live_test_value() { return call(\"live_test_value\") }\n"
  [
    #("lyn.json", "{\"sources\":[\"ui\"]}"),
    #(
      "ui/pages/own.lyngl",
      "pub fn Own() {\n  let v = live(\"news\", call(\"live_test_value\"), \"live_test_value\")\n  return <p>{v}</p>\n}\n"
        <> shown,
    ),
    #(
      "ui/inner.lyngl",
      "module inner\n\npub fn Inner(first: Any) {\n  let v = live(\"news\", first, \"live_test_value\")\n  return <p>{v}</p>\n}\n\npub fn Middle(first: Any) { return <div><Inner first={first} /></div> }\n",
    ),
    #(
      "ui/pages/passed.lyngl",
      "import inner.{Middle}\n\npub fn Passed() {\n  let v = call(\"live_test_value\")\n  return <main><Middle first={v} /></main>\n}\n",
    ),
    #("ui/pages/none.lyngl", "pub fn None() { return <p>none</p> }\n"),
  ]
  |> list.each(fn(f) {
    ffi.write_file_utf8(dir <> "/" <> f.0, f.1) |> should.be_ok
  })
  ffi.ensure(
    fn() {
      let id = app.create(dir)
      app.boot(id) |> should.equal(Ok(Nil))
      run(testing.client(id))
    },
    fn() { ffi.rm_rf(dir) },
  )
}

/// A change right after a page read its value: the page asks for events from before it, whoever read the value.
pub fn a_change_while_the_page_is_made_test() {
  let check = fn() {
    fresh()
    let before = send(1)
    ffi.kv_put("live_test:sent", 0)
    // (what is read, then a change by somebody else)
    ssr.register_fn("live_test_value", fn(_) {
      ffi.kv_put("live_test:sent", send(2))
      JInt(1)
    })
    use tc <- pages
    list.each(["/own", "/passed"], fn(path) {
      let res = testing.get(tc, path)
      res.status |> should.equal(200)
      let assert Ok(#(_, rest)) =
        string.split_once(testing.body_str(res), "\"cursor\":")
      let assert Ok(#(digits, _)) = string.split_once(rest, "}")
      let assert Ok(cursor) = int.parse(digits)
      let sent: Int = case ffi.kv_get("live_test:sent") {
        Ok(v) -> ffi.unsafe_coerce(v)
        Error(_) -> 0
      }
      #(path, cursor >= before, cursor < sent)
      |> should.equal(#(path, True, True))
      has(ask(cursor).1, 2) |> should.be_true
    })
  }
  check()
  use <- database
  check()
  // a page without live values doesn't ask
  use tc <- pages
  db.start_query_capture()
  testing.get(tc, "/none").status |> should.equal(200)
  list.filter(db.captured_queries(), fn(q) { string.contains(q.sql, "live") })
  |> should.equal([])
}

/// A browser's EventSource comes again with the address it began with, and names its last
/// event in a header. Whoever missed very much gets it in parts.
pub fn a_stream_goes_on_after_its_last_event_test() {
  use <- database
  fresh()
  let first = send(1)
  let assert Ok(_) =
    db.execute(
      "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000) INSERT INTO _lyn_live_events (id, channel, event, payload, created_at) SELECT ? + i, 'news', 'n', i, ? FROM n",
      [JInt(first), JInt(ffi.now_sec())],
    )
  let stream = fn(headers) {
    let text =
      batteries.live_handle(http.new_request(
        "GET",
        "/_lyn/live?channels=news&since=0",
        [#("accept", "text/event-stream"), ..headers],
        <<>>,
        "127.0.0.1",
      ))
      |> http.response_body_text
    string.split(text, "\n")
    |> list.filter_map(fn(line) {
      case line {
        "id: " <> id -> int.parse(id)
        _ -> Error(Nil)
      }
    })
  }
  let last = fn(id) { [#("last-event-id", id)] }
  let part = stream([])
  #(list.length(part), list.first(part)) |> should.equal(#(100, Ok(first)))
  let assert Ok(end) = list.last(part)
  stream(last(int.to_string(end))) |> list.first |> should.equal(Ok(end + 1))
  stream(last(int.to_string(first + 100_000))) |> should.equal([])
  stream(last("no number")) |> should.equal(part)
}
