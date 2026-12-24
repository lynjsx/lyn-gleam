//// The services an app uses:
//// 1. Cache with tags: in memory, or Redis
//// 2. Storage: a folder with signed links, or S3
//// 3. Mail: SMTP, a log file, or kept for tests
//// 4. Queue in the database: leases, retries, progress, owners
//// 5. Scheduler with cron times
//// 6. Live channels: closed unless a guard opens them
//// 7. Signed calls between services
//// 8. UI kit and editor server

import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import lyn/activity
import lyn/auth
import lyn/crypto
import lyn/db
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/html
import lyn/http.{type Request, type Response}
import lyn/json.{type JVal, JArr, JBool, JInt, JNull, JObj, JStr}
import lyn/mask

// ============================================================================
// 1. Cache
// ============================================================================

const cache_prefix = "cache:"

const cache_tag_prefix = "cache_tag:"

const cache_redis_key = "cache_redis_url"

const cache_count_key = "cache_puts"

/// Keeps the cache in Redis, shared by all servers of the app:
/// `redis://[user:password@]host[:6379][/0]`, or `rediss://` for TLS.
pub fn cache_use_redis(url: String) -> Result(Nil, String) {
  use _ <- result.map(redis(url, ["PING"]))
  ffi.kv_put(cache_redis_key, url)
}

pub fn cache_use_memory() -> Nil {
  ffi.kv_del(cache_redis_key)
}

@external(erlang, "lyn_service_ffi", "redis")
fn redis(url: String, command: List(String)) -> Result(List(String), String)

fn cache_redis() -> Result(String, Nil) {
  ffi.kv_get(cache_redis_key) |> result.map(ffi.unsafe_coerce)
}

/// A cache that doesn't answer is an empty one; the log says why.
fn asked(answer: Result(a, String), default: a) -> a {
  case answer {
    Ok(v) -> v
    Error(e) -> {
      ffi.write_stderr("[lyn] Redis: " <> e <> "\n")
      default
    }
  }
}

/// Empties the memory cache.
pub fn cache_reset() -> Nil {
  ffi.kv_clear_prefix(cache_prefix)
  ffi.kv_clear_prefix(cache_tag_prefix)
}

pub fn cache_put(
  key: String,
  val: JVal,
  ttl_sec: Int,
  tags: List(String),
) -> Nil {
  case cache_redis() {
    Ok(url) -> {
      let set = ["SET", "lyn:" <> key, json.encode(val)]
      let _ =
        asked(
          redis(url, case ttl_sec > 0 {
            True -> list.append(set, ["EX", int.to_string(ttl_sec)])
            False -> set
          }),
          [],
        )
      list.each(tags, fn(t) {
        asked(redis(url, ["SADD", "lyn-tag:" <> t, "lyn:" <> key]), [])
      })
    }
    Error(_) -> {
      let exp = case ttl_sec > 0 {
        True -> ffi.now_sec() + ttl_sec
        False -> 0
      }
      cache_sweep()
      ffi.kv_put(cache_prefix <> key, #(val, exp))
      // a key of its own for each pair: two requests can add to one tag at once
      list.each(tags, fn(t) {
        ffi.kv_put(cache_tag_prefix <> t <> "\n" <> key, key)
      })
    }
  }
}

/// Now and then, values that nobody asks for any more leave the memory.
fn cache_sweep() -> Nil {
  let n: Int = case ffi.kv_get(cache_count_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> 0
  }
  ffi.kv_put(cache_count_key, n + 1)
  case n % 500 == 499 {
    False -> Nil
    True -> {
      ffi.kv_keys_prefix(cache_prefix)
      |> list.each(fn(k) {
        cache_get(exact.drop_start(k, exact.length(cache_prefix)))
      })
      ffi.kv_keys_prefix(cache_tag_prefix)
      |> list.each(fn(k) {
        case ffi.kv_get(k) {
          Ok(v) ->
            case ffi.kv_get(cache_prefix <> ffi.unsafe_coerce(v)) {
              Ok(_) -> Nil
              Error(_) -> ffi.kv_del(k)
            }
          Error(_) -> Nil
        }
      })
    }
  }
}

pub fn cache_get(key: String) -> Result(JVal, Nil) {
  case cache_redis() {
    Ok(url) ->
      case asked(redis(url, ["GET", "lyn:" <> key]), []) {
        [text, ..] -> json.parse(text) |> result.replace_error(Nil)
        [] -> Error(Nil)
      }
    Error(_) ->
      case ffi.kv_get(cache_prefix <> key) {
        Error(_) -> Error(Nil)
        Ok(v) -> {
          let #(val, exp): #(JVal, Int) = ffi.unsafe_coerce(v)
          case exp > 0 && ffi.now_sec() >= exp {
            True -> {
              ffi.kv_del(cache_prefix <> key)
              Error(Nil)
            }
            False -> Ok(val)
          }
        }
      }
  }
}

pub fn cache_forget(key: String) -> Nil {
  asked(cache_try_forget(key), Nil)
}

/// As cache_forget, but says when the cache doesn't answer.
pub fn cache_try_forget(key: String) -> Result(Nil, String) {
  case cache_redis() {
    Ok(url) -> redis(url, ["DEL", "lyn:" <> key]) |> result.replace(Nil)
    Error(_) -> Ok(ffi.kv_del(cache_prefix <> key))
  }
}

/// Where the values are: "memory" or "redis".
pub fn cache_store() -> String {
  case cache_redis() {
    Ok(_) -> "redis"
    Error(_) -> "memory"
  }
}

pub type CacheEntry {
  /// `expires_at` in Unix seconds; an error for a value that stays.
  CacheEntry(key: String, bytes: Int, expires_at: Result(Int, Nil))
}

@external(erlang, "lyn_service_ffi", "redis_all")
fn redis_all(
  url: String,
  commands: List(List(String)),
) -> Result(List(List(String)), String)

/// The keys that are cached now, never the values: those may be one visitor's.
pub fn cache_entries(limit: Int) -> Result(List(CacheEntry), String) {
  let now = ffi.now_sec()
  case cache_redis() {
    Ok(url) -> {
      use keys <- result.try(redis_keys(url, "lyn:*", limit, "0", []))
      use facts <- result.map(redis_all(
        url,
        list.flat_map(keys, fn(k) { [["STRLEN", k], ["TTL", k]] }),
      ))
      list.zip(keys, list.sized_chunk(facts, 2))
      |> list.map(fn(p) {
        let #(bytes, ttl) = case list.flatten(p.1) {
          [b, t] -> #(int.parse(b), int.parse(t))
          _ -> #(Error(Nil), Error(Nil))
        }
        CacheEntry(exact.drop_start(p.0, 4), result.unwrap(bytes, 0), case ttl {
          Ok(t) if t >= 0 -> Ok(now + t)
          _ -> Error(Nil)
        })
      })
    }
    Error(_) ->
      ffi.kv_keys_prefix(cache_prefix)
      |> list.sort(string.compare)
      |> list.filter_map(fn(k) {
        use v <- result.try(ffi.kv_get(k))
        let #(val, exp): #(JVal, Int) = ffi.unsafe_coerce(v)
        case exp > 0 && now >= exp {
          True -> Error(Nil)
          False ->
            Ok(
              CacheEntry(
                exact.drop_start(k, exact.length(cache_prefix)),
                ffi.bin_size(<<json.encode(val):utf8>>),
                case exp > 0 {
                  True -> Ok(exp)
                  False -> Error(Nil)
                },
              ),
            )
        }
      })
      |> list.take(limit)
      |> Ok
  }
}

/// Some keys of Redis, a page of them at a time (0: all).
fn redis_keys(
  url: String,
  pattern: String,
  limit: Int,
  cursor: String,
  found: List(String),
) -> Result(List(String), String) {
  use answer <- result.try(
    redis(url, ["SCAN", cursor, "MATCH", pattern, "COUNT", "500"]),
  )
  let #(next, keys) = case answer {
    [next, ..keys] -> #(next, keys)
    [] -> #("0", [])
  }
  let found = list.unique(list.append(found, keys))
  case next == "0" || limit > 0 && list.length(found) >= limit {
    True ->
      Ok(case limit > 0 {
        True -> list.take(found, limit)
        False -> found
      })
    False -> redis_keys(url, pattern, limit, next, found)
  }
}

/// Takes everything out of the cache.
pub fn cache_flush() -> Result(Nil, String) {
  case cache_redis() {
    Error(_) -> Ok(cache_reset())
    Ok(url) -> {
      use values <- result.try(redis_keys(url, "lyn:*", 0, "0", []))
      use tags <- result.try(redis_keys(url, "lyn-tag:*", 0, "0", []))
      case list.append(values, tags) {
        [] -> Ok(Nil)
        keys -> redis(url, ["DEL", ..keys]) |> result.replace(Nil)
      }
    }
  }
}

pub fn cache_flush_tag(tag: String) -> Nil {
  case cache_redis() {
    Ok(url) -> {
      let keys = asked(redis(url, ["SMEMBERS", "lyn-tag:" <> tag]), [])
      let _ = asked(redis(url, ["DEL", "lyn-tag:" <> tag, ..keys]), [])
      Nil
    }
    Error(_) ->
      ffi.kv_keys_prefix(cache_tag_prefix <> tag <> "\n")
      |> list.each(fn(k) {
        case ffi.kv_get(k) {
          Ok(v) -> ffi.kv_del(cache_prefix <> ffi.unsafe_coerce(v))
          Error(_) -> Nil
        }
        ffi.kv_del(k)
      })
  }
}

// ============================================================================
// 2. Storage
// ============================================================================

pub type DiskConfig {
  LocalDisk(root: String, url_prefix: String, signing_key: String)
  S3Disk(
    bucket: String,
    region: String,
    access_key: String,
    secret_key: String,
    /// Empty for AWS; else the address of a server that speaks S3
    endpoint: String,
    /// A certificate authority of your own, or empty
    ca_file: String,
  )
}

const disk_prefix = "storage_disk:"

/// A folder. `url_prefix` is where its signed links lead; the app answers there.
/// An empty `signing_key` uses a key made from APP_KEY.
pub fn storage_register_local(
  name: String,
  root: String,
  url_prefix: String,
  signing_key: String,
) -> Nil {
  let _ = ffi.mkdir_p(root)
  ffi.kv_put(disk_prefix <> name, LocalDisk(root, url_prefix, signing_key))
}

pub fn storage_register_s3(
  name: String,
  bucket: String,
  region: String,
  access_key: String,
  secret_key: String,
) -> Nil {
  ffi.kv_put(
    disk_prefix <> name,
    S3Disk(bucket, region, access_key, secret_key, "", ""),
  )
}

/// Any server that speaks S3 (MinIO, R2, …), at `endpoint`: "https://files.example.com".
pub fn storage_register_s3_at(name: String, disk: DiskConfig) -> Nil {
  ffi.kv_put(disk_prefix <> name, disk)
}

fn disk(name: String) -> Result(DiskConfig, String) {
  ffi.kv_get(disk_prefix <> name)
  |> result.map(ffi.unsafe_coerce)
  |> result.replace_error("Unknown storage disk: " <> name)
}

fn normalize_storage_key(key: String) -> Result(String, String) {
  let segs =
    exact.replace(key, "\\", "/")
    |> exact.split("/")
    |> list.filter(fn(s) { s != "" && s != "." })
  case
    segs == []
    || list.contains(segs, "..")
    || ffi.regex_match(key, "[\\x00-\\x1f\\x7f]")
  {
    True -> Error("Not a storage key: " <> string.inspect(key))
    False -> Ok(string.join(segs, "/"))
  }
}

/// The file of a key. A link on the way there could lead out of the folder.
fn local_path(root: String, key: String) -> Result(String, String) {
  use clean <- result.try(normalize_storage_key(key))
  exact.split(clean, "/")
  |> list.try_fold(root, fn(at, seg) {
    let next = at <> "/" <> seg
    case ffi.is_symlink(next) {
      True -> Error("A link in the storage folder isn't followed: " <> key)
      False -> Ok(next)
    }
  })
}

@external(erlang, "lyn_service_ffi", "s3")
fn s3_call(
  method: String,
  endpoint: String,
  path: String,
  body: BitArray,
  region: String,
  access_key: String,
  secret_key: String,
  ca_file: String,
) -> Result(#(Int, BitArray), String)

fn s3(
  d: DiskConfig,
  method: String,
  key: String,
  body: BitArray,
) -> Result(BitArray, String) {
  let assert S3Disk(_, region, ak, sk, _, ca) = d
  use clean <- result.try(normalize_storage_key(key))
  let #(endpoint, path) = s3_place(d, clean)
  use #(status, answer) <- result.try(s3_call(
    method,
    endpoint,
    path,
    body,
    region,
    ak,
    sk,
    ca,
  ))
  case status >= 200 && status < 300 || method == "DELETE" && status == 404 {
    True -> Ok(answer)
    False -> Error("S3 answered " <> int.to_string(status) <> " for " <> clean)
  }
}

/// AWS has a host for each bucket; other servers have the bucket in the path.
fn s3_place(d: DiskConfig, key: String) -> #(String, String) {
  let assert S3Disk(bucket, region, _, _, endpoint, _) = d
  let path =
    exact.split(key, "/")
    |> list.map(html.url_encode)
    |> string.join("/")
  case endpoint {
    "" -> #(
      "https://" <> bucket <> ".s3." <> region <> ".amazonaws.com",
      "/" <> path,
    )
    _ -> #(
      ffi.regex_replace_all(endpoint, "/+$", ""),
      "/" <> bucket <> "/" <> path,
    )
  }
}

pub fn storage_put(
  disk_name: String,
  key: String,
  data: BitArray,
) -> Result(String, String) {
  use d <- result.try(disk(disk_name))
  use clean <- result.try(normalize_storage_key(key))
  case d {
    LocalDisk(root, _, _) -> {
      use path <- result.try(local_path(root, clean))
      ffi.write_file_bin(path, data) |> result.replace(clean)
    }
    S3Disk(..) -> s3(d, "PUT", clean, data) |> result.replace(clean)
  }
}

pub fn storage_get(disk_name: String, key: String) -> Result(BitArray, String) {
  use d <- result.try(disk(disk_name))
  case d {
    LocalDisk(root, _, _) ->
      local_path(root, key) |> result.try(ffi.read_file_bin)
    S3Disk(..) -> s3(d, "GET", key, <<>>)
  }
}

pub fn storage_delete(disk_name: String, key: String) -> Result(Nil, String) {
  use d <- result.try(disk(disk_name))
  case d {
    LocalDisk(root, _, _) -> {
      use path <- result.map(local_path(root, key))
      case ffi.is_file(path) {
        True -> ffi.rm_rf(path)
        False -> Nil
      }
    }
    S3Disk(..) -> s3(d, "DELETE", key, <<>>) |> result.replace(Nil)
  }
}

fn link_signature(
  name: String,
  signing_key: String,
  key: String,
  expires: Int,
) -> Result(String, String) {
  use secret <- result.map(case signing_key {
    "" -> env.key_for("storage-link")
    k -> Ok(k)
  })
  crypto.hmac_sha256_hex(
    secret,
    name <> "|" <> key <> "|" <> int.to_string(expires),
  )
}

/// A link to one file that works for `ttl_sec` seconds, for anyone who has it.
pub fn storage_temporary_url(
  disk_name: String,
  key: String,
  ttl_sec: Int,
) -> Result(String, String) {
  use d <- result.try(disk(disk_name))
  use clean <- result.try(normalize_storage_key(key))
  case d {
    LocalDisk(_, url_prefix, sk) -> {
      let expires = ffi.now_sec() + int.max(1, ttl_sec)
      use sig <- result.map(link_signature(disk_name, sk, clean, expires))
      let path =
        exact.split(clean, "/")
        |> list.map(html.url_encode)
        |> string.join("/")
      url_prefix
      <> "/"
      <> path
      <> "?expires="
      <> int.to_string(expires)
      <> "&sig="
      <> sig
    }
    S3Disk(..) -> Ok(s3_link(d, clean, "GET", ttl_sec))
  }
}

pub fn storage_verify_temporary_url(
  disk_name: String,
  key: String,
  expires: Int,
  sig: String,
) -> Bool {
  case disk(disk_name), normalize_storage_key(key) {
    Ok(LocalDisk(_, _, sk)), Ok(clean) ->
      case link_signature(disk_name, sk, clean, expires) {
        Ok(expected) ->
          crypto.constant_time_eq(sig, expected) && ffi.now_sec() <= expires
        Error(_) -> False
      }
    _, _ -> False
  }
}

/// Answers a signed link of a local disk. An error: the address belongs to no disk.
pub fn storage_response(req: Request) -> Result(Response, Nil) {
  let place =
    ffi.kv_keys_prefix(disk_prefix)
    |> list.find_map(fn(k) {
      let name = exact.drop_start(k, exact.length(disk_prefix))
      case disk(name) {
        Ok(LocalDisk(_, prefix, _)) if prefix != "" ->
          case string.starts_with(req.path, prefix <> "/") {
            True ->
              Ok(#(
                name,
                html.url_decode(exact.drop_start(
                  req.path,
                  exact.length(prefix) + 1,
                )),
              ))
            False -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    })
  use #(name, key) <- result.map(place)
  let expires =
    result.unwrap(int.parse(http.query_param(req, "expires", "")), 0)
  case
    storage_verify_temporary_url(
      name,
      key,
      expires,
      http.query_param(req, "sig", ""),
    )
  {
    False -> http.response_text("This link is not valid any more", 403)
    True ->
      case storage_get(name, key) {
        Error(_) -> http.response_text("Not found", 404)
        Ok(data) -> download(data, key)
      }
  }
}

/// An uploaded file can be anything. Pictures are shown, under the type that their
/// bytes have; the rest is a download, and no script in it runs.
pub fn download(data: BitArray, name: String) -> Response {
  let #(mime, show) = case data {
    <<0x89, "PNG":utf8, _:bits>> -> #("image/png", "inline")
    <<0xff, 0xd8, 0xff, _:bits>> -> #("image/jpeg", "inline")
    <<"GIF8":utf8, _:bits>> -> #("image/gif", "inline")
    <<"RIFF":utf8, _:32, "WEBP":utf8, _:bits>> -> #("image/webp", "inline")
    <<"%PDF-":utf8, _:bits>> -> #("application/pdf", "attachment")
    _ -> #("application/octet-stream", "attachment")
  }
  let file =
    exact.split(name, "/")
    |> list.last
    |> result.unwrap("file")
    |> ffi.regex_replace_all("[^A-Za-z0-9._-]+", "_")
  http.Response(
    status: 200,
    headers: [
      #("Content-Type", mime),
      #("Content-Disposition", show <> "; filename=\"" <> file <> "\""),
      #("Content-Security-Policy", "default-src 'none'; sandbox"),
      #("Cache-Control", "private, max-age=60"),
    ],
    body: data,
  )
}

/// H-30: a link to a file on S3, signed with AWS Signature Version 4.
pub fn s3_presigned_url(
  bucket: String,
  region: String,
  access_key: String,
  secret_key: String,
  key: String,
  method: String,
  ttl_sec: Int,
) -> String {
  s3_link(
    S3Disk(bucket, region, access_key, secret_key, "", ""),
    key,
    method,
    ttl_sec,
  )
}

fn s3_link(d: DiskConfig, key: String, method: String, ttl_sec: Int) -> String {
  let assert S3Disk(_, region, access_key, secret_key, _, _) = d
  let #(endpoint, uri) = s3_place(d, key)
  let host = case exact.split_once(endpoint, "://") {
    Ok(#(_, h)) -> h
    Error(_) -> endpoint
  }
  let ttl = int.max(1, int.min(604_800, ttl_sec))
  let amz_date = ffi.amz_date()
  let date_stamp = exact.slice(amz_date, 0, 8)
  let scope = date_stamp <> "/" <> region <> "/s3/aws4_request"
  let q =
    "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential="
    <> html.url_encode(access_key <> "/" <> scope)
    <> "&X-Amz-Date="
    <> amz_date
    <> "&X-Amz-Expires="
    <> int.to_string(ttl)
    <> "&X-Amz-SignedHeaders=host"
  let canon =
    string.join(
      [method, uri, q, "host:" <> host, "", "host", "UNSIGNED-PAYLOAD"],
      "\n",
    )
  let sts =
    string.join(
      ["AWS4-HMAC-SHA256", amz_date, scope, crypto.sha256_hex(canon)],
      "\n",
    )
  let sign = fn(key, text) {
    crypto.hmac_sha256_bin(key, ffi.bin_from_utf8(text))
  }
  let sig =
    ffi.bin_from_utf8("AWS4" <> secret_key)
    |> sign(date_stamp)
    |> sign(region)
    |> sign("s3")
    |> sign("aws4_request")
    |> sign(sts)
    |> crypto.hex_encode
  endpoint <> uri <> "?" <> q <> "&X-Amz-Signature=" <> sig
}

// ============================================================================
// 3. Mail
// ============================================================================

pub type Smtp {
  Smtp(
    host: String,
    port: Int,
    /// "starttls" (port 587), "implicit" (port 465) or "none"
    tls: String,
    username: String,
    password: String,
    /// A certificate authority of your own, or empty
    ca_file: String,
  )
}

type MailDriver {
  /// Nothing chosen: SMTP_HOST decides
  ByEnv
  Kept
  LogFile(String)
  BySmtp(Smtp)
}

const mail_driver_key = "mail:driver"

const mail_from_key = "mail:from"

const mail_sent_key = "mail:sent"

const mail_keep = 200

@external(erlang, "lyn_service_ffi", "mime")
fn mime(
  from: String,
  to: String,
  subject: String,
  text: String,
) -> Result(String, String)

@external(erlang, "lyn_service_ffi", "smtp_send")
fn smtp_send(
  host: String,
  port: Int,
  tls: String,
  username: String,
  password: String,
  ca_file: String,
  from: String,
  to: String,
  mime: String,
  timeout_ms: Int,
) -> Result(Nil, String)

pub fn mail_reset() -> Nil {
  ffi.kv_put(mail_driver_key, ByEnv)
  ffi.kv_del(mail_from_key)
  ffi.kv_put(mail_sent_key, [])
}

/// Keeps messages instead of sending them: `mail_sent()` lists them.
pub fn mail_fake() -> Nil {
  ffi.kv_put(mail_driver_key, Kept)
  ffi.kv_put(mail_sent_key, [])
}

/// Writes messages to a file instead of sending them.
pub fn mail_use_log(path: String) -> Nil {
  ffi.kv_put(mail_driver_key, LogFile(path))
}

/// Sends by this server. Without it, SMTP_HOST, SMTP_PORT, SMTP_TLS, SMTP_USERNAME,
/// SMTP_PASSWORD and MAIL_FROM decide.
pub fn mail_use_smtp(server: Smtp) -> Nil {
  ffi.kv_put(mail_driver_key, BySmtp(server))
}

pub fn mail_default_from(email: String, name: String) -> Result(Nil, String) {
  let from = case name {
    "" -> email
    _ -> name <> " <" <> email <> ">"
  }
  use _ <- result.map(mime(from, email, "", ""))
  ffi.kv_put(mail_from_key, from)
}

fn mail_from() -> String {
  case ffi.kv_get(mail_from_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> env.get("MAIL_FROM", "noreply@localhost")
  }
}

/// The message as text. A line break in an address or the subject is an error (H-28).
pub fn mail_build_mime(
  to: String,
  subject: String,
  body: String,
) -> Result(String, String) {
  mime(mail_from(), to, subject, body)
}

pub fn mail_send(
  to: String,
  subject: String,
  body: String,
) -> Result(String, String) {
  use text <- result.try(mail_build_mime(to, subject, body))
  let driver: MailDriver = case ffi.kv_get(mail_driver_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> ByEnv
  }
  let sent = case driver, env.get("SMTP_HOST", "") {
    BySmtp(s), _ -> by_smtp(s, to, text)
    LogFile(path), _ ->
      ffi.append_file_utf8(
        path,
        "--- " <> ffi.datetime_iso() <> " ---\n" <> text <> "\n\n",
      )
    Kept, _ -> Ok(Nil)
    ByEnv, "" ->
      case env.is_production() {
        // saying "sent" would lose the message without anyone knowing
        True -> Error("No mail server is set: SMTP_HOST, or mail_use_smtp(…)")
        False -> Ok(Nil)
      }
    ByEnv, host ->
      by_smtp(
        Smtp(
          host: host,
          port: result.unwrap(int.parse(env.get("SMTP_PORT", "587")), 587),
          tls: env.get("SMTP_TLS", "starttls"),
          username: env.get("SMTP_USERNAME", ""),
          password: env.get("SMTP_PASSWORD", ""),
          ca_file: env.get("SMTP_CA_FILE", ""),
        ),
        to,
        text,
      )
  }
  // (Studio shows it; a mail that a test only keeps isn't one)
  case driver, env.get("SMTP_HOST", ""), sent {
    Kept, _, _ -> Nil
    LogFile(_), _, _ -> note_mail(to, subject, body, "log", sent, text)
    ByEnv, "", Ok(_) -> note_mail(to, subject, body, "memory", sent, text)
    ByEnv, "", Error(_) -> note_mail(to, subject, body, "none", sent, text)
    _, _, _ -> note_mail(to, subject, body, "smtp", sent, text)
  }
  use _ <- result.map(sent)
  let kept = case driver, env.get("SMTP_HOST", "") {
    Kept, _ -> True
    ByEnv, "" -> True
    _, _ -> False
  }
  case kept {
    False -> Nil
    True -> {
      let entry =
        JObj([
          #("to", JStr(to)),
          #("subject", JStr(subject)),
          #("body", JStr(body)),
          #("mime", JStr(text)),
        ])
      let all = list.append(mail_sent(), [entry])
      ffi.kv_put(mail_sent_key, list.drop(all, list.length(all) - mail_keep))
    }
  }
  text
}

fn note_mail(
  to: String,
  subject: String,
  body: String,
  transport: String,
  sent: Result(Nil, String),
  message: String,
) -> Nil {
  let error = case sent {
    Ok(_) -> ""
    Error("") -> "The mail wasn't sent"
    Error(why) -> why
  }
  activity.add_mail(mail_from(), to, subject, body, transport, error, message)
}

fn by_smtp(s: Smtp, to: String, text: String) -> Result(Nil, String) {
  smtp_send(
    s.host,
    s.port,
    s.tls,
    s.username,
    s.password,
    s.ca_file,
    mail_from(),
    to,
    text,
    10_000,
  )
}

/// The last messages that were kept instead of sent, oldest first.
pub fn mail_sent() -> List(JVal) {
  case ffi.kv_get(mail_sent_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
}

const mail_job = "_lyn_mail_send"

/// Sends in the background, from the queue "mail"; tried again when it fails.
pub fn mail_queue(
  to: String,
  subject: String,
  body: String,
) -> Result(Int, String) {
  use _ <- result.try(mail_build_mime(to, subject, body))
  queue_dispatch(
    mail_job,
    JObj([#("to", JStr(to)), #("subject", JStr(subject)), #("body", JStr(body))]),
    "mail",
    0,
    "",
  )
}

fn run_mail_job(payload: JVal) -> Result(JVal, String) {
  mail_send(
    json.get_str(payload, "to", ""),
    json.get_str(payload, "subject", ""),
    json.get_str(payload, "body", ""),
  )
  |> result.replace(JObj([#("sent", JBool(True))]))
}

// ============================================================================
// 4. Queue
// ============================================================================

const queue_handler_prefix = "q_handler:"

pub fn queue_reset() -> Nil {
  ffi.kv_clear_prefix(queue_handler_prefix)
}

pub fn queue_register(
  name: String,
  handler: fn(JVal, Int) -> Result(JVal, String),
) -> Nil {
  ffi.kv_put(queue_handler_prefix <> name, handler)
}

pub fn queue_ensure_tables() -> Nil {
  case db.is_connected() {
    False -> Nil
    True -> {
      let _ =
        db.execute(
          "CREATE TABLE IF NOT EXISTS _lyn_jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, queue TEXT NOT NULL DEFAULT 'default', name TEXT NOT NULL, payload TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, max_attempts INTEGER NOT NULL DEFAULT 3, priority INTEGER NOT NULL DEFAULT 0, available_at INTEGER NOT NULL, reserved_at INTEGER NULL, reserved_by TEXT NULL, unique_key TEXT NULL, last_error TEXT NULL, status TEXT NOT NULL DEFAULT 'pending', owner TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL)",
          [],
        )
      let _ =
        db.execute(
          "CREATE TABLE IF NOT EXISTS _lyn_job_progress (job_id INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'pending', progress INTEGER NOT NULL DEFAULT 0, message TEXT NOT NULL DEFAULT '', result TEXT NOT NULL DEFAULT '', owner TEXT NOT NULL DEFAULT '', updated_at INTEGER NOT NULL)",
          [],
        )
      Nil
    }
  }
}

pub fn queue_dispatch(
  name: String,
  payload: JVal,
  queue_name: String,
  delay_sec: Int,
  owner: String,
) -> Result(Int, String) {
  queue_ensure_tables()
  db.transaction(fn() {
    new_job(name, payload, queue_name, delay_sec, owner, JNull)
  })
}

/// As queue_dispatch, but gives the waiting or running job with this key when there is one.
pub fn queue_dispatch_unique(
  unique_key: String,
  name: String,
  payload: JVal,
  queue_name: String,
  delay_sec: Int,
  owner: String,
) -> Result(Int, String) {
  queue_ensure_tables()
  db.transaction(fn() {
    use row <- result.try(
      db.query_one(
        "SELECT id FROM _lyn_jobs WHERE unique_key = ? AND name = ? AND status IN ('pending', 'running') LIMIT 1",
        [JStr(unique_key), JStr(name)],
      ),
    )
    case row {
      JNull ->
        new_job(name, payload, queue_name, delay_sec, owner, JStr(unique_key))
      _ -> Ok(json.get_int(row, "id", 0))
    }
  })
}

fn new_job(
  name: String,
  payload: JVal,
  queue_name: String,
  delay_sec: Int,
  owner: String,
  unique_key: JVal,
) -> Result(Int, String) {
  let now = ffi.now_sec()
  use jid <- result.try(
    db.insert_get_id(
      "INSERT INTO _lyn_jobs (queue, name, payload, available_at, status, owner, unique_key, created_at) VALUES (?, ?, ?, ?, 'pending', ?, ?, ?)",
      [
        JStr(queue_name),
        JStr(name),
        JStr(json.encode(payload)),
        JInt(now + int.max(0, delay_sec)),
        JStr(owner),
        unique_key,
        JInt(now),
      ],
    ),
  )
  db.execute(
    "INSERT OR REPLACE INTO _lyn_job_progress (job_id, name, status, progress, message, result, owner, updated_at) VALUES (?, ?, 'queued', 0, 'Queued...', '', ?, ?)",
    [JInt(jid), JStr(name), JStr(owner), JInt(now)],
  )
  |> result.replace(jid)
}

/// Tells how far a job is, and keeps it: a job that says nothing for five minutes
/// counts as lost and runs again.
pub fn queue_report_progress(
  job_id: Int,
  pct: Int,
  message: String,
  status: String,
  result_val: JVal,
) -> Nil {
  let lease: String = case ffi.pdict_get(lease_key <> int.to_string(job_id)) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> ""
  }
  let mine = case lease {
    // not a worker: the app tells about a job that it runs itself
    "" -> True
    _ ->
      changed(
        db.execute(
          "UPDATE _lyn_jobs SET reserved_at = ? WHERE id = ? AND reserved_by = ?",
          [JInt(ffi.now_sec()), JInt(job_id), JStr(lease)],
        ),
      )
  }
  case mine {
    False -> Nil
    True -> progress(job_id, pct, message, status, result_val)
  }
}

fn changed(r: Result(#(Int, Int), String)) -> Bool {
  case r {
    Ok(#(n, _)) -> n > 0
    Error(_) -> False
  }
}

fn progress(
  job_id: Int,
  pct: Int,
  message: String,
  status: String,
  result_val: JVal,
) -> Nil {
  let res_str = case result_val {
    JNull -> ""
    v -> json.encode(v)
  }
  let _ =
    db.execute(
      "UPDATE _lyn_job_progress SET status = ?, progress = ?, message = ?, result = ?, updated_at = ? WHERE job_id = ?",
      [
        JStr(status),
        JInt(int.max(0, int.min(100, pct))),
        JStr(message),
        JStr(res_str),
        JInt(ffi.now_sec()),
        JInt(job_id),
      ],
    )
  let _ = live_publish("job:" <> int.to_string(job_id), "progress", JNull)
  Nil
}

pub fn queue_job_progress(job_id: Int) -> Result(JVal, Nil) {
  queue_ensure_tables()
  case
    db.query_one("SELECT * FROM _lyn_job_progress WHERE job_id = ? LIMIT 1", [
      JInt(job_id),
    ])
  {
    Ok(JNull) | Error(_) -> Error(Nil)
    Ok(row) -> Ok(row)
  }
}

/// H-19: Enforce strict job ownership (fail-closed if owner is unset or mismatches).
pub fn queue_is_owner(job_id: Int, u: JVal) -> Bool {
  case u == JNull {
    True -> False
    False ->
      case queue_job_progress(job_id) {
        Error(_) -> False
        Ok(row) -> {
          let owner = json.get_str(row, "owner", "")
          let uid = json.get_str(u, "id", "")
          owner != "" && uid != "" && owner == uid
        }
      }
  }
}

const lease_key = "queue:lease:"

const lease_sec = 300

/// Runs the jobs that wait, at most `max_jobs` (0: all). Returns how many ran.
pub fn queue_work(queue_name: String, max_jobs: Int) -> Int {
  queue_ensure_tables()
  do_queue_work(queue_name, max_jobs, 0).0
}

/// One statement takes the job, so two workers never take the same one. A job whose
/// worker died is taken again when its lease is over.
fn claim(queue_name: String, lease: String) -> Result(JVal, String) {
  let now = JInt(ffi.now_sec())
  db.query_one(
    "UPDATE _lyn_jobs SET status = 'running', attempts = attempts + 1, reserved_at = ?, reserved_by = ? WHERE id = (SELECT id FROM _lyn_jobs WHERE queue = ? AND ((status = 'pending' AND available_at <= ?) OR (status = 'running' AND reserved_at < ?)) ORDER BY priority DESC, id ASC LIMIT 1) RETURNING *",
    [
      now,
      JStr(lease),
      JStr(queue_name),
      now,
      JInt(ffi.now_sec() - lease_sec),
    ],
  )
}

/// How many ran, and why the last one couldn't be taken ("" when none waits).
fn do_queue_work(
  queue_name: String,
  max_jobs: Int,
  ran: Int,
) -> #(Int, String) {
  let lease = crypto.random_hex(16)
  let job = case max_jobs > 0 && ran >= max_jobs {
    True -> Ok(JNull)
    False -> claim(queue_name, lease)
  }
  case job {
    Error(why) -> #(ran, why)
    Ok(JNull) -> #(ran, "")
    Ok(job) -> {
      run_job(job, lease)
      do_queue_work(queue_name, max_jobs, ran + 1)
    }
  }
}

fn run_job(job: JVal, lease: String) -> Nil {
  let jid = json.get_int(job, "id", 0)
  let name = json.get_str(job, "name", "")
  let attempts = json.get_int(job, "attempts", 1)
  let max_attempts = json.get_int(job, "max_attempts", 3)
  let payload =
    json.parse(json.get_str(job, "payload", "{}")) |> result.unwrap(JObj([]))
  let key = lease_key <> int.to_string(jid)
  ffi.pdict_put(key, lease)
  // whatever the job did meanwhile, only the worker that still holds it may end it
  let finish = fn(sql, params) {
    ffi.pdict_del(key)
    changed(db.execute(
      "UPDATE _lyn_jobs SET " <> sql <> " WHERE id = ? AND reserved_by = ?",
      list.append(params, [JInt(jid), JStr(lease)]),
    ))
  }
  let handler: Result(fn(JVal, Int) -> Result(JVal, String), Nil) = case name {
    _ if name == mail_job -> Ok(fn(p, _) { run_mail_job(p) })
    _ ->
      ffi.kv_get(queue_handler_prefix <> name) |> result.map(ffi.unsafe_coerce)
  }
  let outcome = case handler, attempts > max_attempts {
    _, True -> Error(#("Its worker stopped each time", False))
    Error(_), _ -> Error(#("No handler is registered for " <> name, False))
    Ok(run), _ -> {
      queue_report_progress(
        jid,
        10,
        "Running " <> name <> "...",
        "running",
        JNull,
      )
      // (what ends the job's process doesn't end the worker)
      let ended =
        alone(fn() {
          ffi.pdict_put(key, lease)
          run(payload, jid)
        })
      case ended {
        Ok(Ok(res)) -> Ok(res)
        Ok(Error(e)) -> Error(#(e, True))
        Error(crash) -> {
          ffi.write_stderr(
            "[lyn] Job " <> name <> " stopped: " <> mask.message(crash) <> "\n",
          )
          Error(#("The job stopped with an error" <> trace_mark <> crash, True))
        }
      }
    }
  }
  case outcome {
    Ok(res) ->
      case finish("status = 'completed'", []) {
        False -> Nil
        True -> {
          let said = case queue_job_progress(jid) {
            Ok(p) -> json.get_str(p, "message", "")
            Error(_) -> ""
          }
          let message = case
            said == "" || string.starts_with(said, "Running ")
          {
            True -> "Completed."
            False -> said
          }
          progress(jid, 100, message, "completed", res)
        }
      }
    Error(#(whole, again)) -> {
      case again && attempts < max_attempts {
        True -> {
          let wait = 5 * int.bitwise_shift_left(1, attempts)
          case
            finish("status = 'pending', available_at = ?, last_error = ?", [
              JInt(ffi.now_sec() + wait),
              JStr(whole),
            ])
          {
            False -> Nil
            True ->
              progress(
                jid,
                0,
                job_failed <> ", next try in " <> int.to_string(wait) <> " s",
                "queued",
                JNull,
              )
          }
        }
        False ->
          case finish("status = 'failed', last_error = ?", [JStr(whole)]) {
            False -> Nil
            True -> progress(jid, 100, job_failed, "failed", JNull)
          }
      }
    }
  }
}

/// What pages read of a job that failed, while developing too: `queue_job_progress` and live
/// events are for anybody. Why it did is in Studio and in the queue's own table.
const job_failed = "The job failed"

/// What a job that crashed keeps in `last_error` behind the message: where it was.
const trace_mark = "\n\nTrace: "

fn split_error(text: String) -> #(String, JVal) {
  case exact.split_once(text, trace_mark) {
    Ok(#(message, trace)) -> #(message, JStr(trace))
    Error(_) -> #(text, JNull)
  }
}

fn error_told(job: JVal) -> JVal {
  told(JStr(split_error(json.get_str(job, "last_error", "")).0))
}

/// Works until the program is stopped.
pub fn queue_watch(queue_names: List(String)) -> Nil {
  let ran = list.fold(queue_names, 0, fn(n, q) { n + queue_work(q, 50) })
  case ran {
    0 -> ffi.sleep_ms(1000)
    _ -> Nil
  }
  queue_watch(queue_names)
}

pub fn queue_status() -> JVal {
  queue_ensure_tables()
  let pending =
    db.scalar_int(
      "SELECT COUNT(*) FROM _lyn_jobs WHERE status = 'pending'",
      [],
      0,
    )
  let running =
    db.scalar_int(
      "SELECT COUNT(*) FROM _lyn_jobs WHERE status = 'running'",
      [],
      0,
    )
  let completed =
    db.scalar_int(
      "SELECT COUNT(*) FROM _lyn_jobs WHERE status = 'completed'",
      [],
      0,
    )
  let failed =
    db.scalar_int(
      "SELECT COUNT(*) FROM _lyn_jobs WHERE status = 'failed'",
      [],
      0,
    )
  JObj([
    #("pending", JInt(pending)),
    #("running", JInt(running)),
    #("completed", JInt(completed)),
    #("failed", JInt(failed)),
  ])
}

// --- What Studio shows of the queue ---

fn count(where: String, params: List(JVal)) -> Result(Int, String) {
  use row <- result.map(db.query_one(
    "SELECT COUNT(*) AS n FROM _lyn_jobs WHERE " <> where,
    params,
  ))
  json.get_int(row, "n", 0)
}

const waiting = "status = 'pending'"

/// `{pending, delayed, reserved, failed, queues: {name: jobs}}`: the jobs that wait or
/// run, and those that failed.
pub fn queue_stats() -> Result(JVal, String) {
  queue_ensure_tables()
  queue_counts()
}

/// As queue_stats, for a queue whose tables are there: it makes none.
pub fn queue_counts() -> Result(JVal, String) {
  let now = JInt(ffi.now_sec())
  use pending <- result.try(count(waiting <> " AND available_at <= ?", [now]))
  use delayed <- result.try(count(waiting <> " AND available_at > ?", [now]))
  use reserved <- result.try(count("status = 'running'", []))
  use failed <- result.try(count("status = 'failed'", []))
  use queues <- result.map(
    db.query(
      "SELECT queue, COUNT(*) AS n FROM _lyn_jobs WHERE status IN ('pending', 'running') GROUP BY queue ORDER BY queue",
      [],
    ),
  )
  JObj([
    #("pending", JInt(pending)),
    #("delayed", JInt(delayed)),
    #("reserved", JInt(reserved)),
    #("failed", JInt(failed)),
    #(
      "queues",
      JObj(
        list.map(queues, fn(q) {
          #(json.get_str(q, "queue", ""), json.get(q, "n"))
        }),
      ),
    ),
  ])
}

/// The names of the queues that have jobs waiting or running.
pub fn queue_names() -> Result(List(String), String) {
  use stats <- result.map(queue_stats())
  list.map(json.get_pairs(json.get(stats, "queues")), fn(q) { q.0 })
}

fn told(v: JVal) -> JVal {
  case v {
    JStr("") -> JNull
    v -> v
  }
}

fn kept(text: JVal) -> JVal {
  json.parse(json.as_str(text)) |> result.unwrap(text)
}

/// The jobs that wait or run, the next one first.
pub fn queue_jobs(limit: Int) -> Result(List(JVal), String) {
  use rows <- result.map(
    db.query(
      "SELECT * FROM _lyn_jobs WHERE status IN ('pending', 'running') ORDER BY priority DESC, available_at, id LIMIT ?",
      [JInt(limit)],
    ),
  )
  use job <- list.map(rows)
  let at = json.get(job, _)
  JObj([
    #("id", at("id")),
    #("queue", at("queue")),
    #("name", at("name")),
    #("payload", kept(at("payload"))),
    #("attempts", at("attempts")),
    #("maxAttempts", at("max_attempts")),
    #("priority", at("priority")),
    #("availableAt", at("available_at")),
    #("reservedAt", at("reserved_at")),
    #("reservedBy", told(at("reserved_by"))),
    #("uniqueKey", told(at("unique_key"))),
    #("lastError", error_told(job)),
    #("createdAt", at("created_at")),
  ])
}

/// The jobs that failed for good, the last one first.
pub fn queue_failed_jobs(limit: Int) -> Result(List(JVal), String) {
  use rows <- result.map(
    db.query(
      "SELECT j.*, COALESCE(p.updated_at, j.reserved_at, j.created_at) AS failed_at FROM _lyn_jobs j LEFT JOIN _lyn_job_progress p ON p.job_id = j.id WHERE j.status = 'failed' ORDER BY failed_at DESC, j.id DESC LIMIT ?",
      [JInt(limit)],
    ),
  )
  use job <- list.map(rows)
  let at = json.get(job, _)
  let #(message, trace) = split_error(json.get_str(job, "last_error", ""))
  JObj([
    #("id", at("id")),
    #("queue", at("queue")),
    #("name", at("name")),
    #("payload", at("payload")),
    #("attempts", at("attempts")),
    // (a job of this port fails with a text)
    #("exception_class", JStr("Error")),
    #("error_message", JStr(message)),
    #("trace", trace),
    #("failed_at", at("failed_at")),
  ])
}

/// The last news from jobs, finished ones too.
pub fn queue_progress_list(limit: Int) -> Result(List(JVal), String) {
  use rows <- result.map(
    db.query(
      "SELECT p.*, COALESCE(j.queue, '') AS queue, j.last_error AS last_error FROM _lyn_job_progress p LEFT JOIN _lyn_jobs j ON j.id = p.job_id ORDER BY p.updated_at DESC, p.job_id DESC LIMIT ?",
      [JInt(limit)],
    ),
  )
  use p <- list.map(rows)
  let at = json.get(p, _)
  JObj([
    #("jobId", at("job_id")),
    #("queue", at("queue")),
    #("name", at("name")),
    #("status", at("status")),
    #("progress", at("progress")),
    #("message", at("message")),
    #("result", case at("result") {
      JStr("") -> JNull
      text -> kept(text)
    }),
    #("error", case at("status") {
      JStr("failed") -> error_told(p)
      _ -> JNull
    }),
    #("updatedAt", at("updated_at")),
  ])
}

const again =
  "UPDATE _lyn_jobs SET status = 'pending', attempts = 0, available_at = ?, reserved_at = NULL, reserved_by = NULL WHERE status = 'failed'"

/// Lets a failed job run again. False when none with this id has failed: of two calls at
/// once, one gets it.
pub fn queue_retry(job_id: Int) -> Result(Bool, String) {
  use done <- result.map(
    db.execute(again <> " AND id = ?", [JInt(ffi.now_sec()), JInt(job_id)]),
  )
  case done.0 > 0 {
    True -> {
      progress(job_id, 0, "Queued again...", "queued", JNull)
      True
    }
    False -> False
  }
}

/// Lets all failed jobs run again. Returns how many.
pub fn queue_retry_all() -> Result(Int, String) {
  use done <- result.map(db.execute(again, [JInt(ffi.now_sec())]))
  done.0
}

/// Takes a failed job away. False when none with this id has failed.
pub fn queue_forget(job_id: Int) -> Result(Bool, String) {
  use done <- result.map(
    db.execute("DELETE FROM _lyn_jobs WHERE status = 'failed' AND id = ?", [
      JInt(job_id),
    ]),
  )
  case done.0 > 0 {
    True -> {
      let _ =
        db.execute("DELETE FROM _lyn_job_progress WHERE job_id = ?", [
          JInt(job_id),
        ])
      True
    }
    False -> False
  }
}

/// Takes all failed jobs away. Returns how many.
pub fn queue_forget_all() -> Result(Int, String) {
  use done <- result.map(
    db.execute("DELETE FROM _lyn_jobs WHERE status = 'failed'", []),
  )
  let _ =
    db.execute(
      "DELETE FROM _lyn_job_progress WHERE status = 'failed' AND job_id NOT IN (SELECT id FROM _lyn_jobs)",
      [],
    )
  done.0
}

/// Runs waiting jobs of these queues, at most `max_jobs` in all. Returns how many ran.
pub fn queue_work_some(queues: List(String), max_jobs: Int) -> Int {
  use ran, queue <- list.fold(queues, 0)
  case ran < max_jobs {
    True -> ran + queue_work(queue, max_jobs - ran)
    False -> ran
  }
}

/// As queue_work_some, but says when the database doesn't answer.
pub fn queue_try_work(
  queues: List(String),
  max_jobs: Int,
) -> Result(Int, String) {
  queue_ensure_tables()
  use ran, queue <- list.try_fold(queues, 0)
  case ran < max_jobs {
    False -> Ok(ran)
    True ->
      case do_queue_work(queue, max_jobs - ran, 0) {
        #(n, "") -> Ok(ran + n)
        #(_, why) -> Error(why)
      }
  }
}

// ============================================================================
// 5. Scheduler
// ============================================================================

pub type CronTask {
  CronTask(
    name: String,
    expression: String,
    description: String,
    run: fn() -> Nil,
  )
}

const sched_key = "schedule:tasks"

/// The minute of a task's last run, in an app without a database
const sched_ran_prefix = "schedule:ran:"

pub fn schedule_reset() -> Nil {
  ffi.kv_put(sched_key, [])
  ffi.kv_clear_prefix(sched_ran_prefix)
}

/// Registers a task for a cron time: "0 7 * * mon-fri", "*/15 * * * *", "@daily".
/// The clock is the server's own. A task whose time can't be read is in the list, with
/// what is wrong with it, and never runs at a time; the app and the other tasks do.
pub fn schedule_call(
  name: String,
  expression: String,
  description: String,
  run: fn() -> Nil,
) -> Nil {
  case cron_problem(expression) {
    "" -> Nil
    e -> env.notice("[lyn] Scheduled task " <> name <> ": " <> e)
  }
  let filtered = list.filter(schedule_list(), fn(t) { t.name != name })
  ffi.kv_put(
    sched_key,
    list.append(filtered, [CronTask(name, expression, description, run)]),
  )
}

pub fn schedule_list() -> List(CronTask) {
  case ffi.kv_get(sched_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
}

pub fn schedule_list_jval() -> JVal {
  JArr(
    list.map(schedule_list(), fn(t) {
      JObj([
        #("name", JStr(t.name)),
        #("expression", JStr(t.expression)),
        #("description", JStr(t.description)),
      ])
    }),
  )
}

/// Runs every task now, whatever its time. Returns how many.
pub fn schedule_run_all() -> Int {
  list.length(schedule_runs_all())
}

/// As schedule_run_all, with how each one ended.
pub fn schedule_runs_all() -> List(#(String, ScheduleRun)) {
  use t <- list.map(schedule_list())
  #(t.name, run_task(t))
}

/// How a run of a task ended. `error` is empty when it ran to its end; `duration_ms` is
/// None when it never began.
pub type ScheduleRun {
  ScheduleRun(ran: Bool, duration_ms: Option(Float), error: String)
}

/// Runs one task now, whatever its time. An error: there is none of this name.
pub fn schedule_run_one(name: String) -> Result(ScheduleRun, Nil) {
  use task <- result.map(list.find(schedule_list(), fn(t) { t.name == name }))
  run_task(task)
}

/// Each task runs in a process of its own: one that ends its process, or leaves a
/// transaction open, takes nothing along.
@external(erlang, "lyn_beam_ffi", "alone")
fn alone(body: fn() -> a) -> Result(a, String)

fn run_task(t: CronTask) -> ScheduleRun {
  let note = activity.run_started(t.name)
  let started = ffi.now_us()
  let outcome = alone(t.run)
  let ms = Some(int.to_float({ ffi.now_us() - started } / 10) /. 100.0)
  let run = case outcome {
    Ok(_) -> ScheduleRun(True, ms, "")
    Error(why) -> ScheduleRun(False, ms, or_failed(mask.message(why)))
  }
  ended(t, note, run)
}

fn or_failed(why: String) -> String {
  case why {
    "" -> "The task failed"
    _ -> why
  }
}

/// A task that couldn't begin has failed, and the others of its minute still run.
fn not_run(t: CronTask, why: String) -> ScheduleRun {
  let note = activity.run_started(t.name)
  ended(t, note, ScheduleRun(False, None, or_failed(mask.message(why))))
}

fn ended(t: CronTask, note: Dynamic, run: ScheduleRun) -> ScheduleRun {
  case run.ran {
    True -> Nil
    False ->
      ffi.write_stderr(
        "[lyn] Scheduled task " <> t.name <> " failed: " <> run.error <> "\n",
      )
  }
  let names = list.map(schedule_list(), fn(t) { t.name })
  activity.run_ended(note, run.ran, run.duration_ms, run.error, names)
  run
}

/// Runs the tasks whose time is this minute, each once, however many servers ask.
/// Call it every minute (`lyngl schedule:run` from cron, or `lyngl schedule:work`).
/// Returns the names of those that ran, also when one stopped with an error.
pub fn schedule_run_due() -> List(String) {
  use #(name, run) <- list.filter_map(schedule_runs_due())
  case run.duration_ms {
    // (it never began)
    None -> Error(Nil)
    Some(_) -> Ok(name)
  }
}

/// As schedule_run_due, with how each one ended; also those that couldn't begin.
pub fn schedule_runs_due() -> List(#(String, ScheduleRun)) {
  let now = ffi.now_sec()
  // (the minute itself, not what the clock shows: that comes twice when it is set back)
  let minute = int.to_string(now / 60)
  use t <- list.filter_map(schedule_list())
  let problem = cron_problem(t.expression)
  use <- bool.guard(problem == "" && !cron_due(t.expression, now), Error(Nil))
  case first_to_run(t.name, minute) {
    Ok(False) -> Error(Nil)
    Ok(True) if problem == "" -> Ok(#(t.name, run_task(t)))
    Ok(True) -> Ok(#(t.name, not_run(t, problem)))
    Error(why) ->
      Ok(#(
        t.name,
        not_run(t, "It can't be told whether another server runs it: " <> why),
      ))
  }
}

@external(erlang, "lyn_service_ffi", "kv_add")
fn kv_add(key: String, val: a) -> Bool

fn first_to_run(name: String, minute: String) -> Result(Bool, String) {
  case db.is_connected() {
    False -> {
      // (one key for a task: they would pile up)
      use <- in_turn("schedule")
      let key = sched_ran_prefix <> name
      let last: String = case ffi.kv_get(key) {
        Ok(v) -> ffi.unsafe_coerce(v)
        Error(_) -> ""
      }
      ffi.kv_put(key, minute)
      Ok(last != minute)
    }
    True -> {
      use _ <- result.try(
        db.execute(
          "CREATE TABLE IF NOT EXISTS _lyn_schedule_runs (name TEXT NOT NULL, minute TEXT NOT NULL, ran_at INTEGER NOT NULL, PRIMARY KEY (name, minute))",
          [],
        ),
      )
      use _ <- result.try(
        db.execute("DELETE FROM _lyn_schedule_runs WHERE ran_at < ?", [
          JInt(ffi.now_sec() - 86_400),
        ]),
      )
      use done <- result.map(
        db.execute(
          "INSERT OR IGNORE INTO _lyn_schedule_runs (name, minute, ran_at) VALUES (?, ?, ?)",
          [JStr(name), JStr(minute), JInt(ffi.now_sec())],
        ),
      )
      done.0 > 0
    }
  }
}

/// Runs the tasks at their times until the program is stopped.
pub fn schedule_watch() -> Nil {
  let _ = schedule_run_due()
  ffi.sleep_ms(60_000 - ffi.now_ms() % 60_000 + 50)
  schedule_watch()
}

const months = [
  "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov",
  "dec",
]

const weekdays = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

/// What is wrong with a cron time, or "".
pub fn cron_problem(expression: String) -> String {
  case cron_fields(expression) {
    Ok(_) -> ""
    Error(why) -> why
  }
}

/// The values each field stands for: minutes, hours, days, months, weekdays (0 = Sunday).
fn cron_fields(expression: String) -> Result(List(#(Bool, List(Int))), String) {
  let text = case string.lowercase(string.trim(expression)) {
    "@yearly" | "@annually" -> "0 0 1 1 *"
    "@monthly" -> "0 0 1 * *"
    "@weekly" -> "0 0 * * 0"
    "@daily" | "@midnight" -> "0 0 * * *"
    "@hourly" -> "0 * * * *"
    t -> t
  }
  let fields = exact.split(ffi.regex_replace_all(text, "\\s+", " "), " ")
  case fields {
    [mi, h, d, mo, dow] ->
      list.try_map(
        [
          #(mi, 0, 59, []),
          #(h, 0, 23, []),
          #(d, 1, 31, []),
          #(mo, 1, 12, months),
          #(dow, 0, 7, weekdays),
        ],
        fn(f) {
          let #(field, low, high, names) = f
          exact.split(field, ",")
          |> list.try_map(cron_part(_, low, high, names))
          |> result.map(fn(vs) {
            #(string.starts_with(field, "*"), list.flatten(vs))
          })
          |> result.replace_error(
            "\"" <> expression <> "\" isn't a cron time: " <> field,
          )
        },
      )
    _ ->
      Error(
        "\""
        <> expression
        <> "\" isn't a cron time: it has five fields (minute hour day month weekday)",
      )
  }
}

fn cron_part(
  part: String,
  low: Int,
  high: Int,
  names: List(String),
) -> Result(List(Int), Nil) {
  let number = fn(s) {
    let named =
      list.index_map(names, fn(n, i) { #(n, i + low) }) |> list.key_find(s)
    use n <- result.try(result.or(named, int.parse(s)))
    case n >= low && n <= high {
      True -> Ok(n)
      False -> Error(Nil)
    }
  }
  let #(range, step) = case exact.split_once(part, "/") {
    Ok(#(r, s)) -> #(r, int.parse(s))
    Error(_) -> #(part, Ok(1))
  }
  let stepped = exact.contains(part, "/")
  use step <- result.try(step)
  use #(a, b) <- result.try(case range, exact.split_once(range, "-") {
    "*", _ -> Ok(#(low, high))
    _, Ok(#(x, y)) -> {
      use a <- result.try(number(x))
      use b <- result.map(number(y))
      #(a, b)
    }
    _, Error(_) ->
      result.map(number(range), fn(a) {
        case stepped {
          True -> #(a, high)
          False -> #(a, a)
        }
      })
  })
  case step > 0 && a <= b {
    False -> Error(Nil)
    True ->
      Ok(
        int.range(a, b + 1, [], list.prepend)
        |> list.filter(fn(n) { { n - a } % step == 0 }),
      )
  }
}

/// Whether a cron time is this minute. As in cron, a day of the month and a weekday
/// together mean one or the other.
pub fn cron_matches(
  expression: String,
  minute: Int,
  hour: Int,
  day: Int,
  month: Int,
  weekday: Int,
) -> Bool {
  case cron_fields(expression) {
    Ok(fields) ->
      on_this_day(fields, day, month, weekday)
      && list.contains(field_values(fields, 0), minute)
      && list.contains(field_values(fields, 1), hour)
    Error(_) -> False
  }
}

fn on_this_day(fields: Fields, day: Int, month: Int, weekday: Int) -> Bool {
  case fields {
    [_, _, #(any_day, d), #(_, mo), #(any_dow, dow)] -> {
      let on_day = list.contains(d, day)
      let on_dow =
        list.contains(dow, weekday) || { weekday == 0 && list.contains(dow, 7) }
      list.contains(mo, month)
      && case any_day || any_dow {
        True -> on_day && on_dow
        False -> on_day || on_dow
      }
    }
    _ -> False
  }
}

fn field_values(fields: Fields, at: Int) -> List(Int) {
  list.drop(fields, at)
  |> list.first
  |> result.map(fn(f) { f.1 })
  |> result.unwrap([])
}

/// How far the server's clock is ahead of UTC at a moment (Unix seconds), in seconds.
@external(erlang, "lyn_service_ffi", "clock_offset")
fn clock_offset(unix: Int) -> Int

/// Year, month, day, hour, minute and weekday (0 = Sunday) of a moment in UTC.
@external(erlang, "lyn_service_ffi", "utc_at")
fn utc_at(unix: Int) -> #(Int, Int, Int, Int, Int, Int)

type Fields =
  List(#(Bool, List(Int)))

/// Whether a cron time is the minute of this moment (Unix seconds) by the server's clock.
///
/// When the clocks change, as cron does it: a time that has both its minute and its hour
/// (`30 2 * * *`) runs once when an hour comes twice, and in the first minute afterwards
/// when its own was left out. One with a `*` there (`*/5 * * * *`, `@hourly`) follows the
/// real time.
pub fn cron_due(expression: String, at: Int) -> Bool {
  cron_due_at(expression, at, clock_offset)
}

/// The next minute after `after` (Unix seconds) that a cron time stands for: the first one
/// that `cron_due` finds. An error when there is none within four years, or the time can't
/// be read.
pub fn cron_next(expression: String, after: Int) -> Result(Int, Nil) {
  cron_next_at(expression, after, clock_offset)
}

/// As cron_due, by the clock that `offset` gives.
@internal
pub fn cron_due_at(
  expression: String,
  at: Int,
  offset: fn(Int) -> Int,
) -> Bool {
  case cron_fields(expression) {
    Ok(fields) -> is_due(fields, at, offset)
    Error(_) -> False
  }
}

/// As cron_next, by the clock that `offset` gives.
@internal
pub fn cron_next_at(
  expression: String,
  after: Int,
  offset: fn(Int) -> Int,
) -> Result(Int, Nil) {
  use fields <- result.try(cron_fields(expression) |> result.replace_error(Nil))
  let first = after - after % 60 + 60
  next_due(fields, first, first + 1461 * 86_400, offset)
}

fn is_due(fields: Fields, at: Int, offset: fn(Int) -> Int) -> Bool {
  // (neither the minute nor the hour starts with `*`)
  let fixed = !list.any(list.take(fields, 2), fn(f) { f.0 })
  let now = shows(fields, at + offset(at))
  use <- bool.guard(!fixed, now)
  case last_change(at, offset), now {
    Error(_), _ -> now
    // the second time the clock shows this minute
    Ok(#(from, by)), True if by < 0 -> at >= from - by
    Ok(_), True -> True
    // the first minute after some were left out: was its own among them?
    Ok(#(from, by)), False if by > 0 && at < from + 60 -> {
      let left_out = from + offset(from) - by
      int.range(0, by / 60, [], list.prepend)
      |> list.any(fn(n) { shows(fields, left_out + n * 60) })
    }
    Ok(_), False -> False
  }
}

/// Whether these fields are a minute of the clock (its time as if it were UTC).
fn shows(fields: Fields, clock: Int) -> Bool {
  let #(_, mo, d, h, mi, dow) = utc_at(clock)
  on_this_day(fields, d, mo, dow)
  && list.contains(field_values(fields, 0), mi)
  && list.contains(field_values(fields, 1), h)
}

/// The change of the clock in the three hours before a moment: when it was, and by how
/// many seconds it went forward (less than 0: back).
fn last_change(at: Int, offset: fn(Int) -> Int) -> Result(#(Int, Int), Nil) {
  let before = offset(at - 10_800)
  let after = offset(at)
  case before == after {
    True -> Error(Nil)
    False -> Ok(#(change_between(at - 10_800, at, offset), after - before))
  }
}

/// The first second with the new offset: `old` has the old one, `new` the new one.
fn change_between(old: Int, new: Int, offset: fn(Int) -> Int) -> Int {
  use <- bool.guard(new - old <= 1, new)
  let middle = { old + new } / 2
  case offset(middle) == offset(old) {
    True -> change_between(middle, new, offset)
    False -> change_between(old, middle, offset)
  }
}

/// Counts moments, not what the clock shows: it may show an hour twice, or leave one out.
fn next_due(
  fields: Fields,
  at: Int,
  end: Int,
  offset: fn(Int) -> Int,
) -> Result(Int, Nil) {
  use <- bool.guard(at > end, Error(Nil))
  use <- bool.guard(is_due(fields, at, offset), Ok(at))
  let #(_, mo, d, h, mi, dow) = utc_at(at + offset(at))
  // To the next day, hour or minute
  let minutes = case
    on_this_day(fields, d, mo, dow),
    list.contains(field_values(fields, 1), h)
  {
    False, _ -> 1440 - 60 * h - mi
    _, False -> 60 - mi
    _, _ -> 1
  }
  let next = at + 60 * minutes
  // but not past a change of the clock, where the next of them is another
  let next = case offset(next) == offset(at) {
    True -> next
    False -> change_between(at, next, offset)
  }
  // (a change is at a whole minute; if one isn't, the minute after it)
  next_due(fields, { next + 59 } / 60 * 60, end, offset)
}

// ============================================================================
// 6. Deny-by-Default Realtime Live Hub (H-19, ETag, JSON & SSE)
// ============================================================================

pub type LiveChannelGuard {
  LiveChannelGuard(
    pattern: String,
    guard: fn(JVal, List(#(String, String))) -> Bool,
  )
}

const live_guards_key = "live:guards"

const live_mem_key = "live:mem_events"

const live_seq_key = "live:mem_seq"

/// Events in memory up to this number are gone: they were an earlier program's, or are
/// too many ago.
const live_gone_key = "live:mem_gone"

pub fn live_reset() -> Nil {
  ffi.kv_put(live_guards_key, [])
  ffi.kv_put(live_mem_key, [])
  ffi.kv_del(live_seq_key)
  ffi.kv_del(live_gone_key)
}

pub fn live_channel(
  pattern: String,
  guard: fn(JVal, List(#(String, String))) -> Bool,
) -> Nil {
  let filtered = list.filter(live_guards(), fn(g) { g.pattern != pattern })
  ffi.kv_put(
    live_guards_key,
    list.append(filtered, [LiveChannelGuard(pattern, guard)]),
  )
}

fn live_guards() -> List(LiveChannelGuard) {
  case ffi.kv_get(live_guards_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
}

fn match_channel_pattern(
  pattern: String,
  channel: String,
) -> Result(List(#(String, String)), Nil) {
  case pattern == channel {
    True -> Ok([])
    False -> {
      let p_segs = exact.split(pattern, ":")
      let c_segs = exact.split(channel, ":")
      case list.length(p_segs) == list.length(c_segs) {
        False -> Error(Nil)
        True -> match_ch_segs(p_segs, c_segs, [])
      }
    }
  }
}

fn match_ch_segs(
  ps: List(String),
  cs: List(String),
  acc: List(#(String, String)),
) -> Result(List(#(String, String)), Nil) {
  case ps, cs {
    [], [] -> Ok(list.reverse(acc))
    [p, ..pt], [c, ..ct] ->
      case is_param(p) {
        True -> {
          let name = exact.slice(p, 1, exact.length(p) - 2)
          match_ch_segs(pt, ct, [#(name, c), ..acc])
        }
        False ->
          case p == c {
            True -> match_ch_segs(pt, ct, acc)
            False -> Error(Nil)
          }
      }
    _, _ -> Error(Nil)
  }
}

/// H-19: Deny-by-default channel authorization.
pub fn live_can_subscribe(channel: String, u: JVal) -> Bool {
  list.any(live_guards(), fn(g) {
    case match_channel_pattern(g.pattern, channel) {
      // a guard that stops with an error opens nothing
      Ok(params) ->
        ffi.attempt(fn() { g.guard(u, params) }) |> result.unwrap(False)
      Error(_) -> False
    }
  })
}

fn live_ensure_table() -> Nil {
  case db.is_connected() {
    False -> Nil
    True -> {
      let _ =
        db.execute(
          "CREATE TABLE IF NOT EXISTS _lyn_live_events (id INTEGER PRIMARY KEY AUTOINCREMENT, channel TEXT NOT NULL, event TEXT NOT NULL DEFAULT 'update', payload TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL)",
          [],
        )
      Nil
    }
  }
}

/// The number of the newest event. Numbers never start over while pages are open, not in
/// a new process or with a new database either: a page ignores those it is past. So each
/// is at least the clock's milliseconds.
pub fn live_current_cursor() -> Int {
  case db.is_connected() {
    // (0 when there is no table yet: looking makes none)
    True ->
      db.scalar_int("SELECT COALESCE(MAX(id), 0) FROM _lyn_live_events", [], 0)
    False ->
      case ffi.kv_get(live_seq_key) {
        Ok(v) -> ffi.unsafe_coerce(v)
        Error(_) -> in_turn("live", live_first_number)
      }
  }
}

/// (Inside `in_turn("live")`.)
fn live_first_number() -> Int {
  case ffi.kv_get(live_seq_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> {
      let now = ffi.now_ms()
      ffi.kv_put(live_gone_key, now)
      ffi.kv_put(live_seq_key, now)
      now
    }
  }
}

/// How far a page with live values is: the newest event when the request began to work
/// them out. A change that comes while a value is being read is news to the page then.
/// Asked once for a request, by its first component that shows a live value.
pub fn live_page_cursor() -> Int {
  case ffi.pdict_get(live_page_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> {
      let cursor = live_current_cursor()
      ffi.pdict_put(live_page_key, cursor)
      cursor
    }
  }
}

pub fn live_new_page() -> Nil {
  ffi.pdict_del(live_page_key)
}

const live_page_key = "live:page_cursor"

/// Tells those who listen on a channel. Returns the event's number, 0 when it couldn't be
/// kept: `live_try_publish` says why.
pub fn live_publish(channel: String, event: String, payload: JVal) -> Int {
  live_try_publish(channel, event, payload) |> result.unwrap(0)
}

/// As live_publish, with the database's error.
pub fn live_try_publish(
  channel: String,
  event: String,
  payload: JVal,
) -> Result(Int, String) {
  let raw_p = case payload {
    JNull -> ""
    v -> json.encode(v)
  }
  case db.is_connected() {
    True -> {
      live_ensure_table()
      use id <- result.map(
        db.insert_get_id(
          "INSERT INTO _lyn_live_events (id, channel, event, payload, created_at) VALUES (MAX(?, (SELECT COALESCE(MAX(seq), 0) + 1 FROM sqlite_sequence WHERE name = '_lyn_live_events')), ?, ?, ?, ?)",
          [
            JInt(ffi.now_ms()),
            JStr(channel),
            JStr(event),
            JStr(raw_p),
            JInt(ffi.now_sec()),
          ],
        ),
      )
      let _ = case id % 200 {
        0 -> live_prune(86_400)
        _ -> 0
      }
      id
    }
    False -> {
      // (one at a time: of two events at once, one would be lost)
      use <- in_turn("live")
      let next = int.max(live_first_number() + 1, ffi.now_ms())
      let ev =
        JObj([
          #("id", JInt(next)),
          #("channel", JStr(channel)),
          #("event", JStr(event)),
          #("payload", payload),
        ])
      // the last ones are enough for those who listen
      let #(kept, dropped) =
        list.split([#(ev, ffi.now_sec()), ..live_kept()], 1000)
      case dropped {
        [last, ..] -> ffi.kv_put(live_gone_key, json.get_int(last.0, "id", 0))
        [] -> Nil
      }
      ffi.kv_put(live_mem_key, kept)
      ffi.kv_put(live_seq_key, next)
      Ok(next)
    }
  }
}

@external(erlang, "lyn_beam_ffi", "locked")
fn in_turn(name: String, body: fn() -> a) -> a

/// The events in memory and when they came, newest first.
fn live_kept() -> List(#(JVal, Int)) {
  case ffi.kv_get(live_mem_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
}

// --- What Studio shows of the live channels ---

pub type LiveEvent {
  /// `payload` is its JSON as text.
  LiveEvent(
    id: Int,
    channel: String,
    event: String,
    payload: String,
    created_at: Int,
  )
}

/// "database" when the app has one, which all its servers share; else "memory".
pub fn live_transport() -> String {
  case db.is_connected() {
    True -> "database"
    False -> "memory"
  }
}

/// The names and patterns that the app opened, in its order.
pub fn live_patterns() -> List(String) {
  list.map(live_guards(), fn(g) { g.pattern })
}

/// Whether a name stands for many channels: `orders:{id}`.
pub fn live_is_pattern(name: String) -> Bool {
  exact.split(name, ":") |> list.any(is_param)
}

fn is_param(part: String) -> Bool {
  string.starts_with(part, "{") && string.ends_with(part, "}")
}

/// Whether the app opened this channel to anybody.
pub fn live_is_registered(channel: String) -> Bool {
  list.any(live_patterns(), fn(p) {
    result.is_ok(match_channel_pattern(p, channel))
  })
}

/// The newest events, the last one first. Reading makes no table. Of a payload that is
/// kept in the database only the first 8,193 characters are read.
pub fn live_events(limit: Int) -> Result(List(LiveEvent), String) {
  case db.is_connected() {
    False ->
      list.take(live_kept(), limit)
      |> list.map(fn(e) {
        let at = json.get(e.0, _)
        LiveEvent(
          json.get_int(e.0, "id", 0),
          json.as_str(at("channel")),
          json.as_str(at("event")),
          json.encode(at("payload")),
          e.1,
        )
      })
      |> Ok
    True -> {
      use there <- result.try(live_table_is_there())
      case there {
        False -> Ok([])
        True -> {
          use rows <- result.map(
            db.query(
              "SELECT id, channel, event, substr(payload, 1, 8193) AS payload, created_at FROM _lyn_live_events ORDER BY id DESC LIMIT ?",
              [JInt(limit)],
            ),
          )
          use r <- list.map(rows)
          LiveEvent(
            json.get_int(r, "id", 0),
            json.get_str(r, "channel", ""),
            json.get_str(r, "event", ""),
            case json.get_str(r, "payload", "") {
              "" -> "null"
              text -> text
            },
            json.get_int(r, "created_at", 0),
          )
        }
      }
    }
  }
}

/// The channels of the newest `scanned` events, the one with the last event first.
pub fn live_seen_channels(scanned: Int) -> Result(List(String), String) {
  case db.is_connected() {
    False ->
      list.take(live_kept(), scanned)
      |> list.map(fn(e) { json.get_str(e.0, "channel", "") })
      |> list.unique
      |> Ok
    True -> {
      use there <- result.try(live_table_is_there())
      case there {
        False -> Ok([])
        True -> {
          use rows <- result.map(
            db.query(
              "SELECT channel, MAX(id) AS last FROM (SELECT id, channel FROM _lyn_live_events ORDER BY id DESC LIMIT ?) GROUP BY channel ORDER BY last DESC",
              [JInt(scanned)],
            ),
          )
          list.map(rows, json.get_str(_, "channel", ""))
        }
      }
    }
  }
}

fn live_table_is_there() -> Result(Bool, String) {
  use row <- result.map(
    db.query_one(
      "SELECT 1 AS there FROM sqlite_master WHERE type = 'table' AND name = '_lyn_live_events'",
      [],
    ),
  )
  row != JNull
}

pub fn live_prune(max_age_sec: Int) -> Int {
  case db.is_connected() {
    False -> 0
    True -> {
      let cutoff = ffi.now_sec() - max_age_sec
      case
        db.execute("DELETE FROM _lyn_live_events WHERE created_at < ?", [
          JInt(cutoff),
        ])
      {
        Ok(#(changes, _)) -> changes
        Error(_) -> 0
      }
    }
  }
}

pub fn live_handle(req: Request) -> Response {
  case req.method == "GET" {
    False ->
      http.response_json(JObj([#("error", JStr("Method not allowed"))]), 405)
      |> http.set_header("Allow", "GET")
    True -> {
      let raw_ch = http.query_param(req, "channels", "")
      let channels =
        raw_ch
        |> exact.split(",")
        |> list.map(string.trim)
        |> list.filter(fn(c) { c != "" })
        |> list.unique
      case channels == [] || list.length(channels) > 20 {
        True ->
          http.response_json(
            JObj([#("error", JStr("Provide 1..20 channels"))]),
            400,
          )
        False -> {
          let u = auth.user()
          let forbidden =
            list.find(channels, fn(ch) { !live_can_subscribe(ch, u) })
          case forbidden {
            Ok(ch) ->
              http.response_json(
                JObj([#("error", JStr("Forbidden channel '" <> ch <> "'"))]),
                403,
              )
            Error(_) -> {
              let number = fn(text) { result.unwrap(int.parse(text), 0) }
              // (an EventSource asks with the same address again, and says in the header
              // which event it had last)
              let since =
                int.max(
                  number(http.query_param(req, "since", "0")),
                  number(http.header(req, "last-event-id", "0")),
                )
              let #(cursor, events) = case db.is_connected() {
                True -> {
                  let newest = live_current_cursor()
                  let phs = string.join(list.map(channels, fn(_) { "?" }), ",")
                  let params = [
                    JInt(since),
                    JInt(newest),
                    ..list.map(channels, fn(c) { JStr(c) })
                  ]
                  let read =
                    db.query(
                      "SELECT * FROM _lyn_live_events WHERE id > ? AND id <= ? AND channel IN ("
                        <> phs
                        <> ") ORDER BY id ASC LIMIT 100",
                      params,
                    )
                  let rows = result.unwrap(read, [])
                  let cur = case read, list.length(rows), list.last(rows) {
                    // what couldn't be read is still to come
                    Error(_), _, _ -> since
                    // when there are more than 100, the next request goes on from here
                    _, 100, Ok(r) -> json.get_int(r, "id", newest)
                    _, _, _ -> newest
                  }
                  let evs =
                    list.map(rows, fn(r) {
                      let raw_p = json.get_str(r, "payload", "")
                      let pval = case raw_p != "" {
                        True ->
                          case json.parse(raw_p) {
                            Ok(pv) -> pv
                            Error(_) -> JNull
                          }
                        False -> JNull
                      }
                      JObj([
                        #("id", JInt(json.get_int(r, "id", 0))),
                        #("channel", JStr(json.get_str(r, "channel", ""))),
                        #("event", JStr(json.get_str(r, "event", "update"))),
                        #("payload", pval),
                      ])
                    })
                  #(cur, evs)
                }
                False -> {
                  let cur = live_current_cursor()
                  let evs =
                    live_kept()
                    |> list.map(fn(e) { e.0 })
                    |> list.take_while(fn(e) {
                      json.get_int(e, "id", 0) > since
                    })
                    |> list.filter(fn(e) {
                      list.contains(channels, json.get_str(e, "channel", ""))
                    })
                    |> list.reverse
                  let gone: Int = case ffi.kv_get(live_gone_key) {
                    Ok(v) -> ffi.unsafe_coerce(v)
                    Error(_) -> 0
                  }
                  // a page from before a restart may have missed any change
                  let missed = case since > 0 && since < gone {
                    False -> []
                    True ->
                      list.map(channels, fn(c) {
                        JObj([
                          #("id", JInt(gone)),
                          #("channel", JStr(c)),
                          #("event", JStr("update")),
                          #("payload", JNull),
                        ])
                      })
                  }
                  #(cur, list.append(missed, evs))
                }
              }
              let accept = string.lowercase(http.header(req, "accept", ""))
              let is_sse =
                http.query_param(req, "stream", "") == "1"
                || exact.contains(accept, "text/event-stream")
              case is_sse {
                True -> {
                  let body = case events {
                    [] ->
                      "retry: 1500\n: cursor "
                      <> int.to_string(cursor)
                      <> "\n\n"
                    _ ->
                      "retry: 1500\n"
                      <> string.concat(
                        list.map(events, fn(ev) {
                          "id: "
                          <> int.to_string(json.get_int(ev, "id", 0))
                          <> "\ndata: "
                          <> json.encode(ev)
                          <> "\n\n"
                        }),
                      )
                  }
                  http.response_sse(body)
                }
                False -> {
                  let etag = "W/\"live-" <> int.to_string(cursor) <> "\""
                  case
                    events == []
                    && http.header(req, "if-none-match", "") == etag
                  {
                    True ->
                      http.Response(
                        status: 304,
                        headers: [
                          #("ETag", etag),
                          #("Cache-Control", "no-store"),
                        ],
                        body: <<>>,
                      )
                    False ->
                      http.response_json(
                        JObj([
                          #("cursor", JInt(cursor)),
                          #("events", JArr(events)),
                        ]),
                        200,
                      )
                      |> http.set_header("ETag", etag)
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}

// ============================================================================
// 7. ServiceMesh (H-18: HMAC-SHA256 + Ed25519 + Replay Cache + Hop Cap=8)
// ============================================================================

pub const mesh_max_hops = 8

const mesh_hmac_key = "mesh:hmac"

const mesh_ed_priv_key = "mesh:ed_priv"

const mesh_ed_pub_prefix = "mesh:ed_pub:"

const mesh_nonce_prefix = "mesh:nonce:"

pub fn mesh_reset() -> Nil {
  ffi.kv_del(mesh_hmac_key)
  ffi.kv_del(mesh_ed_priv_key)
  ffi.kv_clear_prefix(mesh_ed_pub_prefix)
  ffi.kv_clear_prefix(mesh_nonce_prefix)
}

pub fn mesh_configure_hmac(secret: String) -> Result(Nil, String) {
  case env.check_secret(secret, "ServiceAuth HMAC secret") {
    Error(e) -> Error(e)
    Ok(_) -> {
      ffi.kv_put(mesh_hmac_key, secret)
      Ok(Nil)
    }
  }
}

pub fn mesh_configure_ed25519(
  service_name: String,
  priv_b64: String,
  pub_b64: String,
) -> Nil {
  case priv_b64 != "" {
    True -> ffi.kv_put(mesh_ed_priv_key, priv_b64)
    False -> Nil
  }
  case pub_b64 != "" {
    True -> ffi.kv_put(mesh_ed_pub_prefix <> service_name, pub_b64)
    False -> Nil
  }
}

pub fn mesh_sign_request(
  service_name: String,
  method: String,
  path: String,
  body: String,
  alg: String,
  hop: Int,
) -> Result(List(#(String, String)), String) {
  case hop >= mesh_max_hops {
    True -> Error("Service mesh hop cap (8) exceeded (H-18)")
    False -> {
      let ts = int.to_string(ffi.now_sec())
      let nonce = crypto.random_hex(16)
      let canonical =
        service_name
        <> "\n"
        <> method
        <> "\n"
        <> path
        <> "\n"
        <> ts
        <> "\n"
        <> nonce
        <> "\n"
        <> crypto.sha256_hex(body)
      let sig_res = case alg == "ed25519" {
        True ->
          case ffi.kv_get(mesh_ed_priv_key) {
            Ok(v) -> crypto.ed25519_sign(canonical, ffi.unsafe_coerce(v))
            Error(_) -> Error("Ed25519 private key not configured")
          }
        False ->
          case ffi.kv_get(mesh_hmac_key) {
            Ok(v) ->
              Ok(crypto.hmac_sha256_b64url(ffi.unsafe_coerce(v), canonical))
            Error(_) -> Error("HMAC secret not configured")
          }
      }
      case sig_res {
        Error(e) -> Error(e)
        Ok(sig) ->
          Ok([
            #("X-Lyn-Service", service_name),
            #("X-Lyn-Service-Alg", alg),
            #("X-Lyn-Service-Ts", ts),
            #("X-Lyn-Service-Nonce", nonce),
            #("X-Lyn-Service-Sig", sig),
            #("X-Lyn-Service-Hop", int.to_string(hop + 1)),
          ])
      }
    }
  }
}

/// How calls between services are signed here: "ed25519" or "hmac". An error without a key.
pub fn mesh_signs() -> Result(String, Nil) {
  case ffi.kv_get(mesh_ed_priv_key), ffi.kv_get(mesh_hmac_key) {
    Ok(_), _ -> Ok("ed25519")
    _, Ok(_) -> Ok("hmac")
    _, _ -> Error(Nil)
  }
}

/// True once for each nonce. Those older than the time window are forgotten.
fn new_nonce(svc: String, nonce: String) -> Bool {
  let now = ffi.now_sec()
  ffi.kv_keys_prefix(mesh_nonce_prefix)
  |> list.each(fn(k) {
    case ffi.kv_get(k) {
      Ok(v) ->
        case ffi.unsafe_coerce(v) < now - 180 {
          True -> ffi.kv_del(k)
          False -> Nil
        }
      Error(_) -> Nil
    }
  })
  kv_add(mesh_nonce_prefix <> svc <> ":" <> nonce, now)
}

pub fn mesh_verify_request(
  headers: List(#(String, String)),
  method: String,
  path: String,
  body: String,
) -> Result(String, String) {
  let svc = http.header_from(headers, "x-lyn-service", "")
  let ts_s = http.header_from(headers, "x-lyn-service-ts", "")
  let nonce = http.header_from(headers, "x-lyn-service-nonce", "")
  let sig = http.header_from(headers, "x-lyn-service-sig", "")
  let alg = http.header_from(headers, "x-lyn-service-alg", "hmac")
  let hop = case
    int.parse(http.header_from(headers, "x-lyn-service-hop", "0"))
  {
    Ok(h) -> h
    Error(_) -> 0
  }
  case svc == "" || ts_s == "" || nonce == "" || sig == "" {
    True -> Error("Missing required X-Lyn-Service-* header (H-18)")
    False ->
      case hop > mesh_max_hops {
        True -> Error("Service mesh hop cap exceeded (H-18)")
        False ->
          case int.parse(ts_s) {
            Error(_) -> Error("Invalid service timestamp")
            Ok(ts) ->
              case int.absolute_value(ffi.now_sec() - ts) > 60 {
                True -> Error("Service timestamp outside replay window (H-18)")
                False -> {
                  let canonical =
                    svc
                    <> "\n"
                    <> method
                    <> "\n"
                    <> path
                    <> "\n"
                    <> ts_s
                    <> "\n"
                    <> nonce
                    <> "\n"
                    <> crypto.sha256_hex(body)
                  let ok = case alg == "ed25519" {
                    True ->
                      case ffi.kv_get(mesh_ed_pub_prefix <> svc) {
                        Ok(pv) ->
                          crypto.ed25519_verify(
                            canonical,
                            sig,
                            ffi.unsafe_coerce(pv),
                          )
                        Error(_) -> False
                      }
                    False ->
                      case ffi.kv_get(mesh_hmac_key) {
                        Ok(hv) -> {
                          let expected =
                            crypto.hmac_sha256_b64url(
                              ffi.unsafe_coerce(hv),
                              canonical,
                            )
                          crypto.constant_time_eq(sig, expected)
                        }
                        Error(_) -> False
                      }
                  }
                  case ok {
                    False -> Error("Invalid service signature (H-18)")
                    True ->
                      case new_nonce(svc, nonce) {
                        True -> Ok(svc)
                        False -> Error("Service nonce replay detected (H-18)")
                      }
                  }
                }
              }
          }
      }
  }
}

// ============================================================================
// 8. LSP 3.17 Protocol Handler
// ============================================================================

pub const version = "0.5.0"

/// The message that publishes the problems of the file at `uri` with the text `text`
/// (no problems: none, which clears those shown before).
pub fn lsp_report(
  uri: String,
  text: String,
  problems: fn(String, String) -> List(#(Int, String)),
) -> JVal {
  let path = case exact.split_once(uri, "://") {
    Ok(#(_, p)) -> html.url_decode(exact.replace(p, "+", "%2B"))
    Error(_) -> uri
  }
  let place = fn(line, column) {
    JObj([#("line", JInt(int.max(0, line - 1))), #("character", JInt(column))])
  }
  let found =
    list.map(problems(text, path), fn(p) {
      JObj([
        #(
          "range",
          JObj([#("start", place(p.0, 0)), #("end", place(p.0, 1000))]),
        ),
        #("severity", JInt(1)),
        #("source", JStr("lyn")),
        #("message", JStr(p.1)),
      ])
    })
  JObj([
    #("jsonrpc", JStr("2.0")),
    #("method", JStr("textDocument/publishDiagnostics")),
    #("params", JObj([#("uri", JStr(uri)), #("diagnostics", JArr(found))])),
  ])
}

/// What the editor server says to one message. `problems` gives #(line, text) for a
/// file's text and path.
pub fn lsp_answers(
  msg: JVal,
  problems: fn(String, String) -> List(#(Int, String)),
) -> List(JVal) {
  let reply = fn(key, value) {
    [
      JObj([
        #("jsonrpc", JStr("2.0")),
        #("id", json.get(msg, "id")),
        #(key, value),
      ]),
    ]
  }
  let params = json.get(msg, "params")
  let doc = json.get(params, "textDocument")
  let uri = json.get_str(doc, "uri", "")
  let report = fn(text) { [lsp_report(uri, text, problems)] }
  case json.get_str(msg, "method", "") {
    "initialize" ->
      reply(
        "result",
        JObj([
          #(
            "serverInfo",
            JObj([#("name", JStr("lyngl")), #("version", JStr(version))]),
          ),
          #(
            "capabilities",
            JObj([
              #(
                "textDocumentSync",
                JObj([
                  #("openClose", JBool(True)),
                  #("change", JInt(1)),
                  #("save", JObj([#("includeText", JBool(True))])),
                ]),
              ),
              #(
                "completionProvider",
                JObj([#("triggerCharacters", JArr([JStr("@")]))]),
              ),
            ]),
          ),
        ]),
      )
    "textDocument/didOpen" -> report(json.get_str(doc, "text", ""))
    "textDocument/didChange" ->
      case list.last(json.as_list(json.get(params, "contentChanges"))) {
        Ok(c) -> report(json.get_str(c, "text", ""))
        Error(_) -> []
      }
    "textDocument/completion" ->
      [
        "@Route", "@Server", "@Auth", "@Can", "@Permission", "@Middleware",
        "@RateLimit", "@Service", "state", "derived", "context", "live", "prop",
        "Page.title", "Page.head", "Page.path",
      ]
      |> list.map(fn(l) { JObj([#("label", JStr(l)), #("kind", JInt(14))]) })
      |> JArr
      |> reply("result", _)
    "shutdown" -> reply("result", JNull)
    _ ->
      case json.get(msg, "id") {
        // a message without an id wants no answer
        JNull -> []
        _ ->
          reply(
            "error",
            JObj([
              #("code", JInt(-32_601)),
              #("message", JStr("Not supported")),
            ]),
          )
      }
  }
}
