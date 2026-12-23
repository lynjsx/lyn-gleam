//// Messages that Studio and the Admin Console show or keep don't hold a secret.

import bench
import gleam/bit_array
import gleam/list
import gleam/string
import gleeunit/should
import lyn/env
import lyn/ffi
import lyn/json.{JObj, JStr}
import lyn/mask
import lyn/redact

fn same(text: String) {
  mask.message(text) |> should.equal(text)
}

pub fn addresses_test() {
  bench.clean()
  let dots = mask.dots
  [
    #("redis://app:S3cr/et@1@host", "redis://" <> dots <> "@host"),
    #(
      "Can't reach redis://app:S3cr/et@1@host:6379/0 (timeout)",
      "Can't reach redis://" <> dots <> "@host:6379/0 (timeout)",
    ),
    #("smtp://user@mail.example", "smtp://" <> dots <> "@mail.example"),
    #("app:S3cr/et@1@host", dots <> "@host"),
    #("(app:S3cr/et@1@host)", "(" <> dots <> "@host)"),
    #("{\"url\":\"app:s3cret@host\"}", "{\"url\":\"" <> dots <> "@host\"}"),
    #("a:b@one,redis://c:d@two", dots <> "@two"),
    #("password=abc; user=x", "password=" <> dots <> "; user=x"),
    #("PWD='a b' next", "PWD=" <> dots <> " next"),
    #("passwd=a&b=1", "passwd=" <> dots <> "&b=1"),
    #("{password: \"x\"}", "{password: " <> dots <> "}"),
  ]
  |> list.each(fn(c) { mask.message(c.0) |> should.equal(c.1) })
  list.each(
    [
      "ann@x.example", "to: Ann <ann@x.example>",
      "{\"id\":7,\"to\":\"ann@x.example\"}", "no such table: notes",
      "http://127.0.0.1:8080/a?b=c", "a::b@c", "password is wrong", "x:@y",
      "{\"a\":{\"b\":true,\"c\":\"ann@x.example\"}}", "", "at 12:30",
    ],
    same,
  )
}

/// An address in the query of another keeps its secret too, however often it is encoded.
pub fn an_address_in_an_address_test() {
  bench.clean()
  let dots = mask.dots
  let everywhere = fn(text, masked) {
    #(text, mask.message("Can't open " <> text <> " now"))
    |> should.equal(#(text, "Can't open " <> masked <> " now"))
    #(text, redact.text(text, [])) |> should.equal(#(text, masked))
    let of = fn(v) { JObj([#("Referer", JStr(v))]) }
    #(text, redact.headers([#("Referer", text)], []))
    |> should.equal(#(text, of(masked)))
  }
  everywhere("/a?reset%5Ftoken=ab&b=2", "/a?reset%5Ftoken=" <> dots <> "&b=2")
  // Encoded more often than it is read: nobody knows what it says
  everywhere(
    "/login?next=%25252525252Fx%25252525253Ftoken%25252525253Dabc123&b=2",
    "/login?next=" <> dots <> "&b=2",
  )
  list.each(
    [
      "/x?token=abc123", "%2Fx%3Ftoken%3Dabc123",
      "%252Fx%253Fa%253D1%2526token%253Dabc123",
      "%25252Fx%25253Ftoken%25253Dabc123",
      "%2525252Fx%2525253Ftoken%2525253Dabc123", "/x?a=1%26token=abc123",
      "/y%3Fnext%3D%2Fx%253Fapi_key%253Dabc123",
    ],
    fn(next) {
      everywhere(
        "/login?next=" <> next <> "&b=2",
        "/login?next=" <> dots <> "&b=2",
      )
      // A form's field, and what else repeats it
      let field = JObj([#("next", JStr(string.replace(next, "=", "%3D")))])
      let shown = json.encode(redact.value(field, []))
      #(next, string.contains(shown, "abc123"))
      |> should.equal(#(next, False))
      redact.forget("found abc123", redact.secrets("", field))
      |> should.equal("found " <> dots)
    },
  )
  list.each(
    [
      "/x?page=2", "%2Fx%3Fpage%3D2", "100%25", "a%", "%2Ftoken%3Dabc",
      "/x?token=", "/x#token=abc",
    ],
    fn(next) {
      let text = "/login?next=" <> next <> "&b=2"
      everywhere(text, text)
      let field = JObj([#("next", JStr(next))])
      redact.value(field, []) |> should.equal(field)
    },
  )
  redact.value(JStr("/reset?token=abc123&x=1"), [])
  |> should.equal(JStr("/reset?token=" <> dots <> "&x=1"))
}

pub fn the_settings_that_are_secret_test() {
  bench.clean()
  let dir =
    bench.folder("mask", [
      #(
        ".env",
        "SOME_TOKEN=tok-123456\nPUBLIC_NAME=tok-public\nTINY_SECRET=abc\nPWD=/somewhere\nSSH_AUTH_SOCK=/tmp/agent.1\n",
      ),
    ])
  env.load(dir <> "/.env") |> should.be_ok
  env.set_var("STORE_KEY", dir)
  env.set_var("APP_KEY", "a-key/of+the app")
  mask.message(
    "x tok-123456 tok-public abc /somewhere /tmp/agent.1 a-key%2Fof%2Bthe%20app",
  )
  |> should.equal(
    "x " <> mask.dots <> " tok-public abc /somewhere /tmp/agent.1 " <> mask.dots,
  )
  // (the path of a folder that is there is in every message that names a file)
  same("Can't write " <> dir <> "/x")
  bench.clean()
  ffi.rm_rf(dir)
}

pub fn only_the_start_of_a_message_test() {
  bench.clean()
  let long = mask.message(string.repeat("é", 5000))
  long |> should.equal(string.repeat("é", 1000) <> "…")
  mask.start("ééé", 5) |> should.equal(#("éé…", True))
  mask.start("ééé", 6) |> should.equal(#("ééé", False))
  // (the password goes before the cut)
  let text = string.repeat("a", 990) <> " redis://app:s3cret-pass@host"
  string.contains(mask.message(text), "s3cret") |> should.be_false
}

/// Megabytes of bytes that aren't UTF-8, or of what looks like addresses, in no time.
pub fn large_texts_take_no_time_test() {
  bench.clean()
  let bad: String =
    ffi.unsafe_coerce(ffi.bin_concat(list.repeat(<<255>>, 2_000_000)))
  let start = ffi.now_ms()
  mask.message(bad) |> string.length |> should.equal(1001)
  mask.utf8(bad)
  |> bit_array.from_string
  |> bit_array.byte_size
  |> should.equal(6_000_000)
  list.each(["a:@", "://", "x:", "\"password\":", "@", "password="], fn(part) {
    mask.message(string.repeat(part, 100_000))
  })
  { ffi.now_ms() - start < 8000 } |> should.be_true
}

@external(erlang, "lyn_test_ffi", "failing")
fn failing(how: String) -> a

/// What failed is told, without the arguments of the call.
pub fn a_failure_does_not_hold_its_arguments_test() {
  bench.clean()
  list.each(
    ["function_clause", "undef", "badarg", "noproc", "exit", "throw"],
    fn(how) {
      let assert Error(text) = ffi.attempt(fn() { failing(how) })
      string.contains(text, "s3cret-argument") |> should.be_false
      { string.length(text) > 6 } |> should.be_true
    },
  )
  let assert Error(text) = ffi.attempt(fn() { panic as "in words" })
  text |> should.equal("in words")
}
