//// Writes a page that lists, adds, edits and deletes the rows of a table: `lyngl
//// make:crud` and Studio's CRUD generator.
////
//// The page is one `.lyngl` file in lyn.json's `pages`. A table that is there is used as it
//// is, by its own name and columns; for a new one a migration is written too. The page and
//// its server functions carry `@Permission("<table>.manage")`, because a browser can call
//// the functions without the page. With `public` everybody may.

import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import lyn/config
import lyn/crud_rows
import lyn/db.{type Column}
import lyn/exact
import lyn/ffi
import lyn/json.{JStr}
import lyn/project.{type ProjectConfig}
import lyn/redact
import lyn/source_file

pub type Options {
  Options(
    /// `title:string,price:float,notes:text:nullable`, or "" for the table's columns.
    fields: String,
    /// One long list instead of pages: only the rows in view are in the page.
    virtual: Bool,
    /// `@Auth` as well.
    auth: Bool,
    /// No guard at all: everybody may open the page and change the rows.
    public: Bool,
    overwrite: Bool,
  )
}

pub const usual =
  Options(
    fields: "",
    virtual: False,
    auth: False,
    public: False,
    overwrite: False,
  )

pub type Written {
  Written(
    /// From the project's folder.
    path: String,
    component: String,
    table: String,
    route: String,
    /// What the page asks for, or "" when it is for everybody.
    permission: String,
    mode: String,
    migration: Option(String),
  )
}

pub type Field {
  Field(name: String, kind: String, required: Bool)
}

/// A name is in the page dozens of times.
const max_name = 128

const max_fields = 200

pub fn generate(
  model: String,
  cfg: ProjectConfig,
  options: Options,
) -> Result(Written, String) {
  let model = string.trim(model)
  use <- bool.guard(
    model == "",
    Error("Give the name of a table, or of what the table holds"),
  )
  use <- bool.guard(
    exact.contains(model, "\u{0000}"),
    Error("A table's name can't have a NUL in it"),
  )
  use <- bool.guard(
    cfg.pages_dir == "",
    Error("lyn.json has \"pages\": false, so there is no folder for pages"),
  )
  use <- bool.guard(
    options.public && options.auth,
    Error("--public lets everybody in and --auth doesn't: take one of them"),
  )
  use given <- result.try(parse_fields(options.fields))
  use _ <- result.try(
    list.try_each([model, ..list.map(given, fn(f) { f.name })], fn(name) {
      case exact.length(name) > max_name {
        True ->
          Error(
            "A name is "
            <> int.to_string(exact.length(name))
            <> " characters long: "
            <> int.to_string(max_name)
            <> " is the most",
          )
        False -> Ok(Nil)
      }
    }),
  )
  use <- bool.guard(
    list.length(given) > max_fields,
    Error(
      "A page for "
      <> int.to_string(list.length(given))
      <> " fields: "
      <> int.to_string(max_fields)
      <> " is the most",
    ),
  )
  // (a database that can't be read isn't one without this table)
  use there <- result.try(case db.is_configured() {
    True ->
      db.tables()
      |> result.map_error(fn(e) { "The database can't be read: " <> e })
    False -> Ok([])
  })
  use #(table, exists) <- result.try(table_for(model, there))
  use #(fields, key, kept) <- result.try(case exists {
    True -> existing(table, given)
    False ->
      case given {
        [] ->
          Error(
            "There is no table "
            <> table
            <> ": give its fields, like title:string,price:float,done:bool",
          )
        _ -> Ok(#(given, "", []))
      }
  })
  let slug = slug_of(table)
  let file =
    source_file.target(
      config.resolve(cfg.root_dir, cfg.pages_dir),
      slug,
      cfg.extension,
    )
  let shown = project.rel_path(file, cfg.root_dir)
  use <- bool.guard(
    ffi.file_exists(file) && !options.overwrite,
    Error(is_there(shown)),
  )
  use _ <- result.try(case exists || !db.is_configured() {
    True -> Ok(Nil)
    False -> no_second_migration(cfg, table)
  })
  let source = page(table, slug, fields, key, kept, options)
  use _ <- result.try(
    project.check_new(cfg, file, source)
    |> result.map_error(fn(errors) {
      "The page would not work here: "
      <> case errors {
        [e, ..] -> e.message
        [] -> ""
      }
    }),
  )
  let folder = config.resolve(cfg.root_dir, cfg.pages_dir)
  use _ <- result.try(
    ffi.mkdir_p(folder)
    |> result.map_error(fn(e) {
      "Could not make " <> cfg.pages_dir <> ": " <> e
    }),
  )
  // Without `overwrite` the file is made only if it isn't there, so of two at once one is
  // told that it is
  use _ <- result.try(
    case options.overwrite {
      True -> ffi.replace_file(file, source)
      False -> ffi.write_new_file(file, source)
    }
    |> result.map_error(fn(e) {
      case e {
        "exists" -> is_there(shown)
        _ -> "Could not write " <> shown <> ": " <> e
      }
    }),
  )
  use migration <- result.map(case exists {
    True -> Ok(None)
    False ->
      case write_migration(table, fields, cfg) {
        Ok(path) -> Ok(Some(path))
        Error(why) -> {
          // (a page for a table that nobody will make)
          let _ = case options.overwrite {
            True -> Ok(Nil)
            False -> ffi.delete_file(file)
          }
          Error(why)
        }
      }
  })
  Written(
    path: shown,
    component: component_of(slug),
    table: table,
    route: route_of(slug),
    permission: case options.public {
      True -> ""
      False -> slug <> ".manage"
    },
    mode: case options.virtual {
      True -> "VirtualList"
      False -> "Paginated DataTable"
    },
    migration: migration,
  )
}

fn is_there(path: String) -> String {
  path
  <> " is there already (tick Overwrite in Studio, or pass --force, to replace it)"
}

// --- Names ---

/// The table that is meant: one that is there, by its own name, however it is written;
/// else a new one. `Post` is the table `posts`.
fn table_for(
  model: String,
  there: List(String),
) -> Result(#(String, Bool), String) {
  let snake =
    ffi.regex_replace_all(model, "([a-z0-9])([A-Z])", "\\1_\\2")
    |> string.lowercase
    |> ffi.regex_replace_all("[^a-z0-9_]+", "_")
    |> ffi.regex_replace_all("\\A_+|_+\\z", "")
  let found =
    [model, snake, plural(snake)]
    |> list.filter(fn(n) { n != "" })
    |> list.find_map(fn(name) {
      // (SQLite's table names are the same in capitals and small letters)
      list.find(there, fn(t) { t == name })
      |> result.lazy_or(fn() {
        list.find(there, fn(t) { string.lowercase(t) == string.lowercase(name) })
      })
    })
  case found {
    Ok(table) -> Ok(#(table, True))
    Error(_) ->
      case ffi.regex_match(snake, "\\A[a-z][a-z0-9_]*\\z") {
        False ->
          Error(
            "There is no table \""
            <> model
            <> "\", and a new one needs a name of letters, digits and _",
          )
        // a new table: `Post` is what one row is, `posts` is the table's name already
        True ->
          Ok(#(
            case ffi.regex_match(model, "\\A[A-Z]") {
              True -> plural(snake)
              False -> snake
            },
            False,
          ))
      }
  }
}

fn plural(word: String) -> String {
  let ends = fn(pattern) { ffi.regex_match(word, pattern) }
  case word, ends("s\\z"), ends("(x|z|ch|sh)\\z"), ends("[^aeiou]y\\z") {
    "", _, _, _ -> ""
    _, True, _, _ -> word
    _, _, True, _ -> word <> "es"
    _, _, _, True -> exact.drop_end(word, 1) <> "ies"
    _, _, _, _ -> word <> "s"
  }
}

/// The table's name as a file, an address and a part of function names.
fn slug_of(table: String) -> String {
  let slug =
    string.lowercase(table)
    |> ffi.regex_replace_all("[^a-z0-9]+", "_")
    |> ffi.regex_replace_all("\\A_+|_+\\z", "")
  let slug = case slug == "", ffi.regex_match(slug, "\\A[0-9]") {
    True, _ -> "table"
    _, True -> "table_" <> slug
    _, _ -> slug
  }
  // (files of these names are layouts and error pages, not pages)
  case list.contains(["layout", "not_found", "notfound"], slug) {
    True -> slug <> "_rows"
    False -> slug
  }
}

/// `log_entries` is shown at `/log-entries`.
fn route_of(slug: String) -> String {
  "/" <> exact.replace(slug, "_", "-")
}

fn component_of(slug: String) -> String {
  exact.split(slug, "_")
  |> list.map(string.capitalise)
  |> string.concat
  |> string.append("Page")
}

// --- Fields ---

const field_kinds = [
  #("string", "string"),
  #("text", "text"),
  #("int", "int"),
  #("integer", "int"),
  #("float", "float"),
  #("number", "float"),
  #("bool", "bool"),
  #("boolean", "bool"),
  #("email", "email"),
]

/// `title:string,price:float,notes:text:nullable`. Nothing is guessed: a type that isn't
/// known, or a name that no column can have, is an error.
pub fn parse_fields(spec: String) -> Result(List(Field), String) {
  exact.split(spec, ",")
  |> list.map(string.trim)
  |> list.filter(fn(part) { part != "" && part != "id" })
  |> list.try_map(fn(part) {
    let bits = exact.split(part, ":") |> list.map(string.trim)
    let #(name, kind, rest) = case bits {
      [name, kind, ..rest] -> #(name, string.lowercase(kind), rest)
      [name] -> #(name, "string", [])
      [] -> #("", "", [])
    }
    use <- bool.guard(
      !ffi.regex_match(name, "\\A[A-Za-z_][A-Za-z0-9_]*\\z"),
      Error(
        "\""
        <> part
        <> "\" isn't a field: a name has letters, digits and _, like title:string",
      ),
    )
    use kind <- result.try(
      list.key_find(field_kinds, kind)
      |> result.replace_error(
        "\""
        <> kind
        <> "\" isn't a type: use "
        <> string.join(
          list.map(field_kinds, fn(k) { k.1 }) |> list.unique,
          ", ",
        ),
      ),
    )
    case list.map(rest, string.lowercase) {
      [] | ["required"] -> Ok(Field(name, kind, True))
      ["nullable"] -> Ok(Field(name, kind, False))
      _ -> Error("\"" <> part <> "\" ends in something else than :nullable")
    }
  })
  |> result.try(fn(fields) {
    let names = list.map(fields, fn(f) { string.lowercase(f.name) })
    case names == list.unique(names) {
      True -> Ok(fields)
      False -> Error("A field is there twice")
    }
  })
}

/// Whether a page made from a table leaves this column out: by its name it holds a secret (a
/// password's hash, a token), or it decides who may do what, which a form mustn't change.
/// `--fields` can name it.
fn kept_off(name: String) -> Bool {
  redact.is_sensitive(name)
  || ffi.regex_match(
    string.lowercase(name),
    "(?:^|_)(?:salt|otp)(?:_|\\z)|^roles?\\z|^is_(?:admin|staff|superuser)\\z|^admin\\z|permissions?\\z",
  )
}

/// The fields of a table that is there, the name of its key when a form fills it in, and the
/// columns that are left out (True: a new row needs a value for it).
fn existing(
  table: String,
  given: List(Field),
) -> Result(#(List(Field), String, List(#(String, Bool))), String) {
  use columns <- result.try(db.columns(table))
  use key <- result.try(crud_rows.key_of(table, columns))
  let #(counted, typed) = case key {
    crud_rows.KeyColumn(c, True) -> #(c.name, "")
    crud_rows.KeyColumn(c, False) -> #("", c.name)
    crud_rows.RowNumber(_) -> #("", "")
  }
  use <- bool.guard(
    given == [] && typed != "" && kept_off(typed),
    Error(
      "The key of "
      <> table
      <> ", "
      <> typed
      <> ", looks like a secret: name it with --fields if the page may show it",
    ),
  )
  let needed = fn(c: Column) { !c.nullable && c.default == Error(Nil) }
  let #(kept, open) = case given {
    [] ->
      columns
      |> list.filter(fn(c) { c.name != counted })
      |> list.partition(fn(c) { kept_off(c.name) })
    _ -> #([], [])
  }
  use fields <- result.try(case given {
    [] ->
      open
      |> list.filter(fn(c) { !fills_itself(c) })
      |> list.map(fn(c) { Field(c.name, kind_name(c), needed(c)) })
      |> Ok
    _ ->
      list.try_map(given, fn(f) {
        list.find(columns, fn(c) { c.name == f.name })
        |> result.map(fn(c) { Field(..f, required: needed(c)) })
        |> result.replace_error(
          "The table " <> table <> " has no column " <> f.name,
        )
      })
  })
  // (a row can't be added without a key that nobody counts)
  let kept = list.map(kept, fn(c) { #(c.name, needed(c)) })
  let fields = case typed == "" || list.any(fields, fn(f) { f.name == typed }) {
    True -> fields
    False -> [Field(typed, "string", True), ..fields]
  }
  case fields, kept {
    [], [_, ..] ->
      Error(
        "The columns of "
        <> table
        <> " hold secrets or rights by their names ("
        <> string.join(list.map(kept, fn(k) { k.0 }), ", ")
        <> "): name the ones that the page shows with --fields",
      )
    [], [] ->
      Error("The table " <> table <> " has no column that a form can fill in")
    _, _ -> Ok(#(list.take(fields, max_fields), typed, kept))
  }
}

/// Times that the database or the app sets, and binary values, aren't for a form.
fn fills_itself(c: Column) -> Bool {
  let optional = c.nullable || c.default != Error(Nil)
  let times = ["created_at", "updated_at", "deleted_at"]
  optional
  && {
    list.contains(times, string.lowercase(c.name))
    || crud_rows.kind(c.column_type) == crud_rows.Bytes
  }
}

fn kind_name(c: Column) -> String {
  case crud_rows.kind(c.column_type) {
    crud_rows.Switch -> "bool"
    crud_rows.Whole -> "int"
    crud_rows.Number -> "float"
    _ ->
      case
        string.lowercase(c.name) == "email",
        string.uppercase(c.column_type)
      {
        True, _ -> "email"
        _, "CLOB" -> "text"
        _, _ -> "string"
      }
  }
}

fn write_migration(
  table: String,
  fields: List(Field),
  cfg: ProjectConfig,
) -> Result(String, String) {
  let folder = config.resolve(cfg.root_dir, cfg.migrations_dir)
  let file = folder <> "/" <> migration_name(folder, "create_" <> table)
  let columns =
    list.map(fields, fn(f) {
      "    "
      <> db.quote_ident(f.name)
      <> case f.kind {
        "int" -> " INTEGER"
        "float" -> " REAL"
        "bool" -> " BOOLEAN"
        _ -> " TEXT"
      }
      <> case f.required, f.kind {
        _, "bool" -> " NOT NULL DEFAULT 0"
        True, _ -> " NOT NULL"
        False, _ -> ""
      }
      <> ",\n"
    })
    |> string.concat
  let sql =
    "CREATE TABLE "
    <> db.quote_ident(table)
    <> " (\n    id INTEGER PRIMARY KEY AUTOINCREMENT,\n"
    <> columns
    <> "    created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP\n);\n\n-- down\nDROP TABLE "
    <> db.quote_ident(table)
    <> ";\n"
  ffi.mkdir_p(folder)
  |> result.try(fn(_) { ffi.write_new_file(file, sql) })
  |> result.map(fn(_) { project.rel_path(file, cfg.root_dir) })
  |> result.map_error(fn(e) {
    "Could not write the migration in " <> cfg.migrations_dir <> ": " <> e
  })
}

/// The table isn't there, but a migration that makes it may be waiting: a second one would
/// fail when they run.
fn no_second_migration(
  cfg: ProjectConfig,
  table: String,
) -> Result(Nil, String) {
  let waiting =
    ffi.list_dir(config.resolve(cfg.root_dir, cfg.migrations_dir))
    |> result.unwrap([])
    |> list.find(string.ends_with(_, "_create_" <> table <> ".sql"))
  case waiting {
    Error(_) -> Ok(Nil)
    Ok(file) ->
      Error(
        cfg.migrations_dir
        <> "/"
        <> file
        <> " makes the table "
        <> table
        <> " and hasn't run: `lyngl migrate` first, then make the page without fields",
      )
  }
}

/// A new migration's file in this folder: `2026_12_22_101500_create_posts.sql`. They run in
/// the order of their names, so when the newest one there isn't older than now (UTC), this
/// one is called a second after it.
pub fn migration_name(folder: String, what: String) -> String {
  ffi.migration_time(result.unwrap(ffi.list_dir(folder), []))
  <> "_"
  <> what
  <> ".sql"
}

// --- The page ---

/// A comment that names the columns which the page leaves out.
fn left_out(kept: List(#(String, Bool))) -> String {
  let names =
    list.map(kept, fn(k) {
      // (a name can hold anything, so only what is safe in a comment is written)
      ffi.regex_replace_all(k.0, "[^A-Za-z0-9_ ]+", "_")
      <> case k.1 {
        True -> " (can't be empty)"
        False -> ""
      }
    })
  case names, list.any(kept, fn(k) { k.1 }) {
    [], _ -> ""
    _, needed ->
      "// Left out, as they hold secrets or rights: "
      <> string.join(names, ", ")
      <> ".\n"
      <> case needed {
        True ->
          "// A new row needs a value for what can't be empty: write a server function that sets it.\n"
        False -> ""
      }
  }
}

/// A text of the page: any name can be in it.
fn text(s: String) -> String {
  json.encode(JStr(s))
}

/// `values.title`, or `values["order-id"]`.
fn of(object: String, name: String) -> String {
  case is_plain(name) {
    True -> object <> "." <> name
    False -> object <> "[" <> text(name) <> "]"
  }
}

fn is_plain(name: String) -> Bool {
  ffi.regex_match(name, "\\A[A-Za-z_][A-Za-z0-9_]*\\z")
}

fn page_text(name: String) -> String {
  "{" <> text(crud_rows.label(name)) <> "}"
}

fn page(
  table: String,
  slug: String,
  fields: List(Field),
  key: String,
  kept: List(#(String, Bool)),
  options: Options,
) -> String {
  let permission = slug <> ".manage"
  let guards = case options.public, options.auth {
    True, _ -> ""
    _, True -> "/// @Permission(\"" <> permission <> "\")\n/// @Auth\n"
    _, False -> "/// @Permission(\"" <> permission <> "\")\n"
  }
  let address = case route_of(slug) == "/" <> slug {
    True -> ""
    False -> "/// @Route(\"" <> route_of(slug) <> "\")\n"
  }
  let title = crud_rows.label(table)
  let columns =
    list.map(fields, fn(f) { text(f.name) })
    |> string.join(", ")
  let first = case options.virtual {
    True -> "0"
    False -> "1"
  }
  let empty =
    list.map(fields, fn(f) {
      case is_plain(f.name) {
        True -> f.name
        False -> text(f.name)
      }
      <> case f.kind {
        "bool" -> ": false"
        _ -> ": \"\""
      }
    })
    |> string.join(", ")
  let heads =
    list.map(fields, fn(f) {
      "              <th style=\"text-align:left;padding:8px\"><button type=\"button\" style=\"font:inherit;font-weight:600;background:none;border:0;padding:0;cursor:pointer\" onClick={() => sort("
      <> text(f.name)
      <> ")}>"
      <> page_text(f.name)
      <> "{query.sort === "
      <> text(f.name)
      <> " ? (query.down ? \" ↓\" : \" ↑\") : \"\"}</button></th>\n"
    })
    |> string.concat
  let cells =
    list.map(fields, fn(f) {
      let value = of("r.values", f.name)
      "                <td style=\"padding:8px;max-width:320px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap\">{"
      <> case f.kind {
        "bool" -> value <> " ? \"yes\" : \"no\""
        _ -> value <> " ?? \"\""
      }
      <> "}</td>\n"
    })
    |> string.concat
  let inputs = list.map(fields, input(_, key)) |> string.concat
  "module app/pages

// The rows of the table " <> ffi.regex_replace_all(
    table,
    "[\\x00-\\x1f\\x7f]",
    " ",
  ) <> ", made by `lyngl make:crud` or Lyn Studio. It is yours to change.
//
" <> case options.public {
    True ->
      "// Everybody may open this page and change the rows, also signed out (--public). A guard
// belongs above the page and above each server function: a browser can call them without it.
"
    False ->
      "// The server functions carry the permission themselves: a browser can call them without
// the page. Give it to a role in your bootstrap:
//   permissions.define_role(\"editor\", [\""
      <> permission
      <> "\"])
"
  } <> "
/// The columns that this page shows and may write.
" <> left_out(kept) <> "fn " <> slug <> "_columns() {
  return [" <> columns <> "]
}

/// @Server
" <> guards <> "pub fn list_" <> slug <> "(query: Object) {
  return call(\"crud_list\", " <> text(table) <> ", " <> slug <> "_columns(), query)
}

/// Gives \"\", or what is wrong with the row.
/// @Server
" <> guards <> "pub fn save_" <> slug <> "(key: Any, values: Object) {
  return call(\"crud_save\", " <> text(table) <> ", " <> slug <> "_columns(), key, values)
}

/// @Server
" <> guards <> "pub fn delete_" <> slug <> "(key: Any) {
  return call(\"crud_delete\", " <> text(table) <> ", key)
}

" <> address <> guards <> "pub fn " <> component_of(slug) <> "() {
  Page.title(" <> text(title) <> ")
  let query = state({ page: " <> first <> ", search: \"\", sort: \"\", down: false })
  let found = state(call(\"crud_list\", " <> text(table) <> ", " <> slug <> "_columns(), { page: " <> first <> " }))
  let draft = state(null)
  let error = state(\"\")
" <> case options.virtual {
    True -> "  let top = state(0)\n"
    False -> ""
  } <> "
  fn show(change) {
    const next = { ...query, ...change };
    try {
      found = list_" <> slug <> "(next);
      query = { ...next, page: " <> case options.virtual {
    True -> "0"
    False -> "found.page"
  } <> " };
      error = \"\";
    } catch (e) {
      error = e.message;
    }
  }

  fn sort(name) {
    show({ sort: name, down: query.sort === name && !query.down });
  }

  fn save(e) {
    e.preventDefault();
    try {
      error = save_" <> slug <> "(draft.key, draft.values);
    } catch (e) {
      error = e.message;
    }
    if (error === \"\") {
      draft = null;
      show({});
    }
  }

  fn remove(key) {
    try {
      error = delete_" <> slug <> "(key);
    } catch (e) {
      error = e.message;
    }
    // (the list is read again also when the row was gone)
    const said = error;
    show({});
    if (said !== \"\") {
      error = said;
    }
  }

  return (
    <main style=\"max-width:960px;margin:24px auto;padding:0 16px;font:14px/1.5 ui-sans-serif,system-ui,sans-serif\">
      <header style=\"display:flex;gap:12px;align-items:center;margin-bottom:12px\">
        <h1 style=\"margin:0;flex:1\">{" <> text(title) <> "}</h1>
        <input type=\"search\" placeholder=\"Search\" aria-label=\"Search\" value={query.search} onChange={e => show({ search: e.target.value, page: " <> first <> " })} />
        <button type=\"button\" onClick={() => { error = \"\"; draft = { key: null, values: { " <> empty <> " } }; }}>New</button>
      </header>
      {error === \"\" ? null : <p role=\"alert\" style=\"color:#b91c1c\">{error}</p>}
      {draft === null ? null : (
        <form onSubmit={save} style=\"display:grid;gap:10px;padding:14px;border:1px solid #e2e8f0;border-radius:10px;margin-bottom:16px\">
" <> inputs <> "          <div style=\"display:flex;gap:8px\">
            <button type=\"submit\">Save</button>
            <button type=\"button\" onClick={() => { draft = null; error = \"\"; }}>Cancel</button>
          </div>
        </form>
      )}
" <> case options.virtual {
    True ->
      "      <div style=\"height:480px;overflow:auto;border:1px solid #e2e8f0;border-radius:10px\" onScroll={e => top = Math.max(0, Math.floor(e.target.scrollTop / 40) - 5)}>
        <table style=\"width:100%;border-collapse:collapse\">
          <thead>
            <tr>
"
      <> heads
      <> "              <th></th>
            </tr>
          </thead>
          <tbody>
            <tr style={\"height:\" + top * 40 + \"px\"}></tr>
            {found.rows.slice(top, top + 24).map(r => (
              <tr key={r.key} style=\"height:40px;border-top:1px solid #e2e8f0\">
"
      <> cells
      <> buttons
      <> "              </tr>
            ))}
            <tr style={\"height:\" + Math.max(0, found.rows.length - top - 24) * 40 + \"px\"}></tr>
          </tbody>
        </table>
      </div>
      <p>{found.total} rows</p>
"
    False -> "      <div style=\"overflow-x:auto\">
        <table style=\"width:100%;border-collapse:collapse\">
          <thead>
            <tr>
" <> heads <> "              <th></th>
            </tr>
          </thead>
          <tbody>
            {found.rows.map(r => (
              <tr key={r.key} style=\"border-top:1px solid #e2e8f0\">
" <> cells <> buttons <> "              </tr>
            ))}
          </tbody>
        </table>
      </div>
      <nav aria-label=\"Pages\" style=\"display:flex;gap:8px;align-items:center;margin-top:12px\">
        <button type=\"button\" disabled={found.page <= 1} onClick={() => show({ page: found.page - 1 })}>Back</button>
        <span>Page {found.page} of {found.pages}, {found.total} rows</span>
        <button type=\"button\" disabled={found.page >= found.pages} onClick={() => show({ page: found.page + 1 })}>Next</button>
      </nav>
"
  } <> "    </main>
  )
}
"
}

const buttons =
  "                <td style=\"padding:4px 8px;text-align:right;white-space:nowrap\">
                  <button type=\"button\" onClick={() => { error = \"\"; draft = r; }}>Edit</button>
                  <button type=\"button\" onClick={() => remove(r.key)}>Delete</button>
                </td>
"

fn input(f: Field, key: String) -> String {
  let value = of("draft.values", f.name)
  let set = fn(from) {
    "draft = { ...draft, values: { ...draft.values, "
    <> case is_plain(f.name) {
      True -> f.name
      False -> text(f.name)
    }
    <> ": e.target."
    <> from
    <> " } }"
  }
  // (the key of a row that is there stays as it is)
  let fixed = case f.name == key {
    True -> " disabled={draft.key !== null}"
    False -> ""
  }
  let needed = case f.required {
    True -> " required"
    False -> ""
  }
  case f.kind {
    "bool" ->
      "          <label style=\"display:flex;gap:6px;align-items:center\">
            <input type=\"checkbox\" checked={" <> value <> " ? true : false} onChange={e => " <> set(
        "checked",
      ) <> "} /> " <> page_text(f.name) <> "
          </label>
"
    kind -> {
      let field = case kind {
        "text" -> "<textarea rows={4}"
        "int" -> "<input type=\"number\" step=\"1\""
        "float" -> "<input type=\"number\" step=\"any\""
        "email" -> "<input type=\"email\""
        _ -> "<input type=\"text\""
      }
      "          <label style=\"display:grid;gap:4px\">"
      <> page_text(f.name)
      <> "
            "
      <> field
      <> needed
      <> fixed
      <> " value={"
      <> value
      <> " ?? \"\"} onInput={e => "
      <> set("value")
      <> "} />
          </label>
"
    }
  }
}
