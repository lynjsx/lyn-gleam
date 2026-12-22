//// Self-Contained BayaniCoop Backend (`examples/coop/src/coop_app.gleam`).
//// Zero demo logic in `src/lyn/` — it runs because lyn.json names it as `bootstrap`.

import gleam/float
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/admin.{AdminPanel}
import lyn/app
import lyn/auth
import lyn/batteries
import lyn/crypto
import lyn/db
import lyn/env
import lyn/ffi
import lyn/http.{type Request}
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}
import lyn/middleware
import lyn/permissions
import lyn/rpc.{type ParamSpec, type RouteAttrs, ParamSpec, RouteAttrs, RpcSpec}
import lyn/ssr
import lyn/validation

pub fn boot(app_id: String, project_dir: String) -> Nil {
  let data_dir = env.data_dir(project_dir)
  let _ = ffi.mkdir_p(data_dir)
  let assert Ok(_) = db.connect("sqlite:" <> data_dir <> "/coop.sqlite")
    as "The database can't be opened"
  ensure_schema()
  seed_if_empty()

  auth.set_login_redirect("/login")
  auth.configure_resolver(current_member_row)
  auth.define_gate("member", fn(u, _) { is_active(u) })
  auth.define_gate("staff", fn(u, _) { is_staff(u) })
  auth.define_gate("board", fn(u, _) { is_board(u) })
  // @Middleware("active_member") on a page: sign in first, then wait for approval
  middleware.register_named("active_member", fn(req, next) {
    case current_member_row() {
      JNull -> http.response_redirect("/login", 302)
      m ->
        case is_active(m) {
          True -> next(req)
          False -> http.response_redirect("/pending", 302)
        }
    }
  })
  batteries.live_channel("coop", fn(u, _) { is_active(u) })

  ssr.register_fn("coop_full_state", fn(_) { full_state_jval() })
  register_rpcs()
  register_endpoints(app_id)
  register_admin(app_id)
}

fn ensure_schema() -> Nil {
  let stmts = [
    "CREATE TABLE IF NOT EXISTS members (id INTEGER PRIMARY KEY AUTOINCREMENT, member_code TEXT NOT NULL UNIQUE, name TEXT NOT NULL, email TEXT NOT NULL UNIQUE, password_hash TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'active', is_employee INTEGER NOT NULL DEFAULT 0, is_director INTEGER NOT NULL DEFAULT 0, employee_role TEXT NOT NULL DEFAULT '', board_role TEXT NOT NULL DEFAULT '', share_capital REAL NOT NULL DEFAULT 0.0, regular_savings REAL NOT NULL DEFAULT 0.0, time_deposit REAL NOT NULL DEFAULT 0.0, reward_points INTEGER NOT NULL DEFAULT 0, joined_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS loan_configs (id INTEGER PRIMARY KEY AUTOINCREMENT, code TEXT NOT NULL UNIQUE, name TEXT NOT NULL, method TEXT NOT NULL DEFAULT 'diminishing', annual_rate REAL NOT NULL DEFAULT 12.0, min_amount REAL NOT NULL DEFAULT 5000.0, max_amount REAL NOT NULL DEFAULT 250000.0, max_term_months INTEGER NOT NULL DEFAULT 24, service_fee_pct REAL NOT NULL DEFAULT 1.5, comakers_required INTEGER NOT NULL DEFAULT 1, board_threshold REAL NOT NULL DEFAULT 50000.0)",
    "CREATE TABLE IF NOT EXISTS products (id INTEGER PRIMARY KEY AUTOINCREMENT, sku TEXT NOT NULL UNIQUE, name TEXT NOT NULL, category TEXT NOT NULL, price REAL NOT NULL, stock INTEGER NOT NULL DEFAULT 10, appliance_eligible INTEGER NOT NULL DEFAULT 0, active INTEGER NOT NULL DEFAULT 1)",
    "CREATE TABLE IF NOT EXISTS loans (id INTEGER PRIMARY KEY AUTOINCREMENT, loan_number TEXT NOT NULL UNIQUE, member_id INTEGER NOT NULL, config_id INTEGER NOT NULL, principal REAL NOT NULL, term_months INTEGER NOT NULL, annual_rate REAL NOT NULL, method TEXT NOT NULL, monthly_payment REAL NOT NULL, total_payable REAL NOT NULL, balance REAL NOT NULL, purpose TEXT NOT NULL DEFAULT '', product_id INTEGER, delivery_status TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'pending_comakers', created_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS comaker_requests (id INTEGER PRIMARY KEY AUTOINCREMENT, loan_id INTEGER NOT NULL, borrower_id INTEGER NOT NULL, comaker_id INTEGER NOT NULL, guaranteed_amount REAL NOT NULL, status TEXT NOT NULL DEFAULT 'pending', note TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS savings_txns (id INTEGER PRIMARY KEY AUTOINCREMENT, member_id INTEGER NOT NULL, account_type TEXT NOT NULL, kind TEXT NOT NULL, amount REAL NOT NULL, balance_after REAL NOT NULL, reference TEXT NOT NULL, created_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS store_orders (id INTEGER PRIMARY KEY AUTOINCREMENT, order_number TEXT NOT NULL UNIQUE, member_id INTEGER NOT NULL, product_id INTEGER NOT NULL, qty INTEGER NOT NULL DEFAULT 1, total_amount REAL NOT NULL, payment_mode TEXT NOT NULL DEFAULT 'savings', status TEXT NOT NULL DEFAULT 'pending', created_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS petty_cash_fund (id INTEGER PRIMARY KEY, imprest_limit REAL NOT NULL DEFAULT 25000.0, balance REAL NOT NULL DEFAULT 18450.0, custodian_id INTEGER NOT NULL)",
    "CREATE TABLE IF NOT EXISTS petty_vouchers (id INTEGER PRIMARY KEY AUTOINCREMENT, voucher_no TEXT NOT NULL UNIQUE, requester_id INTEGER NOT NULL, category TEXT NOT NULL, description TEXT NOT NULL, amount REAL NOT NULL, status TEXT NOT NULL DEFAULT 'requested', created_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS petty_replenishments (id INTEGER PRIMARY KEY AUTOINCREMENT, requested_by INTEGER NOT NULL, amount REAL NOT NULL, status TEXT NOT NULL DEFAULT 'pending', note TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS resolutions (id INTEGER PRIMARY KEY AUTOINCREMENT, code TEXT NOT NULL UNIQUE, title TEXT NOT NULL, summary TEXT NOT NULL, proposed_by INTEGER NOT NULL, status TEXT NOT NULL DEFAULT 'open', created_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS resolution_votes (id INTEGER PRIMARY KEY AUTOINCREMENT, resolution_id INTEGER NOT NULL, director_id INTEGER NOT NULL, vote TEXT NOT NULL, created_at TEXT NOT NULL, UNIQUE(resolution_id, director_id))",
    "CREATE TABLE IF NOT EXISTS raffles (id INTEGER PRIMARY KEY AUTOINCREMENT, code TEXT NOT NULL UNIQUE, title TEXT NOT NULL, prize TEXT NOT NULL, ticket_price REAL NOT NULL DEFAULT 100.0, status TEXT NOT NULL DEFAULT 'open', winner_member_id INTEGER, winner_ticket TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS raffle_tickets (id INTEGER PRIMARY KEY AUTOINCREMENT, raffle_id INTEGER NOT NULL, member_id INTEGER NOT NULL, ticket_no TEXT NOT NULL UNIQUE, created_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS coop_audit (id INTEGER PRIMARY KEY AUTOINCREMENT, actor_name TEXT NOT NULL, action TEXT NOT NULL, details TEXT NOT NULL, created_at TEXT NOT NULL)",
  ]
  list.each(stmts, fn(sql) {
    let _ = db.execute(sql, [])
    Nil
  })
}

fn seed_if_empty() -> Nil {
  let cnt = db.scalar_int("SELECT COUNT(*) FROM members", [], 0)
  case cnt > 0 {
    True -> Nil
    False -> {
      let pw = crypto.hash_password("coop1234")
      let now = ffi.datetime_iso()
      let mems = [
        #(
          "BC-0001",
          "Elena Santos",
          "elena@coop.local",
          "active",
          1,
          1,
          "Operations Lead",
          "Board Chair",
          65_000.0,
          42_500.0,
          80_000.0,
          420,
        ),
        #(
          "BC-0002",
          "Marco Reyes",
          "marco@coop.local",
          "active",
          1,
          0,
          "Loan Officer",
          "",
          38_000.0,
          29_400.0,
          30_000.0,
          260,
        ),
        #(
          "BC-0003",
          "Carla Mendoza",
          "carla@coop.local",
          "active",
          0,
          0,
          "",
          "",
          22_000.0,
          18_500.0,
          15_000.0,
          185,
        ),
        #(
          "BC-0004",
          "Sofia Lim",
          "sofia@coop.local",
          "active",
          1,
          0,
          "Store & Petty Cash",
          "",
          31_000.0,
          24_100.0,
          20_000.0,
          310,
        ),
        #(
          "BC-0005",
          "David Cruz",
          "david@coop.local",
          "active",
          1,
          1,
          "Treasury Officer",
          "Treasurer",
          54_000.0,
          36_800.0,
          50_000.0,
          340,
        ),
        #(
          "BC-0006",
          "Ramon Bautista",
          "ramon@coop.local",
          "active",
          0,
          1,
          "",
          "Director",
          48_000.0,
          31_200.0,
          40_000.0,
          210,
        ),
      ]
      list.each(mems, fn(m) {
        let _ =
          db.execute(
            "INSERT INTO members (member_code, name, email, password_hash, status, is_employee, is_director, employee_role, board_role, share_capital, regular_savings, time_deposit, reward_points, joined_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            [
              JStr(m.0),
              JStr(m.1),
              JStr(m.2),
              JStr(pw),
              JStr(m.3),
              JInt(m.4),
              JInt(m.5),
              JStr(m.6),
              JStr(m.7),
              JFloat(m.8),
              JFloat(m.9),
              JFloat(m.10),
              JInt(m.11),
              JStr(now),
            ],
          )
        Nil
      })

      let cfgs = [
        #(
          "REG",
          "Regular Multi-Purpose Loan",
          "diminishing",
          12.0,
          5000.0,
          250_000.0,
          24,
          1.5,
          1,
          50_000.0,
        ),
        #(
          "EMG",
          "Emergency Quick Loan",
          "flat",
          9.0,
          3000.0,
          50_000.0,
          12,
          1.0,
          0,
          40_000.0,
        ),
        #(
          "APP",
          "Appliance Installment Plan",
          "diminishing",
          10.0,
          5000.0,
          120_000.0,
          24,
          1.0,
          0,
          80_000.0,
        ),
      ]
      list.each(cfgs, fn(c) {
        let _ =
          db.execute(
            "INSERT INTO loan_configs (code, name, method, annual_rate, min_amount, max_amount, max_term_months, service_fee_pct, comakers_required, board_threshold) VALUES (?,?,?,?,?,?,?,?,?,?)",
            [
              JStr(c.0),
              JStr(c.1),
              JStr(c.2),
              JFloat(c.3),
              JFloat(c.4),
              JFloat(c.5),
              JInt(c.6),
              JFloat(c.7),
              JInt(c.8),
              JFloat(c.9),
            ],
          )
        Nil
      })

      let prods = [
        #("CM-RICE25", "Sinandomeng Rice 25kg Sack", "Groceries", 1320.0, 45, 0),
        #("CM-OIL5L", "Cooking Oil Family Pack 5L", "Groceries", 580.0, 60, 0),
        #("CM-COFFEE", "Barako Arabica Roast 1kg", "Pantry", 640.0, 35, 0),
        #("CM-DETERG", "Eco Laundry Bundle 4kg", "Home", 490.0, 50, 0),
        #(
          "AP-REF12",
          "Inverter No-Frost Refrigerator 12 cu.ft",
          "Appliances",
          24_990.0,
          8,
          1,
        ),
        #(
          "AP-AC15",
          "Split-Type Inverter Aircon 1.5HP",
          "Appliances",
          31_500.0,
          6,
          1,
        ),
        #(
          "AP-WASH9",
          "Fully Automatic Inverter Washer 9kg",
          "Appliances",
          19_800.0,
          10,
          1,
        ),
        #("AP-TV55", "4K Smart LED TV 55-inch", "Appliances", 26_400.0, 7, 1),
      ]
      list.each(prods, fn(p) {
        let _ =
          db.execute(
            "INSERT INTO products (sku, name, category, price, stock, appliance_eligible, active) VALUES (?,?,?,?,?,?,1)",
            [JStr(p.0), JStr(p.1), JStr(p.2), JFloat(p.3), JInt(p.4), JInt(p.5)],
          )
        Nil
      })

      // Seed savings transactions
      let _ =
        db.execute(
          "INSERT INTO savings_txns (member_id, account_type, kind, amount, balance_after, reference, created_at) VALUES (1, 'share_capital', 'deposit', 15000.0, 65000.0, 'SAV-2026-001', ?)",
          [JStr(now)],
        )
      let _ =
        db.execute(
          "INSERT INTO savings_txns (member_id, account_type, kind, amount, balance_after, reference, created_at) VALUES (1, 'regular_savings', 'deposit', 12500.0, 42500.0, 'SAV-2026-002', ?)",
          [JStr(now)],
        )
      let _ =
        db.execute(
          "INSERT INTO savings_txns (member_id, account_type, kind, amount, balance_after, reference, created_at) VALUES (3, 'regular_savings', 'deposit', 8500.0, 18500.0, 'SAV-2026-003', ?)",
          [JStr(now)],
        )

      // Seed loans & co-maker request
      let _ =
        db.execute(
          "INSERT INTO loans (loan_number, member_id, config_id, principal, term_months, annual_rate, method, monthly_payment, total_payable, balance, purpose, product_id, delivery_status, status, created_at) VALUES ('LN-2026-0001', 3, 1, 30000.0, 12, 12.0, 'diminishing', 2665.46, 31985.52, 24000.0, 'Small sari-sari inventory expansion', NULL, '', 'active', ?)",
          [JStr(now)],
        )
      let l2 = case
        db.insert_get_id(
          "INSERT INTO loans (loan_number, member_id, config_id, principal, term_months, annual_rate, method, monthly_payment, total_payable, balance, purpose, product_id, delivery_status, status, created_at) VALUES ('LN-2026-0002', 2, 1, 60000.0, 18, 12.0, 'diminishing', 3658.92, 65860.56, 60000.0, 'Home solar backup installation', NULL, '', 'pending_comakers', ?)",
          [JStr(now)],
        )
      {
        Ok(i) -> i
        Error(_) -> 2
      }
      let _ =
        db.execute(
          "INSERT INTO loans (loan_number, member_id, config_id, principal, term_months, annual_rate, method, monthly_payment, total_payable, balance, purpose, product_id, delivery_status, status, created_at) VALUES ('LN-2026-0003', 3, 3, 24990.0, 12, 10.0, 'diminishing', 2197.02, 26364.24, 24990.0, 'Inverter No-Frost Refrigerator 12 cu.ft', 5, 'scheduled', 'active', ?)",
          [JStr(now)],
        )
      let _ =
        db.execute(
          "INSERT INTO comaker_requests (loan_id, borrower_id, comaker_id, guaranteed_amount, status, note, created_at) VALUES (?, 2, 1, 30000.0, 'pending', 'Co-maker guarantee for solar upgrade', ?)",
          [JInt(l2), JStr(now)],
        )

      // Store order
      let _ =
        db.execute(
          "INSERT INTO store_orders (order_number, member_id, product_id, qty, total_amount, payment_mode, status, created_at) VALUES ('ORD-2026-001', 3, 1, 2, 2640.0, 'savings', 'pending', ?)",
          [JStr(now)],
        )

      // Petty cash fund, vouchers, replenishment
      let _ =
        db.execute(
          "INSERT INTO petty_cash_fund (id, imprest_limit, balance, custodian_id) VALUES (1, 25000.0, 18450.0, 4)",
          [],
        )
      let _ =
        db.execute(
          "INSERT INTO petty_vouchers (voucher_no, requester_id, category, description, amount, status, created_at) VALUES ('PCV-2026-001', 2, 'Field Transport', 'Member home-visit fuel allowance', 1250.0, 'disbursed', ?)",
          [JStr(now)],
        )
      let _ =
        db.execute(
          "INSERT INTO petty_vouchers (voucher_no, requester_id, category, description, amount, status, created_at) VALUES ('PCV-2026-002', 4, 'Office Supplies', 'Receipt thermal paper rolls & folders', 890.0, 'requested', ?)",
          [JStr(now)],
        )
      let _ =
        db.execute(
          "INSERT INTO petty_replenishments (requested_by, amount, status, note, created_at) VALUES (4, 6550.0, 'pending', 'Monthly imprest top-up to ₱25,000', ?)",
          [JStr(now)],
        )

      // Board resolutions
      let r1 = case
        db.insert_get_id(
          "INSERT INTO resolutions (code, title, summary, proposed_by, status, created_at) VALUES ('BR-2026-01', 'Approve 6.5% Annual CBU Patronage Dividend', 'Declare 6.5% dividend distribution on active share capital balances for FY 2026.', 1, 'open', ?)",
          [JStr(now)],
        )
      {
        Ok(i) -> i
        Error(_) -> 1
      }
      let _ =
        db.execute(
          "INSERT INTO resolution_votes (resolution_id, director_id, vote, created_at) VALUES (?, 5, 'yes', ?)",
          [JInt(r1), JStr(now)],
        )

      // Raffle campaign & tickets
      let rf1 = case
        db.insert_get_id(
          "INSERT INTO raffles (code, title, prize, ticket_price, status, created_at) VALUES ('RF-2026-Q2', 'Mid-Year Coop Fiesta Draw', 'Inverter Refrigerator + ₱10,000 Grocery Basket', 100.0, 'open', ?)",
          [JStr(now)],
        )
      {
        Ok(i) -> i
        Error(_) -> 1
      }
      let _ =
        db.execute(
          "INSERT INTO raffle_tickets (raffle_id, member_id, ticket_no, created_at) VALUES (?, 1, 'RF-2026-Q2-0001', ?)",
          [JInt(rf1), JStr(now)],
        )
      let _ =
        db.execute(
          "INSERT INTO raffle_tickets (raffle_id, member_id, ticket_no, created_at) VALUES (?, 3, 'RF-2026-Q2-0002', ?)",
          [JInt(rf1), JStr(now)],
        )
      Nil
    }
  }
}

/// The member of this session, or `JNull`. Nobody is signed in by default.
fn current_member_row() -> JVal {
  case auth.session_get_int("coop_mid", 0) {
    0 -> JNull
    mid ->
      case db.first("SELECT * FROM members WHERE id = ?", [JInt(mid)]) {
        Ok(m) -> auth.strip_password(m)
        Error(_) -> JNull
      }
  }
}

fn is_active(m: JVal) -> Bool {
  m != JNull && json.get_str(m, "status", "") == "active"
}

fn is_board(m: JVal) -> Bool {
  is_active(m) && json.get_int(m, "is_director", 0) == 1
}

fn is_staff(m: JVal) -> Bool {
  is_board(m) || { is_active(m) && json.get_int(m, "is_employee", 0) == 1 }
}

/// Goes on only when `ok`; otherwise answers with the message.
fn check(
  ok: Bool,
  msg: String,
  next: fn() -> Result(JVal, #(Int, String)),
) -> Result(JVal, #(Int, String)) {
  case ok {
    True -> next()
    False -> failed(msg)
  }
}

fn failed(msg: String) -> Result(JVal, #(Int, String)) {
  Ok(JObj([#("ok", JBool(False)), #("error", JStr(msg))]))
}

fn member_to_camel(m: JVal) -> JVal {
  case m == JNull {
    True -> JNull
    False ->
      JObj([
        #("id", JInt(json.get_int(m, "id", 0))),
        #("memberCode", JStr(json.get_str(m, "member_code", ""))),
        #("name", JStr(json.get_str(m, "name", ""))),
        #("email", JStr(json.get_str(m, "email", ""))),
        #("status", JStr(json.get_str(m, "status", "active"))),
        #("isEmployee", JBool(json.get_int(m, "is_employee", 0) == 1)),
        #("isDirector", JBool(json.get_int(m, "is_director", 0) == 1)),
        #("employeeRole", JStr(json.get_str(m, "employee_role", ""))),
        #("boardRole", JStr(json.get_str(m, "board_role", ""))),
        #("shareCapital", JFloat(json.get_float(m, "share_capital", 0.0))),
        #("regularSavings", JFloat(json.get_float(m, "regular_savings", 0.0))),
        #("timeDeposit", JFloat(json.get_float(m, "time_deposit", 0.0))),
        #("rewardPoints", JInt(json.get_int(m, "reward_points", 0))),
      ])
  }
}

fn compute_loan_quote(
  principal: Float,
  term_months: Int,
  annual_rate: Float,
  method: String,
  service_fee_pct: Float,
) -> JVal {
  let n = int.max(1, term_months)
  let r_month = annual_rate /. 100.0 /. 12.0
  let fee = round2(principal *. service_fee_pct /. 100.0)
  let net_proceeds = round2(principal -. fee)
  let #(monthly, schedule) = case method == "flat" || r_month <=. 0.0 {
    True -> {
      let total_int =
        round2(
          principal *. { annual_rate /. 100.0 } *. { int.to_float(n) /. 12.0 },
        )
      let m_pay = round2({ principal +. total_int } /. int.to_float(n))
      let m_prin = round2(principal /. int.to_float(n))
      let m_int = round2(total_int /. int.to_float(n))
      let sched = build_flat_schedule(1, n, principal, m_pay, m_prin, m_int, [])
      #(m_pay, sched)
    }
    False -> {
      let factor = pow_f(1.0 +. r_month, n)
      let m_pay = round2(principal *. r_month *. factor /. { factor -. 1.0 })
      let sched = build_dim_schedule(1, n, principal, r_month, m_pay, [])
      #(m_pay, sched)
    }
  }
  let total_payable = round2(monthly *. int.to_float(n))
  let total_interest = round2(total_payable -. principal)
  JObj([
    #("principal", JFloat(round2(principal))),
    #("termMonths", JInt(n)),
    #("annualRate", JFloat(annual_rate)),
    #("method", JStr(method)),
    #("serviceFee", JFloat(fee)),
    #("netProceeds", JFloat(net_proceeds)),
    #("monthlyPayment", JFloat(monthly)),
    #("totalInterest", JFloat(total_interest)),
    #("totalPayable", JFloat(total_payable)),
    #("schedule", JArr(schedule)),
  ])
}

fn pow_f(base: Float, exp: Int) -> Float {
  case exp <= 0 {
    True -> 1.0
    False -> base *. pow_f(base, exp - 1)
  }
}

fn round2(f: Float) -> Float {
  int.to_float(float.round(f *. 100.0)) /. 100.0
}

fn build_flat_schedule(
  mo: Int,
  n: Int,
  bal: Float,
  m_pay: Float,
  m_prin: Float,
  m_int: Float,
  acc: List(JVal),
) -> List(JVal) {
  case mo > n {
    True -> list.reverse(acc)
    False -> {
      let next_bal = case bal -. m_prin <. 0.01 {
        True -> 0.0
        False -> round2(bal -. m_prin)
      }
      let row =
        JObj([
          #("month", JInt(mo)),
          #("payment", JFloat(m_pay)),
          #("principal", JFloat(m_prin)),
          #("interest", JFloat(m_int)),
          #("balance", JFloat(next_bal)),
        ])
      build_flat_schedule(mo + 1, n, next_bal, m_pay, m_prin, m_int, [
        row,
        ..acc
      ])
    }
  }
}

fn build_dim_schedule(
  mo: Int,
  n: Int,
  bal: Float,
  r: Float,
  m_pay: Float,
  acc: List(JVal),
) -> List(JVal) {
  case mo > n {
    True -> list.reverse(acc)
    False -> {
      let interest = round2(bal *. r)
      let prin = case mo == n || m_pay -. interest >=. bal {
        True -> round2(bal)
        False -> round2(m_pay -. interest)
      }
      let next_bal = case bal -. prin <. 0.01 {
        True -> 0.0
        False -> round2(bal -. prin)
      }
      let row =
        JObj([
          #("month", JInt(mo)),
          #("payment", JFloat(round2(prin +. interest))),
          #("principal", JFloat(prin)),
          #("interest", JFloat(interest)),
          #("balance", JFloat(next_bal)),
        ])
      build_dim_schedule(mo + 1, n, next_bal, r, m_pay, [row, ..acc])
    }
  }
}

/// What the pages show. Staff and board see everything; a member their own loans,
/// orders and passbook, and of the others only names (to choose a co-maker).
fn full_state_jval() -> JVal {
  let me = current_member_row()
  let id = json.get_int(me, "id", 0)
  case everything() {
    JObj(all) -> {
      let staff = is_staff(me)
      let active = is_active(me)
      let own = fn(v) {
        JArr(
          list.filter(json.as_list(v), fn(r) {
            json.get_int(r, "member_id", 0) == id
          }),
        )
      }
      JObj(
        list.map(all, fn(pair) {
          let #(name, value) = pair
          let seen = case name {
            "member" -> value
            _ if staff -> value
            "products" | "raffles" | "loanConfigs" if active -> value
            "pendingCoMakerList"
              | "loanBalance"
              | "coMakerExposure"
              | "myTicketCount"
              if active
            -> value
            "loans" | "savingsTxns" | "orders" if active -> own(value)
            "members" if active ->
              JArr(
                json.as_list(value)
                |> list.filter(fn(m) {
                  json.get_str(m, "status", "") == "active"
                })
                |> list.map(fn(m) {
                  JObj([
                    #("id", json.get(m, "id")),
                    #("memberCode", json.get(m, "memberCode")),
                    #("name", json.get(m, "name")),
                    #("status", json.get(m, "status")),
                  ])
                }),
              )
            "badges" ->
              JObj([
                #("pendingCoMaker", case active {
                  True -> json.get(value, "pendingCoMaker")
                  False -> JInt(0)
                }),
                #("pendingOrders", JInt(0)),
                #("pendingApprovals", JInt(0)),
                #("pendingBoard", JInt(0)),
              ])
            _ ->
              case value {
                JArr(_) -> JArr([])
                JFloat(_) -> JFloat(0.0)
                JInt(_) -> JInt(0)
                _ -> JObj([])
              }
          }
          #(name, seen)
        }),
      )
    }
    other -> other
  }
}

fn everything() -> JVal {
  let cur_raw = current_member_row()
  let cur = member_to_camel(cur_raw)
  let mid = json.get_int(cur_raw, "id", 0)

  let members_raw = case db.query("SELECT * FROM members ORDER BY id ASC", []) {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let members = list.map(members_raw, member_to_camel)
  let loan_cfgs = case
    db.query("SELECT * FROM loan_configs ORDER BY id ASC", [])
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let products = case
    db.query("SELECT * FROM products WHERE active = 1 ORDER BY id ASC", [])
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let loans = case
    db.query(
      "SELECT l.*, m.name AS member_name, c.code AS config_code, COALESCE(p.name, '') AS product_name FROM loans l JOIN members m ON m.id = l.member_id JOIN loan_configs c ON c.id = l.config_id LEFT JOIN products p ON p.id = l.product_id ORDER BY l.id DESC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let savings_txns = case
    db.query(
      "SELECT t.*, m.name AS member_name FROM savings_txns t JOIN members m ON m.id = t.member_id ORDER BY t.id DESC LIMIT 60",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let orders = case
    db.query(
      "SELECT o.*, m.name AS member_name, p.name AS product_name FROM store_orders o JOIN members m ON m.id = o.member_id JOIN products p ON p.id = o.product_id ORDER BY o.id DESC LIMIT 40",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let petty_fund = case
    db.first("SELECT * FROM petty_cash_fund WHERE id = 1", [])
  {
    Ok(f) -> f
    Error(_) ->
      JObj([
        #("imprest_limit", JFloat(25_000.0)),
        #("balance", JFloat(18_450.0)),
      ])
  }
  let vouchers = case
    db.query(
      "SELECT v.*, m.name AS requester_name FROM petty_vouchers v JOIN members m ON m.id = v.requester_id ORDER BY v.id DESC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let repls = case
    db.query(
      "SELECT r.*, m.name AS requester_name FROM petty_replenishments r JOIN members m ON m.id = r.requested_by ORDER BY r.id DESC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let res_rows = case
    db.query("SELECT * FROM resolutions ORDER BY id DESC", [])
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let resolutions =
    list.map(res_rows, fn(r) {
      let rid = json.get_int(r, "id", 0)
      let y =
        db.scalar_int(
          "SELECT COUNT(*) FROM resolution_votes WHERE resolution_id = ? AND vote = 'yes'",
          [JInt(rid)],
          0,
        )
      let n =
        db.scalar_int(
          "SELECT COUNT(*) FROM resolution_votes WHERE resolution_id = ? AND vote = 'no'",
          [JInt(rid)],
          0,
        )
      case r {
        JObj(ps) ->
          JObj(
            ps
            |> list.key_set("yesVotes", JInt(y))
            |> list.key_set("noVotes", JInt(n)),
          )
        other -> other
      }
    })
  let raffle_rows = case
    db.query(
      "SELECT r.*, COALESCE(m.name, '') AS winner_name FROM raffles r LEFT JOIN members m ON m.id = r.winner_member_id ORDER BY r.id DESC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let raffles =
    list.map(raffle_rows, fn(rf) {
      let rfid = json.get_int(rf, "id", 0)
      let tot =
        db.scalar_int(
          "SELECT COUNT(*) FROM raffle_tickets WHERE raffle_id = ?",
          [JInt(rfid)],
          0,
        )
      let mine =
        db.scalar_int(
          "SELECT COUNT(*) FROM raffle_tickets WHERE raffle_id = ? AND member_id = ?",
          [JInt(rfid), JInt(mid)],
          0,
        )
      JObj([
        #("id", JInt(rfid)),
        #("code", JStr(json.get_str(rf, "code", ""))),
        #("title", JStr(json.get_str(rf, "title", ""))),
        #("prize", JStr(json.get_str(rf, "prize", ""))),
        #("ticketPrice", JFloat(json.get_float(rf, "ticket_price", 100.0))),
        #("status", JStr(json.get_str(rf, "status", "open"))),
        #("winnerTicket", JStr(json.get_str(rf, "winner_ticket", ""))),
        #("winnerName", JStr(json.get_str(rf, "winner_name", ""))),
        #("totalTickets", JInt(tot)),
        #("myTickets", JInt(mine)),
      ])
    })

  let pending_cm_rows = case
    db.query(
      "SELECT cr.id, l.loan_number AS loanNumber, m.name AS borrowerName, cr.guaranteed_amount AS guaranteedAmount FROM comaker_requests cr JOIN loans l ON l.id = cr.loan_id JOIN members m ON m.id = cr.borrower_id WHERE cr.comaker_id = ? AND cr.status = 'pending' ORDER BY cr.id DESC",
      [JInt(mid)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }

  let loan_bal =
    db.scalar_float(
      "SELECT COALESCE(SUM(balance), 0) FROM loans WHERE member_id = ? AND status = 'active'",
      [JInt(mid)],
      0.0,
    )
  let cm_exp =
    db.scalar_float(
      "SELECT COALESCE(SUM(guaranteed_amount), 0) FROM comaker_requests WHERE comaker_id = ? AND status = 'accepted'",
      [JInt(mid)],
      0.0,
    )
  let my_tix =
    db.scalar_int(
      "SELECT COUNT(*) FROM raffle_tickets WHERE member_id = ?",
      [JInt(mid)],
      0,
    )
  let pend_mems =
    db.scalar_int(
      "SELECT COUNT(*) FROM members WHERE status = 'pending'",
      [],
      0,
    )
  let pend_loans =
    db.scalar_int(
      "SELECT COUNT(*) FROM loans WHERE status IN ('pending_staff','pending_board','approved_for_disbursement')",
      [],
      0,
    )
  let pend_ord =
    db.scalar_int(
      "SELECT COUNT(*) FROM store_orders WHERE status = 'pending'",
      [],
      0,
    )
  let pend_board =
    db.scalar_int(
      "SELECT COUNT(*) FROM resolutions WHERE status = 'open'",
      [],
      0,
    )

  JObj([
    #("member", cur),
    #("members", JArr(members)),
    #("loanConfigs", JArr(loan_cfgs)),
    #("products", JArr(products)),
    #("loans", JArr(loans)),
    #("savingsTxns", JArr(savings_txns)),
    #("orders", JArr(orders)),
    #("pettyCash", petty_fund),
    #("vouchers", JArr(vouchers)),
    #("replenishments", JArr(repls)),
    #("resolutions", JArr(resolutions)),
    #("raffles", JArr(raffles)),
    #("pendingCoMakerList", JArr(pending_cm_rows)),
    #("loanBalance", JFloat(round2(loan_bal))),
    #("coMakerExposure", JFloat(round2(cm_exp))),
    #("myTicketCount", JInt(my_tix)),
    #(
      "badges",
      JObj([
        #("pendingCoMaker", JInt(list.length(pending_cm_rows))),
        #("pendingOrders", JInt(pend_ord)),
        #("pendingApprovals", JInt(pend_mems + pend_loans)),
        #("pendingBoard", JInt(pend_board)),
      ]),
    ),
  ])
}

// ============================================================================
// 33 RPC Actions
// ============================================================================

fn opt_params(n: Int) -> List(ParamSpec) {
  do_opt_params(1, n, [])
}

fn do_opt_params(i: Int, n: Int, acc: List(ParamSpec)) -> List(ParamSpec) {
  case i > n {
    True -> list.reverse(acc)
    False ->
      do_opt_params(i + 1, n, [
        ParamSpec(
          name: "p" <> int.to_string(i),
          param_type: "any",
          optional: True,
          default: JNull,
        ),
        ..acc
      ])
  }
}

/// Who may call what. The framework checks it before the function runs.
fn guard_of(name: String) -> RouteAttrs {
  let open = rpc.empty_attrs()
  case name {
    "coopState" | "signUp" | "signOut" | "switchDemo" | "checkCoMaker" -> open
    "signIn" -> RouteAttrs(..open, rate_limit: Ok(#(20, 60)))
    "submitBoardLoanDecision"
    | "submitResolution"
    | "submitResolutionVote"
    | "employeesSaveRoles" -> RouteAttrs(..open, abilities: ["board"])
    "savingsPostDividends"
    | "submitApplianceDelivery"
    | "submitStoreOrderStatus"
    | "submitMemberDecision"
    | "submitStaffLoanDecision"
    | "submitDisburseLoan"
    | "submitPettyVoucher"
    | "submitVoucherStep"
    | "submitReplenish"
    | "employeesSaveLoanConfig"
    | "employeesSaveProduct"
    | "submitRaffleBulkTickets"
    | "submitRaffleDraw"
    | "submitNewRaffleCampaign" -> RouteAttrs(..open, abilities: ["staff"])
    _ -> RouteAttrs(..open, abilities: ["member"])
  }
}

fn in_transaction(
  run: fn() -> Result(JVal, #(Int, String)),
) -> Result(JVal, #(Int, String)) {
  let outcome =
    db.transaction(fn() {
      case run() {
        Ok(v) -> Ok(v)
        Error(#(status, msg)) -> Error(int.to_string(status) <> " " <> msg)
      }
    })
  case outcome {
    Ok(v) -> Ok(v)
    Error(e) ->
      case string.split_once(e, " ") {
        Ok(#(status, msg)) ->
          case int.parse(status) {
            Ok(code) -> Error(#(code, msg))
            Error(_) -> Error(#(500, "Please try again"))
          }
        Error(_) -> Error(#(500, "Please try again"))
      }
  }
}

fn check_password(email: String, password: String) -> Result(JVal, Nil) {
  case
    db.first("SELECT * FROM members WHERE LOWER(email) = LOWER(?)", [
      JStr(email),
    ])
  {
    Ok(m) ->
      case
        crypto.verify_password(password, json.get_str(m, "password_hash", ""))
      {
        True -> Ok(auth.strip_password(m))
        False -> Error(Nil)
      }
    Error(_) -> Error(Nil)
  }
}

/// Makes this member the visitor's user. Returns the page to go to.
fn become(m: JVal) -> String {
  auth.session_put("coop_mid", JInt(json.get_int(m, "id", 0)))
  auth.set_user(m)
  case json.get_str(m, "status", "") {
    "active" -> "/"
    _ -> "/pending"
  }
}

fn reg_rpc(
  name: String,
  n_args: Int,
  handler: fn(List(JVal), Request) -> Result(JVal, #(Int, String)),
) -> Nil {
  let attrs = guard_of(name)
  rpc.register(RpcSpec(
    name: name,
    params: opt_params(n_args),
    attrs: attrs,
    source_file: "examples/coop/src/coop_app.gleam",
    // Everything a member may do is one transaction: two requests at once can't
    // both spend the same balance.
    handler: case attrs.abilities {
      [] -> handler
      _ -> fn(args, req) { in_transaction(fn() { handler(args, req) }) }
    },
  ))
}

fn a_str(args: List(JVal), i: Int, d: String) -> String {
  case list.drop(args, i) {
    [JNull, ..] -> d
    [v, ..] -> json.as_str(v)
    [] -> d
  }
}

fn a_int(args: List(JVal), i: Int, d: Int) -> Int {
  case list.drop(args, i) {
    [v, ..] -> json.as_int(v, d)
    [] -> d
  }
}

fn a_float(args: List(JVal), i: Int, d: Float) -> Float {
  case list.drop(args, i) {
    [v, ..] -> json.as_float(v, d)
    [] -> d
  }
}

/// Takes money from a member's regular savings and writes it in the passbook. False
/// (and nothing taken) when there isn't enough.
fn take_savings(mid: Int, amt: Float, kind: String, ref: String) -> Bool {
  case
    db.execute(
      "UPDATE members SET regular_savings = ROUND(regular_savings - ?, 2) WHERE id = ? AND regular_savings >= ?",
      [JFloat(amt), JInt(mid), JFloat(amt)],
    )
  {
    Ok(#(1, _)) -> {
      let left =
        db.scalar_float(
          "SELECT regular_savings FROM members WHERE id = ?",
          [JInt(mid)],
          0.0,
        )
      let _ =
        db.execute(
          "INSERT INTO savings_txns (member_id, account_type, kind, amount, balance_after, reference, created_at) VALUES (?, 'regular_savings', ?, ?, ?, ?, ?)",
          [
            JInt(mid),
            JStr(kind),
            JFloat(0.0 -. amt),
            JFloat(left),
            JStr(ref),
            JStr(ffi.datetime_iso()),
          ],
        )
      True
    }
    _ -> False
  }
}

/// Moves a row on, only from one of the states it may come from.
fn move_on(
  table: String,
  id: Int,
  from: List(String),
  to: String,
) -> Result(JVal, #(Int, String)) {
  let marks = string.join(list.map(from, fn(_) { "?" }), ", ")
  case
    db.execute(
      "UPDATE "
        <> table
        <> " SET status = ? WHERE id = ? AND status IN ("
        <> marks
        <> ")",
      [JStr(to), JInt(id), ..list.map(from, JStr)],
    )
  {
    Ok(#(1, _)) -> Ok(JObj([#("ok", JBool(True)), #("status", JStr(to))]))
    _ -> failed("That isn't waiting for this step")
  }
}

fn raffle_is_open(id: Int) -> Bool {
  result.is_ok(
    db.first("SELECT id FROM raffles WHERE id = ? AND status = 'open'", [
      JInt(id),
    ]),
  )
}

fn new_ticket(raffle: Int, member: Int) -> String {
  let number = "RF-" <> int.to_string(raffle) <> "-" <> crypto.random_hex(3)
  let _ =
    db.execute(
      "INSERT INTO raffle_tickets (raffle_id, member_id, ticket_no, created_at) VALUES (?,?,?,?)",
      [
        JInt(raffle),
        JInt(member),
        JStr(number),
        JStr(ffi.datetime_iso()),
      ],
    )
  number
}

fn valid_acct_col(acct: String) -> Result(String, String) {
  case acct {
    "regular_savings" | "share_capital" | "time_deposit" -> Ok(acct)
    _ -> Error("Invalid account type")
  }
}

const demo_accounts = [
  "elena@coop.local", "marco@coop.local", "carla@coop.local", "sofia@coop.local",
  "david@coop.local", "ramon@coop.local",
]

fn register_rpcs() -> Nil {
  reg_rpc("coopState", 0, fn(_, _) { Ok(full_state_jval()) })
  reg_rpc("signIn", 2, fn(args, req) {
    let email = string.trim(a_str(args, 0, ""))
    case auth.signin_allowed(email, req) {
      False -> failed("Too many tries. Wait a minute.")
      True ->
        case check_password(email, a_str(args, 1, "")) {
          Error(_) -> {
            auth.signin_failed(email, req)
            failed("Invalid email or password")
          }
          Ok(m) -> {
            let _ = auth.session_regenerate(req)
            let page = become(m)
            Ok(JObj([#("ok", JBool(True)), #("redirect", JStr(page))]))
          }
        }
    }
  })
  reg_rpc("signUp", 4, fn(args, req) {
    let name = string.trim(a_str(args, 0, ""))
    let email = string.trim(a_str(args, 1, ""))
    let pw = a_str(args, 2, "")
    let cbu = round2(a_float(args, 3, 5000.0))
    case
      name == ""
      || !string.contains(email, "@")
      || string.length(pw) < 8
      || cbu <. 0.0
      || cbu >. 1_000_000.0
    {
      True ->
        Ok(
          JObj([
            #("ok", JBool(False)),
            #(
              "error",
              JStr("Name, email and a password of 8 characters are required"),
            ),
          ]),
        )
      False -> {
        let seq = db.scalar_int("SELECT MAX(id) + 1 FROM members", [], 7)
        let code = "BC-00" <> int.to_string(seq)
        let hash = crypto.hash_password(pw)
        case
          db.insert_get_id(
            "INSERT INTO members (member_code, name, email, password_hash, status, is_employee, is_director, employee_role, board_role, share_capital, regular_savings, time_deposit, reward_points, joined_at) VALUES (?,?,?,?,'pending',0,0,'','',?,0.0,0.0,0,?)",
            [
              JStr(code),
              JStr(name),
              JStr(email),
              JStr(hash),
              JFloat(cbu),
              JStr(ffi.datetime_iso()),
            ],
          )
        {
          Error(_) -> failed("This email is already registered")
          Ok(new_id) -> {
            let _ = auth.session_regenerate(req)
            auth.session_put("coop_mid", JInt(new_id))
            Ok(JObj([#("ok", JBool(True)), #("redirect", JStr("/pending"))]))
          }
        }
      }
    }
  })
  reg_rpc("signOut", 0, fn(_, _) {
    auth.session_destroy()
    Ok(JStr("/login"))
  })
  // A demo feature: look at the portal as somebody else, without a password.
  reg_rpc("switchDemo", 1, fn(args, req) {
    let email = string.trim(a_str(args, 0, ""))
    case
      list.contains(demo_accounts, email),
      db.first("SELECT * FROM members WHERE email = ?", [JStr(email)])
    {
      True, Ok(m) -> {
        let _ = auth.session_regenerate(req)
        Ok(JStr(become(auth.strip_password(m))))
      }
      _, _ -> Error(#(404, "No such demo account"))
    }
  })
  reg_rpc("savingsDeposit", 2, fn(args, _) {
    let acct = a_str(args, 0, "regular_savings")
    let amt = round2(a_float(args, 1, 0.0))
    case valid_acct_col(acct), amt >. 0.0 {
      Error(e), _ -> Ok(JObj([#("ok", JBool(False)), #("error", JStr(e))]))
      _, False ->
        Ok(
          JObj([
            #("ok", JBool(False)),
            #("error", JStr("Amount must be positive")),
          ]),
        )
      Ok(col), True -> {
        let m = current_member_row()
        let mid = json.get_int(m, "id", 0)
        let cur = json.get_float(m, col, 0.0)
        let nxt = round2(cur +. amt)
        let _ =
          db.execute("UPDATE members SET " <> col <> " = ? WHERE id = ?", [
            JFloat(nxt),
            JInt(mid),
          ])
        let ref_no = "DEP-" <> crypto.random_hex(4)
        let _ =
          db.execute(
            "INSERT INTO savings_txns (member_id, account_type, kind, amount, balance_after, reference, created_at) VALUES (?, ?, 'deposit', ?, ?, ?, ?)",
            [
              JInt(mid),
              JStr(col),
              JFloat(amt),
              JFloat(nxt),
              JStr(ref_no),
              JStr(ffi.datetime_iso()),
            ],
          )
        Ok(JObj([#("ok", JBool(True)), #("balance", JFloat(nxt))]))
      }
    }
  })
  reg_rpc("savingsWithdraw", 2, fn(args, _) {
    let acct = a_str(args, 0, "regular_savings")
    let amt = round2(a_float(args, 1, 0.0))
    case valid_acct_col(acct), amt >. 0.0 {
      Error(e), _ -> Ok(JObj([#("ok", JBool(False)), #("error", JStr(e))]))
      _, False ->
        Ok(
          JObj([
            #("ok", JBool(False)),
            #("error", JStr("Amount must be positive")),
          ]),
        )
      Ok(col), True -> {
        let m = current_member_row()
        let mid = json.get_int(m, "id", 0)
        let cur = json.get_float(m, col, 0.0)
        case cur <. amt {
          True ->
            Ok(
              JObj([
                #("ok", JBool(False)),
                #("error", JStr("Insufficient balance")),
              ]),
            )
          False -> {
            let nxt = round2(cur -. amt)
            let _ =
              db.execute("UPDATE members SET " <> col <> " = ? WHERE id = ?", [
                JFloat(nxt),
                JInt(mid),
              ])
            let ref_no = "WDR-" <> crypto.random_hex(4)
            let _ =
              db.execute(
                "INSERT INTO savings_txns (member_id, account_type, kind, amount, balance_after, reference, created_at) VALUES (?, ?, 'withdraw', ?, ?, ?, ?)",
                [
                  JInt(mid),
                  JStr(col),
                  JFloat(amt),
                  JFloat(nxt),
                  JStr(ref_no),
                  JStr(ffi.datetime_iso()),
                ],
              )
            Ok(JObj([#("ok", JBool(True)), #("balance", JFloat(nxt))]))
          }
        }
      }
    }
  })
  reg_rpc("savingsTransfer", 3, fn(args, _) {
    let from_a = a_str(args, 0, "regular_savings")
    let to_a = a_str(args, 1, "share_capital")
    let amt = round2(a_float(args, 2, 0.0))
    case
      valid_acct_col(from_a),
      valid_acct_col(to_a),
      from_a != to_a && amt >. 0.0
    {
      Ok(fc), Ok(tc), True -> {
        let m = current_member_row()
        let mid = json.get_int(m, "id", 0)
        let f_cur = json.get_float(m, fc, 0.0)
        let t_cur = json.get_float(m, tc, 0.0)
        case f_cur <. amt {
          True ->
            Ok(
              JObj([
                #("ok", JBool(False)),
                #("error", JStr("Insufficient balance")),
              ]),
            )
          False -> {
            let f_nxt = round2(f_cur -. amt)
            let t_nxt = round2(t_cur +. amt)
            let _ =
              db.execute(
                "UPDATE members SET "
                  <> fc
                  <> " = ?, "
                  <> tc
                  <> " = ? WHERE id = ?",
                [JFloat(f_nxt), JFloat(t_nxt), JInt(mid)],
              )
            let ref_no = "TRF-" <> crypto.random_hex(4)
            let _ =
              db.execute(
                "INSERT INTO savings_txns (member_id, account_type, kind, amount, balance_after, reference, created_at) VALUES (?, ?, 'transfer_out', ?, ?, ?, ?)",
                [
                  JInt(mid),
                  JStr(fc),
                  JFloat(amt),
                  JFloat(f_nxt),
                  JStr(ref_no),
                  JStr(ffi.datetime_iso()),
                ],
              )
            let _ =
              db.execute(
                "INSERT INTO savings_txns (member_id, account_type, kind, amount, balance_after, reference, created_at) VALUES (?, ?, 'transfer_in', ?, ?, ?, ?)",
                [
                  JInt(mid),
                  JStr(tc),
                  JFloat(amt),
                  JFloat(t_nxt),
                  JStr(ref_no),
                  JStr(ffi.datetime_iso()),
                ],
              )
            Ok(JObj([#("ok", JBool(True))]))
          }
        }
      }
      _, _, _ ->
        Ok(
          JObj([
            #("ok", JBool(False)),
            #("error", JStr("Invalid transfer parameters")),
          ]),
        )
    }
  })
  reg_rpc("savingsPostDividends", 1, fn(args, _) {
    let asked = a_float(args, 0, 6.5)
    let rate = float.min(25.0, float.max(0.0, asked))
    let mems = case
      db.query(
        "SELECT id, share_capital, regular_savings FROM members WHERE status = 'active'",
        [],
      )
    {
      Ok(rs) -> rs
      Error(_) -> []
    }
    let total =
      list.fold(mems, 0.0, fn(acc, m) {
        let mid = json.get_int(m, "id", 0)
        let div =
          round2(json.get_float(m, "share_capital", 0.0) *. { rate /. 100.0 })
        let nxt = round2(json.get_float(m, "regular_savings", 0.0) +. div)
        let _ =
          db.execute("UPDATE members SET regular_savings = ? WHERE id = ?", [
            JFloat(nxt),
            JInt(mid),
          ])
        let _ =
          db.execute(
            "INSERT INTO savings_txns (member_id, account_type, kind, amount, balance_after, reference, created_at) VALUES (?, 'regular_savings', 'dividend', ?, ?, ?, ?)",
            [
              JInt(mid),
              JFloat(div),
              JFloat(nxt),
              JStr("DIV-" <> crypto.random_hex(3)),
              JStr(ffi.datetime_iso()),
            ],
          )
        acc +. div
      })
    Ok(JObj([#("ok", JBool(True)), #("totalPosted", JFloat(round2(total)))]))
  })
  reg_rpc("loansQuote", 3, fn(args, _) {
    let cid = a_int(args, 0, 1)
    let prin = a_float(args, 1, 30_000.0)
    let term = a_int(args, 2, 12)
    let cfg = case
      db.first("SELECT * FROM loan_configs WHERE id = ?", [JInt(cid)])
    {
      Ok(c) -> c
      Error(_) ->
        JObj([
          #("annual_rate", JFloat(12.0)),
          #("method", JStr("diminishing")),
          #("service_fee_pct", JFloat(1.5)),
        ])
    }
    Ok(compute_loan_quote(
      prin,
      term,
      json.get_float(cfg, "annual_rate", 12.0),
      json.get_str(cfg, "method", "diminishing"),
      json.get_float(cfg, "service_fee_pct", 1.5),
    ))
  })
  reg_rpc("loansApply", 5, fn(args, _) {
    let cid = a_int(args, 0, 1)
    let prin = a_float(args, 1, 30_000.0)
    let term = a_int(args, 2, 12)
    let purpose = a_str(args, 3, "General Loan")
    let comaker_id = a_int(args, 4, 0)
    let mid = json.get_int(current_member_row(), "id", 0)
    let cfg = case
      db.first("SELECT * FROM loan_configs WHERE id = ?", [JInt(cid)])
    {
      Ok(c) -> c
      Error(_) ->
        JObj([
          #("annual_rate", JFloat(12.0)),
          #("method", JStr("diminishing")),
          #("service_fee_pct", JFloat(1.5)),
          #("board_threshold", JFloat(50_000.0)),
        ])
    }
    let q =
      compute_loan_quote(
        prin,
        term,
        json.get_float(cfg, "annual_rate", 12.0),
        json.get_str(cfg, "method", "diminishing"),
        json.get_float(cfg, "service_fee_pct", 1.5),
      )
    let lnum = "LN-2026-" <> crypto.random_hex(3)
    let init_status = case comaker_id > 0 {
      True -> "pending_comakers"
      False -> "pending_staff"
    }
    let comaker_ok =
      comaker_id == 0
      || {
        comaker_id != mid
        && result.is_ok(
          db.first("SELECT id FROM members WHERE id = ? AND status = 'active'", [
            JInt(comaker_id),
          ]),
        )
      }
    let within =
      prin >=. json.get_float(cfg, "min_amount", 5000.0)
      && prin <=. json.get_float(cfg, "max_amount", 250_000.0)
      && term >= 1
      && term <= json.get_int(cfg, "max_term_months", 24)
    use <- check(within, "The amount or term is outside this loan's limits")
    use <- check(comaker_ok, "Choose another active member as co-maker")
    case
      db.insert_get_id(
        "INSERT INTO loans (loan_number, member_id, config_id, principal, term_months, annual_rate, method, monthly_payment, total_payable, balance, purpose, product_id, delivery_status, status, created_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,NULL,'',?,?)",
        [
          JStr(lnum),
          JInt(mid),
          JInt(cid),
          JFloat(prin),
          JInt(term),
          json.get(cfg, "annual_rate"),
          json.get(cfg, "method"),
          json.get(q, "monthlyPayment"),
          json.get(q, "totalPayable"),
          json.get(q, "totalPayable"),
          JStr(purpose),
          JStr(init_status),
          JStr(ffi.datetime_iso()),
        ],
      )
    {
      Error(e) -> Ok(JObj([#("ok", JBool(False)), #("error", JStr(e))]))
      Ok(lid) -> {
        case comaker_id > 0 {
          True -> {
            let _ =
              db.execute(
                "INSERT INTO comaker_requests (loan_id, borrower_id, comaker_id, guaranteed_amount, status, note, created_at) VALUES (?,?,?,?,'pending',?,?)",
                [
                  JInt(lid),
                  JInt(mid),
                  JInt(comaker_id),
                  JFloat(round2(prin /. 2.0)),
                  JStr(purpose),
                  JStr(ffi.datetime_iso()),
                ],
              )
            Nil
          }
          False -> Nil
        }
        Ok(
          JObj([
            #("ok", JBool(True)),
            #("loanNumber", JStr(lnum)),
            #("id", JInt(lid)),
          ]),
        )
      }
    }
  })
  reg_rpc("loansRepay", 2, fn(args, _) {
    let lid = a_int(args, 0, 0)
    let me = current_member_row()
    case db.first("SELECT * FROM loans WHERE id = ?", [JInt(lid)]) {
      Error(_) -> failed("Loan not found")
      Ok(l) -> {
        let owner = json.get_int(l, "member_id", 0)
        let bal = json.get_float(l, "balance", 0.0)
        let amt = float.min(bal, round2(a_float(args, 1, 0.0)))
        use <- check(
          owner == json.get_int(me, "id", 0) || is_staff(me),
          "This isn't your loan",
        )
        use <- check(
          json.get_str(l, "status", "") == "active",
          "Loan is not active",
        )
        use <- check(amt >. 0.0, "Amount must be positive")
        use <- check(
          take_savings(
            owner,
            amt,
            "loan_repayment",
            json.get_str(l, "loan_number", ""),
          ),
          "Insufficient regular savings",
        )
        let rem = round2(bal -. amt)
        let st = case rem <=. 0.01 {
          True -> "paid"
          False -> "active"
        }
        let _ =
          db.execute("UPDATE loans SET balance = ?, status = ? WHERE id = ?", [
            JFloat(rem),
            JStr(st),
            JInt(lid),
          ])
        Ok(
          JObj([
            #("ok", JBool(True)),
            #("balance", JFloat(rem)),
            #("status", JStr(st)),
          ]),
        )
      }
    }
  })
  reg_rpc("loansCoMakerDecision", 2, fn(args, _) {
    let rid = a_int(args, 0, 0)
    let accepted = a_str(args, 1, "") == "accept"
    let me = json.get_int(current_member_row(), "id", 0)
    case
      db.first(
        "SELECT loan_id FROM comaker_requests WHERE id = ? AND comaker_id = ? AND status = 'pending'",
        [JInt(rid), JInt(me)],
      )
    {
      Error(_) -> failed("No such request for you")
      Ok(r) -> {
        let lid = json.get_int(r, "loan_id", 0)
        case accepted {
          True -> {
            let _ = move_on("comaker_requests", rid, ["pending"], "accepted")
            move_on("loans", lid, ["pending_comakers"], "pending_staff")
          }
          False -> {
            let _ = move_on("comaker_requests", rid, ["pending"], "declined")
            move_on("loans", lid, ["pending_comakers"], "rejected")
          }
        }
      }
    }
  })
  reg_rpc("submitApplianceLoan", 3, fn(args, _) {
    let pid = a_int(args, 0, 0)
    let mos = a_int(args, 1, 12)
    let mid = json.get_int(current_member_row(), "id", 0)
    case db.first("SELECT * FROM products WHERE id = ?", [JInt(pid)]) {
      Error(_) ->
        Ok(JObj([#("ok", JBool(False)), #("error", JStr("Product not found"))]))
      Ok(pr) -> {
        use <- check(
          json.get_int(pr, "appliance_eligible", 0) == 1,
          "This product isn't sold on installments",
        )
        use <- check(mos >= 1 && mos <= 36, "Choose 1 to 36 months")
        let price = json.get_float(pr, "price", 10_000.0)
        let q = compute_loan_quote(price, mos, 10.0, "diminishing", 1.0)
        let lnum = "APP-2026-" <> crypto.random_hex(3)
        let _ =
          db.execute(
            "INSERT INTO loans (loan_number, member_id, config_id, principal, term_months, annual_rate, method, monthly_payment, total_payable, balance, purpose, product_id, delivery_status, status, created_at) VALUES (?,?,3,?,?,10.0,'diminishing',?,?,?,?,?,'pending','pending_staff',?)",
            [
              JStr(lnum),
              JInt(mid),
              JFloat(price),
              JInt(mos),
              json.get(q, "monthlyPayment"),
              json.get(q, "totalPayable"),
              json.get(q, "totalPayable"),
              json.get(pr, "name"),
              JInt(pid),
              JStr(ffi.datetime_iso()),
            ],
          )
        Ok(JObj([#("ok", JBool(True)), #("loanNumber", JStr(lnum))]))
      }
    }
  })
  reg_rpc("submitApplianceDelivery", 2, fn(args, _) {
    let lid = a_int(args, 0, 0)
    case
      db.execute(
        "UPDATE loans SET delivery_status = 'delivered' WHERE id = ? AND delivery_status IN ('pending', 'scheduled') AND status = 'active'",
        [JInt(lid)],
      )
    {
      Ok(#(1, _)) -> Ok(JObj([#("ok", JBool(True))]))
      _ -> failed("Only a disbursed appliance loan can be delivered")
    }
  })
  reg_rpc("submitStoreOrder", 3, fn(args, _) {
    let pid = a_int(args, 0, 0)
    let qty = int.max(1, a_int(args, 1, 1))
    let mode = a_str(args, 2, "savings")
    let m = current_member_row()
    let mid = json.get_int(m, "id", 0)
    case db.first("SELECT * FROM products WHERE id = ?", [JInt(pid)]) {
      Error(_) ->
        Ok(JObj([#("ok", JBool(False)), #("error", JStr("Product not found"))]))
      Ok(pr) -> {
        let stock = json.get_int(pr, "stock", 0)
        let total =
          round2(json.get_float(pr, "price", 0.0) *. int.to_float(qty))
        let sav = json.get_float(m, "regular_savings", 0.0)
        case stock < qty, sav <. total {
          True, _ ->
            Ok(JObj([#("ok", JBool(False)), #("error", JStr("Out of stock"))]))
          _, True ->
            Ok(
              JObj([
                #("ok", JBool(False)),
                #("error", JStr("Insufficient regular savings")),
              ]),
            )
          False, False -> {
            let nxt_sav = round2(sav -. total)
            let pts =
              json.get_int(m, "reward_points", 0)
              + float.truncate(total /. 100.0)
            let onum = "ORD-2026-" <> crypto.random_hex(3)
            let _ =
              db.execute("UPDATE products SET stock = stock - ? WHERE id = ?", [
                JInt(qty),
                JInt(pid),
              ])
            let _ =
              db.execute(
                "UPDATE members SET regular_savings = ?, reward_points = ? WHERE id = ?",
                [JFloat(nxt_sav), JInt(pts), JInt(mid)],
              )
            let _ =
              db.execute(
                "INSERT INTO store_orders (order_number, member_id, product_id, qty, total_amount, payment_mode, status, created_at) VALUES (?,?,?,?,?,?,'pending',?)",
                [
                  JStr(onum),
                  JInt(mid),
                  JInt(pid),
                  JInt(qty),
                  JFloat(total),
                  JStr(mode),
                  JStr(ffi.datetime_iso()),
                ],
              )
            Ok(JObj([#("ok", JBool(True)), #("orderNumber", JStr(onum))]))
          }
        }
      }
    }
  })
  reg_rpc("submitStoreOrderStatus", 2, fn(args, _) {
    move_on("store_orders", a_int(args, 0, 0), ["pending"], "fulfilled")
  })
  reg_rpc("submitMemberDecision", 2, fn(args, _) {
    move_on("members", a_int(args, 0, 0), ["pending"], case a_str(args, 1, "") {
      "approve" -> "active"
      _ -> "rejected"
    })
  })
  reg_rpc("submitStaffLoanDecision", 2, fn(args, _) {
    let lid = a_int(args, 0, 0)
    let approve = a_str(args, 1, "") == "approve"
    case
      db.first(
        "SELECT l.principal, c.board_threshold FROM loans l JOIN loan_configs c ON c.id = l.config_id WHERE l.id = ?",
        [JInt(lid)],
      )
    {
      Error(_) -> failed("Loan not found")
      Ok(l) -> {
        let large =
          json.get_float(l, "principal", 0.0)
          >=. json.get_float(l, "board_threshold", 50_000.0)
        move_on("loans", lid, ["pending_staff"], case approve, large {
          False, _ -> "rejected"
          True, True -> "pending_board"
          True, False -> "approved_for_disbursement"
        })
      }
    }
  })
  reg_rpc("submitBoardLoanDecision", 2, fn(args, _) {
    move_on(
      "loans",
      a_int(args, 0, 0),
      ["pending_board"],
      case a_str(args, 1, "") {
        "approve" -> "approved_for_disbursement"
        _ -> "rejected"
      },
    )
  })
  reg_rpc("submitDisburseLoan", 1, fn(args, _) {
    let lid = a_int(args, 0, 0)
    case db.first("SELECT * FROM loans WHERE id = ?", [JInt(lid)]) {
      Error(_) -> failed("Loan not found")
      Ok(l) ->
        case move_on("loans", lid, ["approved_for_disbursement"], "active") {
          Ok(JObj([#("ok", JBool(True)), ..])) as done -> {
            // An appliance loan pays the shop, not the member
            let _ = case json.get(l, "product_id") {
              JNull ->
                db.execute(
                  "UPDATE members SET regular_savings = ROUND(regular_savings + ?, 2) WHERE id = ?",
                  [json.get(l, "principal"), json.get(l, "member_id")],
                )
              _ -> Ok(#(0, 0))
            }
            done
          }
          refused -> refused
        }
    }
  })
  reg_rpc("submitResolution", 2, fn(args, _) {
    let title = string.trim(a_str(args, 0, ""))
    let summary = string.trim(a_str(args, 1, ""))
    let mid = json.get_int(current_member_row(), "id", 0)
    case title == "" {
      True ->
        Ok(JObj([#("ok", JBool(False)), #("error", JStr("Title required"))]))
      False -> {
        let code = "BR-2026-" <> crypto.random_hex(2)
        let _ =
          db.execute(
            "INSERT INTO resolutions (code, title, summary, proposed_by, status, created_at) VALUES (?,?,?,?,'open',?)",
            [
              JStr(code),
              JStr(title),
              JStr(summary),
              JInt(mid),
              JStr(ffi.datetime_iso()),
            ],
          )
        Ok(JObj([#("ok", JBool(True)), #("code", JStr(code))]))
      }
    }
  })
  reg_rpc("submitResolutionVote", 2, fn(args, _) {
    let rid = a_int(args, 0, 0)
    let choice = case a_str(args, 1, "yes") {
      "yes" -> "yes"
      _ -> "no"
    }
    let mid = json.get_int(current_member_row(), "id", 0)
    use <- check(
      result.is_ok(
        db.first("SELECT id FROM resolutions WHERE id = ? AND status = 'open'", [
          JInt(rid),
        ]),
      ),
      "This resolution isn't open",
    )
    let _ =
      db.execute(
        "INSERT OR REPLACE INTO resolution_votes (resolution_id, director_id, vote, created_at) VALUES (?,?,?,?)",
        [JInt(rid), JInt(mid), JStr(choice), JStr(ffi.datetime_iso())],
      )
    let yes_cnt =
      db.scalar_int(
        "SELECT COUNT(*) FROM resolution_votes WHERE resolution_id = ? AND vote = 'yes'",
        [JInt(rid)],
        0,
      )
    case yes_cnt >= 2 {
      True -> {
        let _ =
          db.execute("UPDATE resolutions SET status = 'approved' WHERE id = ?", [
            JInt(rid),
          ])
        Nil
      }
      False -> Nil
    }
    Ok(JObj([#("ok", JBool(True))]))
  })
  reg_rpc("submitPettyVoucher", 3, fn(args, _) {
    let cat = a_str(args, 0, "Operations")
    let desc = a_str(args, 1, "Expense")
    let amt = round2(a_float(args, 2, 0.0))
    let mid = json.get_int(current_member_row(), "id", 0)
    use <- check(amt >. 0.0, "Amount must be positive")
    let vno = "PCV-2026-" <> crypto.random_hex(3)
    let _ =
      db.execute(
        "INSERT INTO petty_vouchers (voucher_no, requester_id, category, description, amount, status, created_at) VALUES (?,?,?,?,?,'requested',?)",
        [
          JStr(vno),
          JInt(mid),
          JStr(cat),
          JStr(desc),
          JFloat(amt),
          JStr(ffi.datetime_iso()),
        ],
      )
    Ok(JObj([#("ok", JBool(True)), #("voucherNo", JStr(vno))]))
  })
  reg_rpc("submitVoucherStep", 2, fn(args, _) {
    let vid = a_int(args, 0, 0)
    case a_str(args, 1, "") {
      "disbursed" -> {
        let amt =
          db.scalar_float(
            "SELECT amount FROM petty_vouchers WHERE id = ?",
            [JInt(vid)],
            0.0,
          )
        let fund =
          db.scalar_float(
            "SELECT balance FROM petty_cash_fund WHERE id = 1",
            [],
            0.0,
          )
        use <- check(
          fund >=. amt,
          "Not enough petty cash. Ask for a replenishment first.",
        )
        case move_on("petty_vouchers", vid, ["requested"], "disbursed") {
          Ok(JObj([#("ok", JBool(True)), ..])) as done -> {
            let _ =
              db.execute(
                "UPDATE petty_cash_fund SET balance = ROUND(balance - ?, 2) WHERE id = 1",
                [JFloat(amt)],
              )
            done
          }
          refused -> refused
        }
      }
      "liquidated" ->
        move_on("petty_vouchers", vid, ["disbursed"], "liquidated")
      _ -> failed("Unknown step")
    }
  })
  reg_rpc("submitReplenish", 3, fn(args, _) {
    let rpid = a_int(args, 2, 0)
    case a_str(args, 1, "request") {
      "approve" ->
        case
          db.first("SELECT amount FROM petty_replenishments WHERE id = ?", [
            JInt(rpid),
          ])
        {
          Error(_) -> failed("Request not found")
          Ok(r) ->
            case
              move_on("petty_replenishments", rpid, ["pending"], "approved")
            {
              Ok(JObj([#("ok", JBool(True)), ..])) as done -> {
                let _ =
                  db.execute(
                    "UPDATE petty_cash_fund SET balance = MIN(imprest_limit, balance + ?) WHERE id = 1",
                    [json.get(r, "amount")],
                  )
                done
              }
              refused -> refused
            }
        }
      _ -> {
        let amt = round2(a_float(args, 0, 0.0))
        use <- check(amt >. 0.0, "Amount must be positive")
        let _ =
          db.execute(
            "INSERT INTO petty_replenishments (requested_by, amount, status, note, created_at) VALUES (?,?,'pending','Replenishment request',?)",
            [
              json.get(current_member_row(), "id"),
              JFloat(amt),
              JStr(ffi.datetime_iso()),
            ],
          )
        Ok(JObj([#("ok", JBool(True))]))
      }
    }
  })
  reg_rpc("employeesSaveLoanConfig", 4, fn(args, _) {
    let cid = a_int(args, 0, 1)
    let rate = a_float(args, 1, 12.0)
    let max_a = a_float(args, 2, 250_000.0)
    let max_t = a_int(args, 3, 24)
    use <- check(
      rate >=. 0.0
        && rate <=. 60.0
        && max_a >=. 5000.0
        && max_t >= 1
        && max_t <= 120,
      "Check the rate, the largest amount and the term",
    )
    let _ =
      db.execute(
        "UPDATE loan_configs SET annual_rate = ?, max_amount = ?, max_term_months = ? WHERE id = ?",
        [JFloat(rate), JFloat(max_a), JInt(max_t), JInt(cid)],
      )
    Ok(JObj([#("ok", JBool(True))]))
  })
  reg_rpc("employeesSaveRoles", 5, fn(args, _) {
    let mid = a_int(args, 0, 0)
    let is_emp = a_int(args, 1, 0)
    let is_dir = a_int(args, 2, 0)
    let erole = a_str(args, 3, "")
    let brole = a_str(args, 4, "")
    let _ =
      db.execute(
        "UPDATE members SET is_employee = ?, is_director = ?, employee_role = ?, board_role = ? WHERE id = ?",
        [JInt(is_emp), JInt(is_dir), JStr(erole), JStr(brole), JInt(mid)],
      )
    Ok(JObj([#("ok", JBool(True))]))
  })
  reg_rpc("employeesSaveProduct", 6, fn(args, _) {
    let sku = a_str(args, 0, "")
    let name = a_str(args, 1, "")
    let cat = a_str(args, 2, "Groceries")
    let price = a_float(args, 3, 100.0)
    let stock = a_int(args, 4, 10)
    let app_el = a_int(args, 5, 0)
    use <- check(
      sku != "" && name != "" && price >. 0.0 && stock >= 0,
      "Code, name, price and stock are required",
    )
    let _ =
      db.execute(
        "INSERT INTO products (sku, name, category, price, stock, appliance_eligible, active) VALUES (?,?,?,?,?,?,1) ON CONFLICT (sku) DO UPDATE SET name = excluded.name, category = excluded.category, price = excluded.price, stock = excluded.stock, appliance_eligible = excluded.appliance_eligible, active = 1",
        [
          JStr(sku),
          JStr(name),
          JStr(cat),
          JFloat(price),
          JInt(stock),
          JInt(app_el),
        ],
      )
    Ok(JObj([#("ok", JBool(True))]))
  })
  reg_rpc("submitRaffleTickets", 2, fn(args, _) {
    let rfid = a_int(args, 0, 0)
    let qty = int.clamp(a_int(args, 1, 1), min: 1, max: 50)
    let mid = json.get_int(current_member_row(), "id", 0)
    case
      db.first("SELECT * FROM raffles WHERE id = ? AND status = 'open'", [
        JInt(rfid),
      ])
    {
      Error(_) -> failed("This raffle isn't open")
      Ok(rf) -> {
        let cost =
          round2(json.get_float(rf, "ticket_price", 100.0) *. int.to_float(qty))
        use <- check(
          take_savings(mid, cost, "raffle", json.get_str(rf, "code", "")),
          "Insufficient savings",
        )
        let numbers =
          list.map(list.repeat(Nil, qty), fn(_) { new_ticket(rfid, mid) })
        Ok(
          JObj([
            #("ok", JBool(True)),
            #("ticketNo", JStr(string.join(numbers, ", "))),
          ]),
        )
      }
    }
  })
  reg_rpc("submitRaffleBulkTickets", 2, fn(args, _) {
    let rfid = a_int(args, 0, 0)
    use <- check(raffle_is_open(rfid), "This raffle isn't open")
    let members =
      db.query("SELECT id FROM members WHERE status = 'active'", [])
      |> result.unwrap([])
    list.each(members, fn(m) { new_ticket(rfid, json.get_int(m, "id", 0)) })
    Ok(JObj([#("ok", JBool(True)), #("issued", JInt(list.length(members)))]))
  })
  reg_rpc("submitRaffleDraw", 1, fn(args, _) {
    let rfid = a_int(args, 0, 0)
    use <- check(raffle_is_open(rfid), "This raffle isn't open")
    case
      db.first(
        "SELECT member_id, ticket_no FROM raffle_tickets WHERE raffle_id = ? ORDER BY RANDOM() LIMIT 1",
        [JInt(rfid)],
      )
    {
      Error(_) ->
        Ok(
          JObj([#("ok", JBool(False)), #("error", JStr("No tickets in raffle"))]),
        )
      Ok(t) -> {
        let wmid = json.get_int(t, "member_id", 1)
        let wtix = json.get_str(t, "ticket_no", "")
        let _ =
          db.execute(
            "UPDATE raffles SET status = 'drawn', winner_member_id = ?, winner_ticket = ? WHERE id = ?",
            [JInt(wmid), JStr(wtix), JInt(rfid)],
          )
        Ok(JObj([#("ok", JBool(True)), #("winnerTicket", JStr(wtix))]))
      }
    }
  })
  reg_rpc("submitNewRaffleCampaign", 3, fn(args, _) {
    let title = string.trim(a_str(args, 0, ""))
    let prize = string.trim(a_str(args, 1, ""))
    let price = a_float(args, 2, 100.0)
    case title == "" || prize == "" || price <=. 0.0 {
      True ->
        Ok(
          JObj([
            #("ok", JBool(False)),
            #("error", JStr("Title, prize and a ticket price are required")),
          ]),
        )
      False -> {
        let code = "RF-2026-" <> crypto.random_hex(2)
        let _ =
          db.execute(
            "INSERT INTO raffles (code, title, prize, ticket_price, status, created_at) VALUES (?,?,?,?,'open',?)",
            [
              JStr(code),
              JStr(title),
              JStr(prize),
              JFloat(price),
              JStr(ffi.datetime_iso()),
            ],
          )
        Ok(JObj([#("ok", JBool(True)), #("code", JStr(code))]))
      }
    }
  })
}

// ============================================================================
// 7 v1 REST & CSV Endpoints + 3 Admin Panels
// ============================================================================

fn register_endpoints(app_id: String) -> Nil {
  let empty = rpc.empty_attrs()
  let staff = RouteAttrs(..empty, abilities: ["staff"])
  app.add_endpoint(
    app_id,
    "GET",
    "/api/v1/health",
    "health",
    empty,
    [],
    fn(_, _) {
      http.response_json(
        JObj([#("ok", JBool(True)), #("app", JStr("bayanicoop"))]),
        200,
      )
    },
  )
  app.add_endpoint(
    app_id,
    "GET",
    "/api/v1/summary",
    "summary",
    empty,
    [],
    fn(_, _) {
      let mems =
        db.scalar_int(
          "SELECT COUNT(*) FROM members WHERE status = 'active'",
          [],
          0,
        )
      let cbu =
        db.scalar_float(
          "SELECT COALESCE(SUM(share_capital), 0) FROM members",
          [],
          0.0,
        )
      let sav =
        db.scalar_float(
          "SELECT COALESCE(SUM(regular_savings), 0) FROM members",
          [],
          0.0,
        )
      let loans =
        db.scalar_float(
          "SELECT COALESCE(SUM(balance), 0) FROM loans WHERE status = 'active'",
          [],
          0.0,
        )
      http.response_json(
        JObj([
          #("activeMembers", JInt(mems)),
          #("totalShareCapital", JFloat(round2(cbu))),
          #("totalSavings", JFloat(round2(sav))),
          #("activeLoanPortfolio", JFloat(round2(loans))),
        ]),
        200,
      )
    },
  )
  app.add_endpoint(
    app_id,
    "GET",
    "/api/v1/loan-configs",
    "loanConfigs",
    empty,
    [],
    fn(_, _) {
      let rows = case
        db.query("SELECT * FROM loan_configs ORDER BY id ASC", [])
      {
        Ok(rs) -> rs
        Error(_) -> []
      }
      http.response_json(JArr(rows), 200)
    },
  )
  app.add_endpoint(
    app_id,
    "GET",
    "/api/v1/loan-quote",
    "loanQuote",
    empty,
    [],
    fn(req, _) {
      let prin = case float.parse(http.query_param(req, "principal", "30000")) {
        Ok(f) -> f
        Error(_) ->
          case int.parse(http.query_param(req, "principal", "30000")) {
            Ok(i) -> int.to_float(i)
            Error(_) -> 30_000.0
          }
      }
      let term = case int.parse(http.query_param(req, "term", "12")) {
        Ok(i) -> i
        Error(_) -> 12
      }
      let method = http.query_param(req, "method", "diminishing")
      http.response_json(compute_loan_quote(prin, term, 12.0, method, 1.5), 200)
    },
  )
  app.add_endpoint(
    app_id,
    "GET",
    "/api/v1/store/products",
    "storeProducts",
    empty,
    [],
    fn(_, _) {
      let rows = case
        db.query("SELECT * FROM products WHERE active = 1 ORDER BY id ASC", [])
      {
        Ok(rs) -> rs
        Error(_) -> []
      }
      http.response_json(JArr(rows), 200)
    },
  )
  app.add_endpoint(
    app_id,
    "GET",
    "/api/v1/raffles",
    "raffles",
    empty,
    [],
    fn(_, _) {
      let rows = case db.query("SELECT * FROM raffles ORDER BY id DESC", []) {
        Ok(rs) -> rs
        Error(_) -> []
      }
      http.response_json(JArr(rows), 200)
    },
  )
  app.add_endpoint(
    app_id,
    "GET",
    "/export/ledger.csv",
    "exportLedger",
    staff,
    [],
    fn(_, _) {
      let rows = case
        db.query(
          "SELECT t.id, m.member_code, m.name AS member_name, t.account_type, t.kind, t.amount, t.balance_after, t.reference, t.created_at FROM savings_txns t JOIN members m ON m.id = t.member_id ORDER BY t.id ASC",
          [],
        )
      {
        Ok(rs) -> rs
        Error(_) -> []
      }
      let csv =
        [
          validation.csv_row([
            "txn_id",
            "member_code",
            "member_name",
            "account_type",
            "kind",
            "amount",
            "balance_after",
            "reference",
            "created_at",
          ]),
          ..list.map(rows, fn(r) {
            validation.csv_row([
              int.to_string(json.get_int(r, "id", 0)),
              json.get_str(r, "member_code", ""),
              json.get_str(r, "member_name", ""),
              json.get_str(r, "account_type", ""),
              json.get_str(r, "kind", ""),
              ffi.float_format2(json.get_float(r, "amount", 0.0)),
              ffi.float_format2(json.get_float(r, "balance_after", 0.0)),
              json.get_str(r, "reference", ""),
              json.get_str(r, "created_at", ""),
            ])
          })
        ]
        |> string.join("\r\n")
      http.response_text(csv, 200)
      |> http.set_header("Content-Type", "text/csv; charset=utf-8")
      |> http.set_header(
        "Content-Disposition",
        "attachment; filename=\"bayanicoop-ledger.csv\"",
      )
    },
  )
}

fn register_admin(app_id: String) -> Nil {
  admin.reset()
  app.enable_admin(app_id, "BayaniCoop Admin")
  // The board runs the console
  permissions.define_role("board", ["admin.access"])
  permissions.configure_role_resolver(fn(u) {
    case is_board(u) {
      True -> ["board"]
      False -> []
    }
  })
  admin.use_accounts(
    admin.Accounts(
      attempt: check_password,
      admins: fn() {
        db.query(
          "SELECT * FROM members WHERE is_director = 1 AND status = 'active' ORDER BY id",
          [],
        )
        |> result.unwrap([])
        |> list.map(auth.strip_password)
      },
      sign_in: fn(m) {
        let _ = become(m)
        Nil
      },
    ),
  )
  admin.group("BayaniCoop", "🏦", 1, "Member equity, loan portfolio & Coop Mart")
  admin.register(
    AdminPanel(
      id: "coop_members",
      group: "BayaniCoop",
      panel_type: "table",
      title: "Members & Equity",
      description: "Cooperative members and share capital",
      order: 1,
      columns: [
        "id",
        "member_code",
        "name",
        "status",
        "share_capital",
        "regular_savings",
      ],
      permission: "",
      danger: False,
      confirm: "",
      handler: fn(_, _) {
        let rows = case
          db.query(
            "SELECT id, member_code, name, status, share_capital, regular_savings FROM members ORDER BY id ASC",
            [],
          )
        {
          Ok(rs) -> rs
          Error(_) -> []
        }
        Ok(JObj([#("rows", JArr(rows))]))
      },
    ),
  )
  admin.register(
    AdminPanel(
      id: "coop_loans",
      group: "BayaniCoop",
      panel_type: "table",
      title: "Loan Portfolio",
      description: "Active and pending member loans",
      order: 2,
      columns: ["id", "loan_number", "principal", "balance", "status"],
      permission: "",
      danger: False,
      confirm: "",
      handler: fn(_, _) {
        let rows = case
          db.query(
            "SELECT id, loan_number, principal, balance, status FROM loans ORDER BY id DESC",
            [],
          )
        {
          Ok(rs) -> rs
          Error(_) -> []
        }
        Ok(JObj([#("rows", JArr(rows))]))
      },
    ),
  )
  admin.register(
    AdminPanel(
      id: "coop_products",
      group: "BayaniCoop",
      panel_type: "table",
      title: "Coop Mart Catalog",
      description: "Groceries & appliance inventory",
      order: 3,
      columns: ["id", "sku", "name", "category", "price", "stock"],
      permission: "",
      danger: False,
      confirm: "",
      handler: fn(_, _) {
        let rows = case
          db.query(
            "SELECT id, sku, name, category, price, stock FROM products ORDER BY id ASC",
            [],
          )
        {
          Ok(rs) -> rs
          Error(_) -> []
        }
        Ok(JObj([#("rows", JArr(rows))]))
      },
    ),
  )
}
