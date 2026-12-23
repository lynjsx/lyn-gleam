//// Whether a visitor is the developer, at this computer. Lyn Studio, hot reloading, source
//// maps and the Admin Console's quick sign-in ask here: they are for nobody else.

import gleam/list
import gleam/string
import lyn/exact
import lyn/ffi
import lyn/http.{type Request}

/// How the names of the headers end in which tunnels and proxies pass on the visitor's
/// address (X-Forwarded-For, X-Original-Forwarded-For…). `Forwarded` and
/// `X-Forwarded-Host` are read apart.
const address_headers = [
  "forwarded-for", "x-real-ip", "cf-connecting-ip", "true-client-ip",
  "x-client-ip", "x-cluster-client-ip", "fly-client-ip",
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
      "forwarded" -> list.any(forwarded_for(h.1), is_remote_hop)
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

/// The `for=` values of a Forwarded header (RFC 7239), each up to the next separator, in
/// quotes or not: whatever else stands there makes the address unreadable.
fn forwarded_for(value: String) -> List(String) {
  exact.replace(value, ";", ",")
  |> exact.split(",")
  |> list.filter_map(fn(pair) {
    case exact.split_once(pair, "=") {
      Ok(#(key, hop)) ->
        case string.lowercase(string.trim(key)) {
          "for" -> Ok(hop)
          _ -> Error(Nil)
        }
      Error(_) -> Error(Nil)
    }
  })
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
  name != ""
  && !is_local_host(name)
  && http.bare_host(name) != http.host_name(req)
}

/// Whether a Host header names this computer: localhost, *.localhost, 127.0.0.1 or [::1],
/// with any port.
pub fn is_local_host(host: String) -> Bool {
  let name = http.bare_host(host)
  name == "localhost"
  || string.ends_with(name, ".localhost")
  || is_loopback(ffi.regex_replace_all(name, "\\A\\[(.*)\\]\\z", "\\1"))
}

/// Whether an address is this computer's: 127.0.0.0/8 or ::1, also written
/// ::ffff:127.0.0.1. Only a whole address is one, not `127.1` or `127.example.com`.
pub fn is_loopback(address: String) -> Bool {
  ffi.ip_in_range(address, "127.0.0.0/8") || ffi.ip_in_range(address, "::1")
}
