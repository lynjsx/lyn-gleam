//// The HTTP server over a real socket: binary bodies, framing, limits.

import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/ffi
import lyn/http
import lyn/server

@external(erlang, "lyn_test_ffi", "raw")
fn raw(port: Int, bytes: BitArray) -> BitArray

@external(erlang, "lyn_test_ffi", "raw_parts")
fn raw_parts(port: Int, parts: List(BitArray), wait_ms: Int) -> BitArray

@external(erlang, "lyn_test_ffi", "silent_connections")
fn silent_connections(port: Int, n: Int) -> Dynamic

@external(erlang, "lyn_test_ffi", "close_all")
fn close_all(socks: Dynamic) -> Nil

@external(erlang, "lyn_beam_ffi", "sha256_hex")
fn sha(data: BitArray) -> String

fn with_server(run: fn(Int) -> a) -> a {
  let assert Ok(handle) =
    server.start("127.0.0.1", 0, fn(req) {
      http.response_text(
        req.method
          <> " "
          <> req.path
          <> " body="
          <> int.to_string(ffi.bin_size(req.body))
          <> " sha="
          <> sha(req.body)
          <> list.fold(req.files, "", fn(acc, f) {
          acc <> " file=" <> f.filename <> ":" <> sha(f.data)
        }),
        200,
      )
    })
  ffi.ensure(fn() { run(handle.port) }, fn() { server.stop(handle) })
}

fn text(out: BitArray) -> String {
  let assert Ok(s) = ffi.utf8_from_bin(out)
  s
}

fn post(headers: String, body: BitArray) -> BitArray {
  ffi.bin_concat([
    ffi.bin_from_utf8("POST /up HTTP/1.1\r\nHost: x\r\n" <> headers <> "\r\n"),
    body,
  ])
}

fn status(out: BitArray) -> String {
  string.slice(text(out), 9, 3)
}

pub fn binary_upload_arrives_unchanged_test() {
  use port <- with_server
  // Not UTF-8, and it holds a blank line
  let image = <<137, 80, 78, 71, 13, 10, 13, 10, 0, 255, 254, 200>>
  let body =
    ffi.bin_concat([
      <<
        "--B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.png\"\r\n\r\n":utf8,
      >>,
      image,
      <<"\r\n--B--\r\n":utf8>>,
    ])
  let out =
    raw(
      port,
      post(
        "Content-Type: multipart/form-data; boundary=B\r\nContent-Length: "
          <> int.to_string(ffi.bin_size(body))
          <> "\r\n",
        body,
      ),
    )
  status(out) |> should.equal("200")
  text(out)
  |> string.contains("file=a.png:" <> sha(image))
  |> should.be_true
}

pub fn chunked_body_is_joined_test() {
  use port <- with_server
  let out =
    raw_parts(
      port,
      [
        post("Transfer-Encoding: chunked\r\n", <<"3\r\nab":utf8>>),
        <<"c\r\n4;x=1\r\ndefg\r\n":utf8>>,
        <<"0\r\n\r\n":utf8>>,
      ],
      30,
    )
  text(out)
  |> string.contains("body=7 sha=" <> sha(<<"abcdefg":utf8>>))
  |> should.be_true
}

pub fn ambiguous_requests_are_refused_test() {
  use port <- with_server
  [
    "Content-Length: 1\r\nContent-Length: 2\r\n",
    "Content-Length: 1\r\nTransfer-Encoding: chunked\r\n",
    "Content-Length: -1\r\n",
    "Content-Length: +1\r\n",
    "Content-Length : 1\r\n",
    "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n",
    "X-A: 1\r\n folded: 2\r\n",
    "No colon here\r\n",
  ]
  |> list.each(fn(h) {
    #(h, status(raw(port, post(h, <<"a":utf8>>)))) |> should.equal(#(h, "400"))
  })
  status(raw(port, post("Transfer-Encoding: gzip\r\n", <<>>)))
  |> should.equal("501")
  status(raw(port, post("Transfer-Encoding: chunked\r\n", <<"zz\r\n":utf8>>)))
  |> should.equal("400")
  status(raw(port, <<"GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n":utf8>>))
  |> should.equal("400")
  status(raw(port, <<"GET http://x/ HTTP/1.1\r\nHost: a\r\n\r\n":utf8>>))
  |> should.equal("400")
}

pub fn size_limits_test() {
  ffi.env_set("LYN_MAX_BODY", "1000")
  ffi.ensure(
    fn() {
      use port <- with_server
      status(raw(port, post("Content-Length: 1001\r\n", <<>>)))
      |> should.equal("413")
      status(raw(
        port,
        post("Transfer-Encoding: chunked\r\n", <<"3e9\r\n":utf8>>),
      ))
      |> should.equal("413")
      let big = string.repeat("a", 70_000)
      status(raw(port, post("X-Big: " <> big <> "\r\n", <<>>)))
      |> should.equal("431")
    },
    fn() { ffi.env_unset("LYN_MAX_BODY") },
  )
}

pub fn connection_limit_frees_up_again_test() {
  ffi.env_set("LYN_MAX_CONNECTIONS", "3")
  ffi.ensure(
    fn() {
      use port <- with_server
      let silent = silent_connections(port, 3)
      ffi.sleep_ms(300)
      status(raw(port, post("", <<>>))) |> should.equal("503")
      close_all(silent)
      ffi.sleep_ms(500)
      status(raw(port, post("", <<>>))) |> should.equal("200")
    },
    fn() { ffi.env_unset("LYN_MAX_CONNECTIONS") },
  )
}

pub fn slow_head_is_cut_off_test() {
  ffi.env_set("LYN_HEAD_TIMEOUT_MS", "600")
  ffi.ensure(
    fn() {
      use port <- with_server
      // Each line is in time, all of them together aren't
      let line = <<"X-A: 1\r\n":utf8>>
      let out =
        raw_parts(
          port,
          [<<"GET / HTTP/1.1\r\n":utf8>>, ..list.repeat(line, 8)],
          100,
        )
      { out == <<>> || status(out) == "408" } |> should.be_true
    },
    fn() { ffi.env_unset("LYN_HEAD_TIMEOUT_MS") },
  )
}

/// A redirect's address goes out in ASCII, whoever wrote it: some clients read a header as
/// Latin-1, and a program that keeps a character's low byte would make a line break of
/// "Ċ" and a slash of "į". Other headers are whole UTF-8.
pub fn an_address_in_a_header_is_ascii_test() {
  let assert Ok(handle) =
    server.start("127.0.0.1", 0, fn(req) {
      let next = http.query_param(req, "next", "")
      case req.path {
        "/go" -> http.response_redirect(next, 302)
        _ ->
          http.response_text("", 302)
          |> http.set_header("LOCATION", next)
          |> http.set_header("X-Name", "č")
      }
    })
  use <- closing(fn() { server.stop(handle) })
  let ask = fn(path, next) {
    text(raw(
      handle.port,
      ffi.bin_from_utf8(
        "GET " <> path <> "?next=" <> next <> " HTTP/1.1\r\nHost: x\r\n\r\n",
      ),
    ))
  }
  let locations = fn(out) {
    let assert Ok(#(head, _)) = string.split_once(out, "\r\n\r\n")
    string.split(head, "\r\n")
    |> list.filter(fn(l) { string.starts_with(string.lowercase(l), "loc") })
    |> list.map(string.drop_start(_, 10))
  }
  list.each(
    [
      #("/%C4%8D", "/%C4%8D"),
      #("/%C4%AF/other.example", "/%C4%AF/other.example"),
      #("/%C4%8D%C4%8A", "/%C4%8D%C4%8A"),
      #("/%C4%8D%C4%8ASet-Cookie:a=b", "/%C4%8D%C4%8ASet-Cookie:a=b"),
      #("/%F0%9F%98%80?a=b%26c=%25C4", "/%F0%9F%98%80?a=b&c=%C4"),
      #("/e%CC%81", "/e%CC%81"),
    ],
    fn(c) {
      locations(ask("/go", c.0)) |> should.equal([c.1])
      locations(ask("/by-hand", c.0)) |> should.equal([c.1])
    },
  )
  string.contains(ask("/by-hand", "/"), "\r\nX-Name: č\r\n") |> should.be_true
}

fn closing(close: fn() -> Nil, body: fn() -> Nil) -> Nil {
  ffi.ensure(body, close)
}
