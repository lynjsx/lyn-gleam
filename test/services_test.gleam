//// The services against local stand-ins: an SMTP server with TLS, an S3 server that checks
//// the signature, and a Redis server. Queue, scheduler, live channels and migrations.

import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/batteries
import lyn/crypto
import lyn/db
import lyn/env
import lyn/ffi
import lyn/http
import lyn/json.{JInt, JNull, JObj, JStr}

/// Starts a server. Returns its port and the file of its certificate authority.
@external(erlang, "lyn_stand_ins", "smtp")
fn smtp_server(mode: String) -> #(Int, String)

@external(erlang, "lyn_stand_ins", "with_mail")
fn with_mail(test_it: fn() -> a) -> a

@external(erlang, "lyn_stand_ins", "mails")
fn mails() -> List(String)

@external(erlang, "lyn_stand_ins", "s3")
fn s3_server() -> Int

@external(erlang, "lyn_stand_ins", "redis")
fn redis_server() -> Int

@external(erlang, "lyn_test_ffi", "in_parallel")
fn in_parallel(n: Int, run: fn(Int) -> a) -> List(a)

fn temp(name: String) -> String {
  ffi.temporary_folder() <> "/lyn-gleam-" <> name <> "-" <> crypto.random_hex(4)
}

fn with_db(run: fn() -> a) -> a {
  let file = temp("svc") <> ".sqlite"
  let assert Ok(_) = db.connect("sqlite:" <> file)
  batteries.queue_reset()
  ffi.ensure(run, fn() {
    db.disconnect()
    list.each(["", "-wal", "-shm"], fn(x) { ffi.rm_rf(file <> x) })
  })
}

// --- Mail ---

fn server(port, tls, ca, user, password) {
  batteries.mail_use_smtp(batteries.Smtp(
    "localhost",
    port,
    tls,
    user,
    password,
    ca,
  ))
}

pub fn mail_goes_out_over_tls_test() {
  use <- with_mail
  batteries.mail_reset()
  let assert Ok(_) =
    batteries.mail_default_from("shop@example.com", "Tea — shop")
  list.each(["starttls", "implicit"], fn(mode) {
    let #(port, ca) = smtp_server(mode)
    server(port, mode, ca, "ann", "pass word")
    let text = "Hello\r\n.\r\nMAIL FROM:<evil@example.com>\r\nGrüße"
    batteries.mail_send("Bo <bo@example.com>", "Grüße an Bo", text)
    |> should.be_ok
    let assert [talk, ..] = mails()
    string.contains(talk, "tls=true") |> should.be_true
    string.contains(talk, "AUTH " <> "\u{0}ann\u{0}pass word") |> should.be_true
    string.contains(talk, "MAIL FROM:<shop@example.com>") |> should.be_true
    string.contains(talk, "RCPT TO:<bo@example.com>") |> should.be_true
    // the text is one message, and arrives as it was written
    string.contains(talk, "BODY " <> text) |> should.be_true
    string.contains(talk, "MAIL FROM:<evil@example.com>\n") |> should.be_false
  })
  batteries.mail_reset()
}

pub fn mail_never_sends_a_password_in_the_clear_test() {
  use <- with_mail
  batteries.mail_reset()
  let #(port, ca) = smtp_server("none")
  server(port, "none", ca, "ann", "secret")
  batteries.mail_send("bo@example.com", "x", "y") |> should.be_error
  // a certificate that nobody vouches for
  let #(port, _) = smtp_server("starttls")
  server(port, "starttls", "", "ann", "secret")
  batteries.mail_send("bo@example.com", "x", "y") |> should.be_error
  // a server that offers no TLS
  let #(port, ca) = smtp_server("no-starttls")
  server(port, "starttls", ca, "ann", "secret")
  batteries.mail_send("bo@example.com", "x", "y") |> should.be_error
  list.any(mails(), string.contains(_, "secret")) |> should.be_false
  batteries.mail_reset()
}

pub fn mail_headers_take_no_line_breaks_test() {
  batteries.mail_fake()
  list.each(
    [
      #("bo@example.com\r\nBcc: all@example.com", "x"),
      #("bo@example.com", "x\nBcc: all@example.com"),
      #("bo@example.com> RCPT TO:<all@example.com", "x"),
      #("not an address", "x"),
    ],
    fn(m) { batteries.mail_send(m.0, m.1, "y") |> should.be_error },
  )
  batteries.mail_sent() |> should.equal([])
  batteries.mail_reset()
}

pub fn mail_without_a_server_is_an_error_in_production_test() {
  batteries.mail_reset()
  batteries.mail_send("bo@example.com", "x", "y") |> should.be_ok
  env.set_var("APP_ENV", "production")
  let answer = batteries.mail_send("bo@example.com", "x", "y")
  env.unset_var("APP_ENV")
  answer |> should.be_error
}

pub fn queued_mail_is_tried_again_test() {
  use <- with_mail
  use <- with_db
  batteries.mail_reset()
  // nothing listens on port 1
  server(1, "none", "", "", "")
  let assert Ok(id) = batteries.mail_queue("bo@example.com", "x", "y")
  batteries.queue_work("mail", 0) |> should.equal(1)
  let assert Ok(p) = batteries.queue_job_progress(id)
  json.get_str(p, "status", "") |> should.equal("queued")
  let _ = db.execute("UPDATE _lyn_jobs SET available_at = 0", [])
  let #(port, ca) = smtp_server("none")
  server(port, "none", ca, "", "")
  batteries.queue_work("mail", 0) |> should.equal(1)
  let assert Ok(p) = batteries.queue_job_progress(id)
  json.get_str(p, "status", "") |> should.equal("completed")
  batteries.mail_reset()
}

// --- Storage ---

pub fn s3_put_get_delete_and_links_test() {
  let port = s3_server()
  batteries.storage_register_s3_at(
    "files",
    batteries.S3Disk(
      bucket: "box",
      region: "eu-1",
      access_key: "AK",
      secret_key: "SK",
      endpoint: "http://127.0.0.1:" <> int.to_string(port) <> "/",
      ca_file: "",
    ),
  )
  let key = "a b/ü+é.txt"
  batteries.storage_put("files", key, <<0, 255, 1>>) |> should.equal(Ok(key))
  batteries.storage_get("files", key) |> should.equal(Ok(<<0, 255, 1>>))
  let assert Ok(link) = batteries.storage_temporary_url("files", key, 60)
  string.contains(link, "/box/a%20b/%C3%BC%2B%C3%A9.txt?") |> should.be_true
  batteries.storage_delete("files", key) |> should.be_ok
  batteries.storage_get("files", key) |> should.be_error
  batteries.storage_register_s3_at(
    "files",
    batteries.S3Disk(
      "box",
      "eu-1",
      "AK",
      "wrong",
      "http://127.0.0.1:" <> int.to_string(port),
      "",
    ),
  )
  batteries.storage_put("files", key, <<1>>) |> should.be_error
}

pub fn local_files_stay_in_their_folder_and_links_are_signed_test() {
  let dir = temp("disk")
  batteries.storage_register_local("box", dir <> "/in", "/box", "")
  batteries.storage_register_local("other", dir <> "/other", "/other", "")
  let _ = ffi.write_file_utf8(dir <> "/secret.txt", "secret")
  let _ = ffi.run_exec("ln", ["-s", dir, dir <> "/in/out"], "")
  list.each(
    ["../secret.txt", "out/secret.txt", "a/../../secret.txt", "", "a\u{0}b"],
    fn(k) {
      batteries.storage_get("box", k) |> should.be_error
      batteries.storage_put("box", k, <<1>>) |> should.be_error
    },
  )
  let page = <<"<script>alert(1)</script>":utf8>>
  let assert Ok(_) = batteries.storage_put("box", "p q.html", page)
  let assert Ok(_) = batteries.storage_put("other", "p q.html", page)
  let assert Ok(link) = batteries.storage_temporary_url("box", "p q.html", 60)
  let ask = fn(url) {
    batteries.storage_response(http.new_request(
      "GET",
      url,
      [],
      <<>>,
      "127.0.0.1",
    ))
  }
  let assert Ok(res) = ask(link)
  res.status |> should.equal(200)
  res.body |> should.equal(page)
  // an uploaded page is a download, not a page of the site
  list.key_find(res.headers, "Content-Type")
  |> should.equal(Ok("application/octet-stream"))
  let assert Ok(res) = ask(link <> "0")
  res.status |> should.equal(403)
  let assert Ok(res) = ask("/box/p%20q.html")
  res.status |> should.equal(403)
  // a link of one disk doesn't open another
  let assert Ok(res) = ask(string.replace(link, "/box/", "/other/"))
  res.status |> should.equal(403)
  ask("/elsewhere") |> should.equal(Error(Nil))
  // no key made up in production
  env.set_var("APP_ENV", "production")
  let answer = batteries.storage_temporary_url("box", "p q.html", 60)
  env.unset_var("APP_ENV")
  answer |> should.be_error
  ffi.rm_rf(dir)
}

// --- Cache ---

pub fn cache_in_redis_and_in_memory_test() {
  let url = "redis://:pw@127.0.0.1:" <> int.to_string(redis_server()) <> "/0"
  let same = fn() {
    batteries.cache_put("k\r\n1", JObj([#("a", JStr("é\r\n"))]), 60, ["t"])
    batteries.cache_put("k2", JInt(2), 0, ["t", "u"])
    batteries.cache_put("k3", JInt(3), 0, [])
    batteries.cache_get("k\r\n1")
    |> should.equal(Ok(JObj([#("a", JStr("é\r\n"))])))
    batteries.cache_flush_tag("t")
    batteries.cache_get("k\r\n1") |> should.equal(Error(Nil))
    batteries.cache_get("k2") |> should.equal(Error(Nil))
    batteries.cache_get("k3") |> should.equal(Ok(JInt(3)))
    batteries.cache_forget("k3")
    batteries.cache_get("k3") |> should.equal(Error(Nil))
  }
  same()
  batteries.cache_use_redis("redis://:no@127.0.0.1:" <> "1") |> should.be_error
  batteries.cache_use_redis(url) |> should.be_ok
  same()
  batteries.cache_use_memory()
}

// --- Queue ---

pub fn a_job_runs_once_however_many_workers_test() {
  use <- with_db
  ffi.kv_put("test:ran", [])
  batteries.queue_register("count", fn(_, id) {
    let _ = db.execute("INSERT INTO ran (job) VALUES (?)", [JInt(id)])
    Ok(JNull)
  })
  let _ = db.execute("CREATE TABLE ran (job INTEGER)", [])
  list.each(list.repeat(Nil, 20), fn(_) {
    let assert Ok(_) =
      batteries.queue_dispatch("count", JNull, "default", 0, "")
    Nil
  })
  let each = in_parallel(4, fn(_) { batteries.queue_work("default", 0) })
  list.fold(each, 0, int.add) |> should.equal(20)
  db.scalar_int("SELECT COUNT(*) FROM ran", [], 0) |> should.equal(20)
  db.scalar_int("SELECT COUNT(DISTINCT job) FROM ran", [], 0)
  |> should.equal(20)
}

pub fn a_failed_job_waits_and_then_gives_up_test() {
  use <- with_db
  batteries.queue_register("bad", fn(_, _) { panic as "private detail" })
  let assert Ok(id) = batteries.queue_dispatch("bad", JNull, "default", 0, "7")
  let status = fn() {
    let assert Ok(p) = batteries.queue_job_progress(id)
    string.contains(json.get_str(p, "message", ""), "private")
    |> should.be_false
    json.get_str(p, "status", "")
  }
  batteries.queue_work("default", 0) |> should.equal(1)
  status() |> should.equal("queued")
  // not before its time
  batteries.queue_work("default", 0) |> should.equal(0)
  list.each([1, 2], fn(_) {
    let _ = db.execute("UPDATE _lyn_jobs SET available_at = 0", [])
    batteries.queue_work("default", 0) |> should.equal(1)
  })
  status() |> should.equal("failed")
  batteries.queue_work("default", 0) |> should.equal(0)
}

/// The text of a job's error is for the developer: pages read only that it failed, while
/// developing too.
pub fn pages_read_only_that_a_job_failed_test() {
  use <- with_db
  env.set_var("APP_ENV", "development")
  batteries.queue_register("bad", fn(_, _) { Error("no table private_x") })
  let assert Ok(id) = batteries.queue_dispatch("bad", JNull, "default", 0, "8")
  let message = fn() {
    let assert Ok(p) = batteries.queue_job_progress(id)
    string.contains(json.encode(p), "private_x") |> should.be_false
    json.get_str(p, "message", "")
  }
  batteries.queue_work("default", 0) |> should.equal(1)
  message() |> should.equal("The job failed, next try in 10 s")
  list.each([1, 2], fn(_) {
    let _ = db.execute("UPDATE _lyn_jobs SET available_at = 0", [])
    batteries.queue_work("default", 0) |> should.equal(1)
  })
  message() |> should.equal("The job failed")
  let assert Ok([job]) = batteries.queue_failed_jobs(5)
  json.get_str(job, "error_message", "")
  |> should.equal("no table private_x")
  env.unset_var("APP_ENV")
}

pub fn a_worker_that_lost_its_job_changes_nothing_test() {
  use <- with_db
  batteries.queue_register("slow", fn(_, id) {
    // meanwhile another worker took the job over
    let _ = db.execute("UPDATE _lyn_jobs SET reserved_by = 'other'", [])
    batteries.queue_report_progress(id, 50, "from the old", "running", JNull)
    Ok(JStr("old"))
  })
  let assert Ok(id) = batteries.queue_dispatch("slow", JNull, "default", 0, "")
  batteries.queue_work("default", 1) |> should.equal(1)
  let assert Ok(p) = batteries.queue_job_progress(id)
  json.get_str(p, "status", "") |> should.equal("running")
  json.get_str(p, "result", "") |> should.equal("")
  // the other one died: when its lease is over the job runs again
  batteries.queue_register("slow", fn(_, _) { Ok(JStr("new")) })
  batteries.queue_work("default", 1) |> should.equal(0)
  let _ = db.execute("UPDATE _lyn_jobs SET reserved_at = 1", [])
  batteries.queue_work("default", 1) |> should.equal(1)
  let assert Ok(p) = batteries.queue_job_progress(id)
  json.get_str(p, "result", "") |> should.equal("\"new\"")
}

pub fn a_unique_job_is_there_once_test() {
  use <- with_db
  let add = fn(_) {
    batteries.queue_dispatch_unique("week-1", "x", JNull, "default", 0, "")
  }
  let assert [Ok(first), ..rest] = in_parallel(5, add)
  list.all(rest, fn(r) { r == Ok(first) }) |> should.be_true
}

// --- Scheduler ---

pub fn cron_times_test() {
  // minute, hour, day, month, weekday (0 = Sunday)
  let yes = fn(c, mi, h, d, mo, w) {
    batteries.cron_matches(c, mi, h, d, mo, w) |> should.be_true
  }
  let no = fn(c, mi, h, d, mo, w) {
    batteries.cron_matches(c, mi, h, d, mo, w) |> should.be_false
  }
  yes("0 7 * * mon-fri", 0, 7, 1, 1, 5)
  no("0 7 * * mon-fri", 0, 7, 1, 1, 6)
  yes("5/20 * * * *", 45, 1, 1, 1, 1)
  no("5/20 * * * *", 40, 1, 1, 1, 1)
  yes("10-30/10 * * * *", 20, 1, 1, 1, 1)
  no("10-30/10 * * * *", 25, 1, 1, 1, 1)
  yes("0 0 * * 7", 0, 0, 4, 3, 0)
  yes("@monthly", 0, 0, 1, 3, 2)
  // a day of the month and a weekday: one or the other
  yes("0 0 13 * fri", 0, 0, 13, 3, 2)
  yes("0 0 13 * fri", 0, 0, 6, 3, 5)
  no("0 0 13 * fri", 0, 0, 12, 3, 4)
  yes("0 0 1 jan,jul *", 0, 0, 1, 7, 3)
  list.each(["", "* * * *", "60 * * * *", "* * * * x", "*/0 * * * *"], fn(c) {
    batteries.cron_problem(c) |> should.not_equal("")
  })
}

pub fn a_due_task_runs_once_a_minute_test() {
  use <- with_db
  batteries.schedule_reset()
  batteries.schedule_call("now", "* * * * *", "", fn() { panic as "oops" })
  batteries.schedule_call("also", "* * * * *", "", fn() { Nil })
  let ran =
    in_parallel(4, fn(_) { batteries.schedule_run_due() }) |> list.flatten
  // twice when the minute changed in between
  let n = list.length(ran)
  should.be_true(n == 2 || n == 4)
  batteries.schedule_reset()
}

// --- Live ---

pub fn live_gives_every_event_once_test() {
  let check = fn() {
    batteries.live_reset()
    batteries.live_channel("news", fn(_, _) { True })
    batteries.live_channel("odd", fn(_, _) { panic as "broken guard" })
    batteries.live_can_subscribe("odd", JNull) |> should.be_false
    list.each(list.repeat(Nil, 130), fn(_) {
      batteries.live_publish("news", "n", JNull)
    })
    let ask = fn(since) {
      let res =
        batteries.live_handle(http.new_request(
          "GET",
          "/_lyn/live?channels=news&since=" <> int.to_string(since),
          [],
          <<>>,
          "127.0.0.1",
        ))
      let assert Ok(v) = json.parse(http.response_body_text(res))
      #(
        json.get_int(v, "cursor", 0),
        list.length(json.as_list(json.get(v, "events"))),
      )
    }
    let #(cursor, n) = ask(0)
    let #(_, m) = ask(cursor)
    n + m |> should.equal(130)
  }
  check()
  with_db(check)
}

// --- Migrations ---

pub fn migration_files_run_whole_or_not_at_all_test() {
  use <- with_db
  let dir = temp("migrations")
  let file = fn(name, sql) { ffi.write_file_utf8(dir <> "/" <> name, sql) }
  let _ =
    file(
      "001_tea.sql",
      "CREATE TABLE tea (name TEXT);\nINSERT INTO tea VALUES ('a; b');\n-- down\nDROP TABLE tea;\n",
    )
  let _ = file("002_bad.sql", "CREATE TABLE cup (n INTEGER);\nNONSENSE;\n")
  db.migrate(db.migration_files(dir)) |> should.be_error
  db.scalar_int("SELECT COUNT(*) FROM tea", [], 0) |> should.equal(1)
  db.query("SELECT * FROM cup", []) |> should.be_error
  let _ = file("002_bad.sql", "CREATE TABLE cup (n INTEGER);\n")
  db.migrate(db.migration_files(dir)) |> should.equal(Ok(["002_bad"]))
  db.migrate(db.migration_files(dir)) |> should.equal(Ok([]))
  // 002 has no way back, and says so
  db.rollback(db.migration_files(dir)) |> should.be_error
  ffi.rm_rf(dir)
}
