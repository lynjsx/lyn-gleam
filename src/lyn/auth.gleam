//// Session Store + Fixation Rotation (H-11), CSRF Tokens, Auth & Fail-Closed Gates (H-13),
//// PBKDF2 Password Hashing (H-14), OAuth2 PKCE S256 (H-15), and JWT HS256 + Revocation (H-16).

import gleam/bool
import gleam/list
import gleam/option.{type Option, Some}
import gleam/result
import gleam/string
import lyn/crypto
import lyn/db
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/html
import lyn/http.{type Request, type Response}
import lyn/json.{type JVal, JInt, JNull, JObj, JStr}
import lyn/redact

const cur_secure_key = "cur_secure"

const cur_request_key = "lyn_auth_request"

const cur_sid_key = "cur_session_id"

const cur_pending_cookie_key = "cur_session_cookie"

const cur_user_key = "cur_auth_user"

const gate_prefix = "auth_gate:"

const resolver_key = "auth_user_resolver"

const login_redir_key = "auth_login_redirect"

const accounts_key = "auth_accounts"

const as_key = "_lyn_as"

const switched_key = "cur_switched"

// ============================================================================
// 1. Sessions (H-11: HttpOnly, SameSite=Lax, Secure on HTTPS, Fixation Rotation)
// ============================================================================

@external(erlang, "lyn_store_ffi", "session_new")
fn store_new(data: List(#(String, JVal))) -> String

@external(erlang, "lyn_store_ffi", "session_get")
fn store_get(sid: String) -> Result(List(#(String, JVal)), Nil)

@external(erlang, "lyn_store_ffi", "session_put")
fn store_put(sid: String, key: String, val: JVal) -> Bool

@external(erlang, "lyn_store_ffi", "session_forget")
fn store_forget(sid: String, key: String) -> Bool

@external(erlang, "lyn_store_ffi", "session_rotate")
fn store_rotate(sid: String, fresh: List(#(String, JVal))) -> String

@external(erlang, "lyn_store_ffi", "session_end")
fn store_end(sid: String) -> Nil

@external(erlang, "lyn_store_ffi", "remember")
fn store_remember(name: String, seconds: Int) -> Nil

@external(erlang, "lyn_store_ffi", "remembered")
fn store_remembered(name: String) -> Bool

@external(erlang, "lyn_store_ffi", "refused_until")
fn store_refused_until() -> Int

@external(erlang, "lyn_store_ffi", "reset")
fn store_reset() -> Nil

/// Keeps sessions and revoked tokens in a file (readable by its owner only), so that a
/// restart doesn't sign everybody out. `lyngl serve` does this by itself.
/// A file that is there and can't be read is moved aside, and a token that was made
/// before is refused: nobody knows any more whether it was revoked.
@external(erlang, "lyn_store_ffi", "open")
pub fn session_file(path: String) -> Result(Nil, String)

pub fn session_reset() -> Nil {
  store_reset()
  ffi.pdict_del(cur_sid_key)
  ffi.pdict_del(cur_pending_cookie_key)
}

/// The request that is being answered, for a function that a page calls with `call(…)`.
pub fn request() -> Result(Request, Nil) {
  ffi.pdict_get(cur_request_key)
  |> result.map(ffi.unsafe_coerce)
  |> result.replace_error(Nil)
}

/// Finds the visitor's session. A visitor without one gets none until something is
/// stored, so visits alone don't fill the memory. Returns the id, or "".
pub fn session_start(req: Request) -> String {
  ffi.pdict_put(cur_request_key, req)
  let sid = http.cookie(req, "lyn_session", "")
  ffi.pdict_put(cur_secure_key, req.scheme == "https")
  ffi.pdict_del(cur_pending_cookie_key)
  let valid =
    ffi.regex_match(sid, "\\A[0-9a-f]{48}\\z")
    && case store_get(sid) {
      Ok(_) -> True
      Error(_) -> False
    }
  let known = case valid {
    True -> sid
    False -> ""
  }
  ffi.pdict_put(cur_sid_key, known)
  known
}

fn use_session(sid: String) -> Nil {
  let secure = case ffi.pdict_get(cur_secure_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> False
  }
  ffi.pdict_put(cur_sid_key, sid)
  ffi.pdict_put(cur_pending_cookie_key, format_cookie(sid, secure))
}

fn format_cookie(sid: String, secure: Bool) -> String {
  let base = "lyn_session=" <> sid <> "; Path=/; HttpOnly; SameSite=Lax"
  case secure {
    True -> base <> "; Secure"
    False -> base
  }
}

pub fn session_id() -> String {
  case ffi.pdict_get(cur_sid_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> ""
  }
}

pub fn session_get(key: String) -> JVal {
  case session_id() {
    "" -> JNull
    sid ->
      case store_get(sid) {
        Ok(data) ->
          case list.key_find(data, key) {
            Ok(v) -> v
            Error(_) -> JNull
          }
        Error(_) -> JNull
      }
  }
}

pub fn session_get_str(key: String, default: String) -> String {
  case session_get(key) {
    JNull -> default
    v -> json.as_str(v)
  }
}

pub fn session_get_int(key: String, default: Int) -> Int {
  case session_get(key) {
    JNull -> default
    v -> json.as_int(v, default)
  }
}

/// Stores a value. A visitor without a session gets one now. A session that was ended
/// meanwhile (signed out in another tab) is not brought back.
pub fn session_put(key: String, val: JVal) -> Nil {
  case session_id() {
    "" -> use_session(store_new([fresh_csrf(), #(key, val)]))
    sid -> {
      let _ = store_put(sid, key, val)
      Nil
    }
  }
}

pub fn session_forget(key: String) -> Nil {
  case session_id() {
    "" -> Nil
    sid -> {
      let _ = store_forget(sid, key)
      Nil
    }
  }
}

fn fresh_csrf() -> #(String, JVal) {
  #("_csrf", JStr(crypto.random_hex(24)))
}

/// The session's token for `X-CSRF-Token`, or "" while there is no session.
pub fn csrf_token() -> String {
  session_get_str("_csrf", "")
}

pub fn verify_csrf(token: String) -> Bool {
  let expected = csrf_token()
  token != "" && expected != "" && crypto.constant_time_eq(token, expected)
}

/// H-11: A new session id and CSRF token for the same data. Call it when somebody
/// signs in, so that an id known from before is worthless.
pub fn session_regenerate(_req: Request) -> String {
  let sid = store_rotate(session_id(), [fresh_csrf()])
  use_session(sid)
  sid
}

/// Ends the session: its cookie, copies included, is worthless from now on.
pub fn session_destroy() -> Nil {
  case session_id() {
    "" -> Nil
    sid -> store_end(sid)
  }
  ffi.pdict_put(cur_sid_key, "")
  ffi.pdict_put(cur_user_key, JNull)
  ffi.pdict_put(
    cur_pending_cookie_key,
    "lyn_session=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0",
  )
}

/// Against guessing passwords: False after five failed sign-ins for one account, or
/// twenty from one address, within a minute. Count failures with `signin_failed`.
pub fn signin_allowed(login: String, req: Request) -> Bool {
  hits("signin:" <> string.lowercase(login), 0) < 5
  && hits("signin-ip:" <> http.network(req.remote_addr), 0) < 20
}

pub fn signin_failed(login: String, req: Request) -> Nil {
  hits("signin:" <> string.lowercase(login), 1)
  hits("signin-ip:" <> http.network(req.remote_addr), 1)
  Nil
}

fn hits(name: String, add: Int) -> Int {
  ffi.hit(name, 60, add).0
}

pub fn apply_pending_cookie(res: Response) -> Response {
  case ffi.pdict_get(cur_pending_cookie_key) {
    Ok(v) -> {
      let cookie_val: String = ffi.unsafe_coerce(v)
      ffi.pdict_del(cur_pending_cookie_key)
      http.add_header(res, "Set-Cookie", cookie_val)
    }
    Error(_) -> res
  }
}

// ============================================================================
// 2. Auth, Fail-Closed Gates (H-13) & Password Stripping
// ============================================================================

pub fn reset() -> Nil {
  ffi.kv_clear_prefix(gate_prefix)
  ffi.kv_del(resolver_key)
  ffi.kv_del(login_redir_key)
  ffi.kv_clear_prefix(accounts_key)
  ffi.pdict_del(cur_user_key)
}

pub fn configure_resolver(resolver: fn() -> JVal) -> Nil {
  ffi.kv_put(resolver_key, resolver)
}

pub fn set_login_redirect(path: String) -> Nil {
  ffi.kv_put(login_redir_key, path)
}

pub fn login_redirect() -> String {
  case ffi.kv_get(login_redir_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> "/login"
  }
}

/// Called when a request begins: who asks isn't known yet. `user` finds out, once, when
/// something wants to know: that can take the database, which many pages don't need.
pub fn begin_request() -> Nil {
  ffi.pdict_del(cur_user_key)
  ffi.pdict_del(switched_key)
}

pub fn authenticate_from_request(_req: Request) -> JVal {
  authenticate()
}

pub fn set_user(u: JVal) -> Nil {
  ffi.pdict_put(cur_user_key, u)
}

pub fn user() -> JVal {
  case ffi.pdict_get(cur_user_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> authenticate()
  }
}

fn authenticate() -> JVal {
  let u = resolve_user()
  ffi.pdict_put(cur_user_key, u)
  u
}

fn resolve_user() -> JVal {
  let own = own_user()
  case switched_to(own) {
    Ok(account) -> {
      ffi.pdict_put(switched_key, True)
      account
    }
    Error(_) -> {
      ffi.pdict_del(switched_key)
      own
    }
  }
}

/// Who signed in to the app in this session.
fn own_user() -> JVal {
  case ffi.kv_get(resolver_key) {
    Ok(v) -> {
      let resolver: fn() -> JVal = ffi.unsafe_coerce(v)
      resolver()
    }
    Error(_) -> session_get("_auth_user")
  }
}

// --- Accounts, and trying the app as another one (Studio, in development) ---

/// How Studio finds the accounts of an app without a `users` table: the first `limit`
/// of them.
pub fn use_accounts(accounts: fn(Int) -> List(JVal)) -> Nil {
  ffi.kv_put(accounts_key, accounts)
}

/// As `use_accounts`, for when there is no `users` table either.
pub fn suggest_accounts(accounts: fn(Int) -> List(JVal)) -> Nil {
  ffi.kv_put(accounts_key <> ":suggested", accounts)
}

fn accounts_of(key: String, limit: Int) -> Result(List(JVal), Nil) {
  use f <- result.map(ffi.kv_get(key))
  let list_them: fn(Int) -> List(JVal) = ffi.unsafe_coerce(f)
  list_them(limit)
}

/// Whether there is a `users` table; an error when that can't be told.
fn has_users_table() -> Result(Bool, String) {
  use <- bool.guard(!db.is_configured(), Ok(False))
  db.columns("users")
  |> result.map(list.any(_, fn(c) { c.name == "id" }))
}

/// The app's accounts, without their passwords. None while they can't be read:
/// `read_accounts` tells why.
pub fn accounts(limit: Int) -> List(JVal) {
  read_accounts(limit) |> result.unwrap([])
}

/// As `accounts`, or why they can't be read.
pub fn read_accounts(limit: Int) -> Result(List(JVal), String) {
  case accounts_of(accounts_key, limit) {
    Ok(own) -> Ok(own)
    Error(_) -> {
      use there <- result.try(has_users_table())
      case there {
        True ->
          db.query("SELECT * FROM users ORDER BY id LIMIT ?", [JInt(limit)])
        False ->
          accounts_of(accounts_key <> ":suggested", limit)
          |> result.unwrap([])
          |> Ok
      }
    }
  }
  |> result.map(fn(all) { list.take(all, limit) |> list.map(without_secrets) })
}

/// The account with this id (as text), or this email address when the id is "".
pub fn find_account(id: String, email: String) -> Result(JVal, Nil) {
  look_up_account(id, email)
  |> result.replace_error(Nil)
  |> result.try(option.to_result(_, Nil))
}

/// As `find_account`, or why the accounts can't be read.
pub fn look_up_account(
  id: String,
  email: String,
) -> Result(Option(JVal), String) {
  let is_it = fn(u) {
    case id {
      "" ->
        string.lowercase(json.get_str(u, "email", ""))
        == string.lowercase(email)
      _ -> json.get(u, "id") != JNull && json.get_str(u, "id", "") == id
    }
  }
  let from_list = fn(key) {
    accounts_of(key, 10_000)
    |> result.try(list.find(_, is_it))
    |> option.from_result
  }
  case ffi.kv_get(accounts_key) {
    Ok(_) -> Ok(from_list(accounts_key))
    Error(_) -> {
      use there <- result.try(has_users_table())
      use rows <- result.map(case there, id {
        False, _ -> Ok([])
        True, "" ->
          db.query("SELECT * FROM users WHERE lower(email) = lower(?) LIMIT 1", [
            JStr(email),
          ])
        // (7 and "7" are the same row's id, "7x" isn't 7)
        True, _ ->
          db.query("SELECT * FROM users WHERE CAST(id AS TEXT) = ? LIMIT 1", [
            JStr(id),
          ])
      })
      case rows {
        [row, ..] -> Some(row)
        [] -> from_list(accounts_key <> ":suggested")
      }
    }
  }
  |> result.map(option.map(_, without_secrets))
}

/// An account as a page may show it: no password, token or secret in it.
pub fn without_secrets(u: JVal) -> JVal {
  case u {
    JObj(pairs) -> JObj(list.filter(pairs, fn(p) { !redact.is_sensitive(p.0) }))
    _ -> u
  }
}

/// From now on this session sees the app as this account does; `stop_impersonating`
/// ends it, and so does another sign-in. Only in development.
pub fn impersonate(account: JVal) -> Nil {
  let own = own_user()
  session_put(
    as_key,
    JObj([
      #("id", JStr(json.get_str(account, "id", ""))),
      #("by", JStr(json.get_str(own, "id", ""))),
    ]),
  )
  let _ = authenticate()
  Nil
}

pub fn stop_impersonating() -> Nil {
  session_forget(as_key)
  let _ = authenticate()
  Nil
}

pub fn is_impersonating() -> Bool {
  let _ = user()
  ffi.pdict_get(switched_key) != Error(Nil)
}

/// The id of the account that signed in before switching, `JNull` for a visitor.
pub fn impersonator_id() -> JVal {
  case is_impersonating() {
    True -> json.get(own_user(), "id")
    False -> JNull
  }
}

/// The account that Studio switched this session to: still there, and the visitor still
/// who asked for it.
fn switched_to(own: JVal) -> Result(JVal, Nil) {
  case env.is_production(), session_get(as_key) {
    False, JObj(_) as switched -> {
      let id = json.get_str(switched, "id", "")
      case json.get_str(switched, "by", "") == json.get_str(own, "id", "") {
        True if id != "" -> find_account(id, "")
        _ -> Error(Nil)
      }
    }
    _, _ -> Error(Nil)
  }
}

pub fn is_authenticated() -> Bool {
  user() != JNull
}

pub fn strip_password(u: JVal) -> JVal {
  case u {
    JObj(pairs) ->
      JObj(
        list.filter(pairs, fn(p) { p.0 != "password" && p.0 != "password_hash" }),
      )
    other -> other
  }
}

/// H-13: Register a named ability gate. Unknown abilities fail closed (False).
pub fn define_gate(
  ability: String,
  check: fn(JVal, List(JVal)) -> Bool,
) -> Nil {
  ffi.kv_put(gate_prefix <> ability, check)
}

pub fn gate_names() -> List(String) {
  ffi.kv_keys_prefix(gate_prefix)
  |> list.map(fn(k) { exact.drop_start(k, exact.length(gate_prefix)) })
}

pub fn can(ability: String, args: List(JVal)) -> Bool {
  can_for(ability, args, user())
}

pub fn can_for(ability: String, args: List(JVal), u: JVal) -> Bool {
  case u == JNull {
    True -> False
    False ->
      case ffi.kv_get(gate_prefix <> ability) {
        Ok(v) -> {
          let check: fn(JVal, List(JVal)) -> Bool = ffi.unsafe_coerce(v)
          check(u, args)
        }
        Error(_) -> False
      }
  }
}

// ============================================================================
// 3. OAuth2 PKCE S256 (H-15)
// ============================================================================

pub fn oauth_begin(
  client_id: String,
  auth_url: String,
  redirect_uri: String,
  scope: String,
) -> #(String, String, String) {
  let state = crypto.random_hex(16)
  let verifier = crypto.random_hex(32)
  let enc = html.url_encode
  let challenge = crypto.pkce_s256_challenge(verifier)
  // In the visitor's own session: somebody else's link can't finish this sign-in.
  session_put(
    "_oauth",
    JObj([
      #("state", JStr(state)),
      #("verifier", JStr(verifier)),
      #("until", JInt(ffi.now_sec() + 600)),
    ]),
  )
  let url =
    auth_url
    <> case exact.contains(auth_url, "?") {
      True -> "&"
      False -> "?"
    }
    <> "response_type=code&client_id="
    <> enc(client_id)
    <> "&redirect_uri="
    <> enc(redirect_uri)
    <> "&scope="
    <> enc(scope)
    <> "&state="
    <> state
    <> "&code_challenge="
    <> challenge
    <> "&code_challenge_method=S256"
  #(url, state, verifier)
}

/// Checks the `state` that came back. It works once, for ten minutes, and only in the
/// session that began the sign-in. Returns the code verifier.
pub fn oauth_verify_state(state: String) -> Result(String, String) {
  let pending = session_get("_oauth")
  session_forget("_oauth")
  let expected = json.get_str(pending, "state", "")
  case
    expected != ""
    && crypto.constant_time_eq(state, expected)
    && ffi.now_sec() <= json.get_int(pending, "until", 0)
  {
    True -> Ok(json.get_str(pending, "verifier", ""))
    False -> Error("Invalid or expired OAuth2 state (H-15)")
  }
}

// ============================================================================
// 4. JWT HS256 with Revocation List (H-16)
// ============================================================================

/// A signed token for `use_for` ("access", "password-reset" …). `jwt_verify` accepts
/// it only for that same purpose.
pub fn jwt_issue_for(
  use_for: String,
  claims: List(#(String, JVal)),
  secret: String,
  ttl_sec: Int,
) -> Result(String, String) {
  case env.check_secret(secret, "JWT secret") {
    Error(e) -> Error(e)
    Ok(_) -> {
      let now = ffi.now_sec()
      let payload =
        claims
        |> list.key_set("iat", JInt(now))
        |> list.key_set("exp", JInt(now + ttl_sec))
        |> list.key_set("jti", JStr(crypto.random_hex(12)))
        |> list.key_set("use", JStr(use_for))
      let part = fn(text) { crypto.b64url_encode(ffi.bin_from_utf8(text)) }
      let signed =
        part("{\"alg\":\"HS256\",\"typ\":\"JWT\"}")
        <> "."
        <> part(json.encode(JObj(payload)))
      Ok(signed <> "." <> crypto.hmac_sha256_b64url(secret, signed))
    }
  }
}

pub fn jwt_issue(
  claims: List(#(String, JVal)),
  secret: String,
  ttl_sec: Int,
) -> Result(String, String) {
  jwt_issue_for("access", claims, secret, ttl_sec)
}

/// Checks an access token: signature, end date, purpose, revocation.
pub fn jwt_verify(token: String, secret: String) -> Result(JVal, String) {
  jwt_verify_for("access", token, secret)
}

pub fn jwt_verify_for(
  use_for: String,
  token: String,
  secret: String,
) -> Result(JVal, String) {
  use _ <- result.try(env.check_secret(secret, "JWT secret"))
  use #(header, payload) <- result.try(case exact.split(token, ".") {
    [h, p, sig] ->
      case
        crypto.constant_time_eq(
          sig,
          crypto.hmac_sha256_b64url(secret, h <> "." <> p),
        )
      {
        True -> Ok(#(h, p))
        False -> Error("Invalid JWT signature (H-16)")
      }
    _ -> Error("Malformed JWT")
  })
  use h <- result.try(jwt_part(header))
  use claims <- result.try(jwt_part(payload))
  let jti = json.get_str(claims, "jti", "")
  let problem = case
    json.get_str(h, "alg", "") == "HS256",
    json.get(claims, "exp"),
    json.get_str(claims, "use", "access") == use_for
  {
    False, _, _ -> "Unsupported JWT algorithm (H-16)"
    _, JInt(exp), True -> {
      let until = store_refused_until()
      let revoked =
        jti != ""
        && {
          is_jwt_revoked(jti)
          || until > 0
          && json.get_int(claims, "iat", 0) <= until
        }
      case ffi.now_sec() >= exp, revoked {
        True, _ -> "JWT expired (H-16)"
        _, True -> "JWT revoked (H-16)"
        False, False -> ""
      }
    }
    _, JInt(_), False -> "JWT made for something else (H-16)"
    _, _, _ -> "JWT without an end date (H-16)"
  }
  case problem {
    "" -> Ok(claims)
    p -> Error(p)
  }
}

fn jwt_part(part: String) -> Result(JVal, String) {
  crypto.b64url_decode(part)
  |> result.try(ffi.utf8_from_bin)
  |> result.try(json.parse)
  |> result.replace_error("Malformed JWT")
}

/// Refuses a token from now on. Remembered for 400 days.
pub fn jwt_revoke(jti: String) -> Nil {
  store_remember("jwt:" <> jti, 34_560_000)
}

pub fn is_jwt_revoked(jti: String) -> Bool {
  store_remembered("jwt:" <> jti)
}
