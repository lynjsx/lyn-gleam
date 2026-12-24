//// All 4 Showcase Apps Parity Suite (`site`, `kanban`, `roster`, `coop`)
//// + Real Node.js `BrowserSession` Hydration / SPA Tests
//// + Architecture Guard (0 demo files in `src/`, 0 hand-written UI `.js` files).

import bench
import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import lyn/app
import lyn/crypto
import lyn/db
import lyn/env
import lyn/ffi
import lyn/http
import lyn/json.{JArr, JInt, JNull, JStr}
import lyn/testing

pub fn architecture_guard_no_demos_in_src_and_no_ui_js_test() {
  let root = ffi.cwd()

  // 1. Assert ZERO demo files under src/
  let #(_, demo_in_src) =
    ffi.run_exec(
      "/bin/sh",
      [
        "-c",
        "find \""
          <> root
          <> "/src\" -iname '*demo*' -o -iname '*kanban*' -o -iname '*roster*' -o -iname '*coop*' -o -iname '*site_app*'",
      ],
      "",
    )
  string.trim(demo_in_src)
  |> should.equal("")

  // 2. Assert ZERO hand-written UI `.js` files under src/ or examples/ (excluding .lyn-cache/ and build/)
  let #(_, hand_js) =
    ffi.run_exec(
      "/bin/sh",
      [
        "-c",
        "find \""
          <> root
          <> "/src\" \""
          <> root
          <> "/examples\" -name '*.js' -not -path '*/.lyn-cache/*' -not -path '*/build/*'",
      ],
      "",
    )
  string.trim(hand_js)
  |> should.equal("")
}

pub fn site_example_ssr_redirect_404_and_browser_cart_test() {
  let root = ffi.cwd() <> "/examples/site"
  let aid = app.create(root)
  should.be_ok(app.boot(aid))
  let tc = testing.client(aid)

  // Home + Static About + Static Products + 301 Redirect + Product Detail + 404
  let r_home = testing.get(tc, "/")
  r_home.status |> should.equal(200)
  should.be_true(string.contains(testing.body_str(r_home), "Welcome"))

  let r_about = testing.get(tc, "/about")
  r_about.status |> should.equal(200)
  should.be_true(string.contains(testing.body_str(r_about), "About us"))

  let r_prods = testing.get(tc, "/products?sort=price")
  r_prods.status |> should.equal(200)
  should.be_true(string.contains(testing.body_str(r_prods), "Sencha green tea"))

  let r_redir = testing.get(tc, "/products/tea")
  r_redir.status |> should.equal(301)
  http.response_header(r_redir, "Location")
  |> should.equal("/products/green-tea")

  let r_prod = testing.get(tc, "/products/green-tea")
  r_prod.status |> should.equal(200)
  should.be_true(string.contains(testing.body_str(r_prod), "Sencha green tea"))

  let r_404 = testing.get(tc, "/nowhere")
  r_404.status |> should.equal(404)
  should.be_true(string.contains(testing.body_str(r_404), "Not found"))

  // Real Node.js BrowserSession: clicking Add to cart updates shared Layout cart counter!
  let assert Ok(bs) =
    testing.browser_eval(
      [#("/products/green-tea", r_prod)],
      "/products/green-tea",
      [],
      "const btns = b.$$('button');\n"
        <> "const addBtn = btns.find(x => x.textContent.includes('Add to cart'));\n"
        <> "addBtn.dispatchEvent({ type: 'click' });\n"
        <> "await settle(15);\n"
        <> "return { cart: b.$('.cart').textContent, inCart: b.$('.in-cart').textContent };",
    )
  let r = json.get(bs, "result")
  should.be_true(string.contains(json.get_str(r, "cart", ""), "1"))
  should.be_true(string.contains(
    json.get_str(r, "inCart", ""),
    "1 in your cart",
  ))
}

pub fn kanban_example_full_parity_and_studio_admin_hmr_test() {
  let root = ffi.cwd() <> "/examples/kanban"
  use <- own_data()
  let aid = app.create(root)
  should.be_ok(app.hot(aid))
  should.be_ok(app.enable_studio(aid))
  should.be_ok(app.boot(aid))
  let tc = testing.client(aid)

  // All pages render 200
  let r_home = testing.get(tc, "/")
  r_home.status |> should.equal(200)
  should.be_true(string.contains(testing.body_str(r_home), "SprintFlow Core"))
  should.be_true(string.contains(testing.body_str(r_home), "kpi-strip"))

  testing.get(tc, "/sprints").status |> should.equal(200)
  testing.get(tc, "/team").status |> should.equal(200)
  testing.get(tc, "/insights").status |> should.equal(200)
  testing.get(tc, "/login").status |> should.equal(200)
  testing.get(tc, "/missing-board").status |> should.equal(404)

  // JSON /_lyn/hmr returns valid JSON with {code, css}
  let r_hmr = testing.get(tc, "/_lyn/hmr")
  r_hmr.status |> should.equal(200)
  let hmr_j = testing.body_json(r_hmr)
  should.be_true(json.get_str(hmr_j, "code", "") != "")
  should.be_true(json.get_str(hmr_j, "css", "") != "")

  // Studio & Admin Console respond 200
  testing.get(tc, "/_lyn/studio").status |> should.equal(200)
  testing.get(tc, "/_lyn/studio/api/overview").status |> should.equal(200)
  // The console asks for an administrator, also while developing
  testing.get(tc, "/_lyn/admin")
  |> testing.body_str
  |> string.contains("id=\"admin-login-form\"")
  |> should.be_true
  testing.admin_api(tc, "GET", "/schema", JNull).status |> should.equal(401)
  testing.admin_login(tc, "alice@corp.com", "wrong").status |> should.equal(401)
  testing.admin_login(tc, "maya@sprintflow.io", "demo1234").status
  |> should.equal(200)
  testing.get(tc, "/_lyn/admin").status |> should.equal(200)
  let r_adm = testing.admin_api(tc, "GET", "/schema", JNull)
  r_adm.status |> should.equal(200)
  should.be_true(string.contains(testing.body_str(r_adm), "SprintFlow Admin"))

  // RPC: load_kanban_board, quick_create_task, move_kanban_task, dispatch_project_export + worker
  let r_board = testing.rpc(tc, "load_kanban_board", [JStr("SFL")])
  r_board.status |> should.equal(200)
  should.be_true(string.contains(testing.body_str(r_board), "SFL-101"))

  // Multipart PNG upload with magic-byte check (H-29)
  let png = <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13>>
  let r_up =
    testing.upload(
      tc,
      "/api/tasks/1/attachments",
      "file",
      "shot.png",
      "image/png",
      png,
      [],
    )
  r_up.status |> should.equal(201)
  should.be_true(string.contains(testing.body_str(r_up), "image/png"))

  // CSV export REST endpoint
  let r_csv = testing.get(tc, "/api/projects/SFL/export.csv")
  r_csv.status |> should.equal(200)
  should.be_true(string.contains(testing.body_str(r_csv), "SFL-101"))
}

pub fn roster_example_full_parity_test() {
  let root = ffi.cwd() <> "/examples/roster"
  use <- own_data()
  let aid = app.create(root)
  should.be_ok(app.boot(aid))
  let tc = testing.client(aid)

  testing.get(tc, "/").status |> should.equal(200)
  testing.get(tc, "/requests").status |> should.equal(200)
  testing.get(tc, "/staff").status |> should.equal(200)
  testing.get(tc, "/analytics").status |> should.equal(200)
  testing.get(tc, "/login").status |> should.equal(200)
  testing.get(tc, "/nope").status |> should.equal(404)

  // REST forecast + holidays + health
  let r_fc = testing.get(tc, "/api/roster/forecast")
  r_fc.status |> should.equal(200)
  should.be_true(
    json.get_float(testing.body_json(r_fc), "totalBudget", 0.0) >. 0.0,
  )
  testing.get(tc, "/api/holidays").status |> should.equal(200)
  testing.get(tc, "/api/health").status |> should.equal(200)

  // RPC: list_week_roster & payroll export job -> owner-isolated CSV download
  let r_wk = testing.rpc(tc, "list_week_roster", [JStr("")])
  r_wk.status |> should.equal(200)
  let r_job = testing.rpc(tc, "dispatch_payroll_export", [JStr("")])
  r_job.status |> should.equal(200)
  let jid =
    json.get_int(json.get(testing.body_json(r_job), "result"), "jobId", 0)
  should.be_true(jid > 0)
  let r_dl = testing.get(tc, "/api/payroll/" <> int_str(jid) <> "/download")
  r_dl.status |> should.equal(200)
  should.be_true(string.contains(testing.body_str(r_dl), "GrossPay"))
}

/// Copies of the examples, as they write into their own folder without `LYN_DATA_DIR`.
pub fn examples_keep_files_in_storage_and_only_the_database_in_database_test() {
  let shot = <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13>>
  use dir, tc <- example_copy("kanban")
  let sent =
    testing.upload(
      tc,
      "/api/tasks/1/attachments",
      "file",
      "shot.png",
      "image/png",
      shot,
      [],
    )
  let id = json.get_int(testing.body_json(sent), "id", 0)
  testing.get(tc, "/api/attachments/" <> int_str(id) <> "/download").status
  |> should.equal(200)
  let job =
    testing.rpc_result(tc, "dispatch_project_export", [JInt(1)])
    |> json.get_int("jobId", 0)
  testing.rpc(tc, "process_kanban_jobs", [JInt(5)]).status |> should.equal(200)
  testing.get(tc, "/api/exports/" <> int_str(job) <> "/download").status
  |> should.equal(200)
  let assert Ok([_]) = ffi.list_dir(dir <> "/storage/attachments")
  let assert Ok([_]) = ffi.list_dir(dir <> "/storage/exports")
  only_the_database(dir)

  use dir, tc <- example_copy("roster")
  let job =
    testing.rpc_result(tc, "dispatch_payroll_export", [JStr("")])
    |> json.get_int("jobId", 0)
  testing.get(tc, "/api/payroll/" <> int_str(job) <> "/download").status
  |> should.equal(200)
  let assert Ok([_]) = ffi.list_dir(dir <> "/storage/exports")
  only_the_database(dir)
}

fn example_copy(name: String, run: fn(String, testing.TestClient) -> a) -> a {
  bench.clean()
  let dir = bench.folder("example-" <> name, [])
  use <- bench.after_all(fn() {
    db.disconnect()
    ffi.rm_rf(dir)
  })
  let from = ffi.cwd() <> "/examples/" <> name <> "/"
  list.each(["lyn.json", "src", "ui", "public"], fn(part) {
    bench.run("cp", ["-R", from <> part, dir <> "/"], 60_000).0
    |> should.equal(0)
  })
  // (lyn_gleam is one folder further up from there)
  list.each(["gleam.toml", "manifest.toml"], fn(part) {
    let assert Ok(text) = ffi.read_file_utf8(from <> part)
    bench.write(dir, [
      #(part, string.replace(text, "\"../..\"", "\"../../..\"")),
    ])
  })
  let aid = app.create(dir)
  app.boot(aid) |> should.be_ok
  run(dir, testing.client(aid))
}

fn only_the_database(dir: String) -> Nil {
  let assert Ok(found) = ffi.list_dir(dir <> "/database")
  list.filter(found, fn(f) { !string.contains(f, ".sqlite") })
  |> should.equal([])
}

pub fn coop_example_full_parity_and_browser_test() {
  let root = ffi.cwd() <> "/examples/coop"
  use <- own_data()
  let aid = app.create(root)
  should.be_ok(app.boot(aid))
  let tc = testing.client(aid)

  // A visitor sees the sign-in page and nothing of the members
  let r_guest = testing.get(tc, "/")
  r_guest.status |> should.equal(302)
  http.response_header(r_guest, "Location") |> should.equal("/login")
  testing.get(tc, "/export/ledger.csv").status |> should.equal(401)
  let guest_login = testing.get(tc, "/login")
  guest_login.status |> should.equal(200)
  should.be_false(string.contains(testing.body_str(guest_login), "SAV-2026-001"))

  // Elena is on the board, Carla a member
  let member = testing.client(aid)
  json.as_bool(json.get(
    testing.rpc_result(member, "signIn", [
      JStr("carla@coop.local"),
      JStr("coop1234"),
    ]),
    "ok",
  ))
  |> should.equal(True)
  testing.get(member, "/export/ledger.csv").status |> should.equal(403)
  testing.rpc(member, "submitStaffLoanDecision", [JInt(1), JStr("approve")]).status
  |> should.equal(403)
  json.as_bool(json.get(
    testing.rpc_result(tc, "signIn", [
      JStr("elena@coop.local"),
      JStr("coop1234"),
    ]),
    "ok",
  ))
  |> should.equal(True)

  let r_home = testing.get(tc, "/")
  r_home.status |> should.equal(200)
  should.be_true(string.contains(testing.body_str(r_home), "BayaniCoop"))

  let r_sav = testing.get(tc, "/savings")
  r_sav.status |> should.equal(200)
  testing.get(tc, "/balances").status |> should.equal(200)
  testing.get(tc, "/loans").status |> should.equal(200)
  testing.get(tc, "/appliances").status |> should.equal(200)
  testing.get(tc, "/store").status |> should.equal(200)
  testing.get(tc, "/raffles").status |> should.equal(200)
  testing.get(tc, "/approvals").status |> should.equal(200)
  testing.get(tc, "/employees").status |> should.equal(200)
  testing.get(tc, "/board").status |> should.equal(200)
  testing.get(tc, "/petty-cash").status |> should.equal(200)
  testing.get(tc, "/login").status |> should.equal(200)
  testing.get(tc, "/signup").status |> should.equal(200)

  // v1 REST API & Ledger CSV
  let r_sum = testing.get(tc, "/api/v1/summary")
  r_sum.status |> should.equal(200)
  should.be_true(
    json.get_int(testing.body_json(r_sum), "activeMembers", 0) >= 6,
  )

  let r_q =
    testing.get(
      tc,
      "/api/v1/loan-quote?principal=30000&term=12&method=diminishing",
    )
  r_q.status |> should.equal(200)
  should.be_true(
    json.get_float(testing.body_json(r_q), "monthlyPayment", 0.0) >. 2500.0,
  )

  let r_csv = testing.get(tc, "/export/ledger.csv")
  r_csv.status |> should.equal(200)
  should.be_true(string.contains(testing.body_str(r_csv), "SAV-2026-001"))

  // RPC savingsDeposit & coopState
  let r_dep =
    testing.rpc(tc, "savingsDeposit", [JStr("regular_savings"), JInt(500)])
  r_dep.status |> should.equal(200)
  should.be_true(
    json.as_bool(json.get(json.get(testing.body_json(r_dep), "result"), "ok")),
  )

  // Real Node.js BrowserSession on BayaniCoop SPA nav: `/` -> `/savings` updates `<header><h1>`!
  let assert Ok(bs) =
    testing.browser_eval(
      [#("/", r_home), #("/savings", r_sav)],
      "/",
      [],
      "const h1Start = b.$('h1').textContent;\n"
        <> "const link = b.$$('a').find(a => a.getAttribute('href') === '/savings');\n"
        <> "link.dispatchEvent({ type: 'click' });\n"
        <> "await settle(25);\n"
        <> "const h1After = b.$('h1').textContent;\n"
        <> "return { h1Start, h1After, path: global.location.pathname };",
    )
  let r = json.get(bs, "result")
  json.get_str(r, "h1Start", "") |> should.equal("Cooperative Dashboard")
  json.get_str(r, "h1After", "") |> should.equal("Savings & CBU Manager")
  json.get_str(r, "path", "") |> should.equal("/savings")
  let assert JArr(errs) = json.get(bs, "errors")
  list.length(errs) |> should.equal(0)
}

/// The demo keeps its database in a folder of this test, not in the project.
fn own_data(run: fn() -> a) -> a {
  let dir = ffi.temporary_folder() <> "/lyn-gleam-demo-" <> crypto.random_hex(6)
  env.set_var("LYN_DATA_DIR", dir)
  ffi.ensure(run, fn() {
    db.disconnect()
    env.unset_var("LYN_DATA_DIR")
    ffi.rm_rf(dir)
  })
}

fn int_str(n: Int) -> String {
  int.to_string(n)
}
