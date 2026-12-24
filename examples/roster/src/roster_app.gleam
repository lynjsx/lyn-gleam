//// Self-Contained ShiftGrid Roster Backend (`examples/roster/src/roster_app.gleam`).
//// Zero demo logic in `src/lyn/` — it runs because lyn.json names it as `bootstrap`.

import gleam/float
import gleam/int
import gleam/list
import gleam/order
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
import lyn/rpc.{type ParamSpec, type RouteAttrs, ParamSpec, RouteAttrs, RpcSpec}
import lyn/ssr
import lyn/validation

const files_dir_key = "roster:files_dir"

pub fn boot(app_id: String, project_dir: String) -> Nil {
  let data_dir = env.data_dir(project_dir)
  let _ = ffi.mkdir_p(data_dir)
  let files_dir = files_dir_of(project_dir)
  let _ = ffi.mkdir_p(files_dir <> "/exports")
  ffi.kv_put(files_dir_key, files_dir)

  let assert Ok(_) = db.connect("sqlite:" <> data_dir <> "/roster.sqlite")
    as "The database can't be opened"
  batteries.queue_ensure_tables()
  ensure_schema()
  seed_if_empty()

  configure_auth_live_queue_schedule()
  register_ssr_helpers()
  register_rpcs()
  register_endpoints(app_id)
  register_admin(app_id)
}

/// What people upload and export goes to `storage` in the project; with `LYN_DATA_DIR` it is
/// in that folder, with the database.
fn files_dir_of(project_dir: String) -> String {
  case string.trim(env.get("LYN_DATA_DIR", "")) {
    "" -> project_dir <> "/storage"
    _ -> env.data_dir(project_dir)
  }
}

fn files_dir() -> String {
  case ffi.kv_get(files_dir_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> "/tmp/lyn-gleam-roster-data"
  }
}

fn ensure_schema() -> Nil {
  let stmts = [
    "CREATE TABLE IF NOT EXISTS departments (id INTEGER PRIMARY KEY AUTOINCREMENT, code TEXT NOT NULL UNIQUE, name TEXT NOT NULL, color TEXT NOT NULL, min_daily_staff INTEGER NOT NULL DEFAULT 2, weekly_budget REAL NOT NULL DEFAULT 6000.0)",
    "CREATE TABLE IF NOT EXISTS employees (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, email TEXT NOT NULL UNIQUE, password_hash TEXT NOT NULL, role TEXT NOT NULL DEFAULT 'staff', title TEXT NOT NULL, department_id INTEGER NOT NULL, hourly_rate REAL NOT NULL DEFAULT 32.0, max_hours_week REAL NOT NULL DEFAULT 40.0, skills TEXT NOT NULL DEFAULT '', active INTEGER NOT NULL DEFAULT 1)",
    "CREATE TABLE IF NOT EXISTS shifts (id INTEGER PRIMARY KEY AUTOINCREMENT, work_date TEXT NOT NULL, start_time TEXT NOT NULL, end_time TEXT NOT NULL, break_mins INTEGER NOT NULL DEFAULT 30, department_id INTEGER NOT NULL, employee_id INTEGER, role_label TEXT NOT NULL DEFAULT 'General', status TEXT NOT NULL DEFAULT 'draft', notes TEXT NOT NULL DEFAULT '')",
    "CREATE TABLE IF NOT EXISTS time_off (id INTEGER PRIMARY KEY AUTOINCREMENT, employee_id INTEGER NOT NULL, start_date TEXT NOT NULL, end_date TEXT NOT NULL, kind TEXT NOT NULL DEFAULT 'pto', status TEXT NOT NULL DEFAULT 'pending', reason TEXT NOT NULL DEFAULT '', reviewed_by INTEGER, created_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS swap_requests (id INTEGER PRIMARY KEY AUTOINCREMENT, shift_id INTEGER NOT NULL, requester_id INTEGER NOT NULL, target_employee_id INTEGER, status TEXT NOT NULL DEFAULT 'pending', reason TEXT NOT NULL DEFAULT '', reviewed_by INTEGER, created_at TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS audit_logs (id INTEGER PRIMARY KEY AUTOINCREMENT, actor_name TEXT NOT NULL, action TEXT NOT NULL, summary TEXT NOT NULL, created_at TEXT NOT NULL)",
  ]
  list.each(stmts, fn(sql) {
    let _ = db.execute(sql, [])
    Nil
  })
}

fn monday_of_week(date_opt: String) -> String {
  let d = case string.trim(date_opt) == "" {
    True -> ffi.date_iso()
    False -> string.trim(date_opt)
  }
  let dow = ffi.day_of_week(d)
  // day_of_week: 1=Mon .. 7=Sun
  let delta = 1 - dow
  ffi.date_add_days_from(d, delta)
}

fn seed_if_empty() -> Nil {
  let cnt = db.scalar_int("SELECT COUNT(*) FROM departments", [], 0)
  case cnt > 0 {
    True -> Nil
    False -> {
      let depts = [
        #("ER", "Emergency Care", "#ef4444", 3, 9500.0),
        #("ICU", "Intensive Care", "#4f46e5", 2, 8200.0),
        #("OPS", "Hospital Ops", "#0ea5e9", 2, 5400.0),
        #("PHM", "Pharmacy", "#10b981", 2, 6200.0),
      ]
      list.each(depts, fn(d) {
        let _ =
          db.execute(
            "INSERT INTO departments (code, name, color, min_daily_staff, weekly_budget) VALUES (?, ?, ?, ?, ?)",
            [JStr(d.0), JStr(d.1), JStr(d.2), JInt(d.3), JFloat(d.4)],
          )
        Nil
      })

      let pw = crypto.hash_password("demo1234")
      let emps = [
        #(
          "Elena Vance",
          "elena@shiftgrid.io",
          "admin",
          "Nursing Director",
          1,
          58.0,
          40.0,
          "RN,Trauma,ACLS",
        ),
        #(
          "Marcus Chen",
          "marcus@shiftgrid.io",
          "manager",
          "ICU Charge RN",
          2,
          52.0,
          40.0,
          "RN,CCRN,Vent",
        ),
        #(
          "Sofia Morales",
          "sofia@shiftgrid.io",
          "staff",
          "ER Triage RN",
          1,
          44.0,
          36.0,
          "RN,Triage,PALS",
        ),
        #(
          "Liam O'Connor",
          "liam@shiftgrid.io",
          "staff",
          "ER Staff RN",
          1,
          41.0,
          40.0,
          "RN,ACLS",
        ),
        #(
          "Priya Nair",
          "priya@shiftgrid.io",
          "staff",
          "ER Paramedic",
          1,
          35.0,
          40.0,
          "EMT-P,Trauma",
        ),
        #(
          "Noah Takahashi",
          "noah@shiftgrid.io",
          "staff",
          "ICU Senior RN",
          2,
          46.0,
          36.0,
          "RN,CCRN",
        ),
        #(
          "Chloe Dubois",
          "chloe@shiftgrid.io",
          "staff",
          "ICU Respiratory Tech",
          2,
          38.0,
          40.0,
          "RRT,Vent",
        ),
        #(
          "Omar Haddad",
          "omar@shiftgrid.io",
          "staff",
          "ICU Night RN",
          2,
          47.0,
          36.0,
          "RN,Night,ACLS",
        ),
        #(
          "Hannah Brooks",
          "hannah@shiftgrid.io",
          "manager",
          "Ops Supervisor",
          3,
          42.0,
          40.0,
          "Dispatch,Safety",
        ),
        #(
          "Mateo Silva",
          "mateo@shiftgrid.io",
          "staff",
          "Patient Transport",
          3,
          28.0,
          40.0,
          "BLS,Transport",
        ),
        #(
          "Aisha Mensah",
          "aisha@shiftgrid.io",
          "staff",
          "Lead Pharmacist",
          4,
          56.0,
          40.0,
          "PharmD,Oncology",
        ),
        #(
          "David Park",
          "david@shiftgrid.io",
          "staff",
          "Pharmacy Tech",
          4,
          31.0,
          40.0,
          "CPhT,Compounding",
        ),
      ]
      list.each(emps, fn(e) {
        let _ =
          db.execute(
            "INSERT INTO employees (name, email, password_hash, role, title, department_id, hourly_rate, max_hours_week, skills, active) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1)",
            [
              JStr(e.0),
              JStr(e.1),
              JStr(pw),
              JStr(e.2),
              JStr(e.3),
              JInt(e.4),
              JFloat(e.5),
              JFloat(e.6),
              JStr(e.7),
            ],
          )
        Nil
      })

      let mon = monday_of_week("")
      let now_iso = ffi.datetime_iso()

      // Seed 46 realistic shifts across current week (Mon..Sun) including open, draft, published, night
      let seed_shifts = [
        // Mon (day 0)
        #(0, "07:00", "15:00", 30, 1, 1, "Charge ER", "published"),
        #(0, "07:00", "15:00", 30, 1, 3, "ER Triage", "published"),
        #(0, "15:00", "23:00", 30, 1, 4, "ER Evening", "published"),
        #(0, "07:00", "19:00", 30, 2, 2, "ICU Charge", "published"),
        #(0, "07:00", "19:00", 30, 2, 6, "ICU Day RN", "published"),
        #(0, "08:00", "16:00", 30, 3, 9, "Ops Lead", "published"),
        #(0, "08:00", "16:00", 30, 4, 11, "Clinical Pharm", "published"),
        // Tue (day 1)
        #(1, "07:00", "15:00", 30, 1, 3, "ER Triage", "published"),
        #(1, "07:00", "15:00", 30, 1, 5, "Trauma Support", "published"),
        #(1, "15:00", "23:00", 30, 1, 4, "ER Evening", "published"),
        #(1, "07:00", "19:00", 30, 2, 6, "ICU Day RN", "published"),
        #(1, "19:00", "07:00", 30, 2, 8, "ICU Night RN", "published"),
        #(1, "08:00", "16:00", 30, 3, 10, "Transport", "published"),
        #(1, "08:00", "16:00", 30, 4, 12, "Dispensary", "published"),
        // Wed (day 2)
        #(2, "07:00", "15:00", 30, 1, 1, "Charge ER", "published"),
        #(2, "07:00", "15:00", 30, 1, 5, "Trauma Support", "published"),
        #(2, "15:00", "23:00", 30, 1, 0, "ER Evening Cover", "published"),
        #(2, "07:00", "19:00", 30, 2, 2, "ICU Charge", "published"),
        #(2, "07:00", "15:00", 30, 2, 7, "Resp Care", "published"),
        #(2, "08:00", "16:00", 30, 3, 9, "Ops Lead", "published"),
        #(2, "08:00", "16:00", 30, 4, 11, "Clinical Pharm", "published"),
        // Thu (day 3)
        #(3, "07:00", "15:00", 30, 1, 3, "ER Triage", "published"),
        #(3, "15:00", "23:00", 30, 1, 4, "ER Evening", "draft"),
        #(3, "07:00", "19:00", 30, 2, 6, "ICU Day RN", "published"),
        #(3, "19:00", "07:00", 30, 2, 8, "ICU Night RN", "draft"),
        #(3, "08:00", "16:00", 30, 3, 10, "Transport", "published"),
        #(3, "08:00", "16:00", 30, 4, 12, "Dispensary", "published"),
        #(3, "14:00", "22:00", 30, 4, 0, "Evening Pharm", "draft"),
        // Fri (day 4)
        #(4, "07:00", "15:00", 30, 1, 1, "Charge ER", "published"),
        #(4, "07:00", "15:00", 30, 1, 5, "Trauma Support", "draft"),
        #(4, "15:00", "23:00", 30, 1, 0, "ER Weekend Eve", "draft"),
        #(4, "07:00", "19:00", 30, 2, 2, "ICU Charge", "published"),
        #(4, "07:00", "15:00", 30, 2, 7, "Resp Care", "draft"),
        #(4, "08:00", "16:00", 30, 3, 9, "Ops Lead", "published"),
        #(4, "08:00", "16:00", 30, 4, 11, "Clinical Pharm", "published"),
        // Sat (day 5)
        #(5, "07:00", "15:00", 30, 1, 3, "ER Triage", "draft"),
        #(5, "15:00", "23:00", 30, 1, 4, "ER Evening", "draft"),
        #(5, "07:00", "19:00", 30, 2, 0, "ICU Weekend RN", "draft"),
        #(5, "19:00", "07:00", 30, 2, 8, "ICU Night RN", "draft"),
        #(5, "08:00", "16:00", 30, 3, 10, "Transport", "draft"),
        #(5, "09:00", "17:00", 30, 4, 12, "Weekend Pharm", "draft"),
        // Sun (day 6)
        #(6, "07:00", "15:00", 30, 1, 5, "Trauma Support", "draft"),
        #(6, "15:00", "23:00", 30, 1, 0, "ER Night Relief", "draft"),
        #(6, "07:00", "19:00", 30, 2, 7, "Resp Care", "draft"),
        #(6, "08:00", "16:00", 30, 3, 0, "Ops Weekend", "draft"),
        #(6, "09:00", "17:00", 30, 4, 11, "Clinical Pharm", "draft"),
      ]
      list.each(seed_shifts, fn(s) {
        let dt = ffi.date_add_days_from(mon, s.0)
        let ev = case s.5 > 0 {
          True -> JInt(s.5)
          False -> JNull
        }
        let _ =
          db.execute(
            "INSERT INTO shifts (work_date, start_time, end_time, break_mins, department_id, employee_id, role_label, status, notes) VALUES (?, ?, ?, ?, ?, ?, ?, ?, '')",
            [
              JStr(dt),
              JStr(s.1),
              JStr(s.2),
              JInt(s.3),
              JInt(s.4),
              ev,
              JStr(s.6),
              JStr(s.7),
            ],
          )
        Nil
      })

      // Seed time-off (1 approved PTO, 1 pending PTO) & 1 pending swap
      let _ =
        db.execute(
          "INSERT INTO time_off (employee_id, start_date, end_date, kind, status, reason, reviewed_by, created_at) VALUES (4, ?, ?, 'pto', 'approved', 'Family trip', 1, ?)",
          [
            JStr(ffi.date_add_days_from(mon, 2)),
            JStr(ffi.date_add_days_from(mon, 2)),
            JStr(now_iso),
          ],
        )
      let _ =
        db.execute(
          "INSERT INTO time_off (employee_id, start_date, end_date, kind, status, reason, reviewed_by, created_at) VALUES (7, ?, ?, 'pto', 'pending', 'Conference workshop', NULL, ?)",
          [
            JStr(ffi.date_add_days_from(mon, 8)),
            JStr(ffi.date_add_days_from(mon, 9)),
            JStr(now_iso),
          ],
        )
      let _ =
        db.execute(
          "INSERT INTO swap_requests (shift_id, requester_id, target_employee_id, status, reason, reviewed_by, created_at) VALUES (2, 3, 4, 'pending', 'Dental appointment in the morning', NULL, ?)",
          [JStr(now_iso)],
        )
      log_audit(
        "Elena Vance",
        "seed.initialized",
        "Seeded 4 departments, 12 staff, and 46 weekly shifts",
      )
    }
  }
}

fn log_audit(actor: String, action: String, summary: String) -> Nil {
  let _ =
    db.execute(
      "INSERT INTO audit_logs (actor_name, action, summary, created_at) VALUES (?, ?, ?, ?)",
      [JStr(actor), JStr(action), JStr(summary), JStr(ffi.datetime_iso())],
    )
  Nil
}

fn current_persona() -> JVal {
  case auth.session_get_int("roster_signed_out", 0) == 1 {
    True -> JNull
    False -> {
      let eid = auth.session_get_int("roster_eid", 0)
      let row = case eid > 0 {
        True ->
          db.first("SELECT * FROM employees WHERE id = ? LIMIT 1", [
            JInt(eid),
          ])
        False -> Error("none")
      }
      case row {
        Ok(u) -> auth.strip_password(u)
        Error(_) ->
          case
            db.first(
              "SELECT * FROM employees WHERE role = 'admin' ORDER BY id ASC LIMIT 1",
              [],
            )
          {
            Ok(u) -> auth.strip_password(u)
            Error(_) -> JNull
          }
      }
    }
  }
}

fn is_manager(u: JVal) -> Bool {
  let r = string.lowercase(json.get_str(u, "role", ""))
  r == "admin" || r == "manager"
}

fn configure_auth_live_queue_schedule() -> Nil {
  auth.set_login_redirect("/login")
  auth.configure_resolver(current_persona)
  auth.define_gate("manage_roster", fn(u, _) { is_manager(u) })

  let allow_all = fn(_u: JVal, _p: List(#(String, String))) { True }
  batteries.live_channel("roster", allow_all)
  batteries.live_channel("approvals", allow_all)
  batteries.live_channel("job:{id}", fn(u, params) {
    let jid = case list.key_find(params, "id") {
      Ok(s) ->
        case int.parse(s) {
          Ok(i) -> i
          Error(_) -> 0
        }
      Error(_) -> 0
    }
    batteries.queue_is_owner(jid, u)
  })

  batteries.queue_register("auto_schedule_week", job_auto_schedule)
  batteries.queue_register("export_payroll_csv", job_export_payroll)

  batteries.schedule_reset()
  batteries.schedule_call(
    "weekly-roster-audit",
    "0 6 * * 1",
    "Weekly schedule compliance audit",
    fn() {
      log_audit(
        "Cron Scheduler",
        "cron.weekly_audit",
        "Scheduled Monday roster compliance check",
      )
    },
  )
}

fn parse_hm_mins(hm: String) -> Int {
  case string.split(hm, ":") {
    [h_s, m_s, ..] -> {
      let h = case int.parse(h_s) {
        Ok(i) -> i
        Error(_) -> 0
      }
      let m = case int.parse(m_s) {
        Ok(i) -> i
        Error(_) -> 0
      }
      h * 60 + m
    }
    _ -> 0
  }
}

fn shift_paid_hours(start_t: String, end_t: String, break_mins: Int) -> Float {
  let s = parse_hm_mins(start_t)
  let e0 = parse_hm_mins(end_t)
  let e = case e0 <= s {
    True -> e0 + 1440
    False -> e0
  }
  let net = int.max(0, e - s - break_mins)
  int.to_float(net) /. 60.0
}

fn round1(f: Float) -> Float {
  int.to_float(float.round(f *. 10.0)) /. 10.0
}

fn is_night_shift(start_t: String, end_t: String) -> Bool {
  parse_hm_mins(end_t) <= parse_hm_mins(start_t)
  || parse_hm_mins(start_t) >= 1140
}

fn week_days(mon: String) -> List(JVal) {
  let today = ffi.date_iso()
  let dows = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
  list.index_map(dows, fn(dow, idx) {
    let dt = ffi.date_add_days_from(mon, idx)
    let label = string.slice(dt, 5, 5)
    let holiday = case label {
      "01-01" -> "New Year"
      "07-04" -> "Independence Day"
      "12-25" -> "Christmas"
      _ -> ""
    }
    JObj([
      #("date", JStr(dt)),
      #("dow", JStr(dow)),
      #("label", JStr(label)),
      #("isToday", JBool(dt == today)),
      #("isWeekend", JBool(idx >= 5)),
      #("holiday", JStr(holiday)),
    ])
  })
}

fn forecast_for_week(mon: String) -> JVal {
  let sun = ffi.date_add_days_from(mon, 6)
  let depts = case db.query("SELECT * FROM departments ORDER BY id ASC", []) {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let emps = case db.query("SELECT * FROM employees WHERE active = 1", []) {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let shifts = case
    db.query("SELECT * FROM shifts WHERE work_date >= ? AND work_date <= ?", [
      JStr(mon),
      JStr(sun),
    ])
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let total_budget =
    list.fold(depts, 0.0, fn(acc, d) {
      acc +. json.get_float(d, "weekly_budget", 0.0)
    })
  let target_per_day =
    list.fold(depts, 0, fn(acc, d) {
      acc + json.get_int(d, "min_daily_staff", 2)
    })

  let #(total_hrs, proj_cost, ot_hrs, ot_emps) =
    list.fold(emps, #(0.0, 0.0, 0.0, 0), fn(acc, emp) {
      let eid = json.get_int(emp, "id", 0)
      let rate = json.get_float(emp, "hourly_rate", 32.0)
      let cap = json.get_float(emp, "max_hours_week", 40.0)
      let e_hrs =
        list.fold(shifts, 0.0, fn(h, sh) {
          case json.get_int(sh, "employee_id", 0) == eid {
            True ->
              h
              +. shift_paid_hours(
                json.get_str(sh, "start_time", "07:00"),
                json.get_str(sh, "end_time", "15:00"),
                json.get_int(sh, "break_mins", 30),
              )
            False -> h
          }
        })
      let ot = case e_hrs >. cap {
        True -> e_hrs -. cap
        False -> 0.0
      }
      let reg = e_hrs -. ot
      let cost = reg *. rate +. ot *. rate *. 1.5
      let ot_cnt = case ot >. 0.0 {
        True -> acc.3 + 1
        False -> acc.3
      }
      #(acc.0 +. e_hrs, acc.1 +. cost, acc.2 +. ot, ot_cnt)
    })

  let open_cnt =
    list.count(shifts, fn(sh) { json.get(sh, "employee_id") == JNull })
  let pub_cnt =
    list.count(shifts, fn(sh) { json.get_str(sh, "status", "") == "published" })
  let draft_cnt =
    list.count(shifts, fn(sh) { json.get_str(sh, "status", "") == "draft" })
  let pct = case total_budget >. 0.0 {
    True -> float.round({ proj_cost /. total_budget } *. 100.0)
    False -> 0
  }

  let daily =
    list.map(week_days(mon), fn(d) {
      let dt = json.get_str(d, "date", "")
      let assigned =
        list.count(shifts, fn(sh) {
          json.get_str(sh, "work_date", "") == dt
          && json.get(sh, "employee_id") != JNull
        })
      let open_d =
        list.count(shifts, fn(sh) {
          json.get_str(sh, "work_date", "") == dt
          && json.get(sh, "employee_id") == JNull
        })
      JObj([
        #("date", JStr(dt)),
        #("dow", JStr(json.get_str(d, "dow", ""))),
        #("assigned", JInt(assigned)),
        #("open", JInt(open_d)),
        #("target", JInt(target_per_day)),
      ])
    })
  let understaffed =
    list.count(daily, fn(d) {
      json.get_int(d, "assigned", 0) < json.get_int(d, "target", 1)
    })

  JObj([
    #("totalBudget", JFloat(round1(total_budget))),
    #("projectedCost", JFloat(round1(proj_cost))),
    #("budgetPct", JInt(pct)),
    #("totalHours", JFloat(round1(total_hrs))),
    #("overtimeHours", JFloat(round1(ot_hrs))),
    #("overtimeEmployees", JInt(ot_emps)),
    #("openCount", JInt(open_cnt)),
    #("publishedCount", JInt(pub_cnt)),
    #("draftCount", JInt(draft_cnt)),
    #("understaffedDays", JInt(understaffed)),
    #("daily", JArr(daily)),
  ])
}

fn list_week_roster_jval(week_opt: String) -> JVal {
  let mon = monday_of_week(week_opt)
  let sun = ffi.date_add_days_from(mon, 6)
  let prev_w = ffi.date_add_days_from(mon, -7)
  let next_w = ffi.date_add_days_from(mon, 7)
  let depts = case db.query("SELECT * FROM departments ORDER BY id ASC", []) {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let raw_shifts = case
    db.query(
      "SELECT s.*, d.code AS dept_code, d.color AS dept_color FROM shifts s JOIN departments d ON d.id = s.department_id WHERE s.work_date >= ? AND s.work_date <= ? ORDER BY s.work_date ASC, s.start_time ASC",
      [JStr(mon), JStr(sun)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let shifts =
    list.map(raw_shifts, fn(sh) {
      let st = json.get_str(sh, "start_time", "07:00")
      let et = json.get_str(sh, "end_time", "15:00")
      let bm = json.get_int(sh, "break_mins", 30)
      let hrs = round1(shift_paid_hours(st, et, bm))
      case sh {
        JObj(ps) ->
          JObj(
            ps
            |> list.key_set("paid_hours", JFloat(hrs))
            |> list.key_set("is_night", JBool(is_night_shift(st, et))),
          )
        other -> other
      }
    })
  let raw_emps = case
    db.query(
      "SELECT e.id, e.name, e.email, e.role, e.title, e.department_id, e.hourly_rate, e.max_hours_week, e.skills, e.active, d.code AS dept_code, d.color AS dept_color FROM employees e JOIN departments d ON d.id = e.department_id WHERE e.active = 1 ORDER BY d.id ASC, e.name ASC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let emps =
    list.map(raw_emps, fn(emp) {
      let eid = json.get_int(emp, "id", 0)
      let cap = json.get_float(emp, "max_hours_week", 40.0)
      let hrs =
        list.fold(shifts, 0.0, fn(a, sh) {
          case json.get_int(sh, "employee_id", 0) == eid {
            True -> a +. json.get_float(sh, "paid_hours", 0.0)
            False -> a
          }
        })
      let util = case cap >. 0.0 {
        True -> float.round({ hrs /. cap } *. 100.0)
        False -> 0
      }
      case emp {
        JObj(ps) ->
          JObj(
            ps
            |> list.key_set("week_hours", JFloat(round1(hrs)))
            |> list.key_set("util_pct", JInt(util))
            |> list.key_set("is_overtime", JBool(hrs >. cap)),
          )
        other -> other
      }
    })
  let pto = case
    db.query(
      "SELECT * FROM time_off WHERE status = 'approved' AND end_date >= ? AND start_date <= ?",
      [JStr(mon), JStr(sun)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  JObj([
    #("week", JStr(mon)),
    #("weekLabel", JStr(mon <> " — " <> sun)),
    #("prevWeek", JStr(prev_w)),
    #("nextWeek", JStr(next_w)),
    #("days", JArr(week_days(mon))),
    #("departments", JArr(depts)),
    #("employees", JArr(emps)),
    #("shifts", JArr(shifts)),
    #("timeOff", JArr(pto)),
    #("forecast", forecast_for_week(mon)),
    #("isManager", JBool(is_manager(current_persona()))),
  ])
}

fn check_compliance(
  emp_id: Int,
  work_date: String,
  start_t: String,
  end_t: String,
  break_mins: Int,
  exclude_id: Int,
) -> JVal {
  let blockers0 = []
  let warnings0 = []
  let pto_cnt =
    db.scalar_int(
      "SELECT COUNT(*) FROM time_off WHERE employee_id = ? AND status = 'approved' AND start_date <= ? AND end_date >= ?",
      [JInt(emp_id), JStr(work_date), JStr(work_date)],
      0,
    )
  let blockers1 = case pto_cnt > 0 {
    True -> ["Employee has approved PTO on " <> work_date, ..blockers0]
    False -> blockers0
  }
  let same_day = case
    db.query(
      "SELECT id, start_time, end_time FROM shifts WHERE employee_id = ? AND work_date = ? AND id <> ?",
      [JInt(emp_id), JStr(work_date), JInt(exclude_id)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let s1 = parse_hm_mins(start_t)
  let e1 = case parse_hm_mins(end_t) <= s1 {
    True -> parse_hm_mins(end_t) + 1440
    False -> parse_hm_mins(end_t)
  }
  let has_overlap =
    list.any(same_day, fn(sh) {
      let s2 = parse_hm_mins(json.get_str(sh, "start_time", "00:00"))
      let e20 = parse_hm_mins(json.get_str(sh, "end_time", "00:00"))
      let e2 = case e20 <= s2 {
        True -> e20 + 1440
        False -> e20
      }
      s1 < e2 && s2 < e1
    })
  let blockers2 = case has_overlap {
    True -> ["Overlapping shift already assigned on " <> work_date, ..blockers1]
    False -> blockers1
  }

  let mon = monday_of_week(work_date)
  let sun = ffi.date_add_days_from(mon, 6)
  let week_shifts = case
    db.query(
      "SELECT start_time, end_time, break_mins FROM shifts WHERE employee_id = ? AND work_date >= ? AND work_date <= ? AND id <> ?",
      [JInt(emp_id), JStr(mon), JStr(sun), JInt(exclude_id)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let cur_hrs =
    list.fold(week_shifts, 0.0, fn(a, sh) {
      a
      +. shift_paid_hours(
        json.get_str(sh, "start_time", "07:00"),
        json.get_str(sh, "end_time", "15:00"),
        json.get_int(sh, "break_mins", 30),
      )
    })
  let new_hrs = shift_paid_hours(start_t, end_t, break_mins)
  let proj = round1(cur_hrs +. new_hrs)
  let cap =
    db.scalar_float(
      "SELECT max_hours_week FROM employees WHERE id = ?",
      [JInt(emp_id)],
      40.0,
    )
  let ot = case proj >. cap {
    True -> round1(proj -. cap)
    False -> 0.0
  }
  let warnings1 = case ot >. 0.0 {
    True -> [
      "Exceeds weekly cap ("
        <> float.to_string(proj)
        <> "h / "
        <> float.to_string(cap)
        <> "h)",
      ..warnings0
    ]
    False -> warnings0
  }
  JObj([
    #("ok", JBool(blockers2 == [])),
    #("blockers", JArr(list.map(list.reverse(blockers2), JStr))),
    #("warnings", JArr(list.map(list.reverse(warnings1), JStr))),
    #("projectedHours", JFloat(proj)),
    #("overtimeHours", JFloat(ot)),
  ])
}

fn pending_approvals_count() -> Int {
  let a =
    db.scalar_int(
      "SELECT COUNT(*) FROM swap_requests WHERE status = 'pending'",
      [],
      0,
    )
  let b =
    db.scalar_int(
      "SELECT COUNT(*) FROM time_off WHERE status = 'pending'",
      [],
      0,
    )
  a + b
}

fn list_requests_jval() -> JVal {
  let u = current_persona()
  let eid = json.get_int(u, "id", 1)
  let swaps = case
    db.query(
      "SELECT sr.*, s.work_date, s.start_time, s.end_time, d.code AS dept_code, req.name AS requester_name, COALESCE(tgt.name, 'Any Qualified') AS target_name FROM swap_requests sr JOIN shifts s ON s.id = sr.shift_id JOIN departments d ON d.id = s.department_id JOIN employees req ON req.id = sr.requester_id LEFT JOIN employees tgt ON tgt.id = sr.target_employee_id ORDER BY sr.id DESC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let pto = case
    db.query(
      "SELECT t.*, e.name AS employee_name, d.code AS dept_code FROM time_off t JOIN employees e ON e.id = t.employee_id JOIN departments d ON d.id = e.department_id ORDER BY t.id DESC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let my_shifts = case
    db.query(
      "SELECT s.id, s.work_date, s.start_time, s.end_time, d.code AS dept_code FROM shifts s JOIN departments d ON d.id = s.department_id WHERE s.employee_id = ? ORDER BY s.work_date ASC LIMIT 20",
      [JInt(eid)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let emps = case
    db.query(
      "SELECT id, name FROM employees WHERE active = 1 ORDER BY name ASC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  JObj([
    #("swaps", JArr(swaps)),
    #("timeOff", JArr(pto)),
    #("myShifts", JArr(my_shifts)),
    #("employees", JArr(emps)),
    #("pendingCount", JInt(pending_approvals_count())),
    #("isManager", JBool(is_manager(u))),
  ])
}

fn list_staff_jval() -> JVal {
  let depts = case
    db.query(
      "SELECT d.*, (SELECT COUNT(*) FROM employees e WHERE e.department_id = d.id AND e.active = 1) AS staff_count FROM departments d ORDER BY d.id ASC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let emps = case
    db.query(
      "SELECT e.id, e.name, e.email, e.role, e.title, e.department_id, e.hourly_rate, e.max_hours_week, e.skills, e.active, d.code AS dept_code FROM employees e JOIN departments d ON d.id = e.department_id ORDER BY e.active DESC, d.id ASC, e.name ASC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  JObj([
    #("departments", JArr(depts)),
    #("employees", JArr(emps)),
    #("isManager", JBool(is_manager(current_persona()))),
  ])
}

fn get_analytics_jval(week_opt: String) -> JVal {
  let mon = monday_of_week(week_opt)
  let sun = ffi.date_add_days_from(mon, 6)
  let depts = case db.query("SELECT * FROM departments ORDER BY id ASC", []) {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let shifts = case
    db.query(
      "SELECT s.*, COALESCE(e.hourly_rate, 35.0) AS rate FROM shifts s LEFT JOIN employees e ON e.id = s.employee_id WHERE s.work_date >= ? AND s.work_date <= ?",
      [JStr(mon), JStr(sun)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let dept_rows =
    list.map(depts, fn(d) {
      let did = json.get_int(d, "id", 0)
      let budget = json.get_float(d, "weekly_budget", 5000.0)
      let spend =
        list.fold(shifts, 0.0, fn(a, sh) {
          case
            json.get_int(sh, "department_id", 0) == did
            && json.get(sh, "employee_id") != JNull
          {
            True -> {
              let hrs =
                shift_paid_hours(
                  json.get_str(sh, "start_time", "07:00"),
                  json.get_str(sh, "end_time", "15:00"),
                  json.get_int(sh, "break_mins", 30),
                )
              a +. hrs *. json.get_float(sh, "rate", 35.0)
            }
            False -> a
          }
        })
      let pct = case budget >. 0.0 {
        True -> float.round({ spend /. budget } *. 100.0)
        False -> 0
      }
      JObj([
        #("id", JInt(did)),
        #("code", JStr(json.get_str(d, "code", ""))),
        #("name", JStr(json.get_str(d, "name", ""))),
        #("color", JStr(json.get_str(d, "color", "#6366f1"))),
        #("budget", JFloat(budget)),
        #("spend", JFloat(round1(spend))),
        #("pct", JInt(pct)),
      ])
    })
  let audits = case
    db.query("SELECT * FROM audit_logs ORDER BY id DESC LIMIT 20", [])
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  JObj([
    #("week", JStr(mon)),
    #("weekLabel", JStr(mon <> " — " <> sun)),
    #("forecast", forecast_for_week(mon)),
    #("departments", JArr(dept_rows)),
    #("auditLogs", JArr(audits)),
    #("isManager", JBool(is_manager(current_persona()))),
  ])
}

fn demo_accounts_jval() -> JVal {
  let rows = case
    db.query(
      "SELECT id, name, email, role, title, department_id FROM employees WHERE active = 1 ORDER BY id ASC LIMIT 8",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  JArr(rows)
}

fn job_progress_jval(jid: Int) -> JVal {
  case batteries.queue_job_progress(jid) {
    Ok(v) -> {
      let r = json.get(v, "result")
      let dl = json.get_str(r, "downloadUrl", "")
      let dets = json.get(r, "details")
      case v {
        JObj(ps) -> {
          let ps1 = case dl != "" {
            True -> list.key_set(ps, "downloadUrl", JStr(dl))
            False -> ps
          }
          let ps2 = case dets {
            JArr(_) -> list.key_set(ps1, "details", dets)
            _ -> ps1
          }
          JObj(ps2)
        }
        other -> other
      }
    }
    Error(_) ->
      JObj([
        #("id", JInt(jid)),
        #("name", JStr("Queued Job")),
        #("status", JStr("pending")),
        #("progress", JInt(0)),
        #("message", JStr("Queued...")),
      ])
  }
}

fn job_auto_schedule(payload: JVal, job_id: Int) -> Result(JVal, String) {
  let mon = monday_of_week(json.get_str(payload, "week", ""))
  let sun = ffi.date_add_days_from(mon, 6)
  batteries.queue_report_progress(
    job_id,
    30,
    "Matching open shifts to eligible staff...",
    "running",
    JNull,
  )
  let open_shifts = case
    db.query(
      "SELECT * FROM shifts WHERE employee_id IS NULL AND work_date >= ? AND work_date <= ?",
      [JStr(mon), JStr(sun)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let filled =
    list.fold(open_shifts, [], fn(acc, sh) {
      let sid = json.get_int(sh, "id", 0)
      let did = json.get_int(sh, "department_id", 1)
      let dt = json.get_str(sh, "work_date", "")
      let st = json.get_str(sh, "start_time", "07:00")
      let et = json.get_str(sh, "end_time", "15:00")
      let bm = json.get_int(sh, "break_mins", 30)
      let cands = case
        db.query(
          "SELECT id, name FROM employees WHERE department_id = ? AND active = 1 ORDER BY id ASC",
          [JInt(did)],
        )
      {
        Ok(rs) -> rs
        Error(_) -> []
      }
      case
        list.find(cands, fn(c) {
          let chk =
            check_compliance(json.get_int(c, "id", 0), dt, st, et, bm, sid)
          json.as_bool(json.get(chk, "ok"))
        })
      {
        Error(_) -> acc
        Ok(best) -> {
          let bid = json.get_int(best, "id", 0)
          let _ =
            db.execute("UPDATE shifts SET employee_id = ? WHERE id = ?", [
              JInt(bid),
              JInt(sid),
            ])
          [
            "Assigned "
              <> json.get_str(best, "name", "")
              <> " to "
              <> dt
              <> " "
              <> st
              <> "-"
              <> et,
            ..acc
          ]
        }
      }
    })
  let _ = batteries.live_publish("roster", "auto_scheduled", JNull)
  log_audit(
    "Auto-Scheduler",
    "roster.auto_schedule",
    "Filled "
      <> int.to_string(list.length(filled))
      <> " open shifts for week "
      <> mon,
  )
  let res =
    JObj([
      #("filled", JInt(list.length(filled))),
      #("details", JArr(list.map(list.reverse(filled), JStr))),
    ])
  batteries.queue_report_progress(
    job_id,
    100,
    "Filled " <> int.to_string(list.length(filled)) <> " open shift(s).",
    "completed",
    res,
  )
  Ok(res)
}

fn job_export_payroll(payload: JVal, job_id: Int) -> Result(JVal, String) {
  let mon = monday_of_week(json.get_str(payload, "week", ""))
  let sun = ffi.date_add_days_from(mon, 6)
  batteries.queue_report_progress(
    job_id,
    30,
    "Calculating regular & overtime payroll...",
    "running",
    JNull,
  )
  let emps = case
    db.query(
      "SELECT e.*, d.code AS dept_code FROM employees e JOIN departments d ON d.id = e.department_id WHERE e.active = 1 ORDER BY e.id ASC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let shifts = case
    db.query(
      "SELECT * FROM shifts WHERE work_date >= ? AND work_date <= ? AND employee_id IS NOT NULL",
      [JStr(mon), JStr(sun)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let rows =
    list.map(emps, fn(emp) {
      let eid = json.get_int(emp, "id", 0)
      let rate = json.get_float(emp, "hourly_rate", 32.0)
      let cap = json.get_float(emp, "max_hours_week", 40.0)
      let hrs =
        list.fold(shifts, 0.0, fn(a, sh) {
          case json.get_int(sh, "employee_id", 0) == eid {
            True ->
              a
              +. shift_paid_hours(
                json.get_str(sh, "start_time", "07:00"),
                json.get_str(sh, "end_time", "15:00"),
                json.get_int(sh, "break_mins", 30),
              )
            False -> a
          }
        })
      let ot = case hrs >. cap {
        True -> hrs -. cap
        False -> 0.0
      }
      let gross = { hrs -. ot } *. rate +. ot *. rate *. 1.5
      [
        json.get_str(emp, "name", ""),
        json.get_str(emp, "dept_code", ""),
        ffi.float_format2(hrs),
        ffi.float_format2(ot),
        ffi.float_format2(rate),
        ffi.float_format2(gross),
      ]
    })
  let csv =
    [
      validation.csv_row([
        "Employee",
        "Dept",
        "Hours",
        "Overtime",
        "Rate",
        "GrossPay",
      ]),
      ..list.map(rows, validation.csv_row)
    ]
    |> string.join("\r\n")
  let p = files_dir() <> "/exports/payroll_" <> int.to_string(job_id) <> ".csv"
  let _ = ffi.write_file_utf8(p, csv)
  let dl = "/api/payroll/" <> int.to_string(job_id) <> "/download"
  let res =
    JObj([#("downloadUrl", JStr(dl)), #("employees", JInt(list.length(rows)))])
  batteries.queue_report_progress(
    job_id,
    100,
    "Payroll CSV ready for "
      <> int.to_string(list.length(rows))
      <> " employees.",
    "completed",
    res,
  )
  Ok(res)
}

fn register_ssr_helpers() -> Nil {
  ssr.register_fn("roster_current_persona", fn(_) { current_persona() })
  ssr.register_fn("roster_demo_accounts", fn(_) { demo_accounts_jval() })
  ssr.register_fn("roster_pending_count", fn(_) {
    JInt(pending_approvals_count())
  })
  ssr.register_fn("roster_list_week", fn(args) {
    let wk = case args {
      [a, ..] -> json.as_str(a)
      [] -> ""
    }
    list_week_roster_jval(wk)
  })
  ssr.register_fn("roster_list_requests", fn(_) { list_requests_jval() })
  ssr.register_fn("roster_list_staff", fn(_) { list_staff_jval() })
  ssr.register_fn("roster_get_analytics", fn(args) {
    let wk = case args {
      [a, ..] -> json.as_str(a)
      [] -> ""
    }
    get_analytics_jval(wk)
  })
  ssr.register_fn("roster_owns_job", fn(args) {
    let jid = case args {
      [a, ..] -> json.as_int(a, 0)
      [] -> 0
    }
    JBool(batteries.queue_is_owner(jid, current_persona()))
  })
  ssr.register_fn("roster_job_progress", fn(args) {
    let jid = case args {
      [a, ..] -> json.as_int(a, 0)
      [] -> 0
    }
    job_progress_jval(jid)
  })
}

// ============================================================================
// 24 RPC Actions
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
    "save_shift"
    | "delete_shift"
    | "publish_week"
    | "copy_previous_week"
    | "review_swap"
    | "review_time_off"
    | "save_employee"
    | "toggle_employee_active"
    | "dispatch_auto_schedule"
    | "dispatch_payroll_export" ->
      RouteAttrs(..open, abilities: ["manage_roster"])
    "claim_open_shift"
    | "list_requests"
    | "create_swap_request"
    | "create_time_off"
    | "process_queued_jobs" -> RouteAttrs(..open, require_auth: True)
    "sign_in_employee" -> RouteAttrs(..open, rate_limit: Ok(#(20, 60)))
    _ -> open
  }
}

fn reg_rpc(
  name: String,
  n_args: Int,
  handler: fn(List(JVal), Request) -> Result(JVal, #(Int, String)),
) -> Nil {
  rpc.register(RpcSpec(
    name: name,
    params: opt_params(n_args),
    attrs: guard_of(name),
    source_file: "examples/roster/src/roster_app.gleam",
    handler: handler,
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

fn check_password(email: String, password: String) -> Result(JVal, Nil) {
  case
    db.first(
      "SELECT * FROM employees WHERE LOWER(email) = LOWER(?) AND active = 1",
      [JStr(email)],
    )
  {
    Ok(u) ->
      case
        crypto.verify_password(password, json.get_str(u, "password_hash", ""))
      {
        True -> Ok(auth.strip_password(u))
        False -> Error(Nil)
      }
    Error(_) -> Error(Nil)
  }
}

/// Makes this account the visitor's user.
fn become(u: JVal) -> Nil {
  auth.session_put("roster_eid", JInt(json.get_int(u, "id", 0)))
  auth.session_put("roster_signed_out", JInt(0))
  auth.set_user(u)
}

fn register_rpcs() -> Nil {
  reg_rpc("list_week_roster", 1, fn(args, _) {
    Ok(list_week_roster_jval(a_str(args, 0, "")))
  })
  reg_rpc("preview_shift_conflicts", 6, fn(args, _) {
    let eid = a_int(args, 0, 0)
    case eid <= 0 {
      True ->
        Ok(
          JObj([
            #("ok", JBool(True)),
            #("blockers", JArr([])),
            #("warnings", JArr([])),
            #("projectedHours", JInt(0)),
            #("overtimeHours", JInt(0)),
          ]),
        )
      False ->
        Ok(check_compliance(
          eid,
          a_str(args, 1, ffi.date_iso()),
          a_str(args, 2, "07:00"),
          a_str(args, 3, "15:00"),
          a_int(args, 4, 30),
          a_int(args, 5, 0),
        ))
    }
  })
  reg_rpc("save_shift", 10, fn(args, _) {
    let sid = a_int(args, 0, 0)
    let wdate = a_str(args, 1, ffi.date_iso())
    let st = a_str(args, 2, "07:00")
    let et = a_str(args, 3, "15:00")
    let bm = a_int(args, 4, 30)
    let did = a_int(args, 5, 1)
    let eid = a_int(args, 6, 0)
    let role = a_str(args, 7, "General")
    let status = a_str(args, 8, "draft")
    let notes = a_str(args, 9, "")
    let ok_check = case eid > 0 {
      False -> Ok(Nil)
      True -> {
        let chk = check_compliance(eid, wdate, st, et, bm, sid)
        case json.as_bool(json.get(chk, "ok")) {
          True -> Ok(Nil)
          False -> Error("Shift conflicts with PTO or existing shift")
        }
      }
    }
    case ok_check {
      Error(msg) -> Ok(JObj([#("ok", JBool(False)), #("error", JStr(msg))]))
      Ok(_) -> {
        let ev = case eid > 0 {
          True -> JInt(eid)
          False -> JNull
        }
        let id_out = case sid > 0 {
          True -> {
            let _ =
              db.execute(
                "UPDATE shifts SET work_date=?, start_time=?, end_time=?, break_mins=?, department_id=?, employee_id=?, role_label=?, status=?, notes=? WHERE id=?",
                [
                  JStr(wdate),
                  JStr(st),
                  JStr(et),
                  JInt(bm),
                  JInt(did),
                  ev,
                  JStr(role),
                  JStr(status),
                  JStr(notes),
                  JInt(sid),
                ],
              )
            sid
          }
          False ->
            case
              db.insert_get_id(
                "INSERT INTO shifts (work_date, start_time, end_time, break_mins, department_id, employee_id, role_label, status, notes) VALUES (?,?,?,?,?,?,?,?,?)",
                [
                  JStr(wdate),
                  JStr(st),
                  JStr(et),
                  JInt(bm),
                  JInt(did),
                  ev,
                  JStr(role),
                  JStr(status),
                  JStr(notes),
                ],
              )
            {
              Ok(i) -> i
              Error(_) -> 0
            }
        }
        let _ = batteries.live_publish("roster", "saved", JNull)
        Ok(JObj([#("ok", JBool(True)), #("id", JInt(id_out))]))
      }
    }
  })
  reg_rpc("delete_shift", 1, fn(args, _) {
    let sid = a_int(args, 0, 0)
    let _ = db.execute("DELETE FROM shifts WHERE id = ?", [JInt(sid)])
    let _ = batteries.live_publish("roster", "deleted", JNull)
    Ok(JObj([#("ok", JBool(True))]))
  })
  reg_rpc("claim_open_shift", 1, fn(args, _) {
    let sid = a_int(args, 0, 0)
    let u = current_persona()
    let eid = json.get_int(u, "id", 0)
    case
      db.first("SELECT * FROM shifts WHERE id = ? AND employee_id IS NULL", [
        JInt(sid),
      ])
    {
      Error(_) ->
        Ok(
          JObj([
            #("ok", JBool(False)),
            #("error", JStr("Shift is no longer open")),
          ]),
        )
      Ok(sh) -> {
        let chk =
          check_compliance(
            eid,
            json.get_str(sh, "work_date", ""),
            json.get_str(sh, "start_time", "07:00"),
            json.get_str(sh, "end_time", "15:00"),
            json.get_int(sh, "break_mins", 30),
            sid,
          )
        case json.as_bool(json.get(chk, "ok")) {
          False ->
            Ok(
              JObj([
                #("ok", JBool(False)),
                #("error", JStr("Cannot claim shift due to conflict or PTO")),
              ]),
            )
          True -> {
            // Only while it is still open: two people may claim it at once
            let _ =
              db.execute(
                "UPDATE shifts SET employee_id = ? WHERE id = ? AND employee_id IS NULL",
                [JInt(eid), JInt(sid)],
              )
            let _ = batteries.live_publish("roster", "claimed", JNull)
            Ok(JObj([#("ok", JBool(True))]))
          }
        }
      }
    }
  })
  reg_rpc("publish_week", 1, fn(args, _) {
    let mon = monday_of_week(a_str(args, 0, ""))
    let sun = ffi.date_add_days_from(mon, 6)
    let n = case
      db.execute(
        "UPDATE shifts SET status = 'published' WHERE work_date >= ? AND work_date <= ? AND status = 'draft'",
        [JStr(mon), JStr(sun)],
      )
    {
      Ok(#(cnt, _)) -> cnt
      Error(_) -> 0
    }
    let _ = batteries.live_publish("roster", "published", JNull)
    log_audit(
      json.get_str(current_persona(), "name", "Manager"),
      "roster.publish",
      "Published " <> int.to_string(n) <> " draft shifts for week " <> mon,
    )
    Ok(JObj([#("ok", JBool(True)), #("published", JInt(n))]))
  })
  reg_rpc("copy_previous_week", 1, fn(args, _) {
    let mon = monday_of_week(a_str(args, 0, ""))
    let prev_mon = ffi.date_add_days_from(mon, -7)
    let prev_sun = ffi.date_add_days_from(mon, -1)
    let prev_shifts = case
      db.query("SELECT * FROM shifts WHERE work_date >= ? AND work_date <= ?", [
        JStr(prev_mon),
        JStr(prev_sun),
      ])
    {
      Ok(rs) -> rs
      Error(_) -> []
    }
    let copied =
      list.fold(prev_shifts, 0, fn(acc, sh) {
        let new_dt =
          ffi.date_add_days_from(json.get_str(sh, "work_date", prev_mon), 7)
        let _ =
          db.execute(
            "INSERT INTO shifts (work_date, start_time, end_time, break_mins, department_id, employee_id, role_label, status, notes) VALUES (?,?,?,?,?,?,?,'draft',?)",
            [
              JStr(new_dt),
              json.get(sh, "start_time"),
              json.get(sh, "end_time"),
              json.get(sh, "break_mins"),
              json.get(sh, "department_id"),
              json.get(sh, "employee_id"),
              json.get(sh, "role_label"),
              json.get(sh, "notes"),
            ],
          )
        acc + 1
      })
    let _ = batteries.live_publish("roster", "copied", JNull)
    Ok(JObj([#("ok", JBool(True)), #("copied", JInt(copied))]))
  })
  reg_rpc("list_requests", 0, fn(_, _) { Ok(list_requests_jval()) })
  reg_rpc("create_swap_request", 3, fn(args, _) {
    let sid = a_int(args, 0, 0)
    let tgt = a_int(args, 1, 0)
    let reason = a_str(args, 2, "")
    let eid = json.get_int(current_persona(), "id", 1)
    let own =
      db.first("SELECT id FROM shifts WHERE id = ? AND employee_id = ?", [
        JInt(sid),
        JInt(eid),
      ])
    case result.is_error(own) {
      True ->
        Ok(
          JObj([
            #("ok", JBool(False)),
            #("error", JStr("Select one of your own shifts to swap")),
          ]),
        )
      False -> {
        let tv = case tgt > 0 {
          True -> JInt(tgt)
          False -> JNull
        }
        let _ =
          db.execute(
            "INSERT INTO swap_requests (shift_id, requester_id, target_employee_id, status, reason, created_at) VALUES (?,?,?,'pending',?,?)",
            [JInt(sid), JInt(eid), tv, JStr(reason), JStr(ffi.datetime_iso())],
          )
        let _ = batteries.live_publish("approvals", "swap_created", JNull)
        Ok(JObj([#("ok", JBool(True))]))
      }
    }
  })
  reg_rpc("create_time_off", 4, fn(args, _) {
    let s_dt = string.trim(a_str(args, 0, ""))
    let e_dt = case string.trim(a_str(args, 1, "")) {
      "" -> s_dt
      v -> v
    }
    let kind = a_str(args, 2, "pto")
    let reason = a_str(args, 3, "")
    let eid = json.get_int(current_persona(), "id", 1)
    case s_dt == "" || string.compare(e_dt, s_dt) == order.Lt {
      True ->
        Ok(
          JObj([
            #("ok", JBool(False)),
            #("error", JStr("Valid start and end date required")),
          ]),
        )
      False -> {
        let _ =
          db.execute(
            "INSERT INTO time_off (employee_id, start_date, end_date, kind, status, reason, created_at) VALUES (?,?,?,?,'pending',?,?)",
            [
              JInt(eid),
              JStr(s_dt),
              JStr(e_dt),
              JStr(kind),
              JStr(reason),
              JStr(ffi.datetime_iso()),
            ],
          )
        let _ = batteries.live_publish("approvals", "pto_created", JNull)
        Ok(JObj([#("ok", JBool(True))]))
      }
    }
  })
  reg_rpc("review_swap", 2, fn(args, _) {
    let id = a_int(args, 0, 0)
    let dec = case a_str(args, 1, "approved") {
      "approved" -> "approved"
      _ -> "rejected"
    }
    let rev = json.get_int(current_persona(), "id", 1)
    let _ =
      db.execute(
        "UPDATE swap_requests SET status = ?, reviewed_by = ? WHERE id = ? AND status = 'pending'",
        [JStr(dec), JInt(rev), JInt(id)],
      )
    case dec == "approved" {
      True ->
        case
          db.first(
            "SELECT shift_id, target_employee_id FROM swap_requests WHERE id = ?",
            [JInt(id)],
          )
        {
          Ok(sr) -> {
            let tid = json.get_int(sr, "target_employee_id", 0)
            let tv = case tid > 0 {
              True -> JInt(tid)
              False -> JNull
            }
            let _ =
              db.execute("UPDATE shifts SET employee_id = ? WHERE id = ?", [
                tv,
                json.get(sr, "shift_id"),
              ])
            Nil
          }
          Error(_) -> Nil
        }
      False -> Nil
    }
    let _ = batteries.live_publish("approvals", "swap_reviewed", JNull)
    let _ = batteries.live_publish("roster", "swap_reviewed", JNull)
    Ok(JObj([#("ok", JBool(True))]))
  })
  reg_rpc("review_time_off", 2, fn(args, _) {
    let id = a_int(args, 0, 0)
    let dec = case a_str(args, 1, "approved") {
      "approved" -> "approved"
      _ -> "rejected"
    }
    let rev = json.get_int(current_persona(), "id", 1)
    let _ =
      db.execute(
        "UPDATE time_off SET status = ?, reviewed_by = ? WHERE id = ? AND status = 'pending'",
        [JStr(dec), JInt(rev), JInt(id)],
      )
    let _ = batteries.live_publish("approvals", "pto_reviewed", JNull)
    let _ = batteries.live_publish("roster", "pto_reviewed", JNull)
    Ok(JObj([#("ok", JBool(True))]))
  })
  reg_rpc("list_staff_directory", 0, fn(_, _) { Ok(list_staff_jval()) })
  reg_rpc("save_employee", 9, fn(args, _) {
    let id = a_int(args, 0, 0)
    let name = string.trim(a_str(args, 1, ""))
    let email = string.trim(a_str(args, 2, ""))
    let wanted = a_str(args, 3, "staff")
    // Only an administrator makes administrators, or changes one
    let role_now = case
      db.first("SELECT role FROM employees WHERE id = ?", [JInt(id)])
    {
      Ok(r) -> json.get_str(r, "role", "staff")
      Error(_) -> "staff"
    }
    let is_admin = json.get_str(current_persona(), "role", "") == "admin"
    let role = case
      list.contains(["staff", "manager"], wanted)
      || { is_admin && wanted == "admin" }
    {
      True -> wanted
      False -> role_now
    }
    let may = is_admin || role_now != "admin"
    let title = a_str(args, 4, "Staff")
    let did = a_int(args, 5, 1)
    let rate = a_float(args, 6, 36.0)
    let cap = a_float(args, 7, 40.0)
    let skills = a_str(args, 8, "")
    case name == "" || email == "" || !may {
      True ->
        Ok(
          JObj([
            #("ok", JBool(False)),
            #(
              "error",
              JStr(case may {
                True -> "Name and email required"
                False -> "Only an administrator changes administrators"
              }),
            ),
          ]),
        )
      False -> {
        case id > 0 {
          True -> {
            let _ =
              db.execute(
                "UPDATE employees SET name=?, email=?, role=?, title=?, department_id=?, hourly_rate=?, max_hours_week=?, skills=? WHERE id=?",
                [
                  JStr(name),
                  JStr(email),
                  JStr(role),
                  JStr(title),
                  JInt(did),
                  JFloat(rate),
                  JFloat(cap),
                  JStr(skills),
                  JInt(id),
                ],
              )
            Nil
          }
          False -> {
            let pw = crypto.hash_password("demo1234")
            let _ =
              db.execute(
                "INSERT INTO employees (name, email, password_hash, role, title, department_id, hourly_rate, max_hours_week, skills, active) VALUES (?,?,?,?,?,?,?,?,?,1)",
                [
                  JStr(name),
                  JStr(email),
                  JStr(pw),
                  JStr(role),
                  JStr(title),
                  JInt(did),
                  JFloat(rate),
                  JFloat(cap),
                  JStr(skills),
                ],
              )
            Nil
          }
        }
        Ok(JObj([#("ok", JBool(True))]))
      }
    }
  })
  reg_rpc("toggle_employee_active", 1, fn(args, _) {
    let eid = a_int(args, 0, 0)
    let _ =
      db.execute(
        "UPDATE employees SET active = CASE WHEN active = 1 THEN 0 ELSE 1 END WHERE id = ?",
        [JInt(eid)],
      )
    Ok(JObj([#("ok", JBool(True))]))
  })
  reg_rpc("get_analytics", 1, fn(args, _) {
    Ok(get_analytics_jval(a_str(args, 0, "")))
  })
  reg_rpc("dispatch_auto_schedule", 1, fn(args, _) {
    let wk = a_str(args, 0, "")
    let uid = int.to_string(json.get_int(current_persona(), "id", 1))
    case
      batteries.queue_dispatch(
        "auto_schedule_week",
        JObj([#("week", JStr(wk))]),
        "default",
        0,
        uid,
      )
    {
      Ok(jid) -> {
        let _ = batteries.queue_work("default", 3)
        Ok(
          JObj([
            #("ok", JBool(True)),
            #("jobId", JInt(jid)),
            #("url", JStr("/jobs/" <> int.to_string(jid))),
          ]),
        )
      }
      Error(e) -> Error(#(500, e))
    }
  })
  reg_rpc("dispatch_payroll_export", 1, fn(args, _) {
    let wk = a_str(args, 0, "")
    let uid = int.to_string(json.get_int(current_persona(), "id", 1))
    case
      batteries.queue_dispatch(
        "export_payroll_csv",
        JObj([#("week", JStr(wk))]),
        "default",
        0,
        uid,
      )
    {
      Ok(jid) -> {
        let _ = batteries.queue_work("default", 3)
        Ok(
          JObj([
            #("ok", JBool(True)),
            #("jobId", JInt(jid)),
            #("url", JStr("/jobs/" <> int.to_string(jid))),
          ]),
        )
      }
      Error(e) -> Error(#(500, e))
    }
  })
  reg_rpc("process_queued_jobs", 0, fn(_, _) {
    let n = batteries.queue_work("default", 10)
    Ok(JObj([#("processed", JInt(n))]))
  })
  reg_rpc("job_progress", 1, fn(args, _) {
    let jid = a_int(args, 0, 0)
    case batteries.queue_is_owner(jid, current_persona()) {
      False -> Error(#(403, "Forbidden"))
      True -> Ok(job_progress_jval(jid))
    }
  })
  // A demo feature: look at the roster as somebody else, without a password.
  reg_rpc("switch_persona", 1, fn(args, req) {
    case
      db.first("SELECT * FROM employees WHERE id = ? AND active = 1", [
        JInt(a_int(args, 0, 0)),
      ])
    {
      Error(_) -> Error(#(404, "Employee not found"))
      Ok(emp) -> {
        let clean = auth.strip_password(emp)
        let _ = auth.session_regenerate(req)
        become(clean)
        Ok(clean)
      }
    }
  })
  reg_rpc("sign_in_employee", 2, fn(args, req) {
    let email = string.trim(a_str(args, 0, ""))
    let failed = fn(msg) {
      Ok(JObj([#("ok", JBool(False)), #("error", JStr(msg))]))
    }
    case auth.signin_allowed(email, req) {
      False -> failed("Too many tries. Wait a minute.")
      True ->
        case check_password(email, a_str(args, 1, "")) {
          Error(_) -> {
            auth.signin_failed(email, req)
            failed("Invalid credentials")
          }
          Ok(emp) -> {
            let _ = auth.session_regenerate(req)
            become(emp)
            Ok(JObj([#("ok", JBool(True)), #("user", emp)]))
          }
        }
    }
  })
  reg_rpc("sign_out_employee", 0, fn(_, _) {
    auth.session_destroy()
    // Signed out on purpose: don't start again as the demo's default user
    auth.session_put("roster_signed_out", JInt(1))
    auth.set_user(JNull)
    Ok(JObj([#("ok", JBool(True))]))
  })
  reg_rpc("pending_approvals_count", 0, fn(_, _) {
    Ok(JInt(pending_approvals_count()))
  })
}

// ============================================================================
// 4 REST Endpoints & 2 Admin Panels
// ============================================================================

fn register_endpoints(app_id: String) -> Nil {
  let empty = rpc.empty_attrs()
  app.add_endpoint(app_id, "GET", "/api/health", "health", empty, [], fn(_, _) {
    http.response_json(
      JObj([#("ok", JBool(True)), #("app", JStr("shiftgrid"))]),
      200,
    )
  })
  app.add_endpoint(
    app_id,
    "GET",
    "/api/holidays",
    "holidays",
    empty,
    [],
    fn(_, _) {
      http.response_json(
        JArr([
          JObj([#("date", JStr("01-01")), #("name", JStr("New Year's Day"))]),
          JObj([#("date", JStr("07-04")), #("name", JStr("Independence Day"))]),
          JObj([#("date", JStr("12-25")), #("name", JStr("Christmas Day"))]),
        ]),
        200,
      )
    },
  )
  app.add_endpoint(
    app_id,
    "GET",
    "/api/roster/forecast",
    "roster_forecast",
    empty,
    [],
    fn(req, _) {
      let wk = http.query_param(req, "week", "")
      http.response_json(forecast_for_week(monday_of_week(wk)), 200)
    },
  )
  app.add_endpoint(
    app_id,
    "GET",
    "/api/payroll/{jobId}/download",
    "download_payroll",
    empty,
    [#("jobId", "int")],
    fn(_req, params) {
      let jid = case list.key_find(params, "jobId") {
        Ok(v) -> json.as_int(v, 0)
        Error(_) -> 0
      }
      case batteries.queue_is_owner(jid, current_persona()) {
        False -> http.response_json(JObj([#("error", JStr("Forbidden"))]), 403)
        True -> {
          let p =
            files_dir() <> "/exports/payroll_" <> int.to_string(jid) <> ".csv"
          case ffi.read_file_utf8(p) {
            Error(_) -> http.response_text("Payroll export not found", 404)
            Ok(csv) ->
              http.response_text(csv, 200)
              |> http.set_header("Content-Type", "text/csv; charset=utf-8")
              |> http.set_header(
                "Content-Disposition",
                "attachment; filename=\"shiftgrid-payroll-"
                  <> int.to_string(jid)
                  <> ".csv\"",
              )
          }
        }
      }
    },
  )
}

fn register_admin(app_id: String) -> Nil {
  admin.reset()
  app.enable_admin(app_id, "ShiftGrid Admin")
  admin.use_accounts(admin.Accounts(
    attempt: check_password,
    admins: fn() {
      db.query(
        "SELECT * FROM employees WHERE role = 'admin' AND active = 1 ORDER BY id",
        [],
      )
      |> result.unwrap([])
      |> list.map(auth.strip_password)
    },
    sign_in: become,
  ))
  admin.group("Roster", "📅", 1, "ShiftGrid schedule, staffing & labor forecast")
  admin.register(
    AdminPanel(
      id: "roster_shifts",
      group: "Roster",
      panel_type: "table",
      title: "Shifts & Coverage",
      description: "Scheduled shifts across departments",
      order: 1,
      columns: [
        "id",
        "work_date",
        "start_time",
        "end_time",
        "role_label",
        "status",
      ],
      permission: "",
      danger: False,
      confirm: "",
      handler: fn(_, _) {
        let rows = case
          db.query(
            "SELECT id, work_date, start_time, end_time, role_label, status FROM shifts ORDER BY work_date DESC LIMIT 100",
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
      id: "roster_employees",
      group: "Roster",
      panel_type: "table",
      title: "Employees",
      description: "Staff directory and hourly rates",
      order: 2,
      columns: ["id", "name", "email", "role", "title"],
      permission: "",
      danger: False,
      confirm: "",
      handler: fn(_, _) {
        let rows = case
          db.query(
            "SELECT id, name, email, role, title FROM employees ORDER BY id ASC",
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
