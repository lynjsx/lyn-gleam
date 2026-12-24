//// The checks that Studio (`/_lyn/studio`), the Admin Console (`/_lyn/admin`), hot reloading
//// and source maps make before anything else, the same in every Lyn port:
////
////  - This computer (`is_local`): whether a visitor is the developer. For Studio without a
////    guard, the console when nothing else decides who gets in, its quick sign-in, hot
////    reloading and source maps: they are for nobody else.
////  - Host (`check_host`): DNS rebinding points a site's own name at 127.0.0.1, so its pages
////    reach the tools from this computer and count as same-origin. Only the Host header
////    gives it away: the tools answer to names that can't be pointed elsewhere (localhost,
////    *.localhost, IP addresses) and to names the developer allowed.
////  - Origin: other than `null`, it must be this host.

import gleam/bool
import gleam/list
import gleam/string
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/http.{type Request}

/// How the names of the headers end in which tunnels and proxies pass on the visitor's
/// address (X-Forwarded-For, X-Original-Forwarded-For, Fastly-Client-IP…). `Forwarded` and
/// `X-Forwarded-Host` are read apart.
const address_headers = [
  "forwarded-for", "real-ip", "connecting-ip", "client-ip",
]

/// Whether a request comes from this computer.
///
/// A connection from 127.0.0.1 isn't enough: a tunnel (ngrok, cloudflared) or a reverse
/// proxy runs on this computer too, and connects from there for visitors anywhere. Most
/// say in a header whom they connect for, so every address in such a header has to be this
/// computer's as well. Headers only ever make a visitor less local, and
/// `LYN_TRUSTED_PROXIES` has no say: what counts is the address that connected.
///
/// What passes on no address can't be told from a browser here: raw TCP (`ssh -R`,
/// `ngrok tcp`, a port forwarded in a router), and a proxy that isn't set to send
/// X-Forwarded-For, such as nginx with only `proxy_pass`.
pub fn is_local(req: Request) -> Bool {
  is_loopback(req.peer) && remote_header(req) == Error(Nil)
}

/// The first header that says the request was made for someone elsewhere, as "name: value".
pub fn remote_header(req: Request) -> Result(String, Nil) {
  list.find_map(req.headers, fn(h) {
    // X_Forwarded_For is X-Forwarded-For to many servers
    let name = ffi.regex_replace_all(string.lowercase(h.0), "[^a-z0-9]", "-")
    let remote = case name {
      "forwarded" -> is_forwarded_elsewhere(h.1, req)
      // a tunnel that asks for localhost here says in this one which name the visitor used
      "x-forwarded-host" ->
        list.any(exact.split(h.1, ","), is_other_host(_, req))
      _ ->
        list.any(address_headers, string.ends_with(name, _))
        && list.any(exact.split(h.1, ","), is_remote_hop)
    }
    case remote {
      True -> Ok(name <> ": " <> exact.slice(h.1, 0, 100))
      False -> Error(Nil)
    }
  })
}

/// For a refusal: which header told, when one did. Otherwise nothing.
pub fn reason(req: Request) -> String {
  case remote_header(req) {
    Ok(header) ->
      ". This request is from another computer, or came through a tunnel or proxy ("
      <> header
      <> "): open it at localhost, on the port that `lyngl dev` shows"
    Error(_) -> ""
  }
}

/// One `name=value` of a Forwarded header (RFC 7239), up to the next separator or the end.
const forwarded_pair =
  "([\\w!#$%&'*+.^`|~-]++)[ \\t]*+=[ \\t]*+(\"(?:[^\"\\\\]|\\\\.)*+\"|[^\\s;,\"\\\\]++)[ \\t]*+(?=[;,]|\\z)"

/// Whether a Forwarded header names an address or a host elsewhere, or can't be read:
/// `garbage`, `for=127.0.0.1 evil` or a quote left open could be what a visitor sent to
/// hide what the proxy added after it.
fn is_forwarded_elsewhere(value: String, req: Request) -> Bool {
  let readable =
    ffi.regex_match(
      value,
      "\\A(?:[ \\t;,]*+" <> forwarded_pair <> ")*+[ \\t;,]*+\\z",
    )
  let pairs =
    ffi.regex_find_all(value, "\\G[ \\t;,]*+" <> forwarded_pair)
    |> list.filter_map(fn(groups) {
      case groups {
        [name, given] ->
          Ok(#(
            string.lowercase(name),
            ffi.regex_replace_all(given, "\\\\(.)", "\\1"),
          ))
        _ -> Error(Nil)
      }
    })
  use <- bool.guard(!readable, True)
  use pair <- list.any(pairs)
  case pair.0 {
    // (an empty one hides an address just as "unknown" does)
    "for" ->
      string.trim(exact.replace(pair.1, "\"", "")) == ""
      || is_remote_hop(pair.1)
    "host" -> is_other_host(pair.1, req)
    _ -> False
  }
}

/// One address, maybe with a port and in quotes: 192.0.2.1, 192.0.2.1:4711,
/// "[2001:db8::1]:4711". Anything else ("unknown", "_hidden", two addresses, a quote left
/// open) counts as remote; an empty place in a list says nothing.
fn is_remote_hop(raw: String) -> Bool {
  let hop =
    string.trim(raw)
    |> ffi.regex_replace_all("\\A\"([^\"]*)\"\\z", "\\1")
    |> string.trim
  let address =
    ffi.regex_replace_all(
      hop,
      "\\A(?|\\[([^\\[\\]]+)\\]|([^:\\[\\]]+))(?::[0-9]+)?\\z",
      "\\1",
    )
  hop != "" && !is_loopback(address)
}

fn is_other_host(raw: String, req: Request) -> Bool {
  let name = string.trim(exact.replace(raw, "\"", ""))
  name != "" && !is_local_host(name) && !same_name(name, req.host)
}

fn same_name(a: String, b: String) -> Bool {
  case host_name(a), host_name(b) {
    Ok(a), Ok(b) -> a == b
    _, _ -> False
  }
}

/// Whether a Host header names this computer: localhost, *.localhost, 127.0.0.1 or [::1],
/// with any port. A name that the developer allowed isn't one: it may be a tunnel's.
pub fn is_local_host(host: String) -> Bool {
  case host_name(host) {
    Ok(name) -> is_localhost_name(name) || is_loopback(name)
    Error(_) -> False
  }
}

fn is_localhost_name(name: String) -> Bool {
  name == "localhost" || string.ends_with(name, ".localhost")
}

/// Whether an address is this computer's: 127.0.0.0/8 or ::1, also written
/// ::ffff:127.0.0.1. Only a whole address is one, not `127.1` or `127.example.com`.
pub fn is_loopback(address: String) -> Bool {
  ffi.ip_in_range(address, "127.0.0.0/8") || ffi.ip_in_range(address, "::1")
}

// --- Host and Origin ---

/// The name in a Host header, in lower case, without its port or IPv6 brackets:
/// "[::1]:8080" is "::1". All of it has to be a name (or an address) and maybe a port:
/// "localhost:80@evil.example" and "[::1].evil.example" are no names.
pub fn host_name(raw: String) -> Result(String, Nil) {
  let host = string.lowercase(trim_blanks(raw))
  case
    ffi.regex_find_all(
      host,
      "\\A\\[([0-9a-f.]*:[0-9a-f:.]*)\\](?::\\d{1,5})?\\z",
    ),
    ffi.regex_find_all(
      host,
      "\\A([^\\s\\x00-\\x1f\\x7f\\[\\]:@/\\\\?#,;\"]+)(?::\\d{1,5})?\\z",
    )
  {
    [[name]], _ | _, [[name]] -> Ok(name)
    _, _ -> Error(Nil)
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
  |> list.flat_map(fn(h) { exact.split(string.lowercase(h.1), ",") })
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
