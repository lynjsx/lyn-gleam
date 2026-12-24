//// In-Process `TestClient` (Cookie Jar, HTTP, JSON, Multipart Upload, RPC)
//// & Real Node.js `BrowserSession` Hydration / SPA / Reactivity Runner.

import gleam/int
import gleam/list
import gleam/string
import lyn/app
import lyn/crypto
import lyn/exact
import lyn/ffi
import lyn/http.{type Response}
import lyn/json.{type JVal, JArr, JObj, JStr}

const jar_prefix = "tc_jar:"

pub type TestClient {
  TestClient(id: String, app_id: String, remote_addr: String, scheme: String)
}

pub fn client(app_id: String) -> TestClient {
  let id = "tc_" <> crypto.random_hex(6)
  ffi.kv_put(jar_prefix <> id, [])
  TestClient(id: id, app_id: app_id, remote_addr: "127.0.0.1", scheme: "http")
}

pub fn with_remote_addr(tc: TestClient, ip: String) -> TestClient {
  TestClient(..tc, remote_addr: ip)
}

pub fn with_scheme(tc: TestClient, scheme: String) -> TestClient {
  TestClient(..tc, scheme: scheme)
}

pub fn cookies(tc: TestClient) -> List(#(String, String)) {
  case ffi.kv_get(jar_prefix <> tc.id) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
}

pub fn set_cookie(tc: TestClient, name: String, value: String) -> Nil {
  let next = list.key_set(cookies(tc), name, value)
  ffi.kv_put(jar_prefix <> tc.id, next)
}

pub fn clear_cookies(tc: TestClient) -> Nil {
  ffi.kv_put(jar_prefix <> tc.id, [])
}

fn absorb_set_cookies(tc: TestClient, res: Response) -> Nil {
  let next =
    list.fold(res.headers, cookies(tc), fn(jar, pair) {
      case string.lowercase(pair.0) == "set-cookie" {
        False -> jar
        True -> {
          let first = case exact.split_once(pair.1, ";") {
            Ok(#(kv, _)) -> kv
            Error(_) -> pair.1
          }
          case exact.split_once(first, "=") {
            Ok(#(k, v)) -> list.key_set(jar, string.trim(k), string.trim(v))
            Error(_) -> jar
          }
        }
      }
    })
  ffi.kv_put(jar_prefix <> tc.id, next)
}

pub fn request(
  tc: TestClient,
  method: String,
  target: String,
  headers: List(#(String, String)),
  body: BitArray,
) -> Response {
  let cookie_hdr =
    cookies(tc)
    |> list.map(fn(c) { c.0 <> "=" <> c.1 })
    |> string.join("; ")
  let base_headers = [
    #("host", "localhost"),
    #("accept", "text/html,application/json,*/*"),
  ]
  let with_cookie = case cookie_hdr == "" {
    True -> base_headers
    False -> [#("cookie", cookie_hdr), ..base_headers]
  }
  let hdrs =
    list.fold(headers, with_cookie, fn(acc, p) {
      list.key_set(acc, string.lowercase(p.0), p.1)
    })
  let req =
    http.Request(
      ..http.new_request(method, target, hdrs, body, tc.remote_addr),
      scheme: tc.scheme,
    )
  let res = app.handle(tc.app_id, req)
  absorb_set_cookies(tc, res)
  res
}

pub fn get(tc: TestClient, path: String) -> Response {
  request(tc, "GET", path, [], <<>>)
}

pub fn get_headers(
  tc: TestClient,
  path: String,
  headers: List(#(String, String)),
) -> Response {
  request(tc, "GET", path, headers, <<>>)
}

pub fn post_json(tc: TestClient, path: String, payload: JVal) -> Response {
  let body = ffi.bin_from_utf8(json.encode(payload))
  request(
    tc,
    "POST",
    path,
    [
      #("content-type", "application/json"),
      #("origin", "http://localhost"),
      #("x-requested-with", "XMLHttpRequest"),
    ],
    body,
  )
}

pub fn delete(tc: TestClient, path: String) -> Response {
  request(
    tc,
    "DELETE",
    path,
    [#("origin", "http://localhost"), #("x-requested-with", "XMLHttpRequest")],
    <<>>,
  )
}

pub fn rpc(tc: TestClient, fn_name: String, args: List(JVal)) -> Response {
  let body =
    ffi.bin_from_utf8(
      json.encode(JObj([#("fn", JStr(fn_name)), #("args", JArr(args))])),
    )
  request(
    tc,
    "POST",
    "/_lyn/rpc",
    [
      #("content-type", "application/json"),
      #("origin", "http://localhost"),
      #("x-lyn-rpc", "1"),
      #("sec-fetch-site", "same-origin"),
    ],
    body,
  )
}

pub fn rpc_batch(
  tc: TestClient,
  calls: List(#(String, List(JVal))),
) -> Response {
  let items =
    list.map(calls, fn(c) { JObj([#("fn", JStr(c.0)), #("args", JArr(c.1))]) })
  let body = ffi.bin_from_utf8(json.encode(JObj([#("batch", JArr(items))])))
  request(
    tc,
    "POST",
    "/_lyn/rpc",
    [
      #("content-type", "application/json"),
      #("origin", "http://localhost"),
      #("x-lyn-rpc", "1"),
      #("sec-fetch-site", "same-origin"),
    ],
    body,
  )
}

pub fn upload(
  tc: TestClient,
  path: String,
  field_name: String,
  filename: String,
  content_type: String,
  file_bytes: BitArray,
  extra_fields: List(#(String, String)),
) -> Response {
  let boundary = "----LynTestBoundary" <> crypto.random_hex(6)
  let field_parts =
    extra_fields
    |> list.map(fn(f) {
      "--"
      <> boundary
      <> "\r\nContent-Disposition: form-data; name=\""
      <> f.0
      <> "\"\r\n\r\n"
      <> f.1
      <> "\r\n"
    })
    |> string.concat
  let file_head =
    "--"
    <> boundary
    <> "\r\nContent-Disposition: form-data; name=\""
    <> field_name
    <> "\"; filename=\""
    <> filename
    <> "\"\r\nContent-Type: "
    <> content_type
    <> "\r\n\r\n"
  let tail = "\r\n--" <> boundary <> "--\r\n"
  let body =
    ffi.bin_concat([
      ffi.bin_from_utf8(field_parts <> file_head),
      file_bytes,
      ffi.bin_from_utf8(tail),
    ])
  request(
    tc,
    "POST",
    path,
    [
      #("content-type", "multipart/form-data; boundary=" <> boundary),
      #("origin", "http://localhost"),
    ],
    body,
  )
}

/// The value a server function answered with, or the error in its place.
pub fn rpc_result(tc: TestClient, fn_name: String, args: List(JVal)) -> JVal {
  json.get(body_json(rpc(tc, fn_name, args)), "result")
}

/// A request to the admin console's API, as the console's own page sends it.
pub fn admin_api(
  tc: TestClient,
  method: String,
  path: String,
  payload: JVal,
) -> Response {
  let body = case method {
    "GET" -> <<>>
    _ -> ffi.bin_from_utf8(json.encode(payload))
  }
  request(
    tc,
    method,
    "/_lyn/admin/api" <> path,
    [
      #("content-type", "application/json"),
      #("origin", tc.scheme <> "://localhost"),
      #("sec-fetch-site", "same-origin"),
      #("x-lyn-admin", "1"),
    ],
    body,
  )
}

/// Signs in to the admin console.
pub fn admin_login(
  tc: TestClient,
  email: String,
  password: String,
) -> Response {
  admin_api(
    tc,
    "POST",
    "/login",
    JObj([#("email", JStr(email)), #("password", JStr(password))]),
  )
}

pub fn body_str(res: Response) -> String {
  bin_str(res.body)
}

fn bin_str(b: BitArray) -> String {
  case ffi.utf8_from_bin(b) {
    Ok(s) -> s
    Error(_) -> ""
  }
}

pub fn body_json(res: Response) -> JVal {
  case json.parse(body_str(res)) {
    Ok(v) -> v
    Error(_) -> json.JNull
  }
}

// ============================================================================
// Real Node.js BrowserSession Runner (`priv/testing/fake-browser.js` + `priv/runtime/lyn.js`)
// ============================================================================

/// Execute real compiled `.lyngl` HTML + browser runtime JS in Node.js headless DOM!
/// `pages`: list of `#(url, Response)` rendered by `TestClient`.
/// `start_url`: initial URL to open.
/// `mock_rpcs`: list of `#(rpc_name, json_result)` answered on `POST /_lyn/rpc`.
/// The page's timers (live updates) end with the script. The answer is
/// `{"result": what the script returned, "errors": [what the page reported]}`.
/// `script_body`: JS async snippet executed with `(browser, settle)` returning a JSON-serializable object.
pub fn browser_eval(
  pages: List(#(String, Response)),
  start_url: String,
  mock_rpcs: List(#(String, JVal)),
  script_body: String,
) -> Result(JVal, String) {
  let priv = ffi.priv_dir()
  let fake_browser_path = priv <> "/testing/fake-browser.js"
  let runtime_path = priv <> "/runtime/lyn.js"
  let pages_obj =
    JObj(
      list.map(pages, fn(pair) {
        let #(url, res) = pair
        let hdrs = JObj(list.map(res.headers, fn(h) { #(h.0, JStr(h.1)) }))
        #(
          url,
          JObj([
            #("status", json.JInt(res.status)),
            #("headers", hdrs),
            #("body", JStr(body_str(res))),
          ]),
        )
      }),
    )
  let rpcs_obj = JObj(mock_rpcs)
  let js =
    "'use strict';\n"
    <> "const { installBrowser, settle } = require("
    <> json.encode(JStr(fake_browser_path))
    <> ");\n"
    <> "const pages = "
    <> json.encode(pages_obj)
    <> ";\n"
    <> "const mockRpcs = "
    <> json.encode(rpcs_obj)
    <> ";\n"
    <> "const b = installBrowser(pages, "
    <> json.encode(JStr(start_url))
    <> ");\n"
    <> "const origFetch = global.fetch;\n"
    <> "global.fetch = async (url, opts) => {\n"
    <> "  const u = new URL(url, global.location.href);\n"
    <> "  if (u.pathname === '/_lyn/rpc' && opts && opts.method === 'POST') {\n"
    <> "    const reqBody = JSON.parse(opts.body || '{}');\n"
    <> "    const callOne = (c) => {\n"
    <> "      const fn = c.fn;\n"
    <> "      const val = Object.prototype.hasOwnProperty.call(mockRpcs, fn) ? mockRpcs[fn] : null;\n"
    <> "      return { ok: true, result: val };\n"
    <> "    };\n"
    <> "    const out = Array.isArray(reqBody) ? reqBody.map(callOne) : callOne(reqBody);\n"
    <> "    return { ok: true, status: 200, url: u.href, headers: { get: () => 'application/json' }, text: async () => JSON.stringify(out), json: async () => out };\n"
    <> "  }\n"
    <> "  return origFetch(url, opts);\n"
    <> "};\n"
    <> "b.start("
    <> json.encode(JStr(runtime_path))
    <> ");\n"
    <> "(async () => {\n"
    <> "  await settle(15);\n"
    <> "  const res = await (async () => {\n"
    <> script_body
    <> "\n  })();\n"
    <> "  process.stdout.write(JSON.stringify({ ok: true, result: res, errors: b.errors }), () => process.exit(0));\n"
    <> "})().catch((err) => {\n"
    <> "  process.stdout.write(JSON.stringify({ ok: false, error: String(err && err.stack || err), errors: b.errors }), () => process.exit(1));\n"
    <> "});\n"

  let tmp_file =
    ffi.temporary_folder()
    <> "/lyn-gleam-browser-"
    <> crypto.random_hex(6)
    <> ".js"
  case ffi.write_file_utf8(tmp_file, js) {
    Error(e) -> Error("Failed to write temp browser script: " <> e)
    Ok(_) -> {
      let #(code, out) = ffi.run_exec("node", [tmp_file], "")
      ffi.rm_rf(tmp_file)
      case json.parse(string.trim(out)) {
        Ok(v) ->
          case code == 0 && json.as_bool(json.get(v, "ok")) {
            True -> Ok(v)
            False -> Error("BrowserSession error: " <> out)
          }
        Error(_) ->
          Error(
            "BrowserSession failed (exit "
            <> int.to_string(code)
            <> "): "
            <> out,
          )
      }
    }
  }
}

/// Validate raw JavaScript syntax with `node --check`.
pub fn node_check_js(js_source: String) -> Result(Nil, String) {
  let tmp =
    ffi.temporary_folder()
    <> "/lyn-gleam-check-"
    <> crypto.random_hex(6)
    <> ".js"
  case ffi.write_file_utf8(tmp, js_source) {
    Error(e) -> Error(e)
    Ok(_) -> {
      let #(code, out) = ffi.run_exec("node", ["--check", tmp], "")
      ffi.rm_rf(tmp)
      case code == 0 {
        True -> Ok(Nil)
        False -> Error(out)
      }
    }
  }
}
