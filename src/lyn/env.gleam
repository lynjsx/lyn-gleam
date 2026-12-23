//// Environment Loader, Secret Masking, 32-Byte Strength Guard & 0600 Private File Writer (H-01..H-03).

import gleam/list
import gleam/string
import lyn/exact
import lyn/ffi

const env_prefix = "env:"

pub fn reset() -> Nil {
  ffi.kv_clear_prefix(env_prefix)
}

pub fn set_var(key: String, value: String) -> Nil {
  ffi.kv_put(env_prefix <> key, value)
}

pub fn unset_var(key: String) -> Nil {
  ffi.kv_del(env_prefix <> key)
}

pub fn get(key: String, default: String) -> String {
  case ffi.kv_get(env_prefix <> key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) ->
      case ffi.env_get(key) {
        Ok(v) -> v
        Error(_) -> default
      }
  }
}

pub fn is_production() -> Bool {
  let e = string.lowercase(string.trim(get("APP_ENV", "development")))
  e == "production" || e == "prod"
}

/// Reads a `.env` file: `NAME=value`, also with `export` before it, quotes around the value and a comment after it. A
/// variable that the program was started with keeps its value.
pub fn load(path: String) -> Result(Nil, String) {
  case ffi.read_file_utf8(path) {
    Error(e) -> Error(e)
    Ok(content) -> {
      // (Windows editors may put a byte order mark before the first name)
      ffi.regex_replace_all(content, "\\A\\x{FEFF}", "")
      |> exact.split("\n")
      |> list.each(fn(raw) {
        let line = case string.trim(raw) {
          "export " <> rest | "export\t" <> rest -> string.trim(rest)
          line -> line
        }
        case line == "" || string.starts_with(line, "#") {
          True -> Nil
          False ->
            case exact.split_once(line, "=") {
              Ok(#(k, v)) -> {
                let key = string.trim(k)
                let val = plain_value(string.trim(v))
                // (what the program was started with wins over the file)
                case key != "" && ffi.env_get(key) == Error(Nil) {
                  True -> set_var(key, val)
                  False -> Nil
                }
              }
              Error(_) -> Nil
            }
        }
      })
      Ok(Nil)
    }
  }
}

/// A value without its quotes and without the comment after it. In quotes, `#` is a sign as any other; without them a
/// comment begins at a `#` that has a blank before it.
fn plain_value(text: String) -> String {
  case ffi.regex_find_all(text, "(?s)\\A([\"'])(.*?)\\1\\s*(?:#.*)?\\z") {
    [[_, inner, ..], ..] -> inner
    _ -> ffi.regex_replace_all(text, "(?s)(?:\\A|\\s+)#.*\\z", "")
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

pub fn masked_all() -> List(#(String, String)) {
  let overrides =
    ffi.kv_keys_prefix(env_prefix)
    |> list.map(fn(k) {
      let name = exact.drop_start(k, exact.length(env_prefix))
      #(name, get(name, ""))
    })
  overrides
  |> list.map(fn(pair) { #(pair.0, mask_value(pair.0, pair.1)) })
}

/// Where an app keeps its database and files: `LYN_DATA_DIR`, or `data` in the project.
pub fn data_dir(project_dir: String) -> String {
  case string.trim(get("LYN_DATA_DIR", "")) {
    "" -> project_dir <> "/data"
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
