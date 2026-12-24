//// The accounts of this app: the table users, and what the server functions of /login,
//// /register and /settings do. Of a password only its hash is kept.

import gleam/bit_array
import gleam/bool
import gleam/io
import gleam/result
import gleam/string
import lyn/auth
import lyn/crypto
import lyn/db
import lyn/ffi
import lyn/json.{type JVal, JBool, JNull, JObj, JStr}
import lyn/ssr

/// What a page gets: `{ ok, message }`.
type Answer =
  Result(String, String)

pub fn register() -> Nil {
  // Each request reads its user again, so one that was removed or lost a role loses access
  // at once
  auth.configure_resolver(fn() {
    case auth.session_get("user_id") {
      JNull -> JNull
      id ->
        db.first("SELECT id, name, email, role FROM users WHERE id = ?", [id])
        |> result.unwrap(JNull)
    }
  })
  auth.set_login_redirect("/login")

  // For pages: call("me"). A browser can't call these, only the server functions in ui/ can
  ssr.register_fn("me", fn(_args) { auth.user() })
  ssr.register_fn("sign_in", fn(args) { told(sign_in(args)) })
  ssr.register_fn("sign_up", fn(args) { told(sign_up(args)) })
  ssr.register_fn("sign_out", fn(_args) {
    auth.session_destroy()
    JBool(True)
  })
  ssr.register_fn("save_name", fn(args) { told(save_name(args)) })
  ssr.register_fn("save_password", fn(args) { told(save_password(args)) })
}

fn told(answer: Answer) -> JVal {
  let #(ok, message) = case answer {
    Ok(message) -> #(True, message)
    Error(message) -> #(False, message)
  }
  JObj([#("ok", JBool(ok)), #("message", JStr(message))])
}

/// The message, and the time it takes, don't tell whether the address has an account.
fn sign_in(args: List(JVal)) -> Answer {
  let assert [JStr(email), JStr(password)] = args
  let assert Ok(req) = auth.request()
  let email = clean_email(email)
  use <- bool.guard(
    !auth.signin_allowed(email, req),
    Error("Too many tries. Please wait a minute"),
  )
  let user =
    db.first("SELECT id, password_hash FROM users WHERE email = ?", [
      JStr(email),
    ])
  let right = case user {
    Ok(user) ->
      crypto.verify_password(password, json.get_str(user, "password_hash", ""))
    Error(_) -> {
      // (as slow as for an account that is there)
      let _ = crypto.hash_password(password)
      False
    }
  }
  case user, right {
    Ok(user), True -> begin(json.get(user, "id"))
    _, _ -> {
      auth.signin_failed(email, req)
      Error("Wrong email or password")
    }
  }
}

/// Makes an account with the role member, and signs it in.
fn sign_up(args: List(JVal)) -> Answer {
  let assert [JStr(name), JStr(email), JStr(password)] = args
  let email = clean_email(email)
  use name <- result.try(name_of(name))
  use <- bool.guard(
    bytes(email) > 254
      || !ffi.regex_match(email, "\\A[^@\\s]+@[^@\\s]+\\.[^@\\s]+\\z"),
    Error("This isn't an email address"),
  )
  use _ <- result.try(password_of(password))
  // The slow part comes first: an address that has an account is answered as late as a new one
  let hash = crypto.hash_password(password)
  let added =
    db.execute(
      "INSERT INTO users (name, email, password_hash) VALUES (?, ?, ?) ON CONFLICT (email) DO NOTHING",
      [JStr(name), JStr(email), JStr(hash)],
    )
  case added, db.first("SELECT id FROM users WHERE email = ?", [JStr(email)]) {
    Ok(#(1, _)), Ok(user) -> begin(json.get(user, "id"))
    Ok(_), _ ->
      Error(
        "This address can't be used. If it is yours, you may have an account already: sign in.",
      )
    Error(why), _ -> {
      io.println_error("sign_up: " <> why)
      Error("The account couldn't be made")
    }
  }
}

fn begin(id: JVal) -> Answer {
  let assert Ok(req) = auth.request()
  let _ = auth.session_regenerate(req)
  auth.session_put("user_id", id)
  Ok("")
}

// Whose account it is comes from the session, never from the browser.

fn save_name(args: List(JVal)) -> Answer {
  let assert [JStr(name)] = args
  use name <- result.try(name_of(name))
  db.execute("UPDATE users SET name = ? WHERE id = ?", [JStr(name), my_id()])
  |> result.replace("Saved")
  |> result.replace_error("The name couldn't be saved")
}

fn save_password(args: List(JVal)) -> Answer {
  let assert [JStr(old), JStr(new)] = args
  let hash =
    db.scalar_str("SELECT password_hash FROM users WHERE id = ?", [my_id()], "")
  use <- bool.guard(
    !crypto.verify_password(old, hash),
    Error("The current password is wrong"),
  )
  use _ <- result.try(password_of(new))
  db.execute("UPDATE users SET password_hash = ? WHERE id = ?", [
    JStr(crypto.hash_password(new)),
    my_id(),
  ])
  |> result.replace("The password was changed")
  |> result.replace_error("The password couldn't be changed")
}

/// The key of whoever is signed in.
pub fn my_id() -> JVal {
  json.get(auth.user(), "id")
}

fn clean_email(email: String) -> String {
  string.lowercase(string.trim(email))
}

fn name_of(name: String) -> Result(String, String) {
  let name = string.trim(name)
  case name == "" || string.length(name) > 100 {
    True -> Error("Give a name of at most 100 characters")
    False -> Ok(name)
  }
}

fn password_of(password: String) -> Result(Nil, String) {
  case string.length(password) < 8, bytes(password) > 1000 {
    True, _ -> Error("A password has at least 8 characters")
    _, True -> Error("This password is too long")
    _, _ -> Ok(Nil)
  }
}

fn bytes(text: String) -> Int {
  bit_array.byte_size(bit_array.from_string(text))
}
