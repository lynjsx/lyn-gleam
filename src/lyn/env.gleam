//// Settings from the environment and `.env`, secrets kept out of sight, and keys of their
//// own for each purpose (H-01..H-03).
////
//// A value set by the code (`set_var`) comes first, then the process environment, then
//// `.env`.

import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/result
import gleam/string
import lyn/ffi

const env_prefix = "env:"

const file_prefix = "dotenv:"

pub fn reset() -> Nil {
  ffi.kv_clear_prefix(env_prefix)
  ffi.kv_clear_prefix(file_prefix)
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

pub fn is_production() -> Bool {
  let e = string.lowercase(string.trim(get("APP_ENV", "development")))
  e == "production" || e == "prod"
}

/// Reads a `.env` file. What the process already has wins over the file.
pub fn load(path: String) -> Result(Nil, String) {
  use bytes <- result.map(ffi.read_file_bin(path))
  // (it is UTF-8 text; one that isn't is read as Latin-1)
  let content =
    ffi.utf8_from_bin(bytes) |> result.lazy_unwrap(fn() { ffi.latin1(bytes) })
  // (Windows editors may start the file with a byte order mark)
  case content {
    "\u{FEFF}" <> rest -> rest
    _ -> content
  }
  |> string.replace("\r\n", "\n")
  |> string.split("\n")
  |> list.each(fn(raw) {
    let line = case string.trim(raw) {
      "export " <> rest -> string.trim(rest)
      line -> line
    }
    case string.starts_with(line, "#"), string.split_once(line, "=") {
      False, Ok(#(k, v)) -> {
        let key = string.trim(k)
        let value = strip_quotes(string.trim(v))
        // (a variable can't be called "" or "A B", nor hold a NUL)
        case
          ffi.regex_match(key, "\\A[A-Za-z_][A-Za-z0-9_.]*\\z")
          && !string.contains(value, "\u{0000}")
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
  |> list.map(string.drop_start(_, string.length(file_prefix)))
  |> list.sort(string.compare)
}

/// The names of the variables that the code set.
pub fn set_keys() -> List(String) {
  ffi.kv_keys_prefix(env_prefix)
  |> list.map(string.drop_start(_, string.length(env_prefix)))
}

fn strip_quotes(s: String) -> String {
  let quoted = fn(q) {
    string.length(s) >= 2 && string.starts_with(s, q) && string.ends_with(s, q)
  }
  case quoted("\"") || quoted("'") {
    True -> string.slice(s, 1, string.length(s) - 2)
    False -> s
  }
}

pub fn is_sensitive_key(key: String) -> Bool {
  let u = string.uppercase(key)
  list.any(
    ["SECRET", "PASSWORD", "PASSWD", "TOKEN", "KEY", "CREDENTIAL", "PRIVATE"],
    fn(needle) { string.contains(u, needle) },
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
  let keep = case string.length(value) {
    n if n < 8 -> 0
    n if n < 16 -> 2
    _ -> 4
  }
  case value {
    "" -> ""
    _ ->
      string.slice(value, 0, keep)
      <> dots
      <> string.slice(value, string.length(value) - keep, keep)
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

/// Where an app keeps its database and files: `LYN_DATA_DIR`, or `database` in the
/// project (`data` in projects from before that was the place).
pub fn data_dir(project_dir: String) -> String {
  case string.trim(get("LYN_DATA_DIR", "")) {
    "" ->
      case
        ffi.is_dir(project_dir <> "/data")
        && !ffi.is_dir(project_dir <> "/database")
      {
        False -> project_dir <> "/database"
        True -> {
          notice("The data folder is now database/ (data/ is still read)")
          project_dir <> "/data"
        }
      }
    dir -> dir
  }
}

/// H-03: Enforce >= 32 bytes & reject placeholder secrets.
pub fn check_secret(secret: String, label: String) -> Result(Nil, String) {
  let trimmed = string.trim(secret)
  let lower = string.lowercase(trimmed)
  let weak =
    trimmed == ""
    || ffi.bin_size(ffi.bin_from_utf8(trimmed)) < 32
    || string.contains(lower, "changeme")
    || string.contains(lower, "secret_here")
    || string.contains(lower, "your-secret")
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
  |> string.split(",")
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
