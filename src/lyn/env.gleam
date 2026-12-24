//// Settings from the environment and `.env`, secrets kept out of sight, and keys of their
//// own for each purpose (H-01..H-03).
////
//// A value set by the code (`set_var`) comes first, then the process environment, then
//// `.env`.

import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/result
import gleam/string
import lyn/exact
import lyn/ffi

const env_prefix = "env:"

const file_prefix = "dotenv:"

const unread_key = "env_file_unread"

const said_key = "env_stage_said"

pub fn reset() -> Nil {
  ffi.kv_clear_prefix(env_prefix)
  ffi.kv_clear_prefix(file_prefix)
  ffi.kv_del(unread_key)
  ffi.kv_del(said_key)
}

pub fn set_var(key: String, value: String) -> Nil {
  ffi.kv_put(env_prefix <> key, value)
}

pub fn unset_var(key: String) -> Nil {
  ffi.kv_del(env_prefix <> key)
}

pub fn get(key: String, default: String) -> String {
  let text = fn(v: Dynamic) -> String { ffi.unsafe_coerce(v) }
  ffi.kv_get(env_prefix <> key)
  |> result.map(text)
  |> result.lazy_or(fn() { ffi.env_get(key) })
  |> result.lazy_or(fn() { ffi.kv_get(file_prefix <> key) |> result.map(text) })
  |> result.unwrap(default)
}

/// As `get`, without what `.env` says.
pub fn get_outside_file(key: String, default: String) -> String {
  case ffi.kv_get(env_prefix <> key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> result.unwrap(ffi.env_get(key), default)
  }
}

/// Names of an environment where somebody develops or tests.
const development = ["development", "dev", "local", "test", "testing"]

/// `APP_ENV` says so. A name that isn't known (`staging`, or `prodution`) counts as
/// production too, and the terminal says so once. Without a name it is development, unless
/// `.env` is there and can't be read: then nobody knows what it says.
pub fn is_production() -> Bool {
  case stage() {
    "" -> result.is_ok(ffi.kv_get(unread_key))
    name ->
      case list.contains(development, string.lowercase(name)) {
        True -> False
        False -> {
          say_unknown()
          True
        }
      }
  }
}

fn stage() -> String {
  string.trim(get("APP_ENV", ""))
}

/// What to tell a developer when this is production only because the name isn't known.
pub fn unknown_stage() -> Result(String, Nil) {
  let name = stage()
  case
    name == ""
    || list.contains(
      ["production", "prod", ..development],
      string.lowercase(name),
    )
  {
    True -> Error(Nil)
    False ->
      Ok(
        "APP_ENV="
        <> ffi.regex_replace_all(
          exact.slice(name, 0, 60),
          "[^\\x20-\\x7E]+",
          "?",
        )
        <> " counts as production. Where you develop, write local, development or test",
      )
  }
}

fn say_unknown() -> Nil {
  case unknown_stage() {
    Error(_) -> Nil
    Ok(note) ->
      case ffi.kv_get(said_key) {
        Ok(said) ->
          case ffi.unsafe_coerce(said) == note {
            True -> Nil
            False -> say(note)
          }
        Error(_) -> say(note)
      }
  }
}

fn say(note: String) -> Nil {
  ffi.kv_put(said_key, note)
  ffi.write_stderr("[lyn] " <> note <> "\n")
}

/// Reads the `.env` of a project, when there is one. One that is there and can't be read is
/// an error: the app would run with another database, or as if it were in development.
pub fn load_project(folder: String) -> Result(Nil, String) {
  let path = folder <> "/.env"
  use <- bool.guard(
    !ffi.file_exists(path) && !ffi.is_symlink(path),
    Ok(ffi.kv_del(unread_key)),
  )
  case load(path) {
    Ok(_) -> Ok(ffi.kv_del(unread_key))
    Error(why) -> {
      ffi.kv_put(unread_key, True)
      Error(
        path
        <> " can't be read ("
        <> why
        <> "). Let this user read it, or remove it: without it the app would run with other settings",
      )
    }
  }
}

@external(erlang, "lyn_beam_ffi", "text_lines")
fn text_lines(bytes: BitArray) -> List(String)

@external(erlang, "lyn_beam_ffi", "without_blanks")
fn without_blanks(text: String) -> String

/// Reads a `.env` file. What the process already has wins over the file.
/// It is UTF-8 text; a line that isn't is read as Latin-1.
pub fn load(path: String) -> Result(Nil, String) {
  use bytes <- result.try(ffi.read_file_bin(path))
  // (Windows editors may start the file with a byte order mark)
  use bytes <- result.map(case bytes {
    <<0xEF, 0xBB, 0xBF, rest:bytes>> -> Ok(rest)
    // (none of its names would be found, and nobody would hear of it)
    <<0xFF, 0xFE, _:bytes>> | <<0xFE, 0xFF, _:bytes>> ->
      Error("it is UTF-16: save it as UTF-8")
    _ -> Ok(bytes)
  })
  text_lines(bytes)
  |> list.each(fn(raw) {
    let line = case without_blanks(raw) {
      "export " <> rest | "export\t" <> rest -> without_blanks(rest)
      line -> line
    }
    case string.starts_with(line, "#"), exact.split_once(line, "=") {
      False, Ok(#(k, v)) -> {
        let key = without_blanks(k)
        let value = plain_value(without_blanks(v))
        // (a variable can't be called "" or "A B", nor hold a NUL)
        case
          ffi.regex_match(key, "\\A[A-Za-z_][A-Za-z0-9_.]*\\z")
          && !exact.contains(value, "\u{0000}")
        {
          True -> ffi.kv_put(file_prefix <> key, value)
          False -> Nil
        }
      }
      _, _ -> Nil
    }
  })
}

/// The names of the variables that `.env` files set, in order.
pub fn file_keys() -> List(String) {
  ffi.kv_keys_prefix(file_prefix)
  |> list.map(exact.drop_start(_, exact.length(file_prefix)))
  |> list.sort(string.compare)
}

/// The names of the variables that the code set.
pub fn set_keys() -> List(String) {
  ffi.kv_keys_prefix(env_prefix)
  |> list.map(exact.drop_start(_, exact.length(env_prefix)))
}

/// A value without its quotes and without a comment behind it. In quotes, `#` is a
/// character as any other.
fn plain_value(text: String) -> String {
  // (no `string.drop_start` and the like: a quote and an accent after it are one
  // character to them)
  let quoted = fn(rest, q) {
    use #(inner, rest) <- result.try(exact.split_once(rest, q))
    if_comment(rest, inner)
  }
  // ("it's" in one pair of quotes, or what isn't closed)
  let around = fn(q) {
    case ffi.regex_find_all(text, "(?s)\\A" <> q <> "(.*)" <> q <> "\\z") {
      [[inner, ..], ..] -> Ok(inner)
      _ -> Error(Nil)
    }
  }
  case text {
    "\"" <> rest -> quoted(rest, "\"") |> result.lazy_or(fn() { around("\"") })
    "'" <> rest -> quoted(rest, "'") |> result.lazy_or(fn() { around("'") })
    _ -> Error(Nil)
  }
  |> result.lazy_unwrap(fn() {
    ffi.regex_replace_all(text, "(?s)(?:\\A|\\s+)#.*\\z", "")
  })
}

/// (nothing but a comment may follow the closing quote)
fn if_comment(rest: String, value: String) -> Result(String, Nil) {
  case without_blanks(rest) {
    "" -> Ok(value)
    "#" <> _ if rest != "" ->
      case string.starts_with(rest, "#") {
        True -> Error(Nil)
        False -> Ok(value)
      }
    _ -> Error(Nil)
  }
}

pub fn is_sensitive_key(key: String) -> Bool {
  let u = string.uppercase(key)
  list.any(
    ["SECRET", "PASSWORD", "PASSWD", "TOKEN", "KEY", "CREDENTIAL", "PRIVATE"],
    fn(needle) { exact.contains(u, needle) },
  )
}

pub fn mask_value(key: String, val: String) -> String {
  case is_sensitive_key(key) {
    True ->
      case val == "" {
        True -> ""
        False -> "********"
      }
    False -> val
  }
}

/// Every variable of `.env` with the middle of its value hidden: `base••••••••21f3`. A
/// value of fewer than 8 characters is hidden whole, so that the ends never give most of
/// it away, nor its length.
pub fn masked_all() -> List(#(String, String)) {
  use key <- list.map(file_keys())
  #(key, mask_middle(get(key, "")))
}

/// The value of a variable that `.env` set, whole: for Studio, when the developer asks.
pub fn file_value(key: String) -> Result(String, Nil) {
  case list.contains(file_keys(), key) {
    True -> Ok(get(key, ""))
    False -> Error(Nil)
  }
}

pub fn mask_middle(value: String) -> String {
  let dots = "••••••••"
  let keep = case exact.length(value) {
    n if n < 8 -> 0
    n if n < 16 -> 2
    _ -> 4
  }
  case value {
    "" -> ""
    _ ->
      exact.slice(value, 0, keep)
      <> dots
      <> exact.slice(value, exact.length(value) - keep, keep)
  }
}

/// Says something once per run on standard error: an older name that is still read, a
/// setting with a wrong value.
pub fn notice(text: String) -> Nil {
  let key = "notice:" <> text
  case ffi.kv_get(key) {
    Ok(_) -> Nil
    Error(_) -> {
      ffi.kv_put(key, True)
      ffi.write_stderr(text <> "\n")
    }
  }
}

/// Says something on standard error at most once in so many seconds, for what each request
/// finds out again. `about` tells one such thing from another.
pub fn notice_again(about: String, seconds: Int, text: String) -> Nil {
  let key = "notice:again:" <> about
  let now = ffi.now_sec()
  let last: Int = case ffi.kv_get(key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> 0
  }
  use <- bool.guard(now - last < seconds, Nil)
  ffi.kv_put(key, now)
  ffi.write_stderr(text <> "\n")
}

/// Where an app keeps its database and files: `LYN_DATA_DIR`, or `database` in the
/// project (`data` in projects from before that was the place).
pub fn data_dir(project_dir: String) -> String {
  case string.trim(get("LYN_DATA_DIR", "")) {
    "" -> {
      let old = project_dir <> "/data"
      let new = project_dir <> "/database"
      // (`lyngl make:migration` makes database/ in an app whose data is in data/)
      let still_old =
        ffi.is_dir(old)
        && { !ffi.is_dir(new) || { has_database(old) && !has_database(new) } }
      use <- bool.guard(!still_old, new)
      notice("The data folder is now database/ (data/ is still read)")
      old
    }
    dir -> dir
  }
}

fn has_database(dir: String) -> Bool {
  ffi.list_dir(dir)
  |> result.unwrap([])
  |> list.any(fn(file) {
    list.any([".sqlite", ".sqlite3", ".db", ".db3"], string.ends_with(file, _))
  })
}

/// H-03: Enforce >= 32 bytes & reject placeholder secrets.
pub fn check_secret(secret: String, label: String) -> Result(Nil, String) {
  let trimmed = string.trim(secret)
  let lower = string.lowercase(trimmed)
  let weak =
    trimmed == ""
    || ffi.bin_size(ffi.bin_from_utf8(trimmed)) < 32
    || exact.contains(lower, "changeme")
    || exact.contains(lower, "secret_here")
    || exact.contains(lower, "your-secret")
    || lower == "00000000000000000000000000000000"
  case weak {
    True ->
      Error(
        label
        <> " must be at least 32 random bytes and not a placeholder (H-03)",
      )
    False -> Ok(Nil)
  }
}

/// H-03: Write sensitive files (.env, keys) with mode 0600.
pub fn write_private_file(
  path: String,
  content: String,
) -> Result(Nil, String) {
  ffi.write_private_file(path, content)
}

/// A comma-separated setting as a list, in lower case.
pub fn list(name: String) -> List(String) {
  get(name, "")
  |> exact.split(",")
  |> list.map(fn(x) { string.lowercase(string.trim(x)) })
  |> list.filter(fn(x) { x != "" })
}

/// A key of its own for each purpose, made from APP_KEY. Without APP_KEY a developer's
/// server makes one up that lasts until it stops; in production that is an error.
pub fn key_for(purpose: String) -> Result(String, String) {
  let master = case get("APP_KEY", ""), is_production() {
    "", False ->
      case ffi.kv_get("env_key:made_up") {
        Ok(v) -> Ok(ffi.unsafe_coerce(v))
        Error(_) -> {
          ffi.kv_put("env_key:made_up", ffi.random_hex(32))
          case ffi.kv_get("env_key:made_up") {
            Ok(v) -> Ok(ffi.unsafe_coerce(v))
            Error(_) -> Error("No key")
          }
        }
      }
    key, _ ->
      case check_secret(key, "APP_KEY") {
        Ok(_) -> Ok(key)
        Error(e) -> Error(e)
      }
  }
  case master {
    Ok(key) -> Ok(ffi.hmac_sha256_hex(key, "lyn:" <> purpose))
    Error(e) -> Error(e)
  }
}
