//// How the Admin Console shows a function, an endpoint or a handler: its tab, the kind
//// of panel, and the form that asks for its values.
////
//// In a `.lyngl` file this is written above a function, `/// @Admin(group: "Users", type:
//// "table", title: "All Users")`; in Gleam it is a value for `admin.endpoint`,
//// `admin.function` and `admin.add`:
////
//// ```gleam
//// Options(..admin_item.options, group: "Users", panel_type: "table", title: "All Users")
//// ```

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import lyn/ffi
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}
import lyn/lang
import lyn/rpc.{type RpcSpec}

pub type Options {
  Options(
    /// The tab it is in; "" is "General"
    group: String,
    /// One of `types`; "" is "action"
    panel_type: String,
    /// "" makes one of the function's name
    title: String,
    /// "" is the first line of the comment above the function
    description: String,
    icon: String,
    order: Int,
    group_order: Option(Int),
    /// The permission it asks for, besides the function's own guards
    ability: String,
    /// What the form asks for, by the parameter's name
    fields: List(#(String, Field)),
    /// Of a table; of an import, the columns of its CSV template
    columns: List(String),
    /// Asked before it runs
    confirm: String,
    danger: Bool,
    /// Whether it runs when its tab opens: `None` decides by the type
    auto_load: Option(Bool),
    submit_label: String,
    hidden: Bool,
  )
}

pub type Field {
  Field(
    label: String,
    /// One of `inputs`; "" goes by the parameter's type and name
    input: String,
    /// One of `value_types`; "" is the parameter's
    value_type: String,
    /// `None` is what the function says
    required: Option(Bool),
    /// `JNull` is what the function says
    default: JVal,
    placeholder: String,
    help: String,
    /// Value and label; with any, the input is a select
    choices: List(#(String, String)),
    min: JVal,
    max: JVal,
    step: JVal,
    /// The height of a textarea
    rows: Int,
  )
}

/// Nothing set: for a record update.
pub const options =
  Options(
    group: "",
    panel_type: "",
    title: "",
    description: "",
    icon: "",
    order: 100,
    group_order: None,
    ability: "",
    fields: [],
    columns: [],
    confirm: "",
    danger: False,
    auto_load: None,
    submit_label: "",
    hidden: False,
  )

/// Nothing set: for a record update.
pub const field =
  Field(
    label: "",
    input: "",
    value_type: "",
    required: None,
    default: JNull,
    placeholder: "",
    help: "",
    choices: [],
    min: JNull,
    max: JNull,
    step: JNull,
    rows: 3,
  )

pub const types = [
  "table", "stats", "chart", "log", "detail", "form", "import", "action",
  "custom",
]

pub const inputs = [
  "text", "number", "checkbox", "select", "textarea", "json", "email",
  "password", "date", "datetime-local", "url", "tel", "color", "file",
]

pub const value_types = ["int", "float", "bool", "string", "array", "mixed"]

// --- The functions of a project's `.lyngl` files ---

/// A server function (`@Server`), or one for the Admin Console alone (`@Admin` without
/// `@Server`: no page can call it).
pub type Function {
  Function(
    spec: RpcSpec,
    options: Option(Options),
    /// The first line of the comment above it
    doc: String,
    line: Int,
    server: Bool,
  )
}

const functions_prefix = "admin:functions:"

/// The functions of a project, instead of those its last compilation found.
pub fn set_functions(root: String, functions: List(Function)) -> Nil {
  ffi.kv_put(functions_prefix <> root, functions)
}

pub fn functions(root: String) -> List(Function) {
  case ffi.kv_get(functions_prefix <> root) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
}

// --- `@Admin(...)` ---

/// What stands between the parentheses of `@Admin(...)`. A key that isn't known is an
/// error: a misspelled `ability` must not leave a function open.
pub fn parse(text: String) -> Result(Options, String) {
  use #(values, named) <- result.try(lang.arguments(text))
  use start <- result.try(case values {
    [] -> Ok(options)
    [JStr(title)] ->
      case list.key_find(named, "title") {
        Ok(_) -> Error("the title is there twice")
        Error(_) -> Ok(Options(..options, title: title))
      }
    _ -> Error("only the title can stand without a name")
  })
  list.try_fold(named, start, option)
}

fn option(o: Options, pair: #(String, JVal)) -> Result(Options, String) {
  let #(key, v) = pair
  let words = fn(use_it: fn(String) -> Options) {
    result.map(text(key, v), use_it)
  }
  case key {
    "group" -> words(fn(s) { Options(..o, group: s) })
    "type" -> {
      use s <- result.try(one_of(key, v, types))
      Ok(Options(..o, panel_type: s))
    }
    "title" -> words(fn(s) { Options(..o, title: s) })
    "description" -> words(fn(s) { Options(..o, description: s) })
    "icon" -> words(fn(s) { Options(..o, icon: s) })
    "ability" -> {
      use s <- result.try(text(key, v))
      case string.trim(s) {
        "" -> Error("`ability` must name a permission")
        _ -> Ok(Options(..o, ability: s))
      }
    }
    "confirm" -> words(fn(s) { Options(..o, confirm: s) })
    "submit_label" -> words(fn(s) { Options(..o, submit_label: s) })
    "order" -> result.map(whole(key, v), fn(n) { Options(..o, order: n) })
    "group_order" ->
      result.map(whole(key, v), fn(n) { Options(..o, group_order: Some(n)) })
    "danger" -> result.map(flag(key, v), fn(b) { Options(..o, danger: b) })
    "hidden" -> result.map(flag(key, v), fn(b) { Options(..o, hidden: b) })
    "auto_load" ->
      result.map(flag(key, v), fn(b) { Options(..o, auto_load: Some(b)) })
    "columns" ->
      case v {
        JArr(items) ->
          list.try_map(items, text(key, _))
          |> result.map(fn(names) { Options(..o, columns: names) })
        _ -> Error("`columns` must be a list of texts")
      }
    "fields" ->
      case v {
        JObj(pairs) ->
          list.try_map(pairs, fn(p) {
            use f <- result.map(parse_field(p.0, p.1))
            #(p.0, f)
          })
          |> result.map(fn(fields) { Options(..o, fields: fields) })
        _ -> Error("`fields` must be a record: {role: {type: \"select\"}}")
      }
    _ ->
      unknown(key, [
        "group", "type", "title", "description", "icon", "order", "group_order",
        "ability", "fields", "columns", "confirm", "danger", "auto_load",
        "submit_label", "hidden",
      ])
  }
}

fn unknown(key: String, known: List(String)) -> Result(a, String) {
  Error("`" <> key <> "` isn't known. Known are " <> string.join(known, ", "))
}

fn parse_field(name: String, v: JVal) -> Result(Field, String) {
  case v {
    JObj(pairs) ->
      list.try_fold(pairs, field, field_option)
      |> result.map_error(fn(why) { "field " <> name <> ": " <> why })
    _ -> Error("field " <> name <> " must be a record: {type: \"select\"}")
  }
}

fn field_option(f: Field, pair: #(String, JVal)) -> Result(Field, String) {
  let #(key, v) = pair
  let bound = fn(use_it: fn(JVal) -> Field) {
    case v {
      JInt(_) | JFloat(_) | JStr(_) | JNull -> Ok(use_it(v))
      _ -> Error("`" <> key <> "` must be a number or a text")
    }
  }
  case key {
    "label" -> result.map(text(key, v), fn(s) { Field(..f, label: s) })
    "type" -> result.map(one_of(key, v, inputs), fn(s) { Field(..f, input: s) })
    "value_type" ->
      result.map(one_of(key, v, value_types), fn(s) {
        Field(..f, value_type: s)
      })
    "required" ->
      result.map(flag(key, v), fn(b) { Field(..f, required: Some(b)) })
    "default" -> Ok(Field(..f, default: v))
    "placeholder" ->
      result.map(text(key, v), fn(s) { Field(..f, placeholder: s) })
    "help" -> result.map(text(key, v), fn(s) { Field(..f, help: s) })
    "options" -> result.map(choices(v), fn(c) { Field(..f, choices: c) })
    "min" -> bound(fn(v) { Field(..f, min: v) })
    "max" -> bound(fn(v) { Field(..f, max: v) })
    "step" -> bound(fn(v) { Field(..f, step: v) })
    "rows" -> result.map(whole(key, v), fn(n) { Field(..f, rows: n) })
    _ ->
      unknown(key, [
        "label", "type", "value_type", "required", "default", "placeholder",
        "help", "options", "min", "max", "step", "rows",
      ])
  }
}

/// `["a", "b"]`, `[{value: "a", label: "First"}]` or `{a: "First"}`.
fn choices(v: JVal) -> Result(List(#(String, String)), String) {
  let wrong =
    "`options` must be a list of values, of {value: …, label: …}, or a record of labels"
  let one = fn(item) {
    case item {
      JObj(_) ->
        case text("value", json.get(item, "value")), json.get(item, "label") {
          Ok(value), JNull -> Ok(#(value, value))
          Ok(value), JStr(label) -> Ok(#(value, label))
          _, _ -> Error(wrong)
        }
      _ -> text("options", item) |> result.map(fn(s) { #(s, s) })
    }
  }
  case v {
    JArr(items) -> list.try_map(items, one)
    JObj(pairs) ->
      list.try_map(pairs, fn(p) {
        text("options", p.1) |> result.map(fn(label) { #(p.0, label) })
      })
    _ -> Error(wrong)
  }
}

fn text(key: String, v: JVal) -> Result(String, String) {
  case v {
    JStr(s) -> Ok(s)
    JInt(n) -> Ok(int.to_string(n))
    JBool(True) -> Ok("true")
    JBool(False) -> Ok("false")
    JFloat(n) -> Ok(lang.js_number(n))
    _ -> Error("`" <> key <> "` must be a text")
  }
}

fn whole(key: String, v: JVal) -> Result(Int, String) {
  case v {
    JInt(n) -> Ok(n)
    _ -> Error("`" <> key <> "` must be a whole number")
  }
}

fn flag(key: String, v: JVal) -> Result(Bool, String) {
  case v {
    JBool(b) -> Ok(b)
    _ -> Error("`" <> key <> "` must be True or False")
  }
}

fn one_of(
  key: String,
  v: JVal,
  allowed: List(String),
) -> Result(String, String) {
  case v {
    JStr(s) ->
      case list.contains(allowed, s) {
        True -> Ok(s)
        False ->
          Error("`" <> key <> "` must be one of " <> string.join(allowed, ", "))
      }
    _ -> Error("`" <> key <> "` must be one of " <> string.join(allowed, ", "))
  }
}
