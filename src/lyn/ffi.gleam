//// Typed Gleam FFI declarations backed by native Erlang/OTP 29 (`src/lyn_beam_ffi.erl`).

import gleam/dynamic.{type Dynamic}

// --- ETS global store & request-local process dictionary ---

@external(erlang, "lyn_beam_ffi", "kv_get")
pub fn kv_get(key: String) -> Result(Dynamic, Nil)

@external(erlang, "lyn_beam_ffi", "kv_put")
pub fn kv_put(key: String, val: a) -> Nil

@external(erlang, "lyn_beam_ffi", "kv_del")
pub fn kv_del(key: String) -> Nil

@external(erlang, "lyn_beam_ffi", "kv_keys_prefix")
pub fn kv_keys_prefix(prefix: String) -> List(String)

@external(erlang, "lyn_beam_ffi", "kv_clear_prefix")
pub fn kv_clear_prefix(prefix: String) -> Nil

@external(erlang, "lyn_beam_ffi", "pdict_get")
pub fn pdict_get(key: String) -> Result(Dynamic, Nil)

@external(erlang, "lyn_beam_ffi", "pdict_put")
pub fn pdict_put(key: String, val: a) -> Nil

@external(erlang, "lyn_beam_ffi", "pdict_del")
pub fn pdict_del(key: String) -> Nil

@external(erlang, "gleam@function", "identity")
pub fn unsafe_coerce(val: a) -> b

// --- Native OTP :crypto ---

@external(erlang, "lyn_beam_ffi", "random_bytes")
pub fn random_bytes(n: Int) -> BitArray

@external(erlang, "lyn_beam_ffi", "random_hex")
pub fn random_hex(n: Int) -> String

@external(erlang, "lyn_beam_ffi", "sha256_bin")
pub fn sha256_bin(data: BitArray) -> BitArray

@external(erlang, "lyn_beam_ffi", "sha256_hex")
pub fn sha256_hex(data: String) -> String

@external(erlang, "lyn_beam_ffi", "hmac_sha256_bin")
pub fn hmac_sha256_bin(key: BitArray, data: BitArray) -> BitArray

@external(erlang, "lyn_beam_ffi", "hmac_sha256_hex")
pub fn hmac_sha256_hex(key: String, data: String) -> String

@external(erlang, "lyn_beam_ffi", "hmac_sha256_b64url")
pub fn hmac_sha256_b64url(key: String, data: String) -> String

@external(erlang, "lyn_beam_ffi", "pbkdf2_sha256_hex")
pub fn pbkdf2_sha256_hex(
  password: String,
  salt: String,
  iterations: Int,
  key_len: Int,
) -> String

@external(erlang, "lyn_beam_ffi", "ed25519_keygen")
pub fn ed25519_keygen() -> #(String, String)

@external(erlang, "lyn_beam_ffi", "ed25519_sign")
pub fn ed25519_sign(msg: String, priv_b64: String) -> Result(String, String)

@external(erlang, "lyn_beam_ffi", "ed25519_verify")
pub fn ed25519_verify(msg: String, sig_b64: String, pub_b64: String) -> Bool

@external(erlang, "lyn_beam_ffi", "constant_time_eq")
pub fn constant_time_eq(a: String, b: String) -> Bool

@external(erlang, "lyn_beam_ffi", "b64_encode")
pub fn b64_encode(bin: BitArray) -> String

@external(erlang, "lyn_beam_ffi", "b64_decode")
pub fn b64_decode(str: String) -> Result(BitArray, String)

@external(erlang, "lyn_beam_ffi", "b64url_encode")
pub fn b64url_encode(bin: BitArray) -> String

@external(erlang, "lyn_beam_ffi", "b64url_decode")
pub fn b64url_decode(str: String) -> Result(BitArray, String)

@external(erlang, "lyn_beam_ffi", "hex_encode")
pub fn hex_encode(bin: BitArray) -> String

@external(erlang, "lyn_beam_ffi", "hex_decode")
pub fn hex_decode(hex: String) -> Result(BitArray, String)

// --- Filesystem, Realpath, Permissions, Env & Clock ---

@external(erlang, "lyn_beam_ffi", "read_file_bin")
pub fn read_file_bin(path: String) -> Result(BitArray, String)

@external(erlang, "lyn_beam_ffi", "read_file_utf8")
pub fn read_file_utf8(path: String) -> Result(String, String)

@external(erlang, "lyn_beam_ffi", "write_file_bin")
pub fn write_file_bin(path: String, data: BitArray) -> Result(Nil, String)

@external(erlang, "lyn_beam_ffi", "write_file_utf8")
pub fn write_file_utf8(path: String, data: String) -> Result(Nil, String)

@external(erlang, "lyn_beam_ffi", "append_file_utf8")
pub fn append_file_utf8(path: String, data: String) -> Result(Nil, String)

@external(erlang, "lyn_beam_ffi", "write_private_file")
pub fn write_private_file(path: String, data: String) -> Result(Nil, String)

@external(erlang, "lyn_beam_ffi", "file_mode")
pub fn file_mode(path: String) -> Result(Int, String)

@external(erlang, "lyn_beam_ffi", "file_exists")
pub fn file_exists(path: String) -> Bool

@external(erlang, "lyn_beam_ffi", "is_dir")
pub fn is_dir(path: String) -> Bool

@external(erlang, "lyn_beam_ffi", "is_file")
pub fn is_file(path: String) -> Bool

@external(erlang, "lyn_beam_ffi", "is_symlink")
pub fn is_symlink(path: String) -> Bool

@external(erlang, "lyn_beam_ffi", "mkdir_p")
pub fn mkdir_p(path: String) -> Result(Nil, String)

@external(erlang, "lyn_beam_ffi", "rm_rf")
pub fn rm_rf(path: String) -> Nil

@external(erlang, "lyn_beam_ffi", "list_dir")
pub fn list_dir(path: String) -> Result(List(String), String)

@external(erlang, "lyn_beam_ffi", "file_mtime")
pub fn file_mtime(path: String) -> Int

@external(erlang, "lyn_beam_ffi", "file_size")
pub fn file_size(path: String) -> Int

@external(erlang, "lyn_beam_ffi", "realpath")
pub fn realpath(path: String) -> String

@external(erlang, "lyn_beam_ffi", "cwd")
pub fn cwd() -> String

/// TMPDIR, or /tmp.
@external(erlang, "lyn_temp_ffi", "place")
pub fn temporary_folder() -> String

@external(erlang, "lyn_beam_ffi", "env_get")
pub fn env_get(name: String) -> Result(String, Nil)

@external(erlang, "lyn_beam_ffi", "env_set")
pub fn env_set(name: String, val: String) -> Nil

@external(erlang, "lyn_beam_ffi", "env_unset")
pub fn env_unset(name: String) -> Nil

@external(erlang, "lyn_beam_ffi", "env_all")
pub fn env_all() -> List(#(String, String))

@external(erlang, "lyn_beam_ffi", "now_sec")
pub fn now_sec() -> Int

@external(erlang, "lyn_beam_ffi", "now_ms")
pub fn now_ms() -> Int

@external(erlang, "lyn_beam_ffi", "date_iso")
pub fn date_iso() -> String

@external(erlang, "lyn_beam_ffi", "date_add_days")
pub fn date_add_days(days: Int) -> String

@external(erlang, "lyn_beam_ffi", "date_add_days_from")
pub fn date_add_days_from(date_str: String, days: Int) -> String

@external(erlang, "lyn_beam_ffi", "day_of_week")
pub fn day_of_week(date_str: String) -> Int

@external(erlang, "lyn_beam_ffi", "datetime_iso")
pub fn datetime_iso() -> String

@external(erlang, "lyn_beam_ffi", "amz_date")
pub fn amz_date() -> String

// --- SQLite3 WAL worker ---

// --- HTTP Server, TCP Client & DNS ---

@external(erlang, "lyn_http_ffi", "listen")
pub fn http_listen(
  host: String,
  port: Int,
  handler: fn(BitArray, String) -> BitArray,
) -> Result(#(Dynamic, Int), String)

@external(erlang, "lyn_http_ffi", "stop")
pub fn http_stop(handle: #(Dynamic, Int)) -> Nil

@external(erlang, "lyn_beam_ffi", "tcp_exchange")
pub fn tcp_exchange(
  host: String,
  port: Int,
  payload: BitArray,
) -> Result(BitArray, String)

/// The host of an address, as a program that opens it reads it.
@external(erlang, "lyn_beam_ffi", "url_host")
pub fn url_host(url: String) -> Result(String, Nil)

@external(erlang, "lyn_beam_ffi", "dns_lookup_ips")
pub fn dns_lookup_ips(host: String) -> List(String)

// --- CLI, Exec, Stdio, Dynamic BEAM Bootstrap ---

@external(erlang, "lyn_beam_ffi", "cli_args")
pub fn cli_args() -> List(String)

@external(erlang, "lyn_beam_ffi", "run_exec")
pub fn run_exec(
  exe: String,
  args: List(String),
  stdin: String,
) -> #(Int, String)

@external(erlang, "lyn_beam_ffi", "read_stdin_line")
pub fn read_stdin_line() -> Result(String, Nil)

@external(erlang, "lyn_beam_ffi", "read_stdin_bytes")
pub fn read_stdin_bytes(n: Int) -> Result(String, Nil)

@external(erlang, "lyn_beam_ffi", "write_stdout")
pub fn write_stdout(s: String) -> Nil

// --- The editor server (`lyngl lsp`) ---

/// Standard input and output as bytes, as the Language Server Protocol counts them.
@external(erlang, "lyn_lsp_ffi", "stdio_bytes")
pub fn lsp_stdio_bytes() -> Nil

/// The next `n` bytes of a message to the editor server (after `lsp_stdio_bytes`).
@external(erlang, "lyn_lsp_ffi", "read")
pub fn lsp_read(n: Int) -> Result(String, Nil)

/// Writes a message of the editor server: its bytes as they are (after `lsp_stdio_bytes`).
@external(erlang, "lyn_lsp_ffi", "write")
pub fn lsp_write(message: String) -> Nil

/// Starts the process that checks open files in the background and writes their
/// diagnostics: `check` gives the framed message for a file's text, `clear` the one
/// for a closed file.
@external(erlang, "lyn_lsp_ffi", "start")
pub fn lsp_checker_start(
  check: fn(String, String) -> String,
  clear: fn(String) -> String,
  timeout_ms: Int,
) -> Nil

/// A new text of a file, to check `delay_ms` from now unless another one comes first.
@external(erlang, "lyn_lsp_ffi", "check")
pub fn lsp_check(uri: String, text: String, delay_ms: Int) -> Nil

@external(erlang, "lyn_lsp_ffi", "close")
pub fn lsp_close(uri: String) -> Nil

/// Waits until no file waits for its check, at most `timeout_ms`.
@external(erlang, "lyn_lsp_ffi", "wait_idle")
pub fn lsp_wait_idle(timeout_ms: Int) -> Nil

@external(erlang, "lyn_beam_ffi", "write_stderr")
pub fn write_stderr(s: String) -> Nil

@external(erlang, "lyn_beam_ffi", "sleep_ms")
pub fn sleep_ms(ms: Int) -> Nil

@external(erlang, "lyn_beam_ffi", "halt_code")
pub fn halt_code(code: Int) -> Nil

@external(erlang, "lyn_beam_ffi", "load_beam_dir")
pub fn load_beam_dir(dir: String) -> Result(Nil, String)

@external(erlang, "lyn_beam_ffi", "call_dynamic_boot")
pub fn call_dynamic_boot(
  ebin: String,
  mod_name: String,
  app_id: String,
  project_dir: String,
) -> Result(Nil, String)

@external(erlang, "lyn_beam_ffi", "call_dynamic_fn")
pub fn call_dynamic_fn(
  mod_name: String,
  fn_name: String,
  args: List(Dynamic),
) -> Result(Dynamic, String)

// --- Regex & Binary/Formatting Helpers ---

@external(erlang, "lyn_beam_ffi", "regex_match")
pub fn regex_match(s: String, pattern: String) -> Bool

@external(erlang, "lyn_beam_ffi", "regex_replace_all")
pub fn regex_replace_all(
  s: String,
  pattern: String,
  replacement: String,
) -> String

@external(erlang, "lyn_beam_ffi", "regex_find_all")
pub fn regex_find_all(s: String, pattern: String) -> List(List(String))

@external(erlang, "lyn_beam_ffi", "float_format2")
pub fn float_format2(f: Float) -> String

@external(erlang, "lyn_beam_ffi", "int_to_hex_byte")
pub fn int_to_hex_byte(n: Int) -> String

@external(erlang, "lyn_beam_ffi", "bin_byte_list")
pub fn bin_byte_list(bin: BitArray) -> List(Int)

@external(erlang, "lyn_beam_ffi", "bin_from_bytes")
pub fn bin_from_bytes(bytes: List(Int)) -> BitArray

@external(erlang, "lyn_beam_ffi", "bin_size")
pub fn bin_size(bin: BitArray) -> Int

@external(erlang, "lyn_beam_ffi", "bin_slice")
pub fn bin_slice(bin: BitArray, start: Int, len: Int) -> BitArray

@external(erlang, "lyn_beam_ffi", "bin_concat")
pub fn bin_concat(parts: List(BitArray)) -> BitArray

@external(erlang, "lyn_beam_ffi", "bin_split")
pub fn bin_split(bin: BitArray, sep: BitArray) -> List(BitArray)

@external(erlang, "lyn_beam_ffi", "bin_split_once")
pub fn bin_split_once(
  bin: BitArray,
  sep: BitArray,
) -> Result(#(BitArray, BitArray), Nil)

@external(erlang, "lyn_beam_ffi", "utf8_from_bin")
pub fn utf8_from_bin(bin: BitArray) -> Result(String, String)

@external(erlang, "lyn_beam_ffi", "bin_from_utf8")
pub fn bin_from_utf8(s: String) -> BitArray

@external(erlang, "lyn_beam_ffi", "codepoint_to_utf8")
pub fn codepoint_to_utf8(cp: Int) -> String

@external(erlang, "lyn_beam_ffi", "utf8_codepoints")
pub fn utf8_codepoints(s: String) -> List(Int)

/// Runs `after` whether `body` returns or crashes.
@external(erlang, "lyn_beam_ffi", "ensure")
pub fn ensure(body: fn() -> a, after: fn() -> b) -> a

/// Runs `undo` only when `body` crashes; the crash goes on.
@external(erlang, "lyn_beam_ffi", "ensure_ok")
pub fn ensure_ok(body: fn() -> a, undo: fn() -> b) -> a

/// Runs a program in a folder, without a shell. Returns its exit code and output.
@external(erlang, "lyn_beam_ffi", "otp_release")
pub fn otp_release() -> String

@external(erlang, "lyn_beam_ffi", "run_in")
pub fn run_in(dir: String, exe: String, args: List(String)) -> #(Int, String)

@external(erlang, "lyn_beam_ffi", "has_program")
pub fn has_program(name: String) -> Bool

/// Is this address inside an address or a CIDR range ("10.0.0.0/8")?
@external(erlang, "lyn_beam_ffi", "ip_in_range")
pub fn ip_in_range(ip: String, range: String) -> Bool

@external(erlang, "lyn_beam_ffi", "is_ip")
pub fn is_ip(text: String) -> Bool

/// Adds to a counter that starts again every `window` seconds. Returns the count and
/// the seconds until then.
@external(erlang, "lyn_store_ffi", "hit")
pub fn hit(name: String, window: Int, add: Int) -> #(Int, Int)

@external(erlang, "lyn_store_ffi", "hits_reset")
pub fn hits_reset() -> Nil

/// What body gives, or the message of the error it stopped with.
@external(erlang, "lyn_beam_ffi", "attempt")
pub fn attempt(body: fn() -> a) -> Result(a, String)

/// The framework's own files (browser code, console pages), in an app's build too.
@external(erlang, "lyn_beam_ffi", "priv_dir")
pub fn priv_dir() -> String

/// Any bytes as text, each byte one character (ISO 8859-1).
@external(erlang, "lyn_beam_ffi", "latin1")
pub fn latin1(bytes: BitArray) -> String

/// A clock for measuring, in microseconds.
@external(erlang, "lyn_beam_ffi", "now_us")
pub fn now_us() -> Int

/// Gives each match to `with`, as its text and its groups ("" for one that isn't part of
/// it), and puts the answer in its place. An error when the pattern gives up on the text.
@external(erlang, "lyn_beam_ffi", "regex_replace_with")
pub fn regex_replace_with(
  s: String,
  pattern: String,
  with: fn(List(String)) -> String,
) -> Result(String, Nil)

/// The first bytes of a text, without half a character at the end.
@external(erlang, "lyn_beam_ffi", "cut")
pub fn cut(s: String, bytes: Int) -> String

/// Puts one text in the place of any of these, the longest where several fit.
@external(erlang, "lyn_beam_ffi", "replace_any")
pub fn replace_any(s: String, these: List(String), by: String) -> String

/// The start of these bytes as text, without half a character at the end. An error when
/// they aren't text.
@external(erlang, "lyn_beam_ffi", "utf8_prefix")
pub fn utf8_prefix(bytes: BitArray, limit: Int) -> Result(String, Nil)

/// Counts up: every call gives a higher number.
@external(erlang, "lyn_beam_ffi", "next_number")
pub fn next_number() -> Int

/// The time of day here, "13:05:59".
@external(erlang, "lyn_beam_ffi", "clock")
pub fn clock() -> String

/// The memory of the whole server, in megabytes.
@external(erlang, "lyn_beam_ffi", "memory_mb")
pub fn memory_mb() -> Float

/// Makes a file only if there is none; the error is "exists" when there is.
@external(erlang, "lyn_beam_ffi", "write_new_file")
pub fn write_new_file(path: String, data: String) -> Result(Nil, String)

/// Writes a file in one step: nobody reads half of it.
@external(erlang, "lyn_beam_ffi", "replace_file")
pub fn replace_file(path: String, data: String) -> Result(Nil, String)

/// Runs `body` while nobody else runs one with the same name.
@external(erlang, "lyn_beam_ffi", "locked")
pub fn locked(name: String, body: fn() -> a) -> a

/// Bytes as text; those that aren't UTF-8 are read as Latin-1.
@external(erlang, "lyn_beam_ffi", "bytes_as_text")
pub fn bytes_as_text(bytes: BitArray) -> String

@external(erlang, "lyn_beam_ffi", "delete_file")
pub fn delete_file(path: String) -> Result(Nil, String)

/// Now in UTC, for a file's name: `20261222_101500`.
/// Every file in a folder and those below it, sorted.
@external(erlang, "lyn_beam_ffi", "walk_files")
pub fn walk_files(dir: String) -> List(String)

/// The time (UTC) that a new migration's name starts with, later than those in `names`.
@external(erlang, "lyn_beam_ffi", "migration_time")
pub fn migration_time(names: List(String)) -> String

/// The name of a function's module as Gleam writes it, and its own name ("" for one
/// without a name).
@external(erlang, "lyn_beam_ffi", "function_name")
pub fn function_name(f: a) -> #(String, String)

/// Unix seconds as `2026-12-22T10:15:00Z`.
@external(erlang, "lyn_beam_ffi", "iso_time")
pub fn iso_time(seconds: Int) -> String
