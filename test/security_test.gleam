//// Security Hardening Suite — All 31 Controls (H-01 .. H-31).

import bench
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import lyn/admin
import lyn/app
import lyn/auth
import lyn/batteries
import lyn/compiler
import lyn/crypto
import lyn/db
import lyn/env
import lyn/ffi
import lyn/html
import lyn/http
import lyn/json.{JInt, JNull, JObj, JStr}
import lyn/middleware
import lyn/rpc
import lyn/studio
import lyn/testing

// H-01 / H-02: Production guards refuse hot(), enable_studio(), non-loopback & cross-site Studio
pub fn h01_h02_production_and_studio_guards_test() {
  env.set_var("APP_ENV", "production")
  let aid = app.create(ffi.temporary_folder() <> "/lyn-gleam-sec-h01")
  should.be_error(app.hot(aid))
  should.be_error(app.enable_studio(aid))

  // Studio loopback & cross-site checks in dev
  env.set_var("APP_ENV", "development")
  let sc = studio.default_config("p")
  let ext_req =
    http.new_request(
      "GET",
      "/_lyn/studio",
      [#("host", "localhost")],
      <<>>,
      "203.0.113.5",
    )
  should.be_error(studio.refuse(sc, ext_req))

  let xsite_req =
    http.new_request(
      "GET",
      "/_lyn/studio",
      [#("host", "localhost"), #("sec-fetch-site", "cross-site")],
      <<>>,
      "127.0.0.1",
    )
  should.be_error(studio.refuse(sc, xsite_req))

  let ok_req =
    http.new_request(
      "GET",
      "/_lyn/studio",
      [#("host", "localhost")],
      <<>>,
      "127.0.0.1",
    )
  should.be_ok(studio.refuse(sc, ok_req))
  env.unset_var("APP_ENV")
}

/// Only names for development are development: a misspelled one, or `staging`, isn't.
pub fn a_name_that_is_not_known_is_production_test() {
  env.reset()
  env.is_production() |> should.be_false
  let is = fn(name) {
    env.set_var("APP_ENV", name)
    env.is_production()
  }
  list.each(
    ["development", "dev", "local", "test", "testing", " Local ", "DEV", " "],
    fn(name) {
      is(name) |> should.be_false
      env.unknown_stage() |> should.be_error
    },
  )
  list.each(["production", "prod", "PROD "], fn(name) {
    is(name) |> should.be_true
    env.unknown_stage() |> should.be_error
  })
  list.each(["staging", "prodution", "docker", "é"], fn(name) {
    is(name) |> should.be_true
    env.unknown_stage() |> should.be_ok
  })
  is("prodution") |> should.be_true
  env.unknown_stage()
  |> should.equal(Ok(
    "APP_ENV=prodution counts as production. Where you develop, write local, development or test",
  ))
  let aid = app.create(ffi.temporary_folder() <> "/lyn-gleam-sec-stage")
  let assert Error(why) = app.enable_studio(aid)
  string.contains(why, "APP_ENV=prodution counts") |> should.be_true
  let assert Error(why) = app.hot(aid)
  string.contains(why, "APP_ENV=prodution counts") |> should.be_true
  // (no line of its own in the terminal)
  is("x\n[lyn] y\u{001B}") |> should.be_true
  let assert Ok(note) = env.unknown_stage()
  string.contains(note, "\n") |> should.be_false
  string.contains(note, "\u{001B}") |> should.be_false
  env.reset()
}

// H-03: Secret masking, 32-byte secret strength guard, and 0600 private file permissions
pub fn h03_env_secrets_and_private_file_test() {
  should.be_true(env.is_sensitive_key("APP_SECRET_KEY"))
  should.be_true(env.is_sensitive_key("DB_PASSWORD"))
  should.be_false(env.is_sensitive_key("APP_NAME"))
  env.mask_value("API_TOKEN", "supersecretvalue")
  |> should.equal("********")

  should.be_error(env.check_secret("too-short", "APP_KEY"))
  should.be_ok(env.check_secret("0123456789abcdef0123456789abcdef", "APP_KEY"))

  let tmp =
    ffi.temporary_folder()
    <> "/lyn-gleam-sec-0600-"
    <> crypto.random_hex(4)
    <> ".key"
  should.be_ok(env.write_private_file(tmp, "secret-key-material"))
  let assert Ok(mode) = ffi.file_mode(tmp)
  { mode % 512 }
  |> should.equal(384)
  ffi.rm_rf(tmp)
}

// H-05: SecurityHeaders (CSP + nonce + HTTPS-only HSTS) and fail-closed CORS
pub fn h05_security_headers_and_cors_test() {
  let req_http = http.new_request("GET", "/", [], <<>>, "127.0.0.1")
  let res_http =
    middleware.apply_security_headers(
      http.response_text("ok", 200),
      req_http,
      "nonce123",
    )
  should.be_true(string.contains(
    http.response_header(res_http, "Content-Security-Policy"),
    "'nonce-nonce123'",
  ))
  http.response_header(res_http, "X-Frame-Options")
  |> should.equal("DENY")
  http.response_header(res_http, "Strict-Transport-Security")
  |> should.equal("")

  env.set_var("LYN_TRUSTED_PROXIES", "127.0.0.0/8")
  let req_https =
    http.new_request(
      "GET",
      "/",
      [#("x-forwarded-proto", "https")],
      <<>>,
      "127.0.0.1",
    )
  env.unset_var("LYN_TRUSTED_PROXIES")
  let res_https =
    middleware.apply_security_headers(
      http.response_text("ok", 200),
      req_https,
      "",
    )
  should.be_true(string.contains(
    http.response_header(res_https, "Strict-Transport-Security"),
    "max-age=",
  ))

  // Fail-closed CORS rejects * + credentials
  let bad_cors =
    middleware.CorsConfig(
      allowed_origins: ["*"],
      allowed_methods: ["GET"],
      allowed_headers: [],
      allow_credentials: True,
      max_age: 600,
    )
  should.be_error(middleware.cors_middleware(bad_cors))
}

// H-06: JSON max depth (64) & multipart limits
pub fn h06_json_max_depth_test() {
  let deep = string.repeat("[", 70) <> "1" <> string.repeat("]", 70)
  should.be_error(json.parse(deep))
  should.be_ok(json.parse("{\"a\":{\"b\":[1,2,3]}}"))
}

// H-07 & H-24: RPC transport security (method, origin, strict JSON types, batch limit)
pub fn h07_h24_rpc_security_and_strict_typing_test() {
  rpc.reset()
  rpc.expose("sec_add")
  rpc.register(
    rpc.RpcSpec(
      name: "sec_add",
      params: [
        rpc.ParamSpec("a", "int", False, JInt(0)),
        rpc.ParamSpec("b", "int", False, JInt(0)),
      ],
      attrs: rpc.empty_attrs(),
      source_file: "test",
      handler: fn(args, _) {
        case args {
          [a, b] -> Ok(JInt(json.as_int(a, 0) + json.as_int(b, 0)))
          _ -> Error(#(400, "bad args"))
        }
      },
    ),
  )

  // GET refused (405)
  let get_req = http.new_request("GET", "/_lyn/rpc", [], <<>>, "127.0.0.1")
  rpc.handle(get_req).status
  |> should.equal(405)

  // Cross-site Origin refused (403)
  let xsite =
    http.new_request(
      "POST",
      "/_lyn/rpc",
      [
        #("host", "localhost"),
        #("content-type", "application/json"),
        #("origin", "https://evil.example"),
        #("x-lyn-rpc", "1"),
      ],
      ffi.bin_from_utf8("{\"fn\":\"sec_add\",\"args\":[1,2]}"),
      "127.0.0.1",
    )
  rpc.handle(xsite).status
  |> should.equal(403)

  // H-24: Passing string where int is expected is rejected (400)
  let bad_type =
    http.new_request(
      "POST",
      "/_lyn/rpc",
      [
        #("host", "localhost"),
        #("content-type", "application/json"),
        #("origin", "http://localhost"),
        #("x-lyn-rpc", "1"),
      ],
      ffi.bin_from_utf8("{\"fn\":\"sec_add\",\"args\":[\"not-an-int\",2]}"),
      "127.0.0.1",
    )
  rpc.handle(bad_type).status
  |> should.equal(400)

  // Valid strict-typed call succeeds (200)
  let ok_req =
    http.new_request(
      "POST",
      "/_lyn/rpc",
      [
        #("host", "localhost"),
        #("content-type", "application/json"),
        #("origin", "http://localhost"),
        #("x-lyn-rpc", "1"),
      ],
      ffi.bin_from_utf8("{\"fn\":\"sec_add\",\"args\":[19,23]}"),
      "127.0.0.1",
    )
  let ok_res = rpc.handle(ok_req)
  ok_res.status
  |> should.equal(200)
  let assert Ok(body_j) = json.parse(http.response_body_text(ok_res))
  json.get_int(body_j, "result", 0)
  |> should.equal(42)
}

// H-08 / H-09 / H-10: Header CRLF guard, Open-Redirect guard, Static Path Traversal & Dotfile guard
/// Addresses that a browser takes for another site's: it leaves out tabs and newlines and
/// reads a backslash as a slash.
const elsewhere = [
  "/\t/evil.example", "/\n/evil.example", "/\r\n/evil.example",
  "\t//evil.example", "\\\\evil.example", "/\\evil.example", "\\/evil.example",
  "/\t\\evil.example", "https:evil.example", "HTTPS:/evil.example",
  "java\tscript:alert(1)", "javascript:alert(1)", "data:text/html,x",
  "/a\u{0000}b", " //evil.example", "", "   ",
  // (not left for the browser to trim)
  " /inside", "\t/inside", "\n/inside", "\u{0000}/inside", "\u{000b}/inside",
]

/// `/<tab>/evil.example`: a page or an endpoint that sends visitors on to an address they
/// gave must not send them to another site.
pub fn a_redirect_stays_at_this_site_test() {
  list.each(elsewhere, fn(to) {
    #(to, result.is_error(html.safe_redirect_location(to)))
    |> should.equal(#(to, True))
  })
  list.each(
    ["/", "/a//b", "/é 😀?q=a:b", "next/page", "?page=2", "#top"],
    fn(to) { html.safe_redirect_location(to) |> should.equal(Ok(to)) },
  )
  let files = [
    #(
      "ui/pages/go.lyngl",
      "module app/pages\n\npub fn Go(next: String = \"/\") {\n  Page.redirect(next)\n  return <p>no</p>\n}\n",
    ),
  ]
  use b <- bench.with("redirects", files, fn(b) {
    app.add_endpoint(
      b.app,
      "GET",
      "/api/go",
      "go",
      rpc.empty_attrs(),
      [],
      fn(req, _) {
        http.response_redirect(http.query_param(req, "next", "/"), 302)
      },
    )
  })
  let leads = fn(from, to) {
    let res = testing.get(b.tc, from <> "?next=" <> html.url_encode(to))
    #(to, http.response_header(res, "location"))
  }
  list.each(["/go", "/api/go"], fn(from) {
    leads(from, "/inside?a=1") |> should.equal(#("/inside?a=1", "/inside?a=1"))
    list.each(elsewhere, fn(to) {
      case string.trim(to) {
        // (the parameter's default)
        "" -> Nil
        _ -> leads(from, to) |> should.equal(#(to, ""))
      }
    })
  })
}

pub fn h08_h09_h10_http_and_static_guards_test() {
  should.be_error(http.validate_header("X-Test", "ok\r\nInjected: 1"))
  should.be_ok(http.validate_header("X-Test", "safe-value"))

  should.be_error(html.safe_redirect_location("https://evil.com/phish"))
  should.be_error(html.safe_redirect_location("//evil.com/phish"))
  should.be_ok(html.safe_redirect_location("/dashboard?tab=1"))
  // A browser drops tabs and newlines in an address, reads \\ as / and needs no // after a scheme
  list.each(
    [
      "/\t/other.example", "\t//other.example", "/\n/other.example",
      "/\r/other.example", "/\\other.example", "\\\\other.example",
      "http:/other.example", "https:other.example", "HTTPS:/other.example",
      "javascript:alert(1)", "mailto:a@other.example", "", " ",
    ],
    fn(to) {
      #(to, html.safe_redirect_location(to) |> is_error)
      |> should.equal(#(to, True))
      http.response_redirect(to, 302)
      |> http.response_header("location")
      |> should.equal("")
    },
  )
  list.each(["/", "/a//b", "/é?q=a:b", "next/page", "?page=2", "#top"], fn(to) {
    html.safe_redirect_location(to) |> should.equal(Ok(to))
  })

  let tmp_pub =
    ffi.temporary_folder() <> "/lyn-gleam-pub-" <> crypto.random_hex(4)
  let _ = ffi.mkdir_p(tmp_pub)
  let _ = ffi.write_file_utf8(tmp_pub <> "/hello.txt", "hi")
  let _ = ffi.write_file_utf8(tmp_pub <> "/.env", "SECRET=1")

  should.be_ok(http.serve_static_file("/hello.txt", tmp_pub, False))
  should.be_error(http.serve_static_file("/.env", tmp_pub, False))
  should.be_error(http.serve_static_file("/../etc/passwd", tmp_pub, False))
  ffi.rm_rf(tmp_pub)
}

// H-11..H-16: Session Fixation Rotation, RateLimiter, Fail-Closed Gate, PBKDF2, OAuth2 PKCE S256, JWT + Revocation
pub fn h11_to_h16_auth_ratelimit_oauth_jwt_test() {
  auth.session_reset()
  auth.reset()
  let req = http.new_request("GET", "/", [], <<>>, "127.0.0.1")
  let sid1 = auth.session_start(req)
  let sid2 = auth.session_regenerate(req)
  should.not_equal(sid1, sid2)

  // H-12 RateLimiter
  let r1 = middleware.rate_limit_hit("sec_bucket", 2, 60)
  let r2 = middleware.rate_limit_hit("sec_bucket", 2, 60)
  let r3 = middleware.rate_limit_hit("sec_bucket", 2, 60)
  should.be_true(r1.allowed)
  should.be_true(r2.allowed)
  should.be_false(r3.allowed)

  // H-13 Fail-closed Gates
  auth.set_user(JObj([#("id", JInt(1)), #("role", JStr("member"))]))
  should.be_false(auth.can("undefined_ability", []))

  // H-15 OAuth2 PKCE S256
  let #(auth_url, state, verifier0) =
    auth.oauth_begin(
      "cid",
      "https://idp.test/auth",
      "http://localhost/cb",
      "openid",
    )
  should.be_true(string.contains(auth_url, "code_challenge_method=S256"))
  let assert Ok(verifier) = auth.oauth_verify_state(state)
  verifier |> should.equal(verifier0)
  // Replay of same state fails!
  should.be_error(auth.oauth_verify_state(state))

  // H-16 JWT HS256 + revocation
  let secret = "0123456789abcdef0123456789abcdef"
  let assert Ok(tok) = auth.jwt_issue([#("sub", JStr("42"))], secret, 3600)
  let assert Ok(claims) = auth.jwt_verify(tok, secret)
  json.get_str(claims, "sub", "")
  |> should.equal("42")
  let jti = json.get_str(claims, "jti", "")
  auth.jwt_revoke(jti)
  should.be_error(auth.jwt_verify(tok, secret))
}

/// Where the file with the revoked tokens is damaged, nobody knows which they were: all that were made before are refused.
pub fn h16_revoked_tokens_whose_file_cannot_be_read_test() {
  let secret = "0123456789abcdef0123456789abcdef"
  let dir = ffi.temporary_folder() <> "/lyn-gleam-revoked"
  let path = dir <> "/sessions"
  let fresh = fn() {
    auth.session_reset()
    ffi.rm_rf(dir)
    let assert Ok(_) = ffi.mkdir_p(dir)
    auth.session_file(path) |> should.be_ok
  }
  let issue = fn() {
    let assert Ok(token) = auth.jwt_issue([#("sub", JStr("7"))], secret, 3600)
    let assert Ok(claims) = auth.jwt_verify(token, secret)
    #(token, json.get_str(claims, "jti", ""))
  }
  let good = fn(t: #(String, String)) {
    result.is_ok(auth.jwt_verify(t.0, secret))
  }
  let asides = fn() {
    list.count(result.unwrap(ffi.list_dir(dir), []), string.contains(
      _,
      "damaged-",
    ))
  }

  // A restart knows them, also after the server was killed
  use damage <- list.each([
    "none", "killed", "empty", "text", "half", "missing", "unreadable",
  ])
  fresh()
  let revoked = issue()
  let other = issue()
  list.repeat("other", 200)
  |> list.index_map(fn(name, i) { auth.jwt_revoke(name <> int.to_string(i)) })
  auth.jwt_revoke(revoked.1)
  damage_sessions(path, damage)
  auth.session_file(path) |> should.be_ok
  #(damage, good(revoked), good(other), asides())
  |> should.equal(case damage {
    "none" | "killed" -> #(damage, False, True, 0)
    _ -> #(damage, False, False, 1)
  })
  // Neither does the next start know which they were
  damage_sessions(path, "none")
  auth.session_file(path) |> should.be_ok
  good(revoked) |> should.be_false
  // (tokens carry whole seconds)
  ffi.sleep_ms(1100)
  good(issue()) |> should.be_true
  auth.session_reset()
  ffi.rm_rf(dir)
}

/// Lets go of the file as a server that ends, forgets what is in memory, and damages the file.
@external(erlang, "lyn_test_ffi", "damage_sessions")
fn damage_sessions(path: String, how: String) -> Nil

// H-18: ServiceMesh HMAC + Ed25519 + Replay Cache + Hop Cap (8)
pub fn h18_service_mesh_hmac_ed25519_replay_hop_test() {
  batteries.mesh_reset()
  let sec = "0123456789abcdef0123456789abcdef"
  should.be_ok(batteries.mesh_configure_hmac(sec))
  let assert Ok(hdrs) =
    batteries.mesh_sign_request(
      "orders",
      "POST",
      "/rpc",
      "{\"x\":1}",
      "hmac",
      1,
    )
  should.be_ok(batteries.mesh_verify_request(hdrs, "POST", "/rpc", "{\"x\":1}"))
  // Replay blocked!
  should.be_error(batteries.mesh_verify_request(
    hdrs,
    "POST",
    "/rpc",
    "{\"x\":1}",
  ))
  // Hop >= 8 blocked!
  should.be_error(batteries.mesh_sign_request(
    "a",
    "POST",
    "/rpc",
    "{}",
    "hmac",
    8,
  ))

  // Ed25519 asymmetric signing
  batteries.mesh_reset()
  let #(priv_k, pub_k) = crypto.ed25519_keygen()
  batteries.mesh_configure_ed25519("svc-a", priv_k, pub_k)
  let assert Ok(ed_hdrs) =
    batteries.mesh_sign_request(
      "svc-a",
      "POST",
      "/rpc",
      "{\"y\":2}",
      "ed25519",
      0,
    )
  should.be_ok(batteries.mesh_verify_request(
    ed_hdrs,
    "POST",
    "/rpc",
    "{\"y\":2}",
  ))
}

// H-21 / H-22 / H-25 / H-28 / H-29 / H-31: SQL ident, JSX security, Mail CRLF, MIME sniff, SSRF
pub fn h21_h25_h28_h29_h31_guards_test() {
  // H-21 SQL identifier injection rejected
  should.be_error(db.safe_ident("users; DROP TABLE users"))
  should.be_ok(db.safe_ident("user_accounts"))

  // H-25 Markup can't hold script: addresses, tags, text events, ways around it
  list.each(
    [
      "<a href=\"javascript:alert(1)\">x</a>",
      "<a href=\" JaVa\tscript:x\">x</a>", "<p>{eval('1+1')}</p>",
      "<p>{x.__proto__}</p>", "<p>{x[\"constructor\"]}</p>",
      "<script>alert(1)</script>", "<p onclick=\"alert(1)\">x</p>",
      "<p onClick=\"alert(1)\">x</p>", "<p srcdoc=\"x\">x</p>",
      "<p html={x}>x</p>", "<p onClick={() => e.innerHTML = x}>x</p>",
      "<p onClick={() => setTimeout(\"alert(1)\", 1)}>x</p>",
      "<p onClick={() => new Function(\"x\")}>x</p>",
    ],
    fn(markup) {
      compiler.compile_source(
        "pub fn Box(x) { return (" <> markup <> ") }",
        "t.lyngl",
      )
      |> should.be_error
    },
  )

  // H-28 Mailer CRLF header injection blocked
  batteries.mail_reset()
  batteries.mail_fake()
  should.be_error(batteries.mail_send(
    "a@b.com\r\nBcc: evil@x.com",
    "Hi",
    "Body",
  ))

  // H-29 Magic-byte MIME sniffer detects real PNG regardless of fake filename
  let png_magic = <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0>>
  html.sniff_mime(png_magic, "shell.php")
  |> should.equal("image/png")

  // H-31 SSRF guard blocks loopback, private RFC1918, link-local metadata 169.254.169.254
  should.be_error(html.validate_outbound_url("http://127.0.0.1/admin"))
  should.be_error(html.validate_outbound_url(
    "http://169.254.169.254/latest/meta-data/",
  ))
  should.be_error(html.validate_outbound_url("http://10.0.0.1/internal"))
  should.be_error(html.validate_outbound_url("file:///etc/passwd"))
  should.be_ok(html.validate_outbound_url("https://93.184.216.34/public"))

  // H-02 Fail-closed Admin in production
  env.set_var("APP_ENV", "production")
  admin.reset()
  let aid = app.create(ffi.temporary_folder() <> "/lyn-gleam-sec-adm")
  app.enable_admin(aid, "Prod Admin")
  let tc = testing.client(aid)
  // (who isn't signed in learns that first; admin_test asks for the header behind it)
  testing.get(tc, "/_lyn/admin/api/schema").status
  |> should.equal(401)
  testing.admin_api(tc, "GET", "/schema", JNull).status
  |> should.equal(401)
  env.unset_var("APP_ENV")
}

fn is_error(r: Result(a, b)) -> Bool {
  case r {
    Ok(_) -> False
    Error(_) -> True
  }
}

/// The address is read as the program that opens it reads it: its host doesn't end at
/// the first `/` only.
pub fn addresses_of_our_own_network_test() {
  let ask = html.validate_outbound_url
  list.each(
    [
      "http://localhost", "http://LOCALHOST?x", "http://localhost#x",
      "http://localhost.", "http://a.localhost:80/", "http://db.internal?x",
      "http://metadata.google.internal?x", "http://db.internal./",
      "http://a@localhost/", "http://a@b@localhost/", "http://%6cocalhost/",
      "http://localhost\\@x.example", "http://127.0.0.1?x", "http://127.9.9.9",
      "http://127.1", "http://2130706433", "http://0.0.0.0", "http://10.1.2.3",
      "http://172.16.0.1", "http://172.31.255.255#x", "http://100.64.0.1",
      "http://192.168.1.1", "http://169.254.169.254", "http://[::1]/",
      "http://[::1]?x", "http://[::]", "http://[fe80::1]", "http://[fd00::1]",
      "http://[::ffff:127.0.0.1]", "http://[::ffff:a00:1]", "http://[::1",
      "http://", "http:///x", "http://?x", "ftp://x.example", "//x.example",
      "javascript:x", "",
    ],
    fn(url) {
      case ask(url) {
        Error(why) -> string.contains(why, "SSRF blocked (H-31)")
        Ok(_) -> False
      }
      |> fn(refused) { #(url, refused) }
      |> should.equal(#(url, True))
    },
  )
  list.each(
    [
      "https://93.184.216.34/a?b#c", "https://93.184.216.34?b",
      "http://172.15.0.1/", "http://172.32.0.1", "http://100.63.0.1",
      "http://[2606:2800:220:1::1]:8080/",
    ],
    fn(url) { ask(url) |> should.equal(Ok(url)) },
  )
  // Names that begin like a network's address are names
  list.each(["fda.example", "fc.example", "10.example", "127.example"], fn(n) {
    #(n, html.is_private_ip(n)) |> should.equal(#(n, False))
  })
}
