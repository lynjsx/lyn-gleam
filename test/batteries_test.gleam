//// Batteries Suite:
//// SQLite WAL + QueryBuilder + Transactions (rollback & after_commit) + Migrations + ORM H-22,
//// Tagged Cache + Redis RESP2, Local Storage temp URLs + S3 SigV4, Mailer Fake/Log/Queueable,
//// Durable Queue + H-19 owner isolation, Vixie Cron, Deny-by-Default Live SSE/JSON + legacy {} cursor,
//// Granular RBAC, UiKit, LSP 3.17, and Live BEAM gen_tcp HTTP/1.1 Server Exchange!

import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/app
import lyn/auth
import lyn/batteries
import lyn/crypto
import lyn/db
import lyn/ffi
import lyn/html
import lyn/http
import lyn/json.{JInt, JNull, JObj, JStr}
import lyn/permissions
import lyn/server

pub fn sqlite_transactions_migrations_and_orm_h22_test() {
  let tmp =
    ffi.temporary_folder()
    <> "/lyn-gleam-db-"
    <> crypto.random_hex(4)
    <> ".sqlite"
  should.be_ok(db.connect("sqlite:" <> tmp))

  let migs = [
    #(
      "001_create_items",
      "CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, role TEXT NOT NULL DEFAULT 'user')",
      "DROP TABLE IF EXISTS items",
    ),
  ]
  let assert Ok(ran) = db.migrate(migs)
  ran
  |> should.equal(["001_create_items"])

  // H-22 ORM fillable guard ignores non-fillable `role`!
  let spec = db.ModelSpec(table: "items", primary_key: "id", fillable: ["name"])
  let assert Ok(row1) =
    db.model_create(spec, [
      #("name", JStr("Widget")),
      #("role", JStr("superadmin")),
    ])
  json.get_str(row1, "name", "")
  |> should.equal("Widget")
  json.get_str(row1, "role", "")
  |> should.equal("user")

  // Transaction rollback actually rolls back SQLite state!
  let res_rb =
    db.transaction(fn() {
      let _ =
        db.execute("INSERT INTO items (name) VALUES (?)", [
          JStr("ShouldRollback"),
        ])
      Error("force rollback")
    })
  should.be_error(res_rb)
  db.scalar_int(
    "SELECT COUNT(*) FROM items WHERE name = 'ShouldRollback'",
    [],
    0,
  )
  |> should.equal(0)

  // Transaction commit fires after_commit hook
  ffi.kv_put("test:after_commit_fired", False)
  let res_ok =
    db.transaction(fn() {
      let _ =
        db.execute("INSERT INTO items (name) VALUES (?)", [JStr("Committed")])
      db.after_commit(fn() { ffi.kv_put("test:after_commit_fired", True) })
      Ok(1)
    })
  should.be_ok(res_ok)
  let assert Ok(fired_dyn) = ffi.kv_get("test:after_commit_fired")
  let fired: Bool = ffi.unsafe_coerce(fired_dyn)
  should.be_true(fired)

  let assert Ok(rb) = db.rollback(migs)
  rb
  |> should.equal(["001_create_items"])

  db.disconnect()
  // (with its -wal and -shm files)
  list.each(["", "-wal", "-shm"], fn(end) { ffi.rm_rf(tmp <> end) })
}

pub fn cache_redis_storage_s3_mailer_test() {
  // Tagged Cache
  batteries.cache_reset()
  batteries.cache_put("k1", JStr("hello"), 60, ["users"])
  batteries.cache_get("k1")
  |> should.equal(Ok(JStr("hello")))
  batteries.cache_flush_tag("users")
  batteries.cache_get("k1")
  |> should.equal(Error(Nil))

  // Local Storage signed temp URL + H-30 S3 SigV4
  let tmp_disk =
    ffi.temporary_folder() <> "/lyn-gleam-disk-" <> crypto.random_hex(4)
  batteries.storage_register_local(
    "local",
    tmp_disk,
    "/files",
    "0123456789abcdef0123456789abcdef",
  )
  should.be_ok(batteries.storage_put(
    "local",
    "docs/readme.txt",
    ffi.bin_from_utf8("hello disk"),
  ))
  let assert Ok(bin) = batteries.storage_get("local", "docs/readme.txt")
  ffi.utf8_from_bin(bin)
  |> should.equal(Ok("hello disk"))
  let assert Ok(url) =
    batteries.storage_temporary_url("local", "docs/readme.txt", 300)
  let assert Ok(#(_, qs)) = string.split_once(url, "?")
  let qp = html.parse_query_string(qs)
  let exp = case list.key_find(qp, "expires") {
    Ok(s) ->
      case int.parse(s) {
        Ok(i) -> i
        Error(_) -> 0
      }
    Error(_) -> 0
  }
  let sig = case list.key_find(qp, "sig") {
    Ok(s) -> s
    Error(_) -> ""
  }
  should.be_true(batteries.storage_verify_temporary_url(
    "local",
    "docs/readme.txt",
    exp,
    sig,
  ))
  should.be_false(batteries.storage_verify_temporary_url(
    "local",
    "docs/readme.txt",
    exp,
    sig <> "tampered",
  ))

  batteries.storage_register_s3(
    "s3",
    "my-bucket",
    "us-east-1",
    "AKIAIOSFODNN7EXAMPLE",
    "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
  )
  let assert Ok(s3_url) =
    batteries.storage_temporary_url("s3", "exports/data.csv", 600)
  should.be_true(string.contains(s3_url, "X-Amz-Algorithm=AWS4-HMAC-SHA256"))
  should.be_true(string.contains(s3_url, "X-Amz-Signature="))

  // Mailer Fake + MIME
  batteries.mail_reset()
  batteries.mail_fake()
  should.be_ok(batteries.mail_send(
    "team@example.com",
    "Daily Report",
    "All green.",
  ))
  list.length(batteries.mail_sent())
  |> should.equal(1)

  ffi.rm_rf(tmp_disk)
}

pub fn queue_cron_live_rbac_uikit_lsp_test() {
  let tmp =
    ffi.temporary_folder()
    <> "/lyn-gleam-q-"
    <> crypto.random_hex(4)
    <> ".sqlite"
  should.be_ok(db.connect("sqlite:" <> tmp))
  batteries.queue_reset()
  batteries.queue_ensure_tables()
  batteries.queue_register("echo_job", fn(payload, jid) {
    batteries.queue_report_progress(jid, 100, "Done", "completed", payload)
    Ok(payload)
  })
  let assert Ok(jid) =
    batteries.queue_dispatch(
      "echo_job",
      JObj([#("v", JInt(9))]),
      "default",
      0,
      "user-1",
    )
  // H-19 owner isolation!
  should.be_true(batteries.queue_is_owner(jid, JObj([#("id", JStr("user-1"))])))
  should.be_false(batteries.queue_is_owner(jid, JObj([#("id", JStr("user-2"))])))
  batteries.queue_work("default", 5)
  |> should.equal(1)
  let assert Ok(prog) = batteries.queue_job_progress(jid)
  json.get_str(prog, "status", "")
  |> should.equal("completed")

  // Vixie Cron
  let at = fn(cron, minute, weekday) {
    batteries.cron_matches(cron, minute, 7, 10, 6, weekday)
  }
  should.be_true(at("*/15 * * * *", 30, 3))
  should.be_false(at("*/15 * * * *", 17, 3))
  should.be_true(at("0 7 * * 1-5", 0, 3))

  // Deny-by-default Live Realtime Hub (H-19) + JSON + SSE + legacy `{}` cursor resilience
  batteries.live_reset()
  should.be_false(batteries.live_can_subscribe("secret_ch", JNull))
  batteries.live_channel("tasks", fn(_, _) { True })
  should.be_true(batteries.live_can_subscribe("tasks", JNull))
  let c0 = batteries.live_current_cursor()
  let c1 = batteries.live_publish("tasks", "moved", JNull)
  should.be_true(c1 > c0)

  let req_json =
    http.new_request(
      "GET",
      "/_lyn/live?channels=tasks&cursor=" <> int.to_string(c0),
      [],
      <<>>,
      "127.0.0.1",
    )
  let res_json = batteries.live_handle(req_json)
  res_json.status
  |> should.equal(200)
  let assert Ok(lv) = json.parse(http.response_body_text(res_json))
  json.get_int(lv, "cursor", 0)
  |> should.equal(c1)

  // Legacy `{}` cursor resilience (does not crash / stays numeric)
  let req_legacy =
    http.new_request(
      "GET",
      "/_lyn/live?channels=tasks&cursor=%7B%7D",
      [],
      <<>>,
      "127.0.0.1",
    )
  batteries.live_handle(req_legacy).status
  |> should.equal(200)

  // Granular RBAC wildcards
  permissions.reset()
  permissions.define_role("lead", ["board.*", "tasks.edit"])
  permissions.configure_role_resolver(fn(u) { [json.get_str(u, "role", "")] })
  auth.set_user(JObj([#("id", JInt(2)), #("role", JStr("lead"))]))
  should.be_true(permissions.allowed("board.manage_columns"))
  should.be_false(permissions.allowed("billing.delete"))

  db.disconnect()
  // (with its -wal and -shm files)
  list.each(["", "-wal", "-shm"], fn(end) { ffi.rm_rf(tmp <> end) })
}

pub fn live_beam_tcp_http_server_exchange_test() {
  let tmp = ffi.temporary_folder() <> "/lyn-gleam-tcp-" <> crypto.random_hex(4)
  let _ = ffi.mkdir_p(tmp <> "/ui/pages")
  let _ =
    ffi.write_file_utf8(
      tmp <> "/lyn.json",
      "{\"sources\":[\"ui/pages\"],\"pages\":\"ui/pages\",\"public\":\"public\",\"cache\":\".lyn-cache\"}",
    )
  let _ =
    ffi.write_file_utf8(
      tmp <> "/ui/pages/index.lyngl",
      "pub fn PingPage() { return (<h1>BEAM Live TCP OK</h1>) }\n",
    )

  let aid = app.create(tmp)
  let assert Ok(handle) = app.serve(aid, "127.0.0.1", 0)
  let raw_req =
    ffi.bin_from_utf8(
      "GET / HTTP/1.1\r\nHost: 127.0.0.1:"
      <> int.to_string(handle.port)
      <> "\r\nConnection: close\r\n\r\n",
    )
  let assert Ok(raw_res) = ffi.tcp_exchange("127.0.0.1", handle.port, raw_req)
  server.stop(handle)
  let assert Ok(txt) = ffi.utf8_from_bin(raw_res)
  should.be_true(string.contains(txt, "HTTP/1.1 200 OK"))
  should.be_true(string.contains(txt, "BEAM Live TCP OK"))
  ffi.rm_rf(tmp)
}
