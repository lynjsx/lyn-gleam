//// Self-Contained SprintFlow Kanban Backend (`examples/kanban/src/kanban_app.gleam`).
//// Zero demo logic in `src/lyn/` — it runs because lyn.json names it as `bootstrap`.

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
import lyn/html
import lyn/http.{type Request}
import lyn/json.{type JVal, JArr, JBool, JInt, JNull, JObj, JStr}
import lyn/permissions
import lyn/rpc.{type ParamSpec, type RouteAttrs, ParamSpec, RouteAttrs, RpcSpec}
import lyn/ssr
import lyn/validation

const files_dir_key = "kanban:files_dir"

pub fn boot(app_id: String, project_dir: String) -> Nil {
  let data_dir = env.data_dir(project_dir)
  let _ = ffi.mkdir_p(data_dir)
  let files_dir = files_dir_of(project_dir)
  let _ = ffi.mkdir_p(files_dir <> "/attachments")
  let _ = ffi.mkdir_p(files_dir <> "/exports")
  ffi.kv_put(files_dir_key, files_dir)

  let assert Ok(_) = db.connect("sqlite:" <> data_dir <> "/kanban.sqlite")
    as "The database can't be opened"
  batteries.queue_ensure_tables()
  ensure_schema()
  seed_if_empty()

  configure_auth_rbac()
  configure_live_queue_schedule()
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
    Error(_) -> "/tmp/lyn-gleam-kanban-data"
  }
}

fn ensure_schema() -> Nil {
  let stmts = [
    "CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, email TEXT NOT NULL UNIQUE, password_hash TEXT NOT NULL, role TEXT NOT NULL DEFAULT 'member', title TEXT NOT NULL DEFAULT 'Engineer', avatar_color TEXT NOT NULL DEFAULT '#6366f1', capacity_pts INTEGER NOT NULL DEFAULT 20)",
    "CREATE TABLE IF NOT EXISTS projects (id INTEGER PRIMARY KEY AUTOINCREMENT, code TEXT NOT NULL UNIQUE, name TEXT NOT NULL, description TEXT NOT NULL DEFAULT '', color TEXT NOT NULL DEFAULT '#6366f1', lead_id INTEGER NULL, next_seq INTEGER NOT NULL DEFAULT 101, created_at INTEGER NOT NULL)",
    "CREATE TABLE IF NOT EXISTS columns (id INTEGER PRIMARY KEY AUTOINCREMENT, project_id INTEGER NOT NULL, slug TEXT NOT NULL, name TEXT NOT NULL, color TEXT NOT NULL DEFAULT '#64748b', wip_limit INTEGER NOT NULL DEFAULT 0, position INTEGER NOT NULL DEFAULT 0, is_done INTEGER NOT NULL DEFAULT 0)",
    "CREATE TABLE IF NOT EXISTS sprints (id INTEGER PRIMARY KEY AUTOINCREMENT, project_id INTEGER NOT NULL, name TEXT NOT NULL, goal TEXT NOT NULL DEFAULT '', start_date TEXT NOT NULL, end_date TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'planned')",
    "CREATE TABLE IF NOT EXISTS tasks (id INTEGER PRIMARY KEY AUTOINCREMENT, project_id INTEGER NOT NULL, column_id INTEGER NOT NULL, sprint_id INTEGER NULL, code TEXT NOT NULL UNIQUE, title TEXT NOT NULL, description TEXT NOT NULL DEFAULT '', priority TEXT NOT NULL DEFAULT 'medium', type TEXT NOT NULL DEFAULT 'feature', story_points INTEGER NOT NULL DEFAULT 3, assignee_id INTEGER NULL, reporter_id INTEGER NULL, due_date TEXT NULL, labels TEXT NOT NULL DEFAULT '', position INTEGER NOT NULL DEFAULT 0, checklist_json TEXT NOT NULL DEFAULT '[]', created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)",
    "CREATE TABLE IF NOT EXISTS task_comments (id INTEGER PRIMARY KEY AUTOINCREMENT, task_id INTEGER NOT NULL, user_id INTEGER NOT NULL, body TEXT NOT NULL, created_at INTEGER NOT NULL)",
    "CREATE TABLE IF NOT EXISTS task_attachments (id INTEGER PRIMARY KEY AUTOINCREMENT, task_id INTEGER NOT NULL, user_id INTEGER NOT NULL, file_name TEXT NOT NULL, storage_path TEXT NOT NULL, mime_type TEXT NOT NULL, size_bytes INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL)",
    "CREATE TABLE IF NOT EXISTS activities (id INTEGER PRIMARY KEY AUTOINCREMENT, project_id INTEGER NOT NULL, task_id INTEGER NULL, actor_name TEXT NOT NULL, action TEXT NOT NULL, summary TEXT NOT NULL, created_at INTEGER NOT NULL)",
  ]
  list.each(stmts, fn(sql) {
    let _ = db.execute(sql, [])
    Nil
  })
}

fn seed_if_empty() -> Nil {
  let cnt = db.scalar_int("SELECT COUNT(*) FROM users", [], 0)
  case cnt > 0 {
    True -> Nil
    False -> {
      let pw = crypto.hash_password("demo1234")
      let now = ffi.now_sec()
      let users = [
        #(
          "Maya Chen",
          "maya@sprintflow.io",
          "admin",
          "VP Engineering",
          "#4f46e5",
          24,
        ),
        #(
          "Devon Brooks",
          "devon@sprintflow.io",
          "lead",
          "Staff Platform Lead",
          "#0ea5e9",
          20,
        ),
        #(
          "Priya Patel",
          "priya@sprintflow.io",
          "member",
          "Senior Backend Eng",
          "#10b981",
          20,
        ),
        #(
          "Lucas Silva",
          "lucas@sprintflow.io",
          "member",
          "Frontend Architect",
          "#f59e0b",
          18,
        ),
        #(
          "Elena Rostova",
          "elena@sprintflow.io",
          "member",
          "QA & Release Eng",
          "#ec4899",
          18,
        ),
        #(
          "Noah Kim",
          "noah@sprintflow.io",
          "viewer",
          "Product Analyst",
          "#64748b",
          10,
        ),
      ]
      list.each(users, fn(u) {
        let _ =
          db.execute(
            "INSERT INTO users (name, email, password_hash, role, title, avatar_color, capacity_pts) VALUES (?, ?, ?, ?, ?, ?, ?)",
            [
              JStr(u.0),
              JStr(u.1),
              JStr(pw),
              JStr(u.2),
              JStr(u.3),
              JStr(u.4),
              JInt(u.5),
            ],
          )
        Nil
      })

      let projs = [
        #(
          "SFL",
          "SprintFlow Core",
          "Realtime BEAM Kanban board, sprint planning & workflow engine",
          "#4f46e5",
          1,
          115,
        ),
        #(
          "MOB",
          "Mobile Companion",
          "iOS & Android offline-first push notifications and sprint triage",
          "#0ea5e9",
          2,
          108,
        ),
        #(
          "INF",
          "Cloud Infra",
          "Zero-downtime rollouts, SQLite WAL backups, and telemetry",
          "#10b981",
          2,
          107,
        ),
      ]
      let p_ids =
        list.map(projs, fn(p) {
          let id = case
            db.insert_get_id(
              "INSERT INTO projects (code, name, description, color, lead_id, next_seq, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
              [
                JStr(p.0),
                JStr(p.1),
                JStr(p.2),
                JStr(p.3),
                JInt(p.4),
                JInt(p.5),
                JInt(now),
              ],
            )
          {
            Ok(i) -> i
            Error(_) -> 1
          }
          let cols = [
            #("backlog", "To Do", "#64748b", 0, 0, 0),
            #("in_progress", "In Progress", "#4f46e5", 3, 1, 0),
            #("review", "In Review", "#f59e0b", 3, 2, 0),
            #("done", "Done", "#10b981", 0, 3, 1),
          ]
          list.each(cols, fn(c) {
            let _ =
              db.execute(
                "INSERT INTO columns (project_id, slug, name, color, wip_limit, position, is_done) VALUES (?, ?, ?, ?, ?, ?, ?)",
                [
                  JInt(id),
                  JStr(c.0),
                  JStr(c.1),
                  JStr(c.2),
                  JInt(c.3),
                  JInt(c.4),
                  JInt(c.5),
                ],
              )
            Nil
          })
          #(p.0, id)
        })

      let sfl_id = case list.key_find(p_ids, "SFL") {
        Ok(i) -> i
        Error(_) -> 1
      }
      let mob_id = case list.key_find(p_ids, "MOB") {
        Ok(i) -> i
        Error(_) -> 2
      }
      let inf_id = case list.key_find(p_ids, "INF") {
        Ok(i) -> i
        Error(_) -> 3
      }

      let sp1 =
        insert_sprint(
          sfl_id,
          "Sprint 14 · Live Reactivity",
          "Ship live SSE cursor sync, drag-and-drop WIP checks & attachments",
          ffi.date_add_days(-6),
          ffi.date_add_days(8),
          "active",
        )
      let sp2 =
        insert_sprint(
          sfl_id,
          "Sprint 15 · Analytics & Automation",
          "Automate sprint rollover, capacity balancer & CSV reporting",
          ffi.date_add_days(9),
          ffi.date_add_days(23),
          "planned",
        )
      let sp_mob =
        insert_sprint(
          mob_id,
          "Sprint 8 · Offline Sync",
          "Delta queue sync and push digests for mobile leads",
          ffi.date_add_days(-4),
          ffi.date_add_days(10),
          "active",
        )
      let sp_inf =
        insert_sprint(
          inf_id,
          "Sprint 11 · Hardening",
          "Zero-trust ServiceMesh rotation and WAL snapshots",
          ffi.date_add_days(-3),
          ffi.date_add_days(11),
          "active",
        )

      let sfl_cols = project_col_ids(sfl_id)
      let mob_cols = project_col_ids(mob_id)
      let inf_cols = project_col_ids(inf_id)

      // 14 SFL tasks (covering all columns, active sprint, planned sprint, backlog, overdue, unassigned, checklist)
      let chk1 =
        "[{\"text\":\"Verify WIP badge color\",\"done\":true},{\"text\":\"Add keyboard fallback\",\"done\":false}]"
      let chk2 =
        "[{\"text\":\"Sniff PNG/PDF magic bytes\",\"done\":true},{\"text\":\"Block executable MIME\",\"done\":true}]"
      let t1 =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 0),
          sp1,
          "SFL-101",
          "Implement multi-column drag-and-drop indicator",
          "Highlight drop slot before target task card during pointer drag.",
          "urgent",
          "feature",
          5,
          1,
          ffi.date_add_days(2),
          "ui,dnd",
          0,
          chk1,
        )
      let _ =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 0),
          sp1,
          "SFL-102",
          "Fix mobile drawer scroll lock",
          "Prevent background board from scrolling while task detail drawer is open.",
          "high",
          "bug",
          3,
          0,
          ffi.date_add_days(-2),
          "ui,bug",
          1,
          "[]",
        )
      let _ =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 0),
          sp2,
          "SFL-103",
          "Add CSV bulk import preview modal",
          "Show validation warnings before committing imported tasks.",
          "medium",
          "feature",
          5,
          0,
          ffi.date_add_days(14),
          "admin,csv",
          2,
          "[]",
        )
      let _ =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 0),
          0,
          "SFL-104",
          "Dark theme contrast audit",
          "Ensure WCAG AA contrast on badges and muted text in dark mode.",
          "low",
          "chore",
          2,
          4,
          ffi.date_add_days(18),
          "a11y,theme",
          3,
          "[]",
        )
      let _ =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 1),
          sp1,
          "SFL-105",
          "Live SSE cursor batching across tabs",
          "Coalesce burst mutations on tasks & sprints channels into single RPC refresh.",
          "urgent",
          "feature",
          8,
          2,
          ffi.date_add_days(1),
          "realtime,beam",
          0,
          chk1,
        )
      let _ =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 1),
          sp1,
          "SFL-106",
          "Enforce column WIP limit warning banner",
          "Turn column header amber/red when active card count exceeds WIP threshold.",
          "high",
          "feature",
          3,
          3,
          ffi.date_add_days(3),
          "kanban,wip",
          1,
          "[]",
        )
      let _ =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 1),
          sp1,
          "SFL-107",
          "Harden attachment upload MIME sniffer",
          "Reject spoofed content-types using magic-byte inspection.",
          "high",
          "spike",
          5,
          3,
          ffi.date_add_days(-1),
          "security,uploads",
          2,
          chk2,
        )
      let _ =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 1),
          sp1,
          "SFL-108",
          "Auto-balance unassigned story points job",
          "Distribute unassigned sprint tasks across engineers by remaining capacity.",
          "medium",
          "feature",
          5,
          0,
          ffi.date_add_days(4),
          "queue,planner",
          3,
          "[]",
        )
      let _ =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 2),
          sp1,
          "SFL-109",
          "Granular RBAC permission stripping at SSR",
          "Omit admin-only action buttons on server before sending HTML.",
          "high",
          "feature",
          5,
          1,
          ffi.date_add_days(2),
          "rbac,ssr",
          0,
          chk2,
        )
      let _ =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 2),
          sp1,
          "SFL-110",
          "Sprint rollover transaction atomicity",
          "Move unfinished tasks cleanly to next planned sprint or backlog.",
          "medium",
          "chore",
          3,
          5,
          ffi.date_add_days(5),
          "sprints,sqlite",
          1,
          "[]",
        )
      let _ =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 3),
          sp1,
          "SFL-111",
          "Zero-JS static 404 & legal routes",
          "Ship 0 bytes of client JS on non-interactive pages.",
          "low",
          "chore",
          2,
          4,
          ffi.date_add_days(-3),
          "perf,compiler",
          0,
          "[]",
        )
      let _ =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 3),
          sp1,
          "SFL-112",
          "PBKDF2-HMAC-SHA256 session rotation",
          "Rotate session ID and CSRF token on sign-in to prevent fixation.",
          "urgent",
          "feature",
          5,
          2,
          ffi.date_add_days(-4),
          "auth,security",
          1,
          "[]",
        )
      let _ =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 0),
          0,
          "SFL-113",
          "Keyboard shortcuts cheat sheet modal",
          "Press ? to open quick navigation & task shortcuts.",
          "low",
          "feature",
          2,
          0,
          ffi.date_add_days(21),
          "ux",
          4,
          "[]",
        )
      let _ =
        insert_task(
          sfl_id,
          nth_int(sfl_cols, 0),
          sp2,
          "SFL-114",
          "Webhook delivery retry backoff",
          "Exponential retry for outbound project event webhooks.",
          "medium",
          "spike",
          3,
          3,
          ffi.date_add_days(16),
          "webhooks,queue",
          5,
          "[]",
        )

      // 6 MOB tasks
      let _ =
        insert_task(
          mob_id,
          nth_int(mob_cols, 0),
          sp_mob,
          "MOB-101",
          "Push notification batching",
          "Collapse rapid mention pings into one notification.",
          "high",
          "feature",
          5,
          4,
          ffi.date_add_days(3),
          "mobile,push",
          0,
          "[]",
        )
      let _ =
        insert_task(
          mob_id,
          nth_int(mob_cols, 1),
          sp_mob,
          "MOB-102",
          "Offline SQLite sync queue",
          "Replay task edits when network reconnects.",
          "urgent",
          "feature",
          8,
          2,
          ffi.date_add_days(2),
          "offline,sync",
          0,
          chk1,
        )
      let _ =
        insert_task(
          mob_id,
          nth_int(mob_cols, 1),
          sp_mob,
          "MOB-103",
          "Swipe-to-move card gesture",
          "Allow horizontal swipe between adjacent columns.",
          "medium",
          "feature",
          3,
          4,
          ffi.date_add_days(5),
          "ux,gesture",
          1,
          "[]",
        )
      let _ =
        insert_task(
          mob_id,
          nth_int(mob_cols, 2),
          sp_mob,
          "MOB-104",
          "Biometric token refresh",
          "Refresh session seamlessly with FaceID.",
          "high",
          "spike",
          5,
          3,
          ffi.date_add_days(4),
          "auth,ios",
          0,
          "[]",
        )
      let _ =
        insert_task(
          mob_id,
          nth_int(mob_cols, 3),
          sp_mob,
          "MOB-105",
          "Adaptive dark splash screen",
          "Match system theme before first paint.",
          "low",
          "chore",
          2,
          5,
          ffi.date_add_days(-2),
          "theme",
          0,
          "[]",
        )
      let _ =
        insert_task(
          mob_id,
          nth_int(mob_cols, 0),
          0,
          "MOB-106",
          "Widget for active sprint burndown",
          "Home screen compact progress bar.",
          "low",
          "feature",
          3,
          0,
          ffi.date_add_days(20),
          "widget",
          1,
          "[]",
        )

      // 6 INF tasks
      let _ =
        insert_task(
          inf_id,
          nth_int(inf_cols, 0),
          sp_inf,
          "INF-101",
          "Automated WAL checkpoint monitor",
          "Alert if WAL file exceeds 64MB.",
          "high",
          "chore",
          3,
          2,
          ffi.date_add_days(4),
          "sqlite,ops",
          0,
          "[]",
        )
      let _ =
        insert_task(
          inf_id,
          nth_int(inf_cols, 1),
          sp_inf,
          "INF-102",
          "Ed25519 ServiceMesh key rotation",
          "Zero-downtime dual-key verification window.",
          "urgent",
          "feature",
          5,
          1,
          ffi.date_add_days(1),
          "security,mesh",
          0,
          chk2,
        )
      let _ =
        insert_task(
          inf_id,
          nth_int(inf_cols, 2),
          sp_inf,
          "INF-103",
          "S3 SigV4 archive lifecycle rule",
          "Expire old CSV exports after 7 days.",
          "medium",
          "chore",
          3,
          3,
          ffi.date_add_days(6),
          "storage,s3",
          0,
          "[]",
        )
      let _ =
        insert_task(
          inf_id,
          nth_int(inf_cols, 3),
          sp_inf,
          "INF-104",
          "BEAM memory telemetry panel",
          "Expose process count and ETS usage in Studio.",
          "medium",
          "feature",
          3,
          2,
          ffi.date_add_days(-1),
          "beam,obs",
          0,
          "[]",
        )
      let _ =
        insert_task(
          inf_id,
          nth_int(inf_cols, 3),
          sp_inf,
          "INF-105",
          "HSTS & CSP nonce validation",
          "Verify headers across all endpoints in CI.",
          "high",
          "chore",
          2,
          5,
          ffi.date_add_days(-3),
          "security,ci",
          1,
          "[]",
        )
      let _ =
        insert_task(
          inf_id,
          nth_int(inf_cols, 0),
          0,
          "INF-106",
          "Multi-region read replica spike",
          "Evaluate Litestream replication latency.",
          "low",
          "spike",
          5,
          0,
          ffi.date_add_days(25),
          "db,scale",
          1,
          "[]",
        )

      let _ =
        db.execute(
          "INSERT INTO task_comments (task_id, user_id, body, created_at) VALUES (?, ?, ?, ?)",
          [
            JInt(t1),
            JInt(2),
            JStr(
              "Pointer drop indicator looks crisp — let's double check WIP warning borders too.",
            ),
            JInt(now - 3600),
          ],
        )
      let _ =
        db.execute(
          "INSERT INTO task_comments (task_id, user_id, body, created_at) VALUES (?, ?, ?, ?)",
          [
            JInt(t1),
            JInt(1),
            JStr(
              "Agreed! Also verified keyboard arrow fallback buttons on every card.",
            ),
            JInt(now - 1200),
          ],
        )
      log_activity(
        sfl_id,
        t1,
        "Maya Chen",
        "seeded",
        "Initialized SprintFlow Core with 14 tasks across Sprint 14 & backlog",
      )
      log_activity(
        mob_id,
        0,
        "Devon Brooks",
        "sprint_started",
        "Started Sprint 8 · Offline Sync on Mobile Companion",
      )
      log_activity(
        inf_id,
        0,
        "Priya Patel",
        "cron_check",
        "Verified WAL checkpoint health & ServiceMesh keys",
      )
    }
  }
}

fn insert_sprint(
  pid: Int,
  name: String,
  goal: String,
  start: String,
  end: String,
  status: String,
) -> Int {
  case
    db.insert_get_id(
      "INSERT INTO sprints (project_id, name, goal, start_date, end_date, status) VALUES (?, ?, ?, ?, ?, ?)",
      [JInt(pid), JStr(name), JStr(goal), JStr(start), JStr(end), JStr(status)],
    )
  {
    Ok(id) -> id
    Error(_) -> 1
  }
}

fn insert_task(
  pid: Int,
  col_id: Int,
  sprint_id: Int,
  code: String,
  title: String,
  desc: String,
  prio: String,
  typ: String,
  pts: Int,
  assignee_id: Int,
  due: String,
  labels: String,
  pos: Int,
  checklist: String,
) -> Int {
  let now = ffi.now_sec()
  let sp_val = case sprint_id > 0 {
    True -> JInt(sprint_id)
    False -> JNull
  }
  let ass_val = case assignee_id > 0 {
    True -> JInt(assignee_id)
    False -> JNull
  }
  case
    db.insert_get_id(
      "INSERT INTO tasks (project_id, column_id, sprint_id, code, title, description, priority, type, story_points, assignee_id, reporter_id, due_date, labels, position, checklist_json, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?, ?, ?)",
      [
        JInt(pid),
        JInt(col_id),
        sp_val,
        JStr(code),
        JStr(title),
        JStr(desc),
        JStr(prio),
        JStr(typ),
        JInt(pts),
        ass_val,
        JStr(due),
        JStr(labels),
        JInt(pos),
        JStr(checklist),
        JInt(now),
        JInt(now),
      ],
    )
  {
    Ok(id) -> id
    Error(_) -> 1
  }
}

fn project_col_ids(pid: Int) -> List(Int) {
  case
    db.query(
      "SELECT id FROM columns WHERE project_id = ? ORDER BY position ASC, id ASC",
      [JInt(pid)],
    )
  {
    Ok(rows) -> list.map(rows, fn(r) { json.get_int(r, "id", 1) })
    Error(_) -> [1, 2, 3, 4]
  }
}

fn nth_int(xs: List(Int), idx: Int) -> Int {
  case list.drop(xs, idx) {
    [x, ..] -> x
    [] -> 1
  }
}

fn log_activity(
  pid: Int,
  tid: Int,
  actor: String,
  action: String,
  summary: String,
) -> Nil {
  let tv = case tid > 0 {
    True -> JInt(tid)
    False -> JNull
  }
  let _ =
    db.execute(
      "INSERT INTO activities (project_id, task_id, actor_name, action, summary, created_at) VALUES (?, ?, ?, ?, ?, ?)",
      [
        JInt(pid),
        tv,
        JStr(actor),
        JStr(action),
        JStr(summary),
        JInt(ffi.now_sec()),
      ],
    )
  let _ = batteries.live_publish("activities", "created", JNull)
  Nil
}

// ============================================================================
// Auth, Gates & Granular RBAC
// ============================================================================

fn current_user() -> JVal {
  case auth.session_get_int("kanban_signed_out", 0) == 1 {
    True -> JNull
    False -> {
      let uid = auth.session_get_int("kanban_uid", 0)
      let row = case uid > 0 {
        True ->
          db.first("SELECT * FROM users WHERE id = ? LIMIT 1", [JInt(uid)])
        False -> Error("none")
      }
      case row {
        Ok(u) -> auth.strip_password(u)
        Error(_) ->
          case
            db.first(
              "SELECT * FROM users WHERE role = 'admin' ORDER BY id ASC LIMIT 1",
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

fn configure_auth_rbac() -> Nil {
  auth.set_login_redirect("/login")
  auth.configure_resolver(current_user)
  auth.define_gate("manage_board", fn(u, _args) {
    let r = string.lowercase(json.get_str(u, "role", ""))
    r == "admin" || r == "lead"
  })
  auth.define_gate("admin_workspace", fn(u, _args) {
    string.lowercase(json.get_str(u, "role", "")) == "admin"
  })

  permissions.reset()
  permissions.define_role("admin", ["*"])
  permissions.define_role("lead", [
    "tasks.create", "tasks.edit", "tasks.delete", "board.manage_columns",
    "insights.view", "insights.export_csv", "insights.run_cron", "users.manage",
  ])
  permissions.define_role("member", [
    "tasks.create", "tasks.edit", "insights.view", "insights.export_csv",
  ])
  permissions.define_role("viewer", ["insights.view"])
  permissions.configure_role_resolver(fn(u) {
    case json.get_str(u, "role", "") {
      "" -> []
      r -> [string.lowercase(r)]
    }
  })
}

fn configure_live_queue_schedule() -> Nil {
  let guard = fn(u: JVal, _params: List(#(String, String))) {
    u != JNull || current_user() != JNull
  }
  list.each(
    [
      "projects", "columns", "sprints", "tasks", "users", "task_comments",
      "task_attachments", "activities", "_lyn_job_progress",
    ],
    fn(ch) { batteries.live_channel(ch, guard) },
  )
  batteries.live_channel("job:{id}", guard)

  batteries.queue_register("auto_balance_sprint", job_auto_balance)
  batteries.queue_register("export_project_csv", job_export_csv)

  batteries.schedule_reset()
  batteries.schedule_call(
    "prune-live-events",
    "0 * * * *",
    "Prune expired realtime live() cursor events",
    fn() {
      let _ = batteries.live_prune(3600)
      Nil
    },
  )
  batteries.schedule_call(
    "overdue-task-audit",
    "30 8 * * 1-5",
    "Log weekday morning overdue-task audit",
    cron_overdue_audit,
  )
}

fn cron_overdue_audit() -> Nil {
  let today = ffi.date_iso()
  let cnt =
    db.scalar_int(
      "SELECT COUNT(*) FROM tasks t JOIN columns c ON c.id = t.column_id WHERE c.is_done = 0 AND t.due_date IS NOT NULL AND t.due_date <> '' AND t.due_date < ?",
      [JStr(today)],
      0,
    )
  log_activity(
    1,
    0,
    "Cron Scheduler",
    "cron_check",
    "Scheduled overdue audit found "
      <> int.to_string(cnt)
      <> " task(s) past due date",
  )
}

fn job_auto_balance(payload: JVal, job_id: Int) -> Result(JVal, String) {
  let pid = json.get_int(payload, "project_id", 1)
  let actor = json.get_str(payload, "actor", "Lead")
  batteries.queue_report_progress(
    job_id,
    25,
    "Analyzing team capacity...",
    "running",
    JNull,
  )
  let unassigned = case
    db.query(
      "SELECT id, story_points, code FROM tasks WHERE project_id = ? AND (assignee_id IS NULL OR assignee_id = 0) ORDER BY story_points DESC",
      [JInt(pid)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let engineers = case
    db.query(
      "SELECT id, name, capacity_pts FROM users WHERE role IN ('admin', 'lead', 'member') ORDER BY id ASC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let assigned_count = case engineers {
    [] -> 0
    _ ->
      list.index_fold(unassigned, 0, fn(acc, t, idx) {
        let tid = json.get_int(t, "id", 0)
        let eng = case list.drop(engineers, idx % list.length(engineers)) {
          [e, ..] -> e
          [] -> JNull
        }
        let eid = json.get_int(eng, "id", 1)
        let _ =
          db.execute(
            "UPDATE tasks SET assignee_id = ?, updated_at = ? WHERE id = ?",
            [JInt(eid), JInt(ffi.now_sec()), JInt(tid)],
          )
        acc + 1
      })
  }
  let _ = batteries.live_publish("tasks", "balanced", JNull)
  log_activity(
    pid,
    0,
    actor,
    "auto_balance",
    "Auto-balanced "
      <> int.to_string(assigned_count)
      <> " unassigned task(s) across engineers",
  )
  let res =
    JObj([
      #("assignedCount", JInt(assigned_count)),
      #("projectId", JInt(pid)),
    ])
  batteries.queue_report_progress(
    job_id,
    100,
    "Assigned " <> int.to_string(assigned_count) <> " unassigned task(s).",
    "completed",
    res,
  )
  Ok(res)
}

fn job_export_csv(payload: JVal, job_id: Int) -> Result(JVal, String) {
  let pid = json.get_int(payload, "project_id", 1)
  batteries.queue_report_progress(
    job_id,
    30,
    "Exporting tasks to CSV...",
    "running",
    JNull,
  )
  let rows = case
    db.query(
      "SELECT t.code, t.title, c.name AS col_name, t.priority, t.type, t.story_points, COALESCE(u.name, 'Unassigned') AS assignee, COALESCE(t.due_date, '') AS due_date FROM tasks t JOIN columns c ON c.id = t.column_id LEFT JOIN users u ON u.id = t.assignee_id WHERE t.project_id = ? ORDER BY c.position ASC, t.position ASC",
      [JInt(pid)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let csv_rows =
    list.map(rows, fn(r) {
      [
        json.get_str(r, "code", ""),
        json.get_str(r, "title", ""),
        json.get_str(r, "col_name", ""),
        json.get_str(r, "priority", ""),
        json.get_str(r, "type", ""),
        int.to_string(json.get_int(r, "story_points", 0)),
        json.get_str(r, "assignee", ""),
        json.get_str(r, "due_date", ""),
      ]
    })
  let csv =
    csv_doc(
      [
        "Code",
        "Title",
        "Column",
        "Priority",
        "Type",
        "Points",
        "Assignee",
        "Due",
      ],
      csv_rows,
    )
  let out_path =
    files_dir() <> "/exports/job_" <> int.to_string(job_id) <> ".csv"
  let _ = ffi.write_file_utf8(out_path, csv)
  let dl = "/api/exports/" <> int.to_string(job_id) <> "/download"
  let res =
    JObj([#("downloadUrl", JStr(dl)), #("rows", JInt(list.length(rows)))])
  batteries.queue_report_progress(
    job_id,
    100,
    "Exported " <> int.to_string(list.length(rows)) <> " tasks.",
    "completed",
    res,
  )
  Ok(res)
}

fn csv_doc(headers: List(String), rows: List(List(String))) -> String {
  [validation.csv_row(headers), ..list.map(rows, validation.csv_row)]
  |> string.join("\r\n")
}

// ============================================================================
// Data Queries (Shared by SSR Helpers, RPCs, REST Endpoints & Admin)
// ============================================================================

fn find_project(code_raw: String) -> JVal {
  let code = string.uppercase(string.trim(code_raw))
  let target = case code == "" {
    True -> "SFL"
    False -> code
  }
  case
    db.first("SELECT * FROM projects WHERE UPPER(code) = ? LIMIT 1", [
      JStr(target),
    ])
  {
    Ok(p) -> p
    Error(_) ->
      case db.first("SELECT * FROM projects ORDER BY id ASC LIMIT 1", []) {
        Ok(p) -> p
        Error(_) ->
          JObj([
            #("id", JInt(1)),
            #("code", JStr("SFL")),
            #("name", JStr("SprintFlow Core")),
            #("color", JStr("#4f46e5")),
          ])
      }
  }
}

fn list_projects_jval() -> JVal {
  let rows = case
    db.query(
      "SELECT p.*, (SELECT COUNT(*) FROM tasks t JOIN columns c ON c.id = t.column_id WHERE t.project_id = p.id AND c.is_done = 0) AS open_count FROM projects p ORDER BY p.id ASC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  JArr(rows)
}

fn demo_users_jval() -> JVal {
  let rows = case
    db.query(
      "SELECT id, name, email, role, title, avatar_color, capacity_pts FROM users ORDER BY id ASC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  JArr(rows)
}

fn enrich_task_row(r: JVal, today: String) -> JVal {
  let labels_str = json.get_str(r, "labels", "")
  let labels =
    labels_str
    |> string.split(",")
    |> list.map(string.trim)
    |> list.filter(fn(s) { s != "" })
    |> list.map(JStr)
  let chk = case json.parse(json.get_str(r, "checklist_json", "[]")) {
    Ok(JArr(items)) -> items
    _ -> []
  }
  let chk_total = list.length(chk)
  let chk_done = list.count(chk, fn(it) { json.as_bool(json.get(it, "done")) })
  let due = json.get_str(r, "due_date", "")
  let is_overdue =
    due != ""
    && string.compare(due, today) == order.Lt
    && json.get_int(r, "is_done", 0) == 0
  let aname = json.get_str(r, "assignee_name", "")
  let ainit = case aname == "" {
    True -> ""
    False -> html.initials(aname)
  }
  case r {
    JObj(pairs) ->
      JObj(
        pairs
        |> list.key_set("labels", JArr(labels))
        |> list.key_set("checklist", JArr(chk))
        |> list.key_set("checklist_total", JInt(chk_total))
        |> list.key_set("checklist_done", JInt(chk_done))
        |> list.key_set("is_overdue", JBool(is_overdue))
        |> list.key_set("is_done", JBool(json.get_int(r, "is_done", 0) == 1))
        |> list.key_set("assignee_initials", JStr(ainit)),
      )
    other -> other
  }
}

fn load_board_jval(code_raw: String) -> JVal {
  let proj = find_project(code_raw)
  let pid = json.get_int(proj, "id", 1)
  let today = ffi.date_iso()
  let cols = case
    db.query(
      "SELECT * FROM columns WHERE project_id = ? ORDER BY position ASC, id ASC",
      [JInt(pid)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let sprints = case
    db.query(
      "SELECT * FROM sprints WHERE project_id = ? ORDER BY CASE status WHEN 'active' THEN 0 WHEN 'planned' THEN 1 ELSE 2 END, id ASC",
      [JInt(pid)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let raw_tasks = case
    db.query(
      "SELECT t.*, c.name AS col_name, c.is_done AS is_done, u.name AS assignee_name, u.avatar_color AS assignee_color, (SELECT COUNT(*) FROM task_comments tc WHERE tc.task_id = t.id) AS comments_count, (SELECT COUNT(*) FROM task_attachments ta WHERE ta.task_id = t.id) AS attachments_count FROM tasks t JOIN columns c ON c.id = t.column_id LEFT JOIN users u ON u.id = t.assignee_id WHERE t.project_id = ? ORDER BY t.position ASC, t.id ASC",
      [JInt(pid)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let tasks = list.map(raw_tasks, fn(r) { enrich_task_row(r, today) })
  JObj([
    #("project", proj),
    #("projects", list_projects_jval()),
    #("columns", JArr(cols)),
    #("sprints", JArr(sprints)),
    #("tasks", JArr(tasks)),
    #("users", demo_users_jval()),
  ])
}

fn project_metrics_jval(code_raw: String) -> JVal {
  let proj = find_project(code_raw)
  let pid = json.get_int(proj, "id", 1)
  let today = ffi.date_iso()
  let total =
    db.scalar_int(
      "SELECT COUNT(*) FROM tasks WHERE project_id = ?",
      [JInt(pid)],
      0,
    )
  let open_t =
    db.scalar_int(
      "SELECT COUNT(*) FROM tasks t JOIN columns c ON c.id = t.column_id WHERE t.project_id = ? AND c.is_done = 0",
      [JInt(pid)],
      0,
    )
  let total_pts =
    db.scalar_int(
      "SELECT COALESCE(SUM(story_points), 0) FROM tasks WHERE project_id = ?",
      [JInt(pid)],
      0,
    )
  let done_pts =
    db.scalar_int(
      "SELECT COALESCE(SUM(t.story_points), 0) FROM tasks t JOIN columns c ON c.id = t.column_id WHERE t.project_id = ? AND c.is_done = 1",
      [JInt(pid)],
      0,
    )
  let pct = case total_pts > 0 {
    True -> { done_pts * 100 } / total_pts
    False -> 0
  }
  let unassigned =
    db.scalar_int(
      "SELECT COUNT(*) FROM tasks t JOIN columns c ON c.id = t.column_id WHERE t.project_id = ? AND c.is_done = 0 AND (t.assignee_id IS NULL OR t.assignee_id = 0)",
      [JInt(pid)],
      0,
    )
  let overdue =
    db.scalar_int(
      "SELECT COUNT(*) FROM tasks t JOIN columns c ON c.id = t.column_id WHERE t.project_id = ? AND c.is_done = 0 AND t.due_date IS NOT NULL AND t.due_date <> '' AND t.due_date < ?",
      [JInt(pid), JStr(today)],
      0,
    )
  let wip_alerts =
    db.scalar_int(
      "SELECT COUNT(*) FROM columns c WHERE c.project_id = ? AND c.wip_limit > 0 AND (SELECT COUNT(*) FROM tasks t WHERE t.column_id = c.id) > c.wip_limit",
      [JInt(pid)],
      0,
    )
  JObj([
    #("totalTasks", JInt(total)),
    #("openTasks", JInt(open_t)),
    #("totalPoints", JInt(total_pts)),
    #("donePoints", JInt(done_pts)),
    #("completionPct", JInt(pct)),
    #("unassignedTasks", JInt(unassigned)),
    #("overdueTasks", JInt(overdue)),
    #("wipAlerts", JInt(wip_alerts)),
  ])
}

fn load_sprints_jval(code_raw: String) -> JVal {
  let proj = find_project(code_raw)
  let pid = json.get_int(proj, "id", 1)
  let today = ffi.date_iso()
  let raw_tasks = case
    db.query(
      "SELECT t.*, c.name AS col_name, c.is_done AS is_done, u.name AS assignee_name, u.avatar_color AS assignee_color FROM tasks t JOIN columns c ON c.id = t.column_id LEFT JOIN users u ON u.id = t.assignee_id WHERE t.project_id = ? ORDER BY t.position ASC, t.id ASC",
      [JInt(pid)],
    )
  {
    Ok(rs) -> list.map(rs, fn(r) { enrich_task_row(r, today) })
    Error(_) -> []
  }
  let raw_sprints = case
    db.query(
      "SELECT * FROM sprints WHERE project_id = ? ORDER BY CASE status WHEN 'active' THEN 0 WHEN 'planned' THEN 1 ELSE 2 END, id ASC",
      [JInt(pid)],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  let active_sp_id = case
    list.find(raw_sprints, fn(s) { json.get_str(s, "status", "") == "active" })
  {
    Ok(sp) -> json.get_int(sp, "id", 0)
    Error(_) -> 0
  }
  let sprints_with_tasks =
    list.map(raw_sprints, fn(sp) {
      let sid = json.get_int(sp, "id", 0)
      let stasks =
        list.filter(raw_tasks, fn(t) { json.get_int(t, "sprint_id", 0) == sid })
      let total_pts =
        list.fold(stasks, 0, fn(a, t) { a + json.get_int(t, "story_points", 0) })
      let done_pts =
        list.fold(stasks, 0, fn(a, t) {
          case json.as_bool(json.get(t, "is_done")) {
            True -> a + json.get_int(t, "story_points", 0)
            False -> a
          }
        })
      let pct = case total_pts > 0 {
        True -> { done_pts * 100 } / total_pts
        False -> 0
      }
      case sp {
        JObj(pairs) ->
          JObj(
            pairs
            |> list.key_set("tasks", JArr(stasks))
            |> list.key_set("total_pts", JInt(total_pts))
            |> list.key_set("done_pts", JInt(done_pts))
            |> list.key_set("pct", JInt(pct)),
          )
        other -> other
      }
    })
  let backlog =
    list.filter(raw_tasks, fn(t) { json.get_int(t, "sprint_id", 0) == 0 })
  JObj([
    #("project", proj),
    #("projects", list_projects_jval()),
    #("sprints", JArr(sprints_with_tasks)),
    #("backlog", JArr(backlog)),
    #("activeSprintId", JInt(active_sp_id)),
  ])
}

fn load_team_jval() -> JVal {
  let rows = case
    db.query(
      "SELECT u.id, u.name, u.email, u.role, u.title, u.avatar_color, u.capacity_pts, (SELECT COALESCE(SUM(t.story_points), 0) FROM tasks t JOIN columns c ON c.id = t.column_id WHERE t.assignee_id = u.id AND c.is_done = 0) AS open_points, (SELECT COUNT(*) FROM tasks t JOIN columns c ON c.id = t.column_id WHERE t.assignee_id = u.id AND c.is_done = 0) AS open_tasks, (SELECT COUNT(*) FROM tasks t JOIN columns c ON c.id = t.column_id WHERE t.assignee_id = u.id AND c.is_done = 1) AS done_tasks FROM users u ORDER BY u.id ASC",
      [],
    )
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  JObj([#("members", JArr(rows))])
}

fn load_insights_jval(code_raw: String) -> JVal {
  let proj = find_project(code_raw)
  let acts = case
    db.query("SELECT * FROM activities ORDER BY id DESC LIMIT 30", [])
  {
    Ok(rs) -> rs
    Error(_) -> []
  }
  JObj([
    #("project", proj),
    #("activities", JArr(acts)),
    #("schedules", batteries.schedule_list_jval()),
    #("scheduledTasks", batteries.schedule_list_jval()),
  ])
}

fn load_task_detail(task_id: Int) -> Result(JVal, #(Int, String)) {
  case
    db.first(
      "SELECT t.*, c.name AS col_name, c.is_done AS is_done, u.name AS assignee_name, u.avatar_color AS assignee_color FROM tasks t JOIN columns c ON c.id = t.column_id LEFT JOIN users u ON u.id = t.assignee_id WHERE t.id = ?",
      [JInt(task_id)],
    )
  {
    Error(_) -> Error(#(404, "Task not found"))
    Ok(row) -> {
      let enriched = enrich_task_row(row, ffi.date_iso())
      let comments = case
        db.query(
          "SELECT tc.id, tc.task_id, tc.user_id, tc.body, datetime(tc.created_at, 'unixepoch') AS created_at, u.name AS author_name FROM task_comments tc LEFT JOIN users u ON u.id = tc.user_id WHERE tc.task_id = ? ORDER BY tc.id ASC",
          [JInt(task_id)],
        )
      {
        Ok(rs) -> rs
        Error(_) -> []
      }
      let atts = case
        db.query(
          "SELECT id, file_name, mime_type, size_bytes, created_at FROM task_attachments WHERE task_id = ? ORDER BY id DESC",
          [JInt(task_id)],
        )
      {
        Ok(rs) ->
          list.map(rs, fn(a) {
            let aid = json.get_int(a, "id", 0)
            case a {
              JObj(ps) ->
                JObj(list.key_set(
                  ps,
                  "download_url",
                  JStr("/api/attachments/" <> int.to_string(aid) <> "/download"),
                ))
              other -> other
            }
          })
        Error(_) -> []
      }
      case enriched {
        JObj(ps) ->
          Ok(JObj(
            ps
            |> list.key_set("comments", JArr(comments))
            |> list.key_set("attachments", JArr(atts)),
          ))
        other -> Ok(other)
      }
    }
  }
}

fn job_progress_jval(jid: Int) -> JVal {
  case batteries.queue_job_progress(jid) {
    Ok(v) -> {
      let dl = json.get_str(json.get(v, "result"), "downloadUrl", "")
      case v {
        JObj(ps) if dl != "" -> JObj(list.key_set(ps, "downloadUrl", JStr(dl)))
        other -> other
      }
    }
    Error(_) ->
      JObj([
        #("id", JInt(jid)),
        #("name", JStr("Background Job")),
        #("status", JStr("pending")),
        #("progress", JInt(0)),
        #("message", JStr("Queued...")),
      ])
  }
}

fn register_ssr_helpers() -> Nil {
  ssr.register_fn("kanban_current_user", fn(_) { current_user() })
  ssr.register_fn("kanban_demo_users", fn(_) { demo_users_jval() })
  ssr.register_fn("kanban_list_projects", fn(_) { list_projects_jval() })
  ssr.register_fn("kanban_load_board", fn(args) {
    let code = case args {
      [a, ..] -> json.as_str(a)
      [] -> "SFL"
    }
    load_board_jval(code)
  })
  ssr.register_fn("kanban_project_metrics", fn(args) {
    let code = case args {
      [a, ..] -> json.as_str(a)
      [] -> "SFL"
    }
    project_metrics_jval(code)
  })
  ssr.register_fn("kanban_load_sprints", fn(args) {
    let code = case args {
      [a, ..] -> json.as_str(a)
      [] -> "SFL"
    }
    load_sprints_jval(code)
  })
  ssr.register_fn("kanban_load_team", fn(_) { load_team_jval() })
  ssr.register_fn("kanban_load_insights", fn(args) {
    let code = case args {
      [a, ..] -> json.as_str(a)
      [] -> "SFL"
    }
    load_insights_jval(code)
  })
  ssr.register_fn("kanban_owns_job", fn(args) {
    let jid = case args {
      [a, ..] -> json.as_int(a, 0)
      [] -> 0
    }
    JBool(batteries.queue_is_owner(jid, current_user()))
  })
  ssr.register_fn("kanban_job_progress", fn(args) {
    let jid = case args {
      [a, ..] -> json.as_int(a, 0)
      [] -> 0
    }
    job_progress_jval(jid)
  })
}

// ============================================================================
// 27 RPC Actions
// ============================================================================

/// Who may call what. The framework checks it before the function runs.
fn guard_of(name: String) -> RouteAttrs {
  let open = rpc.empty_attrs()
  case name {
    "delete_kanban_task"
    | "save_column"
    | "create_sprint"
    | "transition_sprint"
    | "send_sprint_digest"
    | "dispatch_auto_balance"
    | "trigger_scheduled_tasks" ->
      RouteAttrs(..open, abilities: ["manage_board"])
    "move_kanban_task"
    | "quick_create_task"
    | "update_kanban_task"
    | "add_checklist_item"
    | "toggle_checklist_item"
    | "add_task_comment"
    | "assign_task_sprint"
    | "dispatch_project_export"
    | "process_kanban_jobs" -> RouteAttrs(..open, require_auth: True)
    "sign_in_user" -> RouteAttrs(..open, rate_limit: Ok(#(20, 60)))
    _ -> open
  }
}

fn reg_rpc(
  name: String,
  params: List(ParamSpec),
  handler: fn(List(JVal), Request) -> Result(JVal, #(Int, String)),
) -> Nil {
  rpc.register(RpcSpec(
    name: name,
    params: params,
    attrs: guard_of(name),
    source_file: "examples/kanban/src/kanban_app.gleam",
    handler: handler,
  ))
}

fn p_int(name: String) -> ParamSpec {
  ParamSpec(name: name, param_type: "int", optional: False, default: JInt(0))
}

fn p_int_opt(name: String, d: Int) -> ParamSpec {
  ParamSpec(name: name, param_type: "int", optional: True, default: JInt(d))
}

fn p_str(name: String) -> ParamSpec {
  ParamSpec(
    name: name,
    param_type: "string",
    optional: False,
    default: JStr(""),
  )
}

fn p_str_opt(name: String, d: String) -> ParamSpec {
  ParamSpec(name: name, param_type: "string", optional: True, default: JStr(d))
}

fn arg_int(args: List(JVal), idx: Int, def: Int) -> Int {
  case list.drop(args, idx) {
    [v, ..] -> json.as_int(v, def)
    [] -> def
  }
}

fn arg_str(args: List(JVal), idx: Int, def: String) -> String {
  case list.drop(args, idx) {
    [v, ..] -> json.as_str(v)
    [] -> def
  }
}

fn check_password(email: String, password: String) -> Result(JVal, Nil) {
  case
    db.first("SELECT * FROM users WHERE LOWER(email) = LOWER(?)", [JStr(email)])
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
  auth.session_put("kanban_uid", JInt(json.get_int(u, "id", 0)))
  auth.session_put("kanban_signed_out", JInt(0))
  auth.set_user(u)
}

fn register_rpcs() -> Nil {
  reg_rpc("list_projects", [], fn(_, _) { Ok(list_projects_jval()) })
  reg_rpc("load_kanban_board", [p_str_opt("projectCode", "SFL")], fn(args, _) {
    Ok(load_board_jval(arg_str(args, 0, "SFL")))
  })
  reg_rpc("get_project_metrics", [p_str_opt("projectCode", "SFL")], fn(args, _) {
    Ok(project_metrics_jval(arg_str(args, 0, "SFL")))
  })
  // A demo feature: look at the board as somebody else, without a password.
  reg_rpc("switch_user", [p_int("userId")], fn(args, req) {
    case
      db.first("SELECT * FROM users WHERE id = ?", [JInt(arg_int(args, 0, 0))])
    {
      Error(_) -> Error(#(404, "User not found"))
      Ok(u) -> {
        let clean = auth.strip_password(u)
        let _ = auth.session_regenerate(req)
        become(clean)
        Ok(clean)
      }
    }
  })
  reg_rpc("sign_in_user", [p_str("email"), p_str("password")], fn(args, req) {
    let email = string.trim(arg_str(args, 0, ""))
    case auth.signin_allowed(email, req) {
      False -> Error(#(429, "Too many tries. Wait a minute."))
      True ->
        case check_password(email, arg_str(args, 1, "")) {
          Error(_) -> {
            auth.signin_failed(email, req)
            Error(#(401, "Invalid email or password."))
          }
          Ok(u) -> {
            let _ = auth.session_regenerate(req)
            become(u)
            Ok(JObj([#("ok", JBool(True)), #("user", u)]))
          }
        }
    }
  })
  reg_rpc("sign_out_user", [], fn(_, _) {
    auth.session_destroy()
    // Signed out on purpose: don't start again as the demo's default user
    auth.session_put("kanban_signed_out", JInt(1))
    auth.set_user(JNull)
    Ok(JObj([#("ok", JBool(True))]))
  })
  reg_rpc(
    "quick_create_task",
    [
      p_int("projectId"),
      p_int("columnId"),
      p_str("title"),
      p_int_opt("sprintId", 0),
    ],
    fn(args, _) {
      let pid = arg_int(args, 0, 1)
      let cid = arg_int(args, 1, 1)
      let title = string.trim(arg_str(args, 2, ""))
      let sp_id = arg_int(args, 3, 0)
      case title == "" {
        True -> Error(#(422, "Task title is required"))
        False -> {
          let proj = case
            db.first("SELECT code, next_seq FROM projects WHERE id = ?", [
              JInt(pid),
            ])
          {
            Ok(r) -> r
            Error(_) -> JObj([#("code", JStr("SFL")), #("next_seq", JInt(200))])
          }
          let seq = json.get_int(proj, "next_seq", 200)
          let code =
            json.get_str(proj, "code", "SFL") <> "-" <> int.to_string(seq)
          let _ =
            db.execute("UPDATE projects SET next_seq = ? WHERE id = ?", [
              JInt(seq + 1),
              JInt(pid),
            ])
          let max_pos =
            db.scalar_int(
              "SELECT COALESCE(MAX(position), -1) FROM tasks WHERE column_id = ?",
              [JInt(cid)],
              -1,
            )
          let tid =
            insert_task(
              pid,
              cid,
              sp_id,
              code,
              title,
              "",
              "medium",
              "feature",
              3,
              0,
              "",
              "",
              max_pos + 1,
              "[]",
            )
          let actor = json.get_str(current_user(), "name", "Team")
          log_activity(
            pid,
            tid,
            actor,
            "task_created",
            "Created " <> code <> " · " <> title,
          )
          let _ = batteries.live_publish("tasks", "created", JNull)
          let _ = batteries.live_publish("projects", "updated", JNull)
          Ok(JObj([#("id", JInt(tid)), #("code", JStr(code))]))
        }
      }
    },
  )
  reg_rpc(
    "move_kanban_task",
    [p_int("taskId"), p_int("targetColumnId"), p_int_opt("beforeTaskId", 0)],
    fn(args, _) {
      let tid = arg_int(args, 0, 0)
      let col_id = arg_int(args, 1, 0)
      let before_id = arg_int(args, 2, 0)
      case
        db.first("SELECT project_id, code FROM tasks WHERE id = ?", [
          JInt(tid),
        ])
      {
        Error(_) -> Error(#(404, "Task not found"))
        Ok(t) -> {
          let pid = json.get_int(t, "project_id", 1)
          let code = json.get_str(t, "code", "")
          let col_tasks = case
            db.query(
              "SELECT id FROM tasks WHERE column_id = ? AND id <> ? ORDER BY position ASC, id ASC",
              [JInt(col_id), JInt(tid)],
            )
          {
            Ok(rs) -> list.map(rs, fn(r) { json.get_int(r, "id", 0) })
            Error(_) -> []
          }
          let ordered = insert_before(col_tasks, before_id, tid)
          let _ =
            db.execute(
              "UPDATE tasks SET column_id = ?, updated_at = ? WHERE id = ?",
              [JInt(col_id), JInt(ffi.now_sec()), JInt(tid)],
            )
          list.index_map(ordered, fn(id_val, pos) {
            let _ =
              db.execute("UPDATE tasks SET position = ? WHERE id = ?", [
                JInt(pos),
                JInt(id_val),
              ])
            Nil
          })
          let actor = json.get_str(current_user(), "name", "Team")
          log_activity(pid, tid, actor, "task_moved", "Moved " <> code)
          let _ = batteries.live_publish("tasks", "moved", JNull)
          let _ = batteries.live_publish("projects", "updated", JNull)
          Ok(JObj([#("ok", JBool(True))]))
        }
      }
    },
  )
  reg_rpc("get_task_detail", [p_int("taskId")], fn(args, _) {
    load_task_detail(arg_int(args, 0, 0))
  })
  reg_rpc(
    "update_kanban_task",
    [
      p_int("taskId"),
      p_str("title"),
      p_str("desc"),
      p_int("colId"),
      p_int("sprintId"),
      p_str("priority"),
      p_str("type"),
      p_int("points"),
      p_int("assigneeId"),
      p_str("dueDate"),
      p_str("labels"),
    ],
    fn(args, _) {
      let tid = arg_int(args, 0, 0)
      let title = string.trim(arg_str(args, 1, ""))
      let desc = arg_str(args, 2, "")
      let col_id = arg_int(args, 3, 1)
      let sp_id = arg_int(args, 4, 0)
      let prio = arg_str(args, 5, "medium")
      let typ = arg_str(args, 6, "feature")
      let pts = arg_int(args, 7, 3)
      let ass_id = arg_int(args, 8, 0)
      let due = arg_str(args, 9, "")
      let labels = arg_str(args, 10, "")
      case title == "" {
        True -> Error(#(422, "Title is required"))
        False -> {
          let sp_v = case sp_id > 0 {
            True -> JInt(sp_id)
            False -> JNull
          }
          let ass_v = case ass_id > 0 {
            True -> JInt(ass_id)
            False -> JNull
          }
          let _ =
            db.execute(
              "UPDATE tasks SET title = ?, description = ?, column_id = ?, sprint_id = ?, priority = ?, type = ?, story_points = ?, assignee_id = ?, due_date = ?, labels = ?, updated_at = ? WHERE id = ?",
              [
                JStr(title),
                JStr(desc),
                JInt(col_id),
                sp_v,
                JStr(prio),
                JStr(typ),
                JInt(pts),
                ass_v,
                JStr(due),
                JStr(labels),
                JInt(ffi.now_sec()),
                JInt(tid),
              ],
            )
          let _ = batteries.live_publish("tasks", "updated", JNull)
          let _ = batteries.live_publish("sprints", "updated", JNull)
          Ok(JObj([#("ok", JBool(True))]))
        }
      }
    },
  )
  reg_rpc("delete_kanban_task", [p_int("taskId")], fn(args, _) {
    let tid = arg_int(args, 0, 0)
    let _ =
      db.execute("DELETE FROM task_comments WHERE task_id = ?", [JInt(tid)])
    let _ =
      db.execute("DELETE FROM task_attachments WHERE task_id = ?", [JInt(tid)])
    let _ = db.execute("DELETE FROM tasks WHERE id = ?", [JInt(tid)])
    let _ = batteries.live_publish("tasks", "deleted", JNull)
    let _ = batteries.live_publish("projects", "updated", JNull)
    Ok(JObj([#("ok", JBool(True))]))
  })
  reg_rpc("add_checklist_item", [p_int("taskId"), p_str("text")], fn(args, _) {
    let tid = arg_int(args, 0, 0)
    let txt = string.trim(arg_str(args, 1, ""))
    let cur = case
      db.first("SELECT checklist_json FROM tasks WHERE id = ?", [JInt(tid)])
    {
      Ok(r) ->
        case json.parse(json.get_str(r, "checklist_json", "[]")) {
          Ok(JArr(xs)) -> xs
          _ -> []
        }
      Error(_) -> []
    }
    let next =
      list.append(cur, [JObj([#("text", JStr(txt)), #("done", JBool(False))])])
    let _ =
      db.execute(
        "UPDATE tasks SET checklist_json = ?, updated_at = ? WHERE id = ?",
        [JStr(json.encode(JArr(next))), JInt(ffi.now_sec()), JInt(tid)],
      )
    let _ = batteries.live_publish("tasks", "updated", JNull)
    Ok(JArr(next))
  })
  reg_rpc(
    "toggle_checklist_item",
    [p_int("taskId"), p_int("index")],
    fn(args, _) {
      let tid = arg_int(args, 0, 0)
      let idx = arg_int(args, 1, -1)
      let cur = case
        db.first("SELECT checklist_json FROM tasks WHERE id = ?", [
          JInt(tid),
        ])
      {
        Ok(r) ->
          case json.parse(json.get_str(r, "checklist_json", "[]")) {
            Ok(JArr(xs)) -> xs
            _ -> []
          }
        Error(_) -> []
      }
      let next =
        list.index_map(cur, fn(item, i) {
          case i == idx {
            False -> item
            True ->
              JObj([
                #("text", JStr(json.get_str(item, "text", ""))),
                #("done", JBool(!json.as_bool(json.get(item, "done")))),
              ])
          }
        })
      let _ =
        db.execute(
          "UPDATE tasks SET checklist_json = ?, updated_at = ? WHERE id = ?",
          [JStr(json.encode(JArr(next))), JInt(ffi.now_sec()), JInt(tid)],
        )
      let _ = batteries.live_publish("tasks", "updated", JNull)
      Ok(JArr(next))
    },
  )
  reg_rpc("add_task_comment", [p_int("taskId"), p_str("body")], fn(args, _) {
    let tid = arg_int(args, 0, 0)
    let body = string.trim(arg_str(args, 1, ""))
    let uid = json.get_int(current_user(), "id", 1)
    let _ =
      db.execute(
        "INSERT INTO task_comments (task_id, user_id, body, created_at) VALUES (?, ?, ?, ?)",
        [JInt(tid), JInt(uid), JStr(body), JInt(ffi.now_sec())],
      )
    let _ = batteries.live_publish("tasks", "commented", JNull)
    Ok(JObj([#("ok", JBool(True))]))
  })
  reg_rpc(
    "save_column",
    [
      p_int("projectId"),
      p_int("colId"),
      p_str("name"),
      p_str("color"),
      p_int("wipLimit"),
    ],
    fn(args, _) {
      case permissions.allowed("board.manage_columns") {
        False -> Error(#(403, "Requires board.manage_columns permission"))
        True -> {
          let pid = arg_int(args, 0, 1)
          let cid = arg_int(args, 1, 0)
          let name = string.trim(arg_str(args, 2, ""))
          let color = arg_str(args, 3, "#6366f1")
          let wip = int.max(0, arg_int(args, 4, 0))
          case name == "" {
            True -> Error(#(422, "Column name is required"))
            False -> {
              case cid > 0 {
                True -> {
                  let _ =
                    db.execute(
                      "UPDATE columns SET name = ?, color = ?, wip_limit = ? WHERE id = ?",
                      [JStr(name), JStr(color), JInt(wip), JInt(cid)],
                    )
                  Nil
                }
                False -> {
                  let pos =
                    db.scalar_int(
                      "SELECT COALESCE(MAX(position), -1) + 1 FROM columns WHERE project_id = ?",
                      [JInt(pid)],
                      4,
                    )
                  let slug = string.lowercase(string.replace(name, " ", "_"))
                  let _ =
                    db.execute(
                      "INSERT INTO columns (project_id, slug, name, color, wip_limit, position, is_done) VALUES (?, ?, ?, ?, ?, ?, 0)",
                      [
                        JInt(pid),
                        JStr(slug),
                        JStr(name),
                        JStr(color),
                        JInt(wip),
                        JInt(pos),
                      ],
                    )
                  Nil
                }
              }
              let _ = batteries.live_publish("columns", "saved", JNull)
              Ok(JObj([#("ok", JBool(True))]))
            }
          }
        }
      }
    },
  )
  reg_rpc(
    "load_sprints_overview",
    [p_str_opt("projectCode", "SFL")],
    fn(args, _) { Ok(load_sprints_jval(arg_str(args, 0, "SFL"))) },
  )
  reg_rpc(
    "assign_task_sprint",
    [p_int("taskId"), p_int("sprintId")],
    fn(args, _) {
      let tid = arg_int(args, 0, 0)
      let sp_id = arg_int(args, 1, 0)
      let sv = case sp_id > 0 {
        True -> JInt(sp_id)
        False -> JNull
      }
      let _ =
        db.execute(
          "UPDATE tasks SET sprint_id = ?, updated_at = ? WHERE id = ?",
          [sv, JInt(ffi.now_sec()), JInt(tid)],
        )
      let _ = batteries.live_publish("sprints", "assigned", JNull)
      let _ = batteries.live_publish("tasks", "assigned", JNull)
      Ok(JObj([#("ok", JBool(True))]))
    },
  )
  reg_rpc(
    "create_sprint",
    [
      p_int("projectId"),
      p_str("name"),
      p_str("goal"),
      p_str("start"),
      p_str("end"),
    ],
    fn(args, _) {
      let pid = arg_int(args, 0, 1)
      let name = string.trim(arg_str(args, 1, ""))
      let goal = arg_str(args, 2, "")
      let s_dt = arg_str(args, 3, ffi.date_iso())
      let e_dt = arg_str(args, 4, ffi.date_add_days(14))
      case name == "" {
        True -> Error(#(422, "Sprint name is required"))
        False -> {
          let sid = insert_sprint(pid, name, goal, s_dt, e_dt, "planned")
          let _ = batteries.live_publish("sprints", "created", JNull)
          Ok(JObj([#("id", JInt(sid))]))
        }
      }
    },
  )
  reg_rpc(
    "transition_sprint",
    [p_int("sprintId"), p_str("status")],
    fn(args, _) {
      let sid = arg_int(args, 0, 0)
      let status = arg_str(args, 1, "active")
      let pid =
        db.scalar_int(
          "SELECT project_id FROM sprints WHERE id = ?",
          [JInt(sid)],
          1,
        )
      let rolled = case status {
        "active" -> {
          let _ =
            db.execute(
              "UPDATE sprints SET status = 'completed' WHERE project_id = ? AND status = 'active' AND id <> ?",
              [JInt(pid), JInt(sid)],
            )
          let _ =
            db.execute("UPDATE sprints SET status = 'active' WHERE id = ?", [
              JInt(sid),
            ])
          0
        }
        "completed" -> {
          let _ =
            db.execute("UPDATE sprints SET status = 'completed' WHERE id = ?", [
              JInt(sid),
            ])
          let next_sp =
            db.scalar_int(
              "SELECT id FROM sprints WHERE project_id = ? AND status = 'planned' ORDER BY id ASC LIMIT 1",
              [JInt(pid)],
              0,
            )
          let unfinished =
            db.scalar_int(
              "SELECT COUNT(*) FROM tasks t JOIN columns c ON c.id = t.column_id WHERE t.sprint_id = ? AND c.is_done = 0",
              [JInt(sid)],
              0,
            )
          let next_v = case next_sp > 0 {
            True -> JInt(next_sp)
            False -> JNull
          }
          let _ =
            db.execute(
              "UPDATE tasks SET sprint_id = ? WHERE sprint_id = ? AND column_id IN (SELECT id FROM columns WHERE is_done = 0)",
              [next_v, JInt(sid)],
            )
          unfinished
        }
        _ -> 0
      }
      let _ = batteries.live_publish("sprints", "transitioned", JNull)
      let _ = batteries.live_publish("tasks", "rolled_over", JNull)
      Ok(JObj([#("ok", JBool(True)), #("rolledOver", JInt(rolled))]))
    },
  )
  reg_rpc("load_team_workload", [], fn(_, _) { Ok(load_team_jval()) })
  reg_rpc("send_sprint_digest", [p_str("email")], fn(args, _) {
    let to = string.trim(arg_str(args, 0, "maya@sprintflow.io"))
    let _ = batteries.mail_fake()
    case
      batteries.mail_send(
        to,
        "SprintFlow Weekly Digest",
        "Here is your latest sprint summary from SprintFlow on BEAM.",
      )
    {
      Error(e) -> Error(#(422, e))
      Ok(_) ->
        Ok(
          JObj([
            #("ok", JBool(True)),
            #("message", JStr("Sent sprint digest to " <> to)),
          ]),
        )
    }
  })
  reg_rpc("load_insights", [p_str_opt("projectCode", "SFL")], fn(args, _) {
    Ok(load_insights_jval(arg_str(args, 0, "SFL")))
  })
  reg_rpc("dispatch_auto_balance", [p_int("projectId")], fn(args, _) {
    let pid = arg_int(args, 0, 1)
    let u = current_user()
    let uid = int.to_string(json.get_int(u, "id", 1))
    let actor = json.get_str(u, "name", "Lead")
    case
      batteries.queue_dispatch(
        "auto_balance_sprint",
        JObj([#("project_id", JInt(pid)), #("actor", JStr(actor))]),
        "default",
        0,
        uid,
      )
    {
      Ok(jid) -> Ok(JObj([#("jobId", JInt(jid))]))
      Error(e) -> Error(#(500, e))
    }
  })
  reg_rpc("dispatch_project_export", [p_int("projectId")], fn(args, _) {
    let pid = arg_int(args, 0, 1)
    let u = current_user()
    let uid = int.to_string(json.get_int(u, "id", 1))
    case
      batteries.queue_dispatch(
        "export_project_csv",
        JObj([#("project_id", JInt(pid))]),
        "default",
        0,
        uid,
      )
    {
      Ok(jid) -> Ok(JObj([#("jobId", JInt(jid))]))
      Error(e) -> Error(#(500, e))
    }
  })
  reg_rpc("process_kanban_jobs", [p_int_opt("max", 5)], fn(args, _) {
    let max_j = arg_int(args, 0, 5)
    let n = batteries.queue_work("default", max_j)
    Ok(JObj([#("processed", JInt(n))]))
  })
  reg_rpc("trigger_scheduled_tasks", [], fn(_, _) {
    let n = batteries.schedule_run_all()
    Ok(JObj([#("ran", JInt(n))]))
  })
  reg_rpc("job_progress", [p_int("jobId")], fn(args, _) {
    let jid = arg_int(args, 0, 0)
    case batteries.queue_is_owner(jid, current_user()) {
      False -> Error(#(403, "Forbidden: job belongs to another user"))
      True -> Ok(job_progress_jval(jid))
    }
  })
}

fn insert_before(xs: List(Int), before_id: Int, target: Int) -> List(Int) {
  case before_id <= 0 {
    True -> list.append(xs, [target])
    False -> do_insert_before(xs, before_id, target, False, [])
  }
}

fn do_insert_before(
  xs: List(Int),
  before_id: Int,
  target: Int,
  inserted: Bool,
  acc: List(Int),
) -> List(Int) {
  case xs {
    [] ->
      case inserted {
        True -> list.reverse(acc)
        False -> list.reverse([target, ..acc])
      }
    [x, ..rest] if x == before_id ->
      do_insert_before(rest, before_id, target, True, [x, target, ..acc])
    [x, ..rest] ->
      do_insert_before(rest, before_id, target, inserted, [x, ..acc])
  }
}

// ============================================================================
// 12 REST Endpoints
// ============================================================================

fn register_endpoints(app_id: String) -> Nil {
  let empty = rpc.empty_attrs()
  let member = RouteAttrs(..empty, require_auth: True)
  let admins = RouteAttrs(..empty, abilities: ["admin_workspace"])
  app.add_endpoint(
    app_id,
    "GET",
    "/api/projects/{code}/export.csv",
    "export_project_csv_direct",
    member,
    [],
    fn(_req, params) {
      let code = case list.key_find(params, "code") {
        Ok(v) -> json.as_str(v)
        Error(_) -> "SFL"
      }
      let proj = find_project(code)
      let pid = json.get_int(proj, "id", 1)
      let rows = case
        db.query(
          "SELECT t.code, t.title, c.name AS col_name, t.priority, t.story_points FROM tasks t JOIN columns c ON c.id = t.column_id WHERE t.project_id = ? ORDER BY c.position ASC, t.position ASC",
          [JInt(pid)],
        )
      {
        Ok(rs) -> rs
        Error(_) -> []
      }
      let csv =
        csv_doc(
          ["Code", "Title", "Column", "Priority", "Points"],
          list.map(rows, fn(r) {
            [
              json.get_str(r, "code", ""),
              json.get_str(r, "title", ""),
              json.get_str(r, "col_name", ""),
              json.get_str(r, "priority", ""),
              int.to_string(json.get_int(r, "story_points", 0)),
            ]
          }),
        )
      http.response_text(csv, 200)
      |> http.set_header("Content-Type", "text/csv; charset=utf-8")
      |> http.set_header(
        "Content-Disposition",
        "attachment; filename=\""
          <> json.get_str(proj, "code", "SFL")
          <> "-board.csv\"",
      )
    },
  )

  app.add_endpoint(
    app_id,
    "POST",
    "/api/tasks/{taskId}/attachments",
    "upload_task_attachment",
    member,
    [#("taskId", "int")],
    fn(req, params) {
      let tid = case list.key_find(params, "taskId") {
        Ok(v) -> json.as_int(v, 0)
        Error(_) -> 0
      }
      let known = db.first("SELECT id FROM tasks WHERE id = ?", [JInt(tid)])
      case req.files {
        _ if known == Error("Not found") ->
          http.response_json(JObj([#("error", JStr("Task not found"))]), 404)
        [] ->
          http.response_json(JObj([#("error", JStr("No file uploaded"))]), 422)
        [f, ..] -> {
          let sniffed = html.sniff_mime(f.data, f.filename)
          let allowed =
            list.contains(
              [
                "image/png",
                "image/jpeg",
                "image/gif",
                "image/webp",
                "application/pdf",
                "text/plain",
                "text/csv",
              ],
              sniffed,
            )
          case allowed {
            False ->
              http.response_json(
                JObj([#("error", JStr("Disallowed file type: " <> sniffed))]),
                422,
              )
            True -> {
              let safe_name =
                crypto.random_hex(8)
                <> "_"
                <> string.replace(f.filename, "/", "_")
              let save_path = files_dir() <> "/attachments/" <> safe_name
              let _ = ffi.write_file_bin(save_path, f.data)
              let uid = json.get_int(current_user(), "id", 1)
              let aid = case
                db.insert_get_id(
                  "INSERT INTO task_attachments (task_id, user_id, file_name, storage_path, mime_type, size_bytes, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                  [
                    JInt(tid),
                    JInt(uid),
                    JStr(f.filename),
                    JStr(save_path),
                    JStr(sniffed),
                    JInt(ffi.bin_size(f.data)),
                    JInt(ffi.now_sec()),
                  ],
                )
              {
                Ok(i) -> i
                Error(_) -> 0
              }
              let _ =
                batteries.live_publish("tasks", "attachment_uploaded", JNull)
              http.response_json(
                JObj([
                  #("ok", JBool(True)),
                  #("id", JInt(aid)),
                  #("file_name", JStr(f.filename)),
                  #("mime_type", JStr(sniffed)),
                  #(
                    "download_url",
                    JStr(
                      "/api/attachments/" <> int.to_string(aid) <> "/download",
                    ),
                  ),
                ]),
                201,
              )
            }
          }
        }
      }
    },
  )

  app.add_endpoint(
    app_id,
    "GET",
    "/api/attachments/{id}/download",
    "download_attachment",
    member,
    [#("id", "int")],
    fn(_req, params) {
      let aid = case list.key_find(params, "id") {
        Ok(v) -> json.as_int(v, 0)
        Error(_) -> 0
      }
      case
        db.first("SELECT * FROM task_attachments WHERE id = ?", [JInt(aid)])
      {
        Error(_) -> http.response_text("Attachment not found", 404)
        Ok(att) ->
          case ffi.read_file_bin(json.get_str(att, "storage_path", "")) {
            Error(_) -> http.response_text("File missing", 404)
            Ok(bin) ->
              http.Response(
                status: 200,
                headers: [
                  #(
                    "Content-Type",
                    json.get_str(att, "mime_type", "application/octet-stream"),
                  ),
                  #(
                    "Content-Disposition",
                    "attachment; filename=\""
                      <> string.replace(
                      json.get_str(att, "file_name", "file"),
                      "\"",
                      "",
                    )
                      <> "\"",
                  ),
                  #("X-Content-Type-Options", "nosniff"),
                ],
                body: bin,
              )
          }
      }
    },
  )

  app.add_endpoint(
    app_id,
    "GET",
    "/api/exports/{jobId}/download",
    "download_export",
    member,
    [#("jobId", "int")],
    fn(_req, params) {
      let jid = case list.key_find(params, "jobId") {
        Ok(v) -> json.as_int(v, 0)
        Error(_) -> 0
      }
      case batteries.queue_is_owner(jid, current_user()) {
        False -> http.response_json(JObj([#("error", JStr("Forbidden"))]), 403)
        True -> {
          let p = files_dir() <> "/exports/job_" <> int.to_string(jid) <> ".csv"
          case ffi.read_file_utf8(p) {
            Error(_) -> http.response_text("Export not found", 404)
            Ok(csv) ->
              http.response_text(csv, 200)
              |> http.set_header("Content-Type", "text/csv; charset=utf-8")
              |> http.set_header(
                "Content-Disposition",
                "attachment; filename=\"sprintflow-export-"
                  <> int.to_string(jid)
                  <> ".csv\"",
              )
          }
        }
      }
    },
  )

  // Admin REST endpoints
  app.add_endpoint(
    app_id,
    "GET",
    "/api/admin/users",
    "list_admin_users",
    admins,
    [],
    fn(_, _) { http.response_json(JObj([#("rows", demo_users_jval())]), 200) },
  )
  app.add_endpoint(
    app_id,
    "POST",
    "/api/admin/users",
    "create_admin_user",
    admins,
    [],
    fn(_req, params) {
      let name = case list.key_find(params, "name") {
        Ok(v) -> string.trim(json.as_str(v))
        Error(_) -> ""
      }
      let email = case list.key_find(params, "email") {
        Ok(v) -> string.trim(json.as_str(v))
        Error(_) -> ""
      }
      let role = case list.key_find(params, "role") {
        Ok(v) -> json.as_str(v)
        Error(_) -> "member"
      }
      case name == "" || email == "" {
        True ->
          http.response_json(
            JObj([#("error", JStr("Name and email required"))]),
            422,
          )
        False -> {
          let pw = crypto.hash_password("demo1234")
          let _ =
            db.execute(
              "INSERT INTO users (name, email, password_hash, role, title, avatar_color, capacity_pts) VALUES (?, ?, ?, ?, 'Engineer', '#6366f1', 20)",
              [JStr(name), JStr(email), JStr(pw), JStr(role)],
            )
          http.response_json(JObj([#("ok", JBool(True))]), 201)
        }
      }
    },
  )
  app.add_endpoint(
    app_id,
    "POST",
    "/api/admin/users/import",
    "import_users_csv",
    admins,
    [],
    fn(req, _) {
      let raw = case req.files {
        [f, ..] ->
          case ffi.utf8_from_bin(f.data) {
            Ok(s) -> s
            Error(_) -> ""
          }
        [] -> http.body_text(req)
      }
      let #(_, rows) = validation.csv_parse(raw)
      http.response_json(JObj([#("imported", JInt(list.length(rows)))]), 200)
    },
  )
  app.add_endpoint(
    app_id,
    "GET",
    "/api/admin/tasks",
    "list_admin_tasks",
    admins,
    [],
    fn(_, _) {
      let rows = case
        db.query(
          "SELECT code, title, priority, story_points, due_date FROM tasks ORDER BY id DESC LIMIT 100",
          [],
        )
      {
        Ok(rs) -> rs
        Error(_) -> []
      }
      http.response_json(JObj([#("rows", JArr(rows))]), 200)
    },
  )
  app.add_endpoint(
    app_id,
    "POST",
    "/api/admin/tasks/import",
    "import_tasks_csv",
    admins,
    [],
    fn(req, _) {
      let raw = case req.files {
        [f, ..] ->
          case ffi.utf8_from_bin(f.data) {
            Ok(s) -> s
            Error(_) -> ""
          }
        [] -> http.body_text(req)
      }
      let #(_, rows) = validation.csv_parse(raw)
      http.response_json(JObj([#("imported", JInt(list.length(rows)))]), 200)
    },
  )
  app.add_endpoint(
    app_id,
    "GET",
    "/api/admin/activities",
    "list_admin_activities",
    admins,
    [],
    fn(_, _) {
      let rows = case
        db.query(
          "SELECT actor_name AS actor, action, summary, created_at AS at FROM activities ORDER BY id DESC LIMIT 50",
          [],
        )
      {
        Ok(rs) -> rs
        Error(_) -> []
      }
      http.response_json(JObj([#("rows", JArr(rows))]), 200)
    },
  )
  app.add_endpoint(
    app_id,
    "POST",
    "/api/admin/ops/overdue-audit",
    "admin_run_overdue_audit",
    admins,
    [],
    fn(_, _) {
      cron_overdue_audit()
      http.response_json(
        JObj([
          #("ok", JBool(True)),
          #("message", JStr("Overdue task audit completed")),
        ]),
        200,
      )
    },
  )
  app.add_endpoint(
    app_id,
    "GET",
    "/api/health",
    "kanban_health",
    empty,
    [],
    fn(_, _) {
      http.response_json(
        JObj([#("ok", JBool(True)), #("app", JStr("sprintflow"))]),
        200,
      )
    },
  )
}

// ============================================================================
// Application Admin Console (4 Groups, 13 Panels)
// ============================================================================

fn register_admin(app_id: String) -> Nil {
  admin.reset()
  app.enable_admin(app_id, "SprintFlow Admin")
  admin.use_accounts(admin.Accounts(
    attempt: check_password,
    admins: fn() {
      db.query("SELECT * FROM users WHERE role = 'admin' ORDER BY id", [])
      |> result.unwrap([])
      |> list.map(auth.strip_password)
    },
    sign_in: become,
  ))

  admin.group("Dashboard", "📊", 1, "Workspace KPIs and distribution charts")
  admin.group("Team & Projects", "👥", 2, "Users, roles, and CSV imports")
  admin.group("Tasks & Audit", "📋", 3, "Project tasks and audit trail")
  admin.group(
    "Operations",
    "⚡",
    4,
    "Queue worker, cron audits, and live hub maintenance",
  )

  admin.register(
    AdminPanel(
      id: "admin_kpis",
      group: "Dashboard",
      panel_type: "metrics",
      title: "Workspace KPIs",
      description: "Live workspace counters",
      order: 1,
      columns: [],
      permission: "",
      danger: False,
      confirm: "",
      handler: fn(_, _) { Ok(project_metrics_jval("SFL")) },
    ),
  )
  admin.register(
    AdminPanel(
      id: "admin_projects_table",
      group: "Dashboard",
      panel_type: "table",
      title: "Active Projects",
      description: "Projects and open task totals",
      order: 2,
      columns: ["code", "name", "open_count"],
      permission: "",
      danger: False,
      confirm: "",
      handler: fn(_, _) { Ok(JObj([#("rows", list_projects_jval())])) },
    ),
  )
  admin.register(
    AdminPanel(
      id: "admin_column_chart",
      group: "Dashboard",
      panel_type: "chart",
      title: "Tasks by Column",
      description: "Distribution of tasks across Kanban columns",
      order: 3,
      columns: [],
      permission: "",
      danger: False,
      confirm: "",
      handler: fn(_, _) {
        let rows = case
          db.query(
            "SELECT c.name AS label, COUNT(t.id) AS value FROM columns c LEFT JOIN tasks t ON t.column_id = c.id WHERE c.project_id = 1 GROUP BY c.id ORDER BY c.position ASC",
            [],
          )
        {
          Ok(rs) -> rs
          Error(_) -> []
        }
        Ok(JObj([#("series", JArr(rows))]))
      },
    ),
  )
  admin.register(
    AdminPanel(
      id: "admin_users_table",
      group: "Team & Projects",
      panel_type: "table",
      title: "Workspace Users",
      description: "All workspace members and capacities",
      order: 1,
      columns: ["id", "name", "email", "role", "title", "capacity_pts"],
      permission: "",
      danger: False,
      confirm: "",
      handler: fn(_, _) { Ok(JObj([#("rows", demo_users_jval())])) },
    ),
  )
  admin.register(
    AdminPanel(
      id: "admin_invite_user",
      group: "Team & Projects",
      panel_type: "form",
      title: "Invite Member",
      description: "Add a teammate to SprintFlow",
      order: 2,
      columns: ["name", "email", "role"],
      permission: "users.manage",
      danger: False,
      confirm: "",
      handler: fn(body, _) {
        let name = string.trim(json.get_str(body, "name", ""))
        let email = string.trim(json.get_str(body, "email", ""))
        let role = json.get_str(body, "role", "member")
        case name == "" || email == "" {
          True -> Error("Name and email required")
          False -> {
            let pw = crypto.hash_password("demo1234")
            let _ =
              db.execute(
                "INSERT INTO users (name, email, password_hash, role, title, avatar_color, capacity_pts) VALUES (?, ?, ?, ?, 'Engineer', '#6366f1', 20)",
                [JStr(name), JStr(email), JStr(pw), JStr(role)],
              )
            Ok(
              JObj([
                #("ok", JBool(True)),
                #("message", JStr("Invited " <> name)),
              ]),
            )
          }
        }
      },
    ),
  )
  admin.register(
    AdminPanel(
      id: "admin_update_user_role",
      group: "Team & Projects",
      panel_type: "action",
      title: "Update Member Role",
      description: "Change a workspace user's RBAC role",
      order: 3,
      columns: ["userId", "role"],
      permission: "users.manage",
      danger: False,
      confirm: "",
      handler: fn(body, _) {
        let uid = json.get_int(body, "userId", 0)
        let role = json.get_str(body, "role", "member")
        let _ =
          db.execute("UPDATE users SET role = ? WHERE id = ?", [
            JStr(role),
            JInt(uid),
          ])
        Ok(JObj([#("ok", JBool(True))]))
      },
    ),
  )
  admin.register(
    AdminPanel(
      id: "admin_import_users",
      group: "Team & Projects",
      panel_type: "import",
      title: "Bulk Import Members (CSV)",
      description: "Import teammates via CSV",
      order: 4,
      columns: ["name", "email", "role", "title", "capacity_pts"],
      permission: "users.manage",
      danger: False,
      confirm: "",
      handler: fn(body, _) {
        let #(_, rows) = validation.csv_parse(json.get_str(body, "csv", ""))
        Ok(JObj([#("imported", JInt(list.length(rows)))]))
      },
    ),
  )
  admin.register(
    AdminPanel(
      id: "admin_tasks_table",
      group: "Tasks & Audit",
      panel_type: "table",
      title: "Project Tasks",
      description: "All tasks across SprintFlow projects",
      order: 1,
      columns: ["code", "title", "priority", "story_points", "due_date"],
      permission: "",
      danger: False,
      confirm: "",
      handler: fn(_, _) {
        let rows = case
          db.query(
            "SELECT code, title, priority, story_points, due_date FROM tasks ORDER BY id DESC LIMIT 100",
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
      id: "admin_import_tasks",
      group: "Tasks & Audit",
      panel_type: "import",
      title: "Bulk Import Tasks (CSV)",
      description: "Import backlog tasks via CSV",
      order: 2,
      columns: ["title", "priority", "type", "story_points", "labels"],
      permission: "tasks.create",
      danger: False,
      confirm: "",
      handler: fn(body, _) {
        let #(_, rows) = validation.csv_parse(json.get_str(body, "csv", ""))
        Ok(JObj([#("imported", JInt(list.length(rows)))]))
      },
    ),
  )
  admin.register(
    AdminPanel(
      id: "admin_activities_table",
      group: "Tasks & Audit",
      panel_type: "table",
      title: "Audit Activity Log",
      description: "Recent mutations and cron runs",
      order: 3,
      columns: ["actor_name", "action", "summary"],
      permission: "",
      danger: False,
      confirm: "",
      handler: fn(_, _) {
        let rows = case
          db.query(
            "SELECT actor_name, action, summary FROM activities ORDER BY id DESC LIMIT 50",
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
      id: "admin_run_queue_worker",
      group: "Operations",
      panel_type: "action",
      title: "Process Background Jobs",
      description: "Run pending jobs in the durable SQLite queue",
      order: 1,
      columns: [],
      permission: "",
      danger: False,
      confirm: "",
      handler: fn(_, _) {
        let n = batteries.queue_work("default", 20)
        Ok(JObj([#("processed", JInt(n))]))
      },
    ),
  )
  admin.register(
    AdminPanel(
      id: "admin_overdue_audit",
      group: "Operations",
      panel_type: "action",
      title: "Run Overdue Task Audit",
      description: "Audit all overdue tasks across projects",
      order: 2,
      columns: [],
      permission: "insights.run_cron",
      danger: False,
      confirm: "",
      handler: fn(_, _) {
        cron_overdue_audit()
        Ok(JObj([#("ok", JBool(True))]))
      },
    ),
  )
  admin.register(
    AdminPanel(
      id: "admin_prune_live_events",
      group: "Operations",
      panel_type: "action",
      title: "Prune Realtime Live Events",
      description: "Remove expired live() cursor entries",
      order: 3,
      columns: [],
      permission: "",
      danger: True,
      confirm: "Prune expired live() cursor events?",
      handler: fn(_, _) {
        let n = batteries.live_prune(3600)
        Ok(JObj([#("pruned", JInt(n))]))
      },
    ),
  )
}
