//// Runs a component on the server: its setup (`state`, `context`, `live`, `prop`,
//// `Page.…`, `let`, `if`) and its markup. Values follow JavaScript's rules, because the
//// browser shows the same markup from the same source and both must agree.

import gleam/dict.{type Dict}
import gleam/float
import gleam/int
import gleam/list
import gleam/order
import gleam/result
import gleam/string
import lyn/auth
import lyn/exact
import lyn/ffi
import lyn/html
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}
import lyn/lang.{
  type Expr, type Node, type Stmt, Assign, Attr, Binary, Call, CaseOf, Cond,
  Does, Element, Flag, Fragment, Fun, Gives, Hole, Index, ListOf, Lit, Markup,
  Member, Name, New, Part, Plain, Record, Spread, Step, Text, Unary, Undefined,
  Value,
}
import lyn/permissions
import lyn/runtime.{
  type RenderCtx, type RenderSignal, RenderError, RenderNotFound, RenderOk,
  RenderRedirect,
}

// --- Functions of the app, for `call("name", …)` ---

const fn_prefix = "lyngl_fn:"

pub fn register_fn(name: String, handler: fn(List(JVal)) -> JVal) -> Nil {
  ffi.kv_put(fn_prefix <> name, handler)
}

pub fn reset_fns() -> Nil {
  ffi.kv_clear_prefix(fn_prefix)
}

pub fn registered_fns() -> List(String) {
  ffi.kv_keys_prefix(fn_prefix)
  |> list.map(string.drop_start(_, string.length(fn_prefix)))
}

pub fn call_registered_fn(name: String, args: List(JVal)) -> JVal {
  case ffi.kv_get(fn_prefix <> name) {
    Ok(v) -> {
      let f: fn(List(JVal)) -> JVal = ffi.unsafe_coerce(v)
      f(args)
    }
    Error(_) -> stop("No function is registered as \"" <> name <> "\"")
  }
}

// --- Where it is ---

const place_key = "render:place"

/// What runs next stands here in the file (as `lyn/lang` keeps places), for the line that
/// an error names.
fn here(at: Int) -> Nil {
  ffi.pdict_put(place_key, at)
}

/// Where the last thing that ran stands: after an error, what caused it.
pub fn place() -> Int {
  case ffi.pdict_get(place_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> 0
  }
}

/// Ends the rendering: the visitor gets the error page, the log gets the message.
fn stop(message: String) -> a {
  panic as message
}

// --- Values ---

pub type Val {
  VNull
  VUndef
  VBool(Bool)
  VInt(Int)
  VFloat(Float)
  VStr(String)
  VList(List(Val))
  VObj(List(#(String, Val)))
  /// A list or an object as it came from the app; its items are opened when they are read
  VJson(JVal)
  VFun(fn(List(Val)) -> Val)
  VHtml(String)
}

pub fn from_json(v: JVal) -> Val {
  case v {
    JNull -> VNull
    JBool(b) -> VBool(b)
    JInt(n) -> VInt(n)
    JFloat(f) -> number(f)
    JStr(s) -> VStr(s)
    JArr(_) | JObj(_) -> VJson(v)
  }
}

pub fn to_json(v: Val) -> JVal {
  case v {
    VNull | VUndef | VFun(_) | VHtml(_) -> JNull
    VBool(b) -> JBool(b)
    VInt(n) -> JInt(n)
    VFloat(f) -> JFloat(f)
    VStr(s) -> JStr(s)
    VJson(j) -> j
    VList(xs) -> JArr(list.map(xs, to_json))
    VObj(ps) ->
      JObj(
        list.filter_map(ps, fn(p) {
          case p.1 {
            VUndef | VFun(_) -> Error(Nil)
            v -> Ok(#(p.0, to_json(v)))
          }
        }),
      )
  }
}

/// A whole number is an Int, as JavaScript writes 2.0 as 2.
fn number(f: Float) -> Val {
  case f <. 9_007_199_254_740_992.0 && f >. -9_007_199_254_740_992.0 {
    True -> {
      let n = float.truncate(f)
      case int.to_float(n) == f {
        True -> VInt(n)
        False -> VFloat(f)
      }
    }
    False -> VFloat(f)
  }
}

pub fn truthy(v: Val) -> Bool {
  case v {
    VNull | VUndef | VBool(False) | VInt(0) | VStr("") -> False
    VFloat(f) -> f != 0.0
    _ -> True
  }
}

pub fn text(v: Val) -> String {
  case v {
    VNull -> "null"
    VUndef -> "undefined"
    VBool(True) -> "true"
    VBool(False) -> "false"
    VInt(n) -> int.to_string(n)
    VFloat(f) -> lang.js_number(f)
    VStr(s) -> s
    VHtml(s) -> s
    VFun(_) -> "function"
    VObj(_) | VJson(JObj(_)) -> "[object Object]"
    _ -> join(items(v), ",")
  }
}

fn join(xs: List(Val), with: String) -> String {
  list.map(xs, fn(x) {
    case x {
      VNull | VUndef -> ""
      _ -> text(x)
    }
  })
  |> string.join(with)
}

fn items(v: Val) -> List(Val) {
  case v {
    VList(xs) -> xs
    VJson(JArr(xs)) -> list.map(xs, from_json)
    VStr(s) -> list.map(string.to_graphemes(s), VStr)
    VNull | VUndef -> stop("A list was expected, the value is missing")
    _ -> stop("A list was expected, not " <> kind(v))
  }
}

fn pairs(v: Val) -> List(#(String, Val)) {
  case v {
    VObj(ps) -> ps
    VJson(JObj(ps)) -> list.map(ps, fn(p) { #(p.0, from_json(p.1)) })
    VList(_) | VJson(JArr(_)) ->
      list.index_map(items(v), fn(x, i) { #(int.to_string(i), x) })
    VNull | VUndef -> []
    _ -> []
  }
}

fn kind(v: Val) -> String {
  case v {
    VNull | VObj(_) | VList(_) | VJson(_) | VHtml(_) -> "object"
    VUndef -> "undefined"
    VBool(_) -> "boolean"
    VInt(_) | VFloat(_) -> "number"
    VStr(_) -> "string"
    VFun(_) -> "function"
  }
}

/// A number, or an error when the value isn't one (JavaScript's NaN).
fn to_number(v: Val) -> Result(Float, Nil) {
  case v {
    VInt(n) -> Ok(int.to_float(n))
    VFloat(f) -> Ok(f)
    VNull | VBool(False) -> Ok(0.0)
    VBool(True) -> Ok(1.0)
    VStr(s) ->
      case string.trim(s) {
        "" -> Ok(0.0)
        t ->
          case int.parse(t), float.parse(t) {
            Ok(n), _ if n < 9_007_199_254_740_992 -> Ok(int.to_float(n))
            _, Ok(f) -> Ok(f)
            Ok(n), _ -> Ok(int.to_float(n))
            _, _ -> Error(Nil)
          }
      }
    _ -> Error(Nil)
  }
}

const nan = VStr("NaN")

fn from_number(r: Result(Float, Nil)) -> Val {
  case r {
    Ok(f) -> number(f)
    Error(_) -> nan
  }
}

fn arithmetic(
  a: Val,
  b: Val,
  whole: fn(Int, Int) -> Int,
  parts: fn(Float, Float) -> Float,
) -> Val {
  case a, b {
    VInt(x), VInt(y) -> VInt(whole(x, y))
    _, _ ->
      case to_number(a), to_number(b) {
        Ok(x), Ok(y) -> number(parts(x, y))
        _, _ -> nan
      }
  }
}

fn compare(a: Val, b: Val, holds: fn(order.Order) -> Bool) -> Val {
  case a, b {
    VStr(x), VStr(y) -> VBool(holds(string.compare(x, y)))
    _, _ ->
      case to_number(a), to_number(b) {
        Ok(x), Ok(y) -> VBool(holds(float.compare(x, y)))
        _, _ -> VBool(False)
      }
  }
}

pub fn strict(a: Val, b: Val) -> Bool {
  case a, b {
    VJson(x), VJson(y) -> x == y
    VFun(_), _ | _, VFun(_) -> False
    _, _ -> a == b
  }
}

fn loose(a: Val, b: Val) -> Bool {
  case a, b {
    VNull, VUndef | VUndef, VNull -> True
    VNull, _ | VUndef, _ | _, VNull | _, VUndef -> a == b
    VStr(_), VStr(_) -> a == b
    VStr(_), VInt(_) | VStr(_), VFloat(_) | VStr(_), VBool(_) ->
      same_number(a, b)
    VInt(_), _ | VFloat(_), _ | VBool(_), _ ->
      case kind(b) {
        "object" -> text(a) == text(b)
        _ -> same_number(a, b)
      }
    _, _ -> strict(a, b)
  }
}

fn same_number(a: Val, b: Val) -> Bool {
  case to_number(a), to_number(b) {
    Ok(x), Ok(y) -> x == y
    _, _ -> False
  }
}

fn added(a: Val, b: Val) -> Val {
  let texts = fn(v) {
    case v {
      VStr(_) | VList(_) | VObj(_) | VJson(_) | VFun(_) | VHtml(_) -> True
      _ -> False
    }
  }
  case texts(a) || texts(b) {
    True -> VStr(text(a) <> text(b))
    False -> arithmetic(a, b, fn(x, y) { x + y }, fn(x, y) { x +. y })
  }
}

fn operate(op: String, a: Val, b: Val) -> Val {
  case op {
    "+" -> added(a, b)
    "<>" -> VStr(text(a) <> text(b))
    "-" -> arithmetic(a, b, fn(x, y) { x - y }, fn(x, y) { x -. y })
    "*" -> arithmetic(a, b, fn(x, y) { x * y }, fn(x, y) { x *. y })
    "/" ->
      case to_number(a), to_number(b) {
        Ok(_), Ok(0.0) -> VStr("Infinity")
        Ok(x), Ok(y) -> number(x /. y)
        _, _ -> nan
      }
    "%" ->
      case a, b {
        VInt(_), VInt(0) -> nan
        VInt(x), VInt(y) -> VInt(x % y)
        _, _ ->
          case to_number(a), to_number(b) {
            Ok(x), Ok(y) if y != 0.0 ->
              number(x -. y *. int.to_float(float.truncate(x /. y)))
            _, _ -> nan
          }
      }
    "===" -> VBool(strict(a, b))
    "!==" -> VBool(!strict(a, b))
    "==" -> VBool(loose(a, b))
    "!=" -> VBool(!loose(a, b))
    "<" -> compare(a, b, fn(o) { o == order.Lt })
    "<=" -> compare(a, b, fn(o) { o != order.Gt })
    ">" -> compare(a, b, fn(o) { o == order.Gt })
    ">=" -> compare(a, b, fn(o) { o != order.Lt })
    _ -> stop("The server doesn't know the operator " <> op)
  }
}

// --- Expressions ---

pub type Env =
  Dict(String, Val)

pub fn eval(e: Expr, env: Env) -> Val {
  case e {
    Lit(v) -> from_json(v)
    Undefined -> VUndef
    Name(n, at) ->
      case dict.get(env, n) {
        Ok(v) -> v
        Error(_) -> {
          here(at)
          named_fn(n)
        }
      }
    Member(of, name, maybe, at) ->
      case eval(of, env), maybe {
        VUndef, True | VNull, True -> VUndef
        v, _ -> {
          here(at)
          property(v, name)
        }
      }
    Index(of, i, at) -> {
      let v = eval(of, env)
      let i = eval(i, env)
      here(at)
      indexed(v, i)
    }
    Call(f, args, at) -> call(f, args, env, at)
    New(_, _, at) | Assign(_, _, _, at) | Step(_, _, _, at) -> {
      here(at)
      stop("This can't run while the page is rendered")
    }
    Fun(ps, body, _) ->
      VFun(fn(args) {
        let env = bind(ps, args, env)
        case body {
          Gives(e) -> eval(e, env)
          Does(b) -> run_body(b, env)
        }
      })
    Unary(op, a) -> unary(op, eval(a, env))
    Binary("||", a, b) -> {
      let v = eval(a, env)
      case truthy(v) {
        True -> v
        False -> eval(b, env)
      }
    }
    Binary("&&", a, b) -> {
      let v = eval(a, env)
      case truthy(v) {
        True -> eval(b, env)
        False -> v
      }
    }
    Binary("??", a, b) ->
      case eval(a, env) {
        VNull | VUndef -> eval(b, env)
        v -> v
      }
    Binary(op, a, b) -> {
      let left = eval(a, env)
      operate(op, left, eval(b, env))
    }
    Cond(c, a, b) ->
      case truthy(eval(c, env)) {
        True -> eval(a, env)
        False -> eval(b, env)
      }
    CaseOf(subject, branches) -> choose(eval(subject, env), branches, env)
    ListOf(xs) -> VList(list_of(xs, env))
    Spread(a) -> eval(a, env)
    Record(ps) ->
      VObj(
        list.fold(ps, [], fn(acc, p) {
          case p.0 {
            "..." ->
              list.fold(pairs(eval(p.1, env)), acc, fn(acc, p) {
                list.key_set(acc, p.0, p.1)
              })
            k -> list.key_set(acc, k, eval(p.1, env))
          }
        }),
      )
    Markup(n) -> VHtml(render(n, env))
  }
}

fn list_of(xs: List(Expr), env: Env) -> List(Val) {
  list.flat_map(xs, fn(x) {
    case x {
      Spread(a) -> items(eval(a, env))
      _ -> [eval(x, env)]
    }
  })
}

fn bind(names: List(String), args: List(Val), env: Env) -> Env {
  case names, args {
    [], _ -> env
    [n, ..ns], [] -> bind(ns, [], dict.insert(env, n, VUndef))
    [n, ..ns], [a, ..rest] -> bind(ns, rest, dict.insert(env, n, a))
  }
}

fn choose(v: Val, branches: List(lang.Branch), env: Env) -> Val {
  case branches {
    [] -> VNull
    [b, ..rest] -> {
      let hit =
        list.find_map(b.patterns, fn(p) {
          case p {
            lang.IsAny -> Ok(env)
            lang.IsName(n) -> Ok(dict.insert(env, n, v))
            lang.IsLit(JNull) ->
              case v {
                VNull | VUndef -> Ok(env)
                _ -> Error(Nil)
              }
            lang.IsLit(l) ->
              case strict(from_json(l), v) {
                True -> Ok(env)
                False -> Error(Nil)
              }
          }
        })
      case hit {
        Error(_) -> choose(v, rest, env)
        Ok(env2) ->
          case b.guard {
            Ok(g) ->
              case truthy(eval(g, env2)) {
                True -> eval(b.value, env2)
                False -> choose(v, rest, env)
              }
            Error(_) -> eval(b.value, env2)
          }
      }
    }
  }
}

fn unary(op: String, v: Val) -> Val {
  case op, v {
    "!", _ -> VBool(!truthy(v))
    "typeof", _ -> VStr(kind(v))
    "-", VInt(n) -> VInt(-n)
    "-", _ -> from_number(result.map(to_number(v), fn(f) { 0.0 -. f }))
    _, _ -> from_number(to_number(v))
  }
}

fn property(v: Val, name: String) -> Val {
  case v, name {
    VNull, _ | VUndef, _ -> stop("Can't read ." <> name <> " of " <> text(v))
    VList(xs), "length" -> VInt(list.length(xs))
    VJson(JArr(xs)), "length" -> VInt(list.length(xs))
    VStr(s), "length" -> VInt(string.length(s))
    VObj(ps), _ -> list.key_find(ps, name) |> result.unwrap(VUndef)
    VJson(JObj(ps)), _ ->
      list.key_find(ps, name)
      |> result.map(from_json)
      |> result.unwrap(VUndef)
    _, _ -> VUndef
  }
}

fn indexed(v: Val, i: Val) -> Val {
  case v, i {
    VList(_), VInt(n) | VJson(JArr(_)), VInt(n) | VStr(_), VInt(n) if n >= 0 ->
      items(v) |> list.drop(n) |> list.first |> result.unwrap(VUndef)
    _, _ -> property(v, text(i))
  }
}

fn call(f: Expr, args: List(Expr), env: Env, at: Int) -> Val {
  case f {
    Member(Name("Page", _), "path", _, _) -> VStr(runtime.page_path())
    Member(Name(of, _), name, _, _) ->
      case dict.has_key(env, of) {
        False -> {
          let args = list_of(args, env)
          here(at)
          library(of, name, args)
        }
        True -> method_call(f, args, env)
      }
    Member(_, _, _, _) -> method_call(f, args, env)
    _ -> {
      let run = eval(f, env)
      let args = list_of(args, env)
      here(at)
      case run {
        VFun(run) -> run(args)
        _ -> stop("This isn't a function")
      }
    }
  }
}

fn method_call(f: Expr, args: List(Expr), env: Env) -> Val {
  let assert Member(of, name, maybe, at) = f
  case eval(of, env), maybe {
    VNull, True | VUndef, True -> VUndef
    v, _ -> {
      let args = list_of(args, env)
      here(at)
      case v {
        VObj(_) | VJson(JObj(_)) ->
          case property(v, name) {
            VFun(run) -> run(args)
            _ -> method(v, name, args)
          }
        _ -> method(v, name, args)
      }
    }
  }
}

fn arg(args: List(Val), n: Int) -> Val {
  list.drop(args, n) |> list.first |> result.unwrap(VUndef)
}

fn whole(v: Val, otherwise: Int) -> Int {
  case v {
    VUndef -> otherwise
    _ -> result.unwrap(result.map(to_number(v), float.truncate), 0)
  }
}

fn function(v: Val) -> fn(List(Val)) -> Val {
  case v {
    VFun(f) -> f
    _ -> stop("A function was expected, not " <> kind(v))
  }
}

pub const list_methods = [
  "map", "filter", "find", "findIndex", "some", "every", "reduce", "flatMap",
  "join", "slice", "concat", "includes", "indexOf", "flat", "sort", "reverse",
  "at", "toString",
]

pub const text_methods = [
  "split", "trim", "trimStart", "trimEnd", "toUpperCase", "toLowerCase",
  "charAt", "padStart", "padEnd", "startsWith", "endsWith", "replace",
  "replaceAll", "repeat", "slice", "substring", "includes", "indexOf", "concat",
  "at", "toString", "toFixed",
]

fn method(v: Val, name: String, args: List(Val)) -> Val {
  case v {
    VList(_) | VJson(JArr(_)) -> list_method(items(v), name, args)
    VStr(s) -> text_method(s, name, args)
    VNull | VUndef -> stop("Can't call ." <> name <> "() on " <> text(v))
    _ ->
      case name {
        "toString" -> VStr(text(v))
        "toFixed" ->
          case to_number(v) {
            Ok(f) -> VStr(lang.fixed(f, whole(arg(args, 0), 0)))
            Error(_) -> nan
          }
        _ -> stop("." <> name <> "() can't be called on this while rendering")
      }
  }
}

/// Where a JavaScript slice starts or ends: from the end when it is negative.
fn bound(v: Val, length: Int, otherwise: Int) -> Int {
  let n = whole(v, otherwise)
  case n < 0 {
    True -> int.max(0, length + n)
    False -> int.min(n, length)
  }
}

fn list_method(xs: List(Val), name: String, args: List(Val)) -> Val {
  let first = arg(args, 0)
  let each = fn(x, i) { function(first)([x, VInt(i), VList(xs)]) }
  let found = fn() {
    list.index_map(xs, fn(x, i) { #(x, i) })
    |> list.find(fn(p) { truthy(each(p.0, p.1)) })
  }
  let length = list.length(xs)
  case name {
    "map" -> VList(list.index_map(xs, each))
    "flatMap" -> VList(list.index_map(xs, each) |> list.flat_map(flat_items))
    "flat" -> VList(list.flat_map(xs, flat_items))
    "filter" ->
      VList(
        list.index_map(xs, fn(x, i) { #(x, truthy(each(x, i))) })
        |> list.filter_map(fn(p) {
          case p.1 {
            True -> Ok(p.0)
            False -> Error(Nil)
          }
        }),
      )
    "find" ->
      case found() {
        Ok(p) -> p.0
        Error(_) -> VUndef
      }
    "findIndex" ->
      case found() {
        Ok(p) -> VInt(p.1)
        Error(_) -> VInt(-1)
      }
    "some" -> VBool(result.is_ok(found()))
    "every" ->
      VBool(
        list.index_map(xs, each)
        |> list.all(truthy),
      )
    "reduce" -> {
      let f = function(first)
      let #(start, rest, from) = case args, xs {
        [_, start, ..], _ -> #(start, xs, 0)
        _, [x, ..rest] -> #(x, rest, 1)
        _, [] -> stop(".reduce() of an empty list needs a first value")
      }
      list.index_fold(rest, start, fn(acc, x, i) { f([acc, x, VInt(i + from)]) })
    }
    "join" ->
      VStr(
        join(xs, case first {
          VUndef -> ","
          s -> text(s)
        }),
      )
    "slice" -> {
      let from = bound(first, length, 0)
      let to = bound(arg(args, 1), length, length)
      VList(xs |> list.drop(from) |> list.take(int.max(0, to - from)))
    }
    "concat" -> VList(list.append(xs, list.flat_map(args, flat_items)))
    "includes" -> VBool(list.any(xs, strict(_, first)))
    "indexOf" ->
      VInt(
        list.index_map(xs, fn(x, i) { #(x, i) })
        |> list.find_map(fn(p) {
          case strict(p.0, first) {
            True -> Ok(p.1)
            False -> Error(Nil)
          }
        })
        |> result.unwrap(-1),
      )
    "at" -> {
      let n = whole(first, 0)
      let i = case n < 0 {
        True -> length + n
        False -> n
      }
      case i < 0 {
        True -> VUndef
        False -> arg(xs, i)
      }
    }
    "reverse" -> VList(list.reverse(xs))
    "sort" ->
      VList(
        list.sort(xs, fn(a, b) {
          case first {
            VFun(f) ->
              case to_number(f([a, b])) {
                Ok(n) -> float.compare(n, 0.0)
                Error(_) -> order.Eq
              }
            _ -> string.compare(text(a), text(b))
          }
        }),
      )
    "toString" -> VStr(join(xs, ","))
    _ -> stop("." <> name <> "() isn't known for a list on the server")
  }
}

fn flat_items(v: Val) -> List(Val) {
  case v {
    VList(_) | VJson(JArr(_)) -> items(v)
    _ -> [v]
  }
}

fn text_method(s: String, name: String, args: List(Val)) -> Val {
  let first = arg(args, 0)
  let length = string.length(s)
  let part = fn(from, to) { VStr(string.slice(s, from, int.max(0, to - from))) }
  let pad = fn() {
    let with = case arg(args, 1) {
      VUndef -> " "
      p -> text(p)
    }
    #(whole(first, 0), with)
  }
  case name {
    "split" ->
      case first {
        VUndef -> VList([VStr(s)])
        VStr("") -> VList(items(VStr(s)))
        sep -> VList(list.map(exact.split(s, text(sep)), VStr))
      }
    "trim" -> VStr(string.trim(s))
    "trimStart" -> VStr(string.trim_start(s))
    "trimEnd" -> VStr(string.trim_end(s))
    "toUpperCase" -> VStr(string.uppercase(s))
    "toLowerCase" -> VStr(string.lowercase(s))
    "charAt" -> {
      let i = whole(first, 0)
      case i < 0 {
        True -> VStr("")
        False -> VStr(string.slice(s, i, 1))
      }
    }
    "at" -> {
      let n = whole(first, 0)
      let i = case n < 0 {
        True -> length + n
        False -> n
      }
      case i < 0 || i >= length {
        True -> VUndef
        False -> VStr(string.slice(s, i, 1))
      }
    }
    "padStart" -> {
      let #(n, with) = pad()
      VStr(string.pad_start(s, n, with))
    }
    "padEnd" -> {
      let #(n, with) = pad()
      VStr(string.pad_end(s, n, with))
    }
    "startsWith" -> VBool(string.starts_with(s, text(first)))
    "endsWith" -> VBool(string.ends_with(s, text(first)))
    "includes" -> VBool(exact.contains(s, text(first)))
    "indexOf" ->
      case exact.split_once(s, text(first)) {
        Ok(#(before, _)) -> VInt(string.length(before))
        Error(_) -> VInt(-1)
      }
    "replace" ->
      case exact.split_once(s, text(first)) {
        Ok(#(a, b)) -> VStr(a <> text(arg(args, 1)) <> b)
        Error(_) -> VStr(s)
      }
    "replaceAll" -> VStr(exact.replace(s, text(first), text(arg(args, 1))))
    "repeat" -> VStr(string.repeat(s, int.max(0, whole(first, 0))))
    "slice" ->
      part(bound(first, length, 0), bound(arg(args, 1), length, length))
    "substring" -> {
      let a = int.clamp(whole(first, 0), 0, length)
      let b = int.clamp(whole(arg(args, 1), length), 0, length)
      part(int.min(a, b), int.max(a, b))
    }
    "concat" -> VStr(s <> string.concat(list.map(args, text)))
    "toString" -> VStr(s)
    _ -> stop("." <> name <> "() isn't known for text on the server")
  }
}

/// Functions that work the same in both places, and those of the server only.
pub const plain_fns = [
  "String", "Number", "Boolean", "parseInt", "parseFloat", "isNaN",
  "encodeURIComponent", "upper", "lower", "is_null", "not", "str", "int",
  "empty_obj", "initials", "fmt", "fmtMoney", "fmtPhp", "allowed",
]

pub const server_fns = ["call", "can", "date_iso", "date_add_days"]

fn named_fn(name: String) -> Val {
  let one = fn(f: fn(Val) -> Val) { VFun(fn(args) { f(arg(args, 0)) }) }
  case name {
    "String" | "str" ->
      VFun(fn(args) {
        case args {
          [] -> VStr("")
          [v, ..] -> VStr(text(v))
        }
      })
    "Number" ->
      VFun(fn(args) {
        case args {
          [] -> VInt(0)
          [v, ..] -> from_number(to_number(v))
        }
      })
    "Boolean" -> one(fn(v) { VBool(truthy(v)) })
    "int" | "parseInt" -> one(fn(v) { leading_number(v, "^\\s*([+-]?\\d+)") })
    "parseFloat" ->
      one(leading_number(_, "^\\s*([+-]?\\d+(?:\\.\\d+)?(?:[eE][+-]?\\d+)?)"))
    "isNaN" -> one(fn(v) { VBool(result.is_error(to_number(v))) })
    "encodeURIComponent" -> one(fn(v) { VStr(html.url_encode(text(v))) })
    "upper" -> one(fn(v) { VStr(string.uppercase(shown(v))) })
    "lower" -> one(fn(v) { VStr(string.lowercase(shown(v))) })
    "is_null" -> one(fn(v) { VBool(v == VNull || v == VUndef) })
    "not" -> one(fn(v) { VBool(!truthy(v)) })
    "empty_obj" -> one(fn(_) { VObj([]) })
    "initials" -> one(fn(v) { VStr(html.initials(shown(v))) })
    "fmt" -> one(fn(v) { VStr(money(v, 2)) })
    "fmtMoney" -> one(fn(v) { VStr("$" <> money(v, 0)) })
    "fmtPhp" -> one(fn(v) { VStr("₱" <> money(v, 2)) })
    "allowed" -> one(fn(v) { VBool(permissions.allowed(text(v))) })
    "can" ->
      VFun(fn(args) {
        VBool(auth.can(
          text(arg(args, 0)),
          list.map(list.drop(args, 1), to_json),
        ))
      })
    "call" ->
      VFun(fn(args) {
        from_json(call_registered_fn(
          text(arg(args, 0)),
          list.map(list.drop(args, 1), to_json),
        ))
      })
    "date_iso" -> one(fn(_) { VStr(ffi.date_iso()) })
    "date_add_days" -> one(fn(v) { VStr(ffi.date_add_days(whole(v, 0))) })
    _ -> stop("`" <> name <> "` isn't defined")
  }
}

/// Text without "null" and "undefined".
fn shown(v: Val) -> String {
  case v {
    VNull | VUndef -> ""
    _ -> text(v)
  }
}

/// What `<textarea value={…}>` shows: as the browser's runtime writes a value.
fn filled(v: Val) -> String {
  case v {
    VBool(True) -> "1"
    VBool(False) -> ""
    _ -> shown(v)
  }
}

fn leading_number(v: Val, pattern: String) -> Val {
  case ffi.regex_find_all(text(v), pattern) {
    [[n, ..], ..] -> from_number(to_number(VStr(n)))
    _ -> nan
  }
}

/// 1234.5 as 1,234.50
fn money(v: Val, decimals: Int) -> String {
  let n = result.unwrap(to_number(v), 0.0)
  let digits = lang.fixed(float.absolute_value(n), decimals)
  let #(whole, part) = case exact.split_once(digits, ".") {
    Ok(#(a, b)) -> #(a, "." <> b)
    Error(_) -> #(digits, "")
  }
  let sign = case n <. 0.0 {
    True -> "-"
    False -> ""
  }
  sign <> thousands(whole) <> part
}

fn thousands(s: String) -> String {
  let n = string.length(s)
  case n > 3 {
    True -> thousands(string.drop_end(s, 3)) <> "," <> string.slice(s, n - 3, 3)
    False -> s
  }
}

pub const libraries = [
  #("Math", [
    "round", "floor", "ceil", "abs", "min", "max", "trunc", "pow", "sqrt",
    "sign",
  ]),
  #("Object", ["keys", "values", "entries", "assign"]),
  #("Array", ["isArray"]),
  #("JSON", ["stringify"]),
]

fn library(of: String, name: String, args: List(Val)) -> Val {
  let first = arg(args, 0)
  let math = fn(f: fn(Float) -> Float) {
    from_number(result.map(to_number(first), f))
  }
  let extreme = fn(pick: fn(Float, Float) -> Float) {
    case list.try_map(args, to_number) {
      Ok([x, ..rest]) -> number(list.fold(rest, x, pick))
      _ -> nan
    }
  }
  case of, name {
    "Math", "round" -> math(fn(f) { float.floor(f +. 0.5) })
    "Math", "floor" -> math(float.floor)
    "Math", "ceil" -> math(float.ceiling)
    "Math", "abs" -> math(float.absolute_value)
    "Math", "trunc" -> math(fn(f) { int.to_float(float.truncate(f)) })
    "Math", "sign" ->
      math(fn(f) {
        case f >. 0.0, f <. 0.0 {
          True, _ -> 1.0
          _, True -> -1.0
          _, _ -> 0.0
        }
      })
    "Math", "min" -> extreme(float.min)
    "Math", "max" -> extreme(float.max)
    "Math", "sqrt" ->
      from_number(result.try(to_number(first), float.square_root))
    "Math", "pow" ->
      case to_number(first), to_number(arg(args, 1)) {
        Ok(a), Ok(b) -> from_number(float.power(a, b))
        _, _ -> nan
      }
    "Object", "keys" -> VList(list.map(pairs(first), fn(p) { VStr(p.0) }))
    "Object", "values" -> VList(list.map(pairs(first), fn(p) { p.1 }))
    "Object", "entries" ->
      VList(list.map(pairs(first), fn(p) { VList([VStr(p.0), p.1]) }))
    "Object", "assign" ->
      VObj(
        list.fold(list.flat_map(args, pairs), [], fn(acc, p) {
          list.key_set(acc, p.0, p.1)
        }),
      )
    "Array", "isArray" ->
      VBool(case first {
        VList(_) | VJson(JArr(_)) -> True
        _ -> False
      })
    "JSON", "stringify" if first == VUndef -> VUndef
    "JSON", "stringify" -> VStr(json.encode(to_json(first)))
    _, _ -> stop(of <> "." <> name <> "() can't be called while rendering")
  }
}

// --- Statements ---

pub type Flow {
  Next(Env)
  Gave(Val)
  Left(Env, again: Bool)
  Stopped(RenderSignal)
}

fn run_body(b: List(Stmt), env: Env) -> Val {
  case run(b, env) {
    Gave(v) -> v
    _ -> VUndef
  }
}

/// A function of a file, with the defaults of its parameters.
pub type Helper {
  Helper(
    name: String,
    params: List(#(String, Result(Expr, Nil))),
    body: List(Stmt),
  )
}

/// The functions of a file, for its components and for each other.
pub fn helpers(found: List(Helper)) -> Env {
  list.map(found, fn(h) {
    let body = lang.last_is_value(h.body)
    let run = fn(args) {
      let env = helpers(found)
      run_body(body, bind_defaults(h.params, args, env))
    }
    #(h.name, VFun(run))
  })
  |> dict.from_list
}

fn bind_defaults(
  params: List(#(String, Result(Expr, Nil))),
  args: List(Val),
  env: Env,
) -> Env {
  list.index_fold(params, env, fn(bound, p, i) {
    let v = case arg(args, i), p.1 {
      VUndef, Ok(e) -> eval(e, env)
      v, _ -> v
    }
    dict.insert(bound, p.0, v)
  })
}

/// Runs a server function that is written in a `.lyngl` file.
pub fn run_function(
  helpers: Env,
  params: List(String),
  body: List(Stmt),
  args: List(JVal),
) -> JVal {
  let env = bind(params, list.map(args, from_json), helpers)
  to_json(run_body(lang.last_is_value(body), env))
}

pub fn run(stmts: List(Stmt), env: Env) -> Flow {
  case stmts {
    [] -> Next(env)
    [s, ..rest] ->
      case run_one(s, env) {
        Next(env) -> run(rest, env)
        other -> other
      }
  }
}

/// The statements of a block: what it declares ends with it.
fn run_block(b: List(Stmt), env: Env) -> Flow {
  let own =
    list.filter_map(b, fn(s) {
      case s {
        lang.Let(n, _, _) -> Ok(n)
        _ -> Error(Nil)
      }
    })
  let after = fn(inner) {
    list.fold(own, inner, fn(acc, n) {
      case dict.get(env, n) {
        Ok(v) -> dict.insert(acc, n, v)
        Error(_) -> dict.delete(acc, n)
      }
    })
  }
  case run(b, env) {
    Next(inner) -> Next(after(inner))
    Left(inner, again) -> Left(after(inner), again)
    other -> other
  }
}

fn run_one(s: Stmt, env: Env) -> Flow {
  let at = lang.stmt_at(s)
  // (0: a loop's step, which has no place of its own)
  case at {
    0 -> Nil
    _ -> here(at)
  }
  // (what an expression ran may stand elsewhere)
  let value = fn(e) {
    let v = eval(e, env)
    here(at)
    v
  }
  case s {
    lang.Let(n, e, _) -> Next(dict.insert(env, n, declared(n, e, env)))
    lang.Do(Assign(op, Name(n, _), e, _), _) -> {
      let old = result.unwrap(dict.get(env, n), VUndef)
      let value = fn() { eval(e, env) }
      let new = case op {
        "=" -> value()
        "||=" ->
          case truthy(old) {
            True -> old
            False -> value()
          }
        "&&=" ->
          case truthy(old) {
            True -> value()
            False -> old
          }
        "??=" ->
          case old {
            VNull | VUndef -> value()
            _ -> old
          }
        _ -> operate(string.slice(op, 0, 1), old, value())
      }
      Next(dict.insert(env, n, new))
    }
    lang.Do(Step(op, _, Name(n, _), _), _) -> {
      let old = result.unwrap(dict.get(env, n), VUndef)
      Next(dict.insert(
        env,
        n,
        operate(string.slice(op, 0, 1), from_number(to_number(old)), VInt(1)),
      ))
    }
    lang.Do(Call(Member(Name("Page", _), name, _, _), args, _), _) -> {
      let args = list_of(args, env)
      here(at)
      page_call(name, args, env)
    }
    lang.Do(Call(Name("context_set", _), args, _), _) ->
      case list_of(args, env) {
        [k, v, ..] -> {
          runtime.context_set(text(k), to_json(v))
          Next(env)
        }
        _ -> stop("context_set takes a name and a value")
      }
    lang.Do(e, _) -> {
      let _ = eval(e, env)
      Next(env)
    }
    lang.If(c, yes, no, _) ->
      case truthy(eval(c, env)) {
        True -> run_block(yes, env)
        False -> run_block(no, env)
      }
    lang.Return(Ok(e), _) -> Gave(eval(e, env))
    lang.Return(Error(_), _) -> Gave(VUndef)
    lang.ForOf(n, e, body, _) -> loop_over(n, items(value(e)), body, env)
    lang.While(c, body, _) -> loop_while(c, body, [], env, 0)
    lang.For(first, c, step, body, _) ->
      case run(first, env) {
        Next(env) -> loop_while(c, body, [lang.Do(step, 0)], env, 0)
        other -> other
      }
    lang.Break -> Left(env, False)
    lang.Continue -> Left(env, True)
    lang.Fn(_, _, _, _) -> Next(env)
    lang.Head(kind, e, _) -> page_call(kind, [value(e)], env)
    lang.Throw(e, _) -> stop(text(value(e)))
    lang.Try(_, _, _, _, _) -> stop("`try` can't run while rendering")
  }
}

fn loop_over(n: String, xs: List(Val), body: List(Stmt), env: Env) -> Flow {
  case xs {
    [] -> Next(env)
    [x, ..rest] ->
      case run_block(body, dict.insert(env, n, x)) {
        Next(env) | Left(env, True) -> loop_over(n, rest, body, env)
        Left(env, False) -> Next(env)
        other -> other
      }
  }
}

fn loop_while(
  c: Expr,
  body: List(Stmt),
  step: List(Stmt),
  env: Env,
  turns: Int,
) -> Flow {
  case truthy(eval(c, env)), turns > 1_000_000 {
    _, True -> stop("This loop doesn't end")
    False, _ -> Next(env)
    True, _ ->
      case run_block(body, env) {
        Next(env) | Left(env, True) ->
          case run(step, env) {
            Next(env) -> loop_while(c, body, step, env, turns + 1)
            other -> other
          }
        Left(env, False) -> Next(env)
        other -> other
      }
  }
}

fn page_call(name: String, args: List(Val), env: Env) -> Flow {
  let first = arg(args, 0)
  case name {
    "title" -> {
      runtime.page_title(shown(first))
      Next(env)
    }
    "head" -> {
      runtime.page_head(shown(first))
      Next(env)
    }
    "redirect" -> Stopped(RenderRedirect(text(first), whole(arg(args, 1), 302)))
    "not_found" ->
      Stopped(
        RenderNotFound(case first {
          VUndef -> "Not Found"
          m -> text(m)
        }),
      )
    _ -> stop("Page." <> name <> "() doesn't exist")
  }
}

// --- What a component declares ---

const ctx_key = "render:ctx"

fn ctx() -> RenderCtx {
  case ffi.pdict_get(ctx_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> runtime.ctx_new("", "")
  }
}

fn set_ctx(c: RenderCtx) -> Nil {
  ffi.pdict_put(ctx_key, c)
}

fn declared(name: String, e: Expr, env: Env) -> Val {
  let keep = fn(v: Val) { from_json(to_json(v)) }
  case e {
    Call(Name("state", _), args, _) -> {
      let v = keep(arg(list_of(args, env), 0))
      set_ctx(runtime.ctx_state(ctx(), name, to_json(v)))
      v
    }
    Call(Name("prop", _), args, _) -> {
      let v = keep(arg(list_of(args, env), 0))
      set_ctx(runtime.ctx_prop(ctx(), name, to_json(v)))
      v
    }
    Call(Name("derived", _), [inner], _) -> eval(inner, env)
    Call(Name("context", _), args, _) -> {
      let args = list_of(args, env)
      let #(v, c) =
        runtime.ctx_context(
          ctx(),
          name,
          text(arg(args, 0)),
          to_json(arg(args, 1)),
        )
      set_ctx(c)
      from_json(v)
    }
    Call(Name("live", _), args, _) -> {
      let args = list_of(args, env)
      let channels = case arg(args, 0) {
        VStr(s) -> [s]
        v -> list.map(items(v), text)
      }
      let first = to_json(arg(args, 1))
      let rpc_args = case arg(args, 3) {
        VNull | VUndef -> []
        v -> list.map(items(v), to_json)
      }
      set_ctx(runtime.ctx_live(
        ctx(),
        name,
        channels,
        first,
        text(arg(args, 2)),
        rpc_args,
      ))
      from_json(first)
    }
    _ -> eval(e, env)
  }
}

/// How a component is rendered: as it is, or with marks for the browser.
pub type Mode {
  Static
  /// Its markup is one block that the browser renders again
  Block
  /// Marks around single texts and attributes
  Fine(states: List(String))
  /// `{children}` stays where it is; the parts beside it are blocks
  Around(states: List(String))
}

/// Runs a component: its setup, then its markup, unless the setup returned some.
pub fn render_component(
  helpers: Env,
  setup: List(Stmt),
  view: Node,
  mode: Mode,
  props: List(#(String, Val)),
  ctx0: RenderCtx,
) -> #(RenderSignal, RenderCtx) {
  let outer = ctx()
  let nested = nested_in_block()
  set_ctx(ctx0)
  let outcome =
    ffi.attempt(fn() {
      set_nested(mode == Block)
      case run(setup, dict.merge(helpers, dict.from_list(props))) {
        Stopped(signal) -> signal
        Gave(v) -> RenderOk(framed(child(v), mode))
        Next(env) | Left(env, _) -> RenderOk(render_view(view, mode, env))
      }
    })
  let last = ctx()
  set_ctx(outer)
  set_nested(nested)
  case outcome {
    Ok(signal) -> #(signal, last)
    Error(message) -> #(RenderError(message), last)
  }
}

fn framed(inner: String, mode: Mode) -> String {
  case mode {
    Block -> "<div>" <> runtime.reactive_block(0, inner) <> "</div>"
    _ -> inner
  }
}

/// The same for a component inside a block of another one: without marks of its own.
pub fn render_inside(
  helpers: Env,
  setup: List(Stmt),
  view: Node,
  props: List(#(String, Val)),
  ctx0: RenderCtx,
) -> #(RenderSignal, RenderCtx) {
  let outer = ctx()
  set_ctx(ctx0)
  let outcome =
    ffi.attempt(fn() {
      case run(setup, dict.merge(helpers, dict.from_list(props))) {
        Stopped(signal) -> signal
        Gave(v) -> RenderOk(child(v))
        Next(env) | Left(env, _) -> RenderOk(render(view, env))
      }
    })
  let last = ctx()
  set_ctx(outer)
  // (here and not further out: the place is one of this component's file)
  #(
    case outcome {
      Ok(signal) -> signal
      Error(message) -> RenderError(message)
    },
    last,
  )
}

const nested_key = "render:nested"

fn nested_in_block() -> Bool {
  case ffi.pdict_get(nested_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> False
  }
}

fn set_nested(v: Bool) -> Nil {
  ffi.pdict_put(nested_key, v)
}

// --- Markup ---

/// A value as a child: nothing for null and booleans, a list's items one after another.
fn child(v: Val) -> String {
  case v {
    VHtml(s) -> s
    VNull | VUndef | VBool(_) | VFun(_) -> ""
    VList(_) | VJson(JArr(_)) -> string.concat(list.map(items(v), child))
    VObj(_) | VJson(JObj(_)) ->
      string.concat(list.map(pairs(v), fn(p) { child(p.1) }))
    _ -> html.escape(text(v))
  }
}

pub fn render(node: Node, env: Env) -> String {
  case node {
    Text(t) -> html.escape(t)
    Hole(e, at) -> {
      here(at)
      child(eval(e, env))
    }
    Fragment(kids) -> render_all(kids, env)
    Element(tag, attrs, kids, _) ->
      case permitted(attrs) {
        False -> ""
        True -> tagged(tag, attrs, env, "", fn() { render_all(kids, env) })
      }
    Part(name, attrs, kids, at) ->
      case permitted(attrs) {
        False -> ""
        True -> render_part(name, attrs, kids, env, at)
      }
  }
}

fn render_all(kids: List(Node), env: Env) -> String {
  string.concat(list.map(kids, render(_, env)))
}

pub fn permitted(attrs: List(lang.Attr)) -> Bool {
  list.all(attrs, fn(a) {
    case a {
      Attr("permission", Plain(p), _) -> permissions.allowed(p)
      _ -> True
    }
  })
}

fn attr_value(
  attrs: List(lang.Attr),
  name: String,
  env: Env,
) -> Result(Val, Nil) {
  list.find_map(attrs, fn(a) {
    case a {
      Attr(n, Value(e), at) if n == name -> {
        here(at)
        Ok(eval(e, env))
      }
      Attr(n, Plain(s), _) if n == name -> Ok(VStr(s))
      _ -> Error(Nil)
    }
  })
}

const select_key = "render:select"

fn tagged(
  tag: String,
  attrs: List(lang.Attr),
  env: Env,
  mark: String,
  inner: fn() -> String,
) -> String {
  let value = fn() { attr_value(attrs, "value", env) }
  let open = fn(attrs) { "<" <> tag <> mark <> attrs_html(attrs, env) }
  let without_value = fn() {
    list.filter(attrs, fn(a: lang.Attr) { a.name != "value" })
  }
  case tag {
    "textarea" ->
      case value() {
        Ok(v) ->
          open(without_value())
          <> ">"
          <> html.escape(case filled(v) {
            // the browser drops a first line end, "\r" and "\r\n" too
            "\n" <> _ as s | "\r" <> _ as s -> "\n" <> s
            s -> s
          })
          <> "</textarea>"
        Error(_) -> open(attrs) <> ">" <> inner() <> "</textarea>"
      }
    "select" ->
      case value() {
        Ok(v) -> {
          let outer = ffi.pdict_get(select_key)
          ffi.pdict_put(select_key, shown(v))
          let inside = inner()
          case outer {
            Ok(o) -> ffi.pdict_put(select_key, o)
            Error(_) -> ffi.pdict_del(select_key)
          }
          open(without_value()) <> ">" <> inside <> "</select>"
        }
        Error(_) -> open(attrs) <> ">" <> inner() <> "</select>"
      }
    "option" -> {
      let inside = inner()
      let own = case value() {
        Ok(v) -> shown(v)
        Error(_) -> inside
      }
      let chosen = case ffi.pdict_get(select_key) {
        Ok(v) -> {
          let wanted: String = ffi.unsafe_coerce(v)
          wanted == own
        }
        Error(_) -> False
      }
      open(attrs)
      <> case chosen {
        True -> " selected>"
        False -> ">"
      }
      <> inside
      <> "</option>"
    }
    _ ->
      case list.contains(lang.void_tags, tag) {
        True -> open(attrs) <> ">"
        False -> open(attrs) <> ">" <> inner() <> "</" <> tag <> ">"
      }
  }
}

fn attrs_html(attrs: List(lang.Attr), env: Env) -> String {
  list.map(attrs, fn(a) {
    case a.name, a.value {
      "permission", _ | "key", _ -> ""
      _, Flag -> " " <> a.name
      _, Plain(s) -> html.attribute(a.name, JStr(s))
      _, Value(e) ->
        case lang.is_event(a.name) {
          True -> ""
          False -> {
            here(a.at)
            html.attribute(a.name, to_json(eval(e, env)))
          }
        }
    }
  })
  |> string.concat
}

/// The attributes of a component's tag, as its parameters.
fn part_props(
  attrs: List(lang.Attr),
  kids: List(Node),
  env: Env,
) -> List(#(String, Val)) {
  let given =
    list.filter_map(attrs, fn(a) {
      case a.name, a.value {
        "permission", _ | "key", _ -> Error(Nil)
        n, Flag -> Ok(#(n, VBool(True)))
        n, Plain(s) -> Ok(#(n, VStr(s)))
        n, Value(e) ->
          case lang.is_event(n) {
            True -> Ok(#(n, VFun(fn(_) { VUndef })))
            False -> {
              here(a.at)
              Ok(#(n, eval(e, env)))
            }
          }
      }
    })
  case kids {
    [] -> given
    _ -> list.append(given, [#("children", VHtml(render_all(kids, env)))])
  }
}

fn render_part(
  name: String,
  attrs: List(lang.Attr),
  kids: List(Node),
  env: Env,
  at: Int,
) -> String {
  let props = part_props(attrs, kids, env)
  let kept =
    list.map(props, fn(p) {
      case p {
        #("children", VHtml(s)) -> #("children", JStr(s))
        _ -> #(p.0, to_json(p.1))
      }
    })
  let signal = case nested_in_block() {
    True -> runtime.render_nested(name, kept)
    False -> runtime.render_component(name, kept)
  }
  here(at)
  case signal {
    RenderOk(s) -> s
    RenderError(m) -> stop(m)
    RenderNotFound(m) -> stop(name <> ": " <> m)
    RenderRedirect(_, _) ->
      stop(name <> ": a redirect belongs to the page, not to a part of it")
  }
}

// --- Markup with marks for the browser ---

/// What a component returned, with the marks of its mode.
pub fn render_view(node: Node, mode: Mode, env: Env) -> String {
  case mode {
    Static -> render(node, env)
    Block -> framed(render(node, env), Block)
    Fine(states) -> fine(node, states, env, #(0, 0)).0
    Around(states) -> around(node, states, env, #(0, 0)).0
  }
}

/// Numbers given out so far: elements, then texts or blocks.
type Seq =
  #(Int, Int)

fn fine(
  node: Node,
  states: List(String),
  env: Env,
  seq: Seq,
) -> #(String, Seq) {
  case node {
    Text(t) -> #(html.escape(t), seq)
    Hole(e, at) -> {
      here(at)
      case reads(lang.names(e), states) {
        False -> #(child(eval(e, env)), seq)
        True -> #(
          "<!--pe:t:"
            <> int.to_string(seq.1)
            <> "-->"
            <> child(eval(e, env))
            <> "<!--/pe:t:"
            <> int.to_string(seq.1)
            <> "-->",
          #(seq.0, seq.1 + 1),
        )
      }
    }
    Fragment(kids) -> in_turn(kids, states, env, seq, fine)
    Element(tag, attrs, kids, _) ->
      case permitted(attrs) {
        False -> #("", seq)
        True -> {
          let #(mark, seq) = element_mark(attrs, states, seq)
          let #(inner, after) = in_turn(kids, states, env, seq, fine)
          #(tagged(tag, attrs, env, mark, fn() { inner }), after)
        }
      }
    Part(_, _, _, _) -> #(render(node, env), seq)
  }
}

fn reads(names: List(String), states: List(String)) -> Bool {
  list.any(names, fn(n) { n == "Page.path" || list.contains(states, n) })
}

/// Whether the browser changes this element's own attributes.
pub fn changes(attrs: List(lang.Attr), states: List(String)) -> Bool {
  list.any(attrs, fn(a) {
    case a.value {
      Value(e) -> lang.is_event(a.name) || reads(lang.names(e), states)
      _ -> False
    }
  })
}

fn element_mark(
  attrs: List(lang.Attr),
  states: List(String),
  seq: Seq,
) -> #(String, Seq) {
  case changes(attrs, states) {
    True -> #(
      " data-pe-e=\"" <> int.to_string(seq.0) <> "\"",
      #(seq.0 + 1, seq.1),
    )
    False -> #("", seq)
  }
}

fn in_turn(
  kids: List(Node),
  states: List(String),
  env: Env,
  seq: Seq,
  each: fn(Node, List(String), Env, Seq) -> #(String, Seq),
) -> #(String, Seq) {
  let #(parts, seq) =
    list.fold(kids, #([], seq), fn(acc, k) {
      let #(s, seq) = each(k, states, env, acc.1)
      #([s, ..acc.0], seq)
    })
  #(string.concat(list.reverse(parts)), seq)
}

pub fn holds_children(node: Node) -> Bool {
  case node {
    Text(_) -> False
    Hole(Name("children", _), _) -> True
    Hole(_, _) -> False
    Fragment(kids) -> list.any(kids, holds_children)
    Element(_, _, kids, _) | Part(_, _, kids, _) ->
      list.any(kids, holds_children)
  }
}

/// Whether the browser has something to do in this markup.
pub fn is_active(node: Node, states: List(String)) -> Bool {
  case node {
    Text(_) -> False
    Hole(e, _) -> reads(lang.names(e), states) || has_handlers(e)
    Fragment(kids) -> list.any(kids, is_active(_, states))
    Element(_, attrs, kids, _) | Part(_, attrs, kids, _) ->
      changes(attrs, states) || list.any(kids, is_active(_, states))
  }
}

/// Whether markup inside an expression has event handlers.
fn has_handlers(e: Expr) -> Bool {
  case e {
    Markup(n) -> is_active(n, [])
    Fun(_, Gives(e), _) | Unary(_, e) | Spread(e) | Member(e, _, _, _) ->
      has_handlers(e)
    Fun(_, Does(b), _) -> list.any(b, stmt_has_handlers)
    Binary(_, a, b) | Index(a, b, _) -> has_handlers(a) || has_handlers(b)
    Cond(a, b, c) -> list.any([a, b, c], has_handlers)
    Call(f, args, _) -> list.any([f, ..args], has_handlers)
    ListOf(xs) -> list.any(xs, has_handlers)
    CaseOf(_, bs) -> list.any(bs, fn(b) { has_handlers(b.value) })
    Record(ps) -> list.any(ps, fn(p) { has_handlers(p.1) })
    _ -> False
  }
}

pub fn stmt_has_handlers(s: Stmt) -> Bool {
  case s {
    lang.Let(_, e, _) | lang.Do(e, _) | lang.Return(Ok(e), _) -> has_handlers(e)
    lang.If(_, y, n, _) ->
      list.any(y, stmt_has_handlers) || list.any(n, stmt_has_handlers)
    lang.ForOf(_, _, b, _) | lang.While(_, b, _) | lang.For(_, _, _, b, _) ->
      list.any(b, stmt_has_handlers)
    _ -> False
  }
}

fn around(
  node: Node,
  states: List(String),
  env: Env,
  seq: Seq,
) -> #(String, Seq) {
  case node, holds_children(node) {
    Hole(_, _), True -> #(render(node, env), seq)
    _, False ->
      case is_active(node, states) {
        False -> #(render(node, env), seq)
        True -> {
          let outer = nested_in_block()
          set_nested(True)
          let inner = render(node, env)
          set_nested(outer)
          #(runtime.reactive_block(seq.1, inner), #(seq.0, seq.1 + 1))
        }
      }
    Fragment(kids), True -> in_turn(kids, states, env, seq, around)
    Element(tag, attrs, kids, _), True -> {
      let #(mark, seq) = element_mark(attrs, states, seq)
      let #(inner, after) = in_turn(kids, states, env, seq, around)
      #(tagged(tag, attrs, env, mark, fn() { inner }), after)
    }
    _, True -> #(render(node, env), seq)
  }
}
