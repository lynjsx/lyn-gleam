//// Roles and user groups that administrators make in the Admin Console's Access Control
//// tab, kept in the app's database, in the same tables as in every Lyn port:
////
////  - `lyn_permission_objects`: permission objects made in the console
////  - `lyn_roles`, `lyn_role_permissions`: a role and the keys it grants (`tasks.*` and
////    `*` work)
////  - `lyn_user_groups`, `lyn_user_group_members`, `lyn_group_roles`: groups of users, and
////    the roles a group has
////  - `lyn_user_roles`: roles given to one user
////
//// A user gets the roles of their groups, their own, and the role whose short name is
//// their `role`. `lyn/permissions` adds what these grant to what the code gives.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import lyn/db
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/json.{type JVal, JArr, JBool, JInt, JNull, JObj, JStr}
import lyn/mask

const grants_key = "rbac:grants"

const tables = [
  "CREATE TABLE IF NOT EXISTS lyn_permission_objects (id INTEGER PRIMARY KEY AUTOINCREMENT, perm_key TEXT NOT NULL UNIQUE, label TEXT NOT NULL DEFAULT '', category TEXT NOT NULL DEFAULT 'General', description TEXT, is_custom INTEGER NOT NULL DEFAULT 1, created_at TEXT, updated_at TEXT)",
  "CREATE TABLE IF NOT EXISTS lyn_roles (id INTEGER PRIMARY KEY AUTOINCREMENT, slug TEXT NOT NULL UNIQUE, name TEXT NOT NULL, description TEXT, is_system INTEGER NOT NULL DEFAULT 0, created_at TEXT, updated_at TEXT)",
  "CREATE TABLE IF NOT EXISTS lyn_role_permissions (id INTEGER PRIMARY KEY AUTOINCREMENT, role_id INTEGER NOT NULL, permission_key TEXT NOT NULL, UNIQUE (role_id, permission_key))",
  "CREATE TABLE IF NOT EXISTS lyn_user_groups (id INTEGER PRIMARY KEY AUTOINCREMENT, slug TEXT NOT NULL UNIQUE, name TEXT NOT NULL, description TEXT, created_at TEXT, updated_at TEXT)",
  "CREATE TABLE IF NOT EXISTS lyn_user_group_members (id INTEGER PRIMARY KEY AUTOINCREMENT, group_id INTEGER NOT NULL, user_id TEXT NOT NULL, UNIQUE (group_id, user_id))",
  "CREATE TABLE IF NOT EXISTS lyn_group_roles (id INTEGER PRIMARY KEY AUTOINCREMENT, group_id INTEGER NOT NULL, role_id INTEGER NOT NULL, UNIQUE (group_id, role_id))",
  "CREATE TABLE IF NOT EXISTS lyn_user_roles (id INTEGER PRIMARY KEY AUTOINCREMENT, user_id TEXT NOT NULL, role_id INTEGER NOT NULL, UNIQUE (user_id, role_id))",
]

/// Why something wasn't done: what was asked for isn't allowed, or the database failed.
pub type Problem {
  NotAllowed(String)
  Broken(String)
}

/// Whether these are there. An error when that can't be told: an empty list would look as
/// if nobody had a role.
fn have(names: List(String)) -> Result(Bool, Problem) {
  use <- bool.guard(!db.is_configured(), Ok(False))
  list.try_map(names, db.is_there)
  |> result.map(list.all(_, fn(is_there) { is_there }))
  |> result.map_error(Broken)
}

fn have_roles() -> Result(Bool, Problem) {
  have(["lyn_roles", "lyn_role_permissions"])
}

pub fn ensure_tables() -> Result(Nil, Problem) {
  use <- bool.guard(
    !db.is_configured(),
    Error(NotAllowed(
      "No database connected. Set \"database\" in lyn.json (or call db.connect) to manage roles and user groups.",
    )),
  )
  list.try_each(tables, run(_, []))
}

/// A key as it is compared: in lower case, without blanks around it.
pub fn key(text: String) -> String {
  string.lowercase(string.trim(text))
}

fn keys(texts: List(String)) -> List(String) {
  list.map(texts, key)
  |> list.filter(fn(k) { k != "" })
  |> list.unique
  |> list.sort(string.compare)
}

/// `"tasks.edit, tasks.delete"` and `"tasks.edit|tasks.delete"` are two keys.
pub fn split_keys(text: String) -> List(String) {
  exact.split(exact.replace(text, "|", ","), ",") |> keys
}

fn rows(sql: String, params: List(JVal)) -> Result(List(JVal), Problem) {
  db.query(sql, params) |> result.map_error(Broken)
}

/// How many rows it changed.
fn change(sql: String, params: List(JVal)) -> Result(Int, Problem) {
  db.execute(sql, params)
  |> result.map(fn(done) { done.0 })
  |> result.map_error(Broken)
}

fn run(sql: String, params: List(JVal)) -> Result(Nil, Problem) {
  change(sql, params) |> result.replace(Nil)
}

fn ints(rows: List(JVal), column: String) -> List(Int) {
  list.filter_map(rows, fn(r) {
    case json.get(r, column) {
      JInt(n) -> Ok(n)
      _ -> Error(Nil)
    }
  })
}

// --- What a user gets ---

/// What the roles in the database grant this user. Kept for the request, at most a
/// second: a page asks for many keys.
pub fn grants(user: JVal) -> List(String) {
  let now = ffi.now_ms()
  let kept: List(#(JVal, Int, List(String))) = case ffi.pdict_get(grants_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
  case list.find(kept, fn(k) { k.0 == user && now - k.1 < 1000 }) {
    Ok(#(_, _, found)) -> found
    Error(_) -> {
      let found = read_grants(user)
      let others = list.filter(kept, fn(k) { k.0 != user && now - k.1 < 1000 })
      ffi.pdict_put(grants_key, [#(user, now, found), ..others])
      found
    }
  }
}

pub fn forget_grants() -> Nil {
  ffi.pdict_del(grants_key)
}

/// (nobody gets anything from a database that can't be read)
fn read_grants(user: JVal) -> List(String) {
  let found = {
    use there <- result.try(have_roles())
    use <- bool.guard(!there, Ok([]))
    use ids <- result.try(role_ids(user))
    use <- bool.guard(ids == [], Ok([]))
    let marks = string.join(list.map(ids, fn(_) { "?" }), ", ")
    use granted <- result.map(rows(
      "SELECT p.permission_key FROM lyn_role_permissions p JOIN lyn_roles r ON r.id = p.role_id WHERE p.role_id IN ("
        <> marks
        <> ")",
      list.map(ids, JInt),
    ))
    list.map(granted, json.get_str(_, "permission_key", "")) |> keys
  }
  case found {
    Ok(granted) -> granted
    Error(problem) -> {
      env.notice_again(
        "rbac",
        60,
        "[lyn] The database can't be read, so the roles of the Admin Console give nobody a permission: "
          <> mask.message(reason(problem)),
      )
      []
    }
  }
}

fn reason(problem: Problem) -> String {
  case problem {
    NotAllowed(why) | Broken(why) -> why
  }
}

/// (what a deleted group left behind, or somebody wrote by hand for one that isn't there,
/// gives nothing)
fn role_ids(user: JVal) -> Result(List(Int), Problem) {
  let id = case json.get(user, "id") {
    JNull -> ""
    _ -> json.get_str(user, "id", "")
  }
  let of_user = fn(tables, sql) {
    use there <- result.try(have(tables))
    use <- bool.guard(!there || id == "", Ok([]))
    rows(sql, [JStr(id)]) |> result.map(ints(_, "role_id"))
  }
  use from_groups <- result.try(of_user(
    ["lyn_user_groups", "lyn_user_group_members", "lyn_group_roles"],
    "SELECT gr.role_id AS role_id FROM lyn_user_group_members m JOIN lyn_user_groups g ON g.id = m.group_id JOIN lyn_group_roles gr ON gr.group_id = g.id WHERE m.user_id = ?",
  ))
  use own <- result.try(of_user(
    ["lyn_user_roles"],
    "SELECT role_id FROM lyn_user_roles WHERE user_id = ?",
  ))
  use from_role <- result.map(case key(json.get_str(user, "role", "")) {
    "" -> Ok([])
    slug ->
      rows("SELECT id FROM lyn_roles WHERE slug = ?", [JStr(slug)])
      |> result.map(ints(_, "id"))
  })
  list.unique(list.flatten([from_groups, own, from_role]))
}

// --- The permission objects ---

type Entry {
  Entry(
    key: String,
    label: String,
    category: String,
    description: String,
    custom: Bool,
    sources: List(JVal),
  )
}

/// The permission objects: the keys found in the app's code, each with where it is, and
/// those made in the console. By category and key.
pub fn catalog(found: List(#(String, JVal))) -> Result(List(JVal), Problem) {
  let entries: Dict(String, Entry) = dict.new()
  let from_code =
    list.fold(found, entries, fn(all, f) {
      list.fold(split_keys(f.0), all, fn(all, k) {
        let e = entry(all, k)
        dict.insert(
          all,
          k,
          Entry(..e, sources: case list.contains(e.sources, f.1) {
            True -> e.sources
            False -> list.append(e.sources, [f.1])
          }),
        )
      })
    })
  use there <- result.try(have(["lyn_permission_objects"]))
  use custom <- result.map(case there {
    True -> rows("SELECT * FROM lyn_permission_objects ORDER BY perm_key", [])
    False -> Ok([])
  })
  let source = JObj([#("kind", JStr("custom")), #("tag", JStr("Admin Custom"))])
  let own = fn(value, usual) {
    case value {
      "" -> usual
      _ -> value
    }
  }
  list.fold(custom, from_code, fn(all, row) {
    case key(json.get_str(row, "perm_key", "")) {
      "" -> all
      k -> {
        let e = entry(all, k)
        dict.insert(
          all,
          k,
          Entry(
            key: k,
            label: own(json.get_str(row, "label", ""), e.label),
            category: own(json.get_str(row, "category", ""), e.category),
            description: own(
              json.get_str(row, "description", ""),
              e.description,
            ),
            custom: True,
            sources: list.append(e.sources, [source]),
          ),
        )
      }
    }
  })
  |> dict.values
  |> list.sort(fn(a, b) {
    string.compare(string.lowercase(a.category), string.lowercase(b.category))
    |> order.break_tie(string.compare(a.key, b.key))
  })
  |> list.map(fn(e) {
    JObj([
      #("key", JStr(e.key)),
      #("label", JStr(e.label)),
      #("category", JStr(e.category)),
      #("description", JStr(e.description)),
      #("isCustom", JBool(e.custom)),
      #("sources", JArr(e.sources)),
    ])
  })
}

fn entry(all: Dict(String, Entry), k: String) -> Entry {
  dict.get(all, k)
  |> result.lazy_unwrap(fn() {
    Entry(k, label_of(k), category_of(k), "", False, [])
  })
}

fn category_of(k: String) -> String {
  case k, ffi.regex_find_all(k, "\\A([^.:]+)[.:]") {
    "*", _ -> "System"
    _, [[first, ..], ..] -> humanize(first)
    _, _ -> "General"
  }
}

fn label_of(k: String) -> String {
  case k {
    "*" -> "Full Access (All Permissions)"
    _ ->
      exact.split(exact.replace(k, ":", "."), ".")
      |> list.filter(fn(part) { part != "" })
      |> list.map(humanize)
      |> string.join(" — ")
  }
}

fn humanize(word: String) -> String {
  ffi.regex_replace_all(word, "[_-]+", " ")
  |> exact.split(" ")
  |> list.filter(fn(w) { w != "" })
  |> list.map(string.capitalise)
  |> string.join(" ")
}

pub fn save_permission(
  raw_key: String,
  label: String,
  category: String,
  description: String,
) -> Result(JVal, Problem) {
  let k = key(raw_key)
  use <- bool.guard(
    !ffi.regex_match(k, "\\A[a-z0-9*][a-z0-9._:*-]{0,188}\\z"),
    Error(NotAllowed(
      "Invalid permission key '"
      <> exact.slice(raw_key, 0, 200)
      <> "'. Use lowercase letters, numbers, dots, colons, underscores, or hyphens (e.g. 'tasks.delete').",
    )),
  )
  use _ <- result.try(ensure_tables())
  let own = fn(value, usual) {
    case string.trim(value) {
      "" -> usual
      v -> v
    }
  }
  let label = own(label, label_of(k))
  let category = own(category, category_of(k))
  let description = string.trim(description)
  use _ <- result.map(
    run(
      "INSERT INTO lyn_permission_objects (perm_key, label, category, description, is_custom, created_at) VALUES (?, ?, ?, ?, 1, ?) ON CONFLICT (perm_key) DO UPDATE SET label = excluded.label, category = excluded.category, description = excluded.description, updated_at = excluded.created_at",
      [
        JStr(k),
        JStr(label),
        JStr(category),
        JStr(description),
        JStr(ffi.datetime_iso()),
      ],
    ),
  )
  JObj([
    #("key", JStr(k)),
    #("label", JStr(label)),
    #("category", JStr(category)),
    #("description", JStr(description)),
    #("isCustom", JBool(True)),
  ])
}

/// Takes the key away from every role, too.
pub fn delete_permission(raw_key: String) -> Result(Bool, Problem) {
  use _ <- result.try(ensure_tables())
  let k = [JStr(key(raw_key))]
  use <- changed
  use gone <- result.try(change(
    "DELETE FROM lyn_permission_objects WHERE perm_key = ?",
    k,
  ))
  use _ <- result.map(run(
    "DELETE FROM lyn_role_permissions WHERE permission_key = ?",
    k,
  ))
  gone > 0
}

/// In one transaction, so that two at once can't take the same short name, and a role is
/// never seen without its permissions.
fn changed(body: fn() -> Result(a, Problem)) -> Result(a, Problem) {
  let done = db.transaction_or(Broken, body)
  forget_grants()
  done
}

// --- Roles ---

pub fn list_roles() -> Result(List(JVal), Problem) {
  use there <- result.try(have_roles())
  use <- bool.guard(!there, Ok([]))
  use granted <- result.try(
    rows("SELECT role_id, permission_key FROM lyn_role_permissions", []),
  )
  let permissions = list.group(granted, json.get_int(_, "role_id", 0))
  use has_groups <- result.try(have(["lyn_group_roles", "lyn_user_groups"]))
  use given <- result.try(case has_groups {
    True ->
      rows(
        "SELECT gr.role_id, gr.group_id FROM lyn_group_roles gr JOIN lyn_user_groups g ON g.id = gr.group_id",
        [],
      )
    False -> Ok([])
  })
  let groups = list.group(given, json.get_int(_, "role_id", 0))
  use found <- result.map(rows("SELECT * FROM lyn_roles ORDER BY name, id", []))
  use r <- list.map(found)
  let id = json.get_int(r, "id", 0)
  let of = fn(all) { result.unwrap(dict.get(all, id), []) }
  let granted =
    of(permissions) |> list.map(json.get_str(_, "permission_key", "")) |> keys
  let in_groups =
    of(groups) |> ints("group_id") |> list.unique |> list.sort(int.compare)
  JObj([
    #("id", JInt(id)),
    #("slug", JStr(json.get_str(r, "slug", ""))),
    #("name", JStr(json.get_str(r, "name", ""))),
    #("description", JStr(json.get_str(r, "description", ""))),
    #("isSystem", JBool(json.get_int(r, "is_system", 0) == 1)),
    #("permissions", JArr(list.map(granted, JStr))),
    #("permissionCount", JInt(list.length(granted))),
    #("groupIds", JArr(list.map(in_groups, JInt))),
    #("groupCount", JInt(list.length(in_groups))),
  ])
}

fn with_id(all: List(JVal), id: Int) -> Result(JVal, Nil) {
  list.find(all, fn(r) { json.get(r, "id") == JInt(id) })
}

fn texts_of(row: JVal, key: String) -> List(String) {
  json.get_arr(row, key) |> list.map(json.as_str)
}

/// The keys a role grants; none for a role that isn't there.
pub fn role_permissions(id: Int) -> Result(List(String), Problem) {
  use roles <- result.map(list_roles())
  with_id(roles, id)
  |> result.map(texts_of(_, "permissions"))
  |> result.unwrap([])
}

/// A new role (`None`), or a change to one.
pub fn save_role(
  id: Option(Int),
  name: String,
  slug: String,
  description: String,
  granted: List(String),
) -> Result(JVal, Problem) {
  use _ <- result.try(ensure_tables())
  use id <- result.try({
    use <- changed
    use id <- result.try(save_named(
      "lyn_roles",
      "Role",
      id,
      name,
      slug,
      description,
    ))
    use _ <- result.try(
      run("DELETE FROM lyn_role_permissions WHERE role_id = ?", [JInt(id)]),
    )
    list.try_each(keys(granted), fn(k) {
      run(
        "INSERT INTO lyn_role_permissions (role_id, permission_key) VALUES (?, ?)",
        [JInt(id), JStr(k)],
      )
    })
    |> result.replace(id)
  })
  use roles <- result.try(list_roles())
  with_id(roles, id) |> result.replace_error(NotAllowed("Role not found."))
}

pub fn delete_role(id: Int) -> Result(Bool, Problem) {
  use _ <- result.try(ensure_tables())
  use <- changed
  use _ <- result.try(
    list.try_each(
      ["lyn_role_permissions", "lyn_group_roles", "lyn_user_roles"],
      fn(table) {
        run("DELETE FROM " <> table <> " WHERE role_id = ?", [JInt(id)])
      },
    ),
  )
  change("DELETE FROM lyn_roles WHERE id = ?", [JInt(id)])
  |> result.map(fn(gone) { gone > 0 })
}

// --- User groups ---

/// (the roles and members of a group that isn't there aren't listed, nor a role that isn't)
pub fn list_groups() -> Result(List(JVal), Problem) {
  use there <- result.try(
    have([
      "lyn_roles", "lyn_role_permissions", "lyn_user_groups", "lyn_group_roles",
      "lyn_user_group_members",
    ]),
  )
  use <- bool.guard(!there, Ok([]))
  use roles <- result.try(list_roles())
  use given <- result.try(
    rows("SELECT group_id, role_id FROM lyn_group_roles", []),
  )
  let role_ids = list.group(given, json.get_int(_, "group_id", 0))
  use belong <- result.try(
    rows("SELECT group_id, user_id FROM lyn_user_group_members", []),
  )
  let members = list.group(belong, json.get_int(_, "group_id", 0))
  use found <- result.map(
    rows("SELECT * FROM lyn_user_groups ORDER BY name, id", []),
  )
  use g <- list.map(found)
  let id = json.get_int(g, "id", 0)
  let of = fn(all) { result.unwrap(dict.get(all, id), []) }
  let own =
    of(role_ids)
    |> ints("role_id")
    |> list.unique
    |> list.sort(int.compare)
    |> list.filter_map(with_id(roles, _))
  let member_ids =
    of(members)
    |> list.map(json.get_str(_, "user_id", ""))
    |> list.unique
    |> list.sort(string.compare)
  JObj([
    #("id", JInt(id)),
    #("slug", JStr(json.get_str(g, "slug", ""))),
    #("name", JStr(json.get_str(g, "name", ""))),
    #("description", JStr(json.get_str(g, "description", ""))),
    #("roleIds", JArr(list.map(own, json.get(_, "id")))),
    #(
      "roles",
      JArr(list.map(own, pick(_, ["id", "slug", "name", "permissionCount"]))),
    ),
    #("memberIds", JArr(list.map(member_ids, JStr))),
    #("memberCount", JInt(list.length(member_ids))),
    #(
      "effectivePermissions",
      list.flat_map(own, texts_of(_, "permissions"))
        |> keys
        |> list.map(JStr)
        |> JArr,
    ),
  ])
}

fn pick(row: JVal, names: List(String)) -> JVal {
  JObj(list.filter(json.get_pairs(row), fn(p) { list.contains(names, p.0) }))
}

/// The keys a group's members get; none for a group that isn't there.
pub fn group_permissions(id: Int) -> Result(List(String), Problem) {
  use groups <- result.map(list_groups())
  with_id(groups, id)
  |> result.map(texts_of(_, "effectivePermissions"))
  |> result.unwrap([])
}

/// A new group (`None`), or a change to one: its roles and members are those given.
pub fn save_group(
  id: Option(Int),
  name: String,
  slug: String,
  description: String,
  role_ids: List(Int),
  members: List(String),
) -> Result(JVal, Problem) {
  use _ <- result.try(ensure_tables())
  let role_ids = list.unique(role_ids)
  let members =
    list.map(members, string.trim)
    |> list.filter(fn(m) { m != "" })
    |> list.unique
  use id <- result.try({
    use <- changed
    use id <- result.try(save_named(
      "lyn_user_groups",
      "User group",
      id,
      name,
      slug,
      description,
    ))
    // A role that isn't there can't be judged now, and a later one could get its id
    use there <- result.try(rows("SELECT id FROM lyn_roles", []))
    let known = ints(there, "id")
    use _ <- result.try(
      list.try_each(role_ids, fn(r) {
        case list.contains(known, r) {
          True -> Ok(Nil)
          False ->
            Error(NotAllowed("Role #" <> int.to_string(r) <> " not found."))
        }
      }),
    )
    let fill = fn(table, column, values: List(JVal)) {
      use _ <- result.try(
        run("DELETE FROM " <> table <> " WHERE group_id = ?", [JInt(id)]),
      )
      list.try_each(values, fn(v) {
        run(
          "INSERT INTO "
            <> table
            <> " (group_id, "
            <> column
            <> ") VALUES (?, ?)",
          [JInt(id), v],
        )
      })
    }
    use _ <- result.try(fill(
      "lyn_group_roles",
      "role_id",
      list.map(role_ids, JInt),
    ))
    fill("lyn_user_group_members", "user_id", list.map(members, JStr))
    |> result.replace(id)
  })
  use groups <- result.try(list_groups())
  with_id(groups, id)
  |> result.replace_error(NotAllowed("User group not found."))
}

pub fn delete_group(id: Int) -> Result(Bool, Problem) {
  use _ <- result.try(ensure_tables())
  use <- changed
  use _ <- result.try(
    list.try_each(["lyn_group_roles", "lyn_user_group_members"], fn(table) {
      run("DELETE FROM " <> table <> " WHERE group_id = ?", [JInt(id)])
    }),
  )
  change("DELETE FROM lyn_user_groups WHERE id = ?", [JInt(id)])
  |> result.map(fn(gone) { gone > 0 })
}

/// The row of a role or a user group; gives its id.
fn save_named(
  table: String,
  what: String,
  id: Option(Int),
  raw_name: String,
  raw_slug: String,
  raw_description: String,
) -> Result(Int, Problem) {
  let name = string.trim(raw_name)
  use <- bool.guard(name == "", Error(NotAllowed(what <> " name is required.")))
  let given = string.trim(raw_slug) != ""
  let slug = case given {
    True -> slug_of(raw_slug)
    False -> slug_of(name)
  }
  let description = JStr(string.trim(raw_description))
  let now = JStr(ffi.datetime_iso())
  use same <- result.try(
    rows("SELECT id FROM " <> table <> " WHERE slug = ?", [JStr(slug)]),
  )
  let taken = ints(same, "id") |> list.first |> option.from_result
  case id {
    None ->
      case taken {
        Some(_) ->
          Error(NotAllowed(what <> " slug '" <> slug <> "' already exists."))
        None ->
          db.insert_get_id(
            "INSERT INTO "
              <> table
              <> " (slug, name, description, created_at) VALUES (?, ?, ?, ?)",
            [JStr(slug), JStr(name), description, now],
          )
          |> result.map_error(Broken)
      }
    Some(own) -> {
      use there <- result.try(
        change(
          "UPDATE "
            <> table
            <> " SET name = ?, description = ?, updated_at = ? WHERE id = ?",
          [JStr(name), description, now, JInt(own)],
        ),
      )
      case there, given, taken {
        0, _, _ ->
          Error(NotAllowed(what <> " #" <> int.to_string(own) <> " not found."))
        _, False, _ -> Ok(own)
        _, True, Some(other) if other != own ->
          Error(NotAllowed(what <> " slug '" <> slug <> "' is already in use."))
        _, True, _ ->
          run("UPDATE " <> table <> " SET slug = ? WHERE id = ?", [
            JStr(slug),
            JInt(own),
          ])
          |> result.replace(own)
      }
    }
  }
}

fn slug_of(text: String) -> String {
  let slug =
    ffi.regex_replace_all(string.lowercase(text), "[^a-z0-9]+", "_")
    |> ffi.regex_replace_all("\\A_+|_+\\z", "")
  case slug {
    "" -> "custom"
    _ -> slug
  }
}

// --- One user ---

/// Which groups a user is in, which roles they have, and why.
pub type Membership {
  Membership(groups: List(JVal), roles: List(JVal))
}

pub fn membership(id: String, role: String) -> Result(Membership, Problem) {
  use roles <- result.try(list_roles())
  use all_groups <- result.try(list_groups())
  let groups =
    list.filter(all_groups, fn(g) {
      list.contains(texts_of(g, "memberIds"), id)
    })
  use there <- result.try(have(["lyn_user_roles"]))
  use direct <- result.map(case there {
    True ->
      rows("SELECT role_id FROM lyn_user_roles WHERE user_id = ?", [JStr(id)])
      |> result.map(ints(_, "role_id"))
    False -> Ok([])
  })
  let slug = key(role)
  let reasons =
    list.flatten([
      list.flat_map(groups, fn(g) {
        list.map(ints_of(g, "roleIds"), fn(r) {
          #(r, "group: " <> json.get_str(g, "name", ""))
        })
      }),
      list.map(direct, fn(r) { #(r, "direct assignment") }),
      list.filter(roles, fn(r) {
        slug != "" && json.get_str(r, "slug", "") == slug
      })
        |> list.map(fn(r) {
          #(json.get_int(r, "id", 0), "user.role (" <> slug <> ")")
        }),
    ])
  let held =
    list.filter_map(roles, fn(r) {
      let why =
        list.filter(reasons, fn(w) { JInt(w.0) == json.get(r, "id") })
        |> list.map(fn(w) { w.1 })
        |> list.unique
      case why {
        [] -> Error(Nil)
        _ ->
          Ok(
            JObj([
              #("id", json.get(r, "id")),
              #("slug", json.get(r, "slug")),
              #("name", json.get(r, "name")),
              #("sources", JArr(list.map(why, JStr))),
              #("permissions", json.get(r, "permissions")),
            ]),
          )
      }
    })
  Membership(list.map(groups, pick(_, ["id", "slug", "name"])), held)
}

fn ints_of(row: JVal, key: String) -> List(Int) {
  json.get_arr(row, key)
  |> list.filter_map(fn(v) {
    case v {
      JInt(n) -> Ok(n)
      _ -> Error(Nil)
    }
  })
}
