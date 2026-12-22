//// The checks that Studio (`/_lyn/studio`), the Admin Console (`/_lyn/admin`) and hot
//// reloading make before anything else, the same in every Lyn port:
////
////  - Host: DNS rebinding points a site's own name at 127.0.0.1, so its pages reach the
////    tools from this computer and count as same-origin. Only the Host header gives it
////    away: the tools answer to names that can't be pointed elsewhere (localhost,
////    *.localhost, IP addresses) and to names the developer allowed.
////  - Origin: other than `null`, it must be this host.
////  - This computer (`is_local`): for Studio without a guard, the Admin Console when
////    nothing else decides who gets in, its quick sign-in, and hot reloading.

import gleam/bool
import gleam/int
import gleam/list
import gleam/order
import gleam/result
import gleam/string
import lyn/env
import lyn/ffi
import lyn/http.{type Request}

/// Headers in which proxies and tunnels name the visitor's address, the ones they are
/// likeliest to write first.
const address_headers = [
  "x-forwarded-for", "x-real-ip", "cf-connecting-ip", "true-client-ip",
  "x-client-ip", "x-cluster-client-ip", "fly-client-ip",
]

// --- This computer ---

/// Whether a request comes from this computer, for what only the developer may use.
///
/// A connection from 127.0.0.1 isn't enough: a tunnel (ngrok, cloudflared) or a reverse
/// proxy runs on this computer too, and connects from 127.0.0.1 for a visitor anywhere.
/// Most say whom they connect for in a header, so every address in such a header has to
/// be this computer's as well, and X-Forwarded-Host, when sent, a name of this computer
/// or the Host itself. Headers only ever make a visitor less local. The address is the
/// one that connected (`peer`), never one that LYN_TRUSTED_PROXIES took from a header.
///
/// What passes on no address can't be told from a browser here: raw TCP (`ssh -R`,
/// `ngrok tcp`, a router's port forward), and a proxy that isn't set to send
/// X-Forwarded-For.
pub fn is_local(req: Request) -> Bool {
  is_loopback(req.peer) && remote_header(req) == Error(Nil)
}

/// The first header that says the request was made for someone elsewhere, as
/// "Name: value". Every spelling of a name counts (X_Forwarded_For: other servers fold
/// them into X-Forwarded-For), and every header sent under it. In a fixed order.
pub fn remote_header(req: Request) -> Result(String, Nil) {
  let host = result.unwrap(host_name(host_header(req)), "")
  req.headers
  |> list.map(fn(h) { #(rank(header_name(h.0)), header_name(h.0), h) })
  |> list.sort(fn(a, b) {
    int.compare(a.0, b.0)
    |> order.break_tie(string.compare(a.2.0, b.2.0))
  })
  |> list.find_map(fn(entry) {
    let #(_, name, #(raw, value0)) = entry
    let value = trim_blanks(value0)
    // (no header has a name with a space: a server made one of a folded line)
    let remote =
      value != ""
      && { ffi.regex_match(raw, "\\s") || says_remote(name, value, host) }
    case remote {
      True -> Ok(shown_name(name) <> ": " <> shown_value(value))
      False -> Error(Nil)
    }
  })
}

fn says_remote(name: String, value: String, host: String) -> Bool {
  case name {
    "forwarded" -> has_remote_hop(forwarded_for(value))
    // A tunnel that asks for localhost here tells in this one the name the visitor used
    "x-forwarded-host" ->
      string.split(value, ",")
      |> list.map(trim_quoted)
      |> list.any(fn(n) {
        n != "" && !is_local_host(n) && host_name(n) != Ok(host)
      })
    _ -> names_address(name) && has_remote_hop(string.split(value, ","))
  }
}

/// Whether a header of this name names the visitor's address: one of the address
/// headers, also glued to what a server read before it, or Forwarded.
pub fn names_address(name: String) -> Bool {
  let n = header_name(name)
  n == "forwarded"
  || list.any(address_headers, fn(h) { string.ends_with(n, h) })
}

fn rank(name: String) -> Int {
  address_headers
  |> list.index_map(fn(h, i) { #(h, i) })
  |> list.find(fn(p) { string.ends_with(name, p.0) })
  |> result.map(fn(p) { p.1 })
  |> result.unwrap(case name {
    "forwarded" -> 8
    "x-forwarded-host" -> 9
    _ -> 10
  })
}

/// A header's name as servers that fold names see it: every character but a letter or a
/// digit is `-`.
pub fn header_name(name: String) -> String {
  ffi.regex_replace_all(string.lowercase(name), "[^a-z0-9]", "-")
}

/// Addresses, maybe with a port; anything else ("unknown", "_hidden", more than an
/// address) counts as remote.
fn has_remote_hop(hops: List(String)) -> Bool {
  list.any(hops, fn(hop0) {
    let hop = trim_quoted(hop0)
    let address = case
      ffi.regex_find_all(hop, "\\A\\[([^\\[\\]]+)\\](?::\\d+)?\\z"),
      ffi.regex_find_all(hop, "\\A([^:\\[\\]]+)(?::\\d+)?\\z")
    {
      [[a]], _ -> a
      _, [[a]] -> a
      // (a bare IPv6 address, or no address)
      _, _ -> hop
    }
    hop != "" && !is_loopback(address)
  })
}

/// The for= values of a Forwarded header (RFC 7239). A quote the visitor left open takes
/// in what comes after it, the proxy's own element too, and then isn't an address.
fn forwarded_for(value: String) -> List(String) {
  ffi.regex_find_all(
    value,
    "(?i)(?:^|[;,])\\s*for\\s*=\\s*(\"[^\"]*\"|[^;,\\s]*)",
  )
  |> list.flatten
}

/// For a refusal: which header told, when one did. Otherwise nothing.
pub fn reason(req: Request) -> String {
  case remote_header(req) {
    Error(_) -> ""
    Ok(header) ->
      ". This request is from another computer, or came through a proxy or tunnel ("
      <> header
      <> "): open it at localhost, on the port `lyngl serve` shows"
  }
}

fn shown_name(name: String) -> String {
  string.split(name, "-") |> list.map(string.capitalise) |> string.join("-")
}

/// At most 100 characters of it, and only printable ASCII: it goes into a message.
fn shown_value(value: String) -> String {
  ffi.regex_replace_all(string.slice(value, 0, 100), "[^ -~]", "?")
}

/// Whether a Host header names this computer: localhost, *.localhost, 127.0.0.1 or
/// [::1], with any port.
pub fn is_local_host(host: String) -> Bool {
  case host_name(host) {
    Error(_) -> False
    Ok(name) -> is_localhost_name(name) || is_loopback(name)
  }
}

fn is_localhost_name(name: String) -> Bool {
  name == "localhost"
  || { string.ends_with(name, ".localhost") && name != ".localhost" }
}

/// Every browser and tunnel sends Host; a request without one is a program's on this
/// computer. A name the developer allowed (LYN_ADMIN_HOSTS) doesn't count: it may be a
/// tunnel's.
pub fn asks_for_this_computer(req: Request) -> Bool {
  case trim_blanks(host_header(req)) {
    "" -> True
    host -> is_local_host(host)
  }
}

/// Whether an address is this computer's: 127.0.0.0/8 or ::1, also written
/// ::ffff:127.0.0.1. Only a whole address counts: not 127.1, 2130706433 or [::1].
pub fn is_loopback(address: String) -> Bool {
  let a = string.lowercase(trim_blanks(address))
  ffi.ip_in_range(a, "127.0.0.0/8")
  || ffi.ip_in_range(a, "::1")
  || a == "localhost"
}

// --- Host and Origin ---

/// The name in a Host header, in lower case, without its port or IPv6 brackets:
/// "[::1]:8080" is "::1".
pub fn host_name(raw: String) -> Result(String, Nil) {
  let host = string.lowercase(trim_blanks(raw))
  let name = case string.starts_with(host, "["), string.split(host, ":") {
    True, _ ->
      case string.split_once(string.drop_start(host, 1), "]") {
        Ok(#(inside, _)) -> inside
        Error(_) -> ""
      }
    False, [before, _] -> before
    // (no port, or a bare IPv6 address)
    False, _ -> host
  }
  case name {
    "" -> Error(Nil)
    _ -> Ok(name)
  }
}

/// The Host header as the browser sent it ("" without one).
pub fn host_header(req: Request) -> String {
  http.header(req, "host", "")
}

/// The host names allowed besides localhost, *.localhost and IP addresses: `variable`
/// (comma-separated, from .env or the environment) and `extra`.
pub fn allowed_hosts(variable: String, extra: List(String)) -> List(String) {
  list.append(extra, env.list(variable))
  |> list.filter_map(host_name)
  |> list.unique
}

/// Error with the name refused. `open`: whether localhost, *.localhost and IP addresses
/// count (they don't for a tool behind a guard or a password, which checks only the
/// allowed names, and only when there are some).
pub fn check_host(
  req: Request,
  allowed: List(String),
  open: Bool,
) -> Result(Nil, String) {
  use <- bool.guard(!open && allowed == [], Ok(Nil))
  // (blanks only: a NUL is part of the name, and no name has one)
  case trim_blanks(host_header(req)) {
    // Every browser sends Host: a request without one isn't a rebinding page
    "" -> Ok(Nil)
    raw ->
      case host_name(raw) {
        Error(_) -> Error(raw)
        Ok(name) -> {
          let local = is_localhost_name(name) || ffi.is_ip(name)
          case list.contains(allowed, name) || { open && local } {
            True -> Ok(Nil)
            False -> Error(name)
          }
        }
      }
  }
}

fn fetch_sites(req: Request) -> List(String) {
  req.headers
  |> list.filter(fn(h) { h.0 == "sec-fetch-site" })
  |> list.flat_map(fn(h) { string.split(string.lowercase(h.1), ",") })
  |> list.map(trim_blanks)
}

/// A browser says another site sent this, or Sec-Fetch-Site has a value that no browser
/// sends.
pub fn is_cross_site(req: Request) -> Bool {
  !list.all(fetch_sites(req), fn(site) {
    list.contains(["", "same-origin", "same-site", "none"], site)
  })
}

/// For a call of the tools' own pages: nothing says that another site (or another port
/// of this host) sent it.
pub fn is_own_page(req: Request) -> Bool {
  list.all(fetch_sites(req), fn(site) {
    list.contains(["same-origin", "none"], site)
  })
}

/// Whether a browser says that this page of our own asks for it (a frame).
pub fn is_same_origin(req: Request) -> Bool {
  fetch_sites(req) == ["same-origin"]
}

/// An Origin (other than `null`) whose host and port aren't the Host's (80 or 443 by the
/// Origin's scheme when Host has none).
pub fn has_foreign_origin(req: Request) -> Bool {
  let host = string.lowercase(trim_blanks(host_header(req)))
  req.headers
  |> list.filter(fn(h) { h.0 == "origin" })
  |> list.map(fn(h) { string.lowercase(trim_blanks(h.1)) })
  |> list.any(fn(origin) {
    case origin {
      "" | "null" -> False
      _ ->
        case
          ffi.regex_find_all(
            origin,
            "\\A([a-z][a-z0-9+.-]*)://(\\[[0-9a-f:.]+\\]|[^\\s/?#@:\\[\\]\\x00-\\x1f]+)(?::(\\d{1,5}))?\\z",
          )
        {
          [[scheme, name, ..port]] -> {
            let default = case scheme {
              "https" -> ":443"
              _ -> ":80"
            }
            let origin_port = case port {
              [p] if p != "" -> ":" <> p
              _ -> default
            }
            let own = case ffi.regex_match(host, "(\\]|\\A[^:]*):\\d+\\z") {
              True -> host
              False -> host <> default
            }
            name <> origin_port != own
          }
          _ -> True
        }
    }
  })
}

fn trim_blanks(s: String) -> String {
  ffi.regex_replace_all(s, "\\A[ \\t]+|[ \\t]+\\z", "")
}

fn trim_quoted(s: String) -> String {
  ffi.regex_replace_all(s, "\\A[ \\t\"]+|[ \\t\"]+\\z", "")
}
