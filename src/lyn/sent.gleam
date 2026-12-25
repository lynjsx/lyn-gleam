//// Which values of the server's a component needs in the browser, on the page that is being made.
////
//// `{may && n < 5 ? code : ""}` needs `code` there only if `may` holds: state changes in the
//// browser, `may` doesn't. So after a component is rendered, its code is gone through once more
//// with what the server knows. A side of a condition that this rules out is left out, and a
//// value that nothing else reads isn't sent.

import gleam/dict.{type Dict}
import gleam/list
import gleam/result
import gleam/set.{type Set}
import lyn/ffi
import lyn/json.{type JVal, JArr, JBool, JNull, JStr}
import lyn/lang.{
  type Attr, type Expr, type Node, type Stmt, Assign, Binary, Call, CaseOf, Cond,
  Does, Element, Flag, Fragment, Fun, Gives, Hole, Index, ListOf, Lit, Markup,
  Member, Name, New, Part, Plain, Record, Spread, Step, Text, Unary, Undefined,
  Value,
}
import lyn/ssr.{type Val}

/// What is needed of a component that others show in their markup.
pub type Shape {
  Shape(
    /// With the value of one that isn't given
    params: List(#(String, JVal)),
    helpers: ssr.Env,
    /// Those of them whose value isn't the same each time
    loose: List(String),
    setup: List(Stmt),
    view: Node,
  )
}

/// A name of the component's: what a use of it needs, and what is known of it.
type Seen {
  Seen(
    needs: Set(String),
    /// Whether it may hold, and whether it may not
    may: May,
    /// It is true or false, and nothing else
    is_bool: Bool,
    /// The browser changes it by itself
    is_state: Bool,
    /// The code it comes from
    from: Result(#(Expr, Env), Nil),
  )
}

type May {
  May(yes: Bool, no: Bool)
}

type Env {
  Env(
    /// What no state can change. The other names aren't in here: code that reads one doesn't run.
    values: Dict(String, Val),
    seen: Dict(String, Seen),
    /// What the component's functions need that aren't values, such as handlers
    fns: Dict(String, Set(String)),
    /// A name that isn't known is also one of the language's functions
    hides_fns: Bool,
    depth: Int,
  )
}

const both = May(True, True)

const shape_key = "sent_shape:"

/// Notes what a component looks like, for those that show it.
pub fn register(name: String, shape: Shape) -> Nil {
  ffi.kv_put(shape_key <> name, shape)
}

/// The names of the parameters and of the values of `prop(…)` that the browser needs.
/// `props`: all there are.
pub fn needed(
  shape: Shape,
  mode: ssr.Mode,
  props: List(#(String, JVal)),
) -> List(String) {
  let given = list.map(props, fn(p) { #(p.0, Ok(p.1)) })
  set.to_list(walked(shape, mode, given, False, 0))
}

fn walked(
  shape: Shape,
  mode: ssr.Mode,
  given: List(#(String, Result(JVal, Nil))),
  is_inside: Bool,
  depth: Int,
) -> Set(String) {
  let start =
    Env(
      values: dict.drop(shape.helpers, shape.loose),
      seen: dict.new(),
      fns: dict.new(),
      hides_fns: False,
      depth: depth,
    )
  let start =
    list.fold(shape.params, start, fn(env, p) {
      let value = case p.0, list.key_find(given, p.0) {
        "children", _ -> Error(Nil)
        _, Ok(v) -> v
        _, Error(_) -> Ok(p.1)
      }
      sent(env, p.0, value)
    })
  let run = fn(fns) {
    flow(shape.setup, Env(..start, fns: fns), Place(False, is_inside, given))
  }
  // A handler may use what is declared after it, and other handlers
  let first = run(dict.new())
  let fns = handlers(shape.setup, first.env, dict.new())
  let done = case dict.is_empty(fns) {
    True -> first
    False -> run(fns)
  }
  case done.stops {
    True -> done.needs
    False ->
      set.union(done.needs, case mode {
        ssr.Static -> set.new()
        ssr.Block -> node(shape.view, done.env)
        ssr.Fine(active) -> marked(shape.view, active, done.env)
        ssr.Around(active) -> around(shape.view, active, done.env)
      })
  }
}

fn handlers(
  setup: List(Stmt),
  env: Env,
  fns: Dict(String, Set(String)),
) -> Dict(String, Set(String)) {
  let env = Env(..env, fns: fns)
  let next =
    list.fold(setup, dict.new(), fn(acc, s) {
      case s {
        lang.Fn(n, ps, b, _) ->
          dict.insert(acc, n, called(ps, Does(b), [], Env(..env, depth: 0)))
        _ -> acc
      }
    })
  case next == fns {
    True -> fns
    False -> handlers(setup, env, next)
  }
}

// --- Names ---

fn sent(env: Env, name: String, value: Result(JVal, Nil)) -> Env {
  put(env, name, result.map(value, ssr.from_json), set.from_list([name]))
}

fn put(
  env: Env,
  name: String,
  value: Result(Val, Nil),
  needs: Set(String),
) -> Env {
  put_as(env, name, value, Seen(needs, both, False, False, Error(Nil)))
}

fn put_as(env: Env, name: String, value: Result(Val, Nil), seen: Seen) -> Env {
  case value {
    Ok(v) ->
      Env(
        ..env,
        values: dict.insert(env.values, name, v),
        seen: dict.insert(
          env.seen,
          name,
          Seen(..seen, may: holds(v), is_bool: is_bool_value(v)),
        ),
      )
    Error(_) ->
      Env(
        ..env,
        values: dict.delete(env.values, name),
        seen: dict.insert(env.seen, name, seen),
        hides_fns: env.hides_fns || list.contains(ssr.plain_fns, name),
      )
  }
}

fn put_state(env: Env, name: String) -> Env {
  put_as(env, name, Error(Nil), Seen(set.new(), both, False, True, Error(Nil)))
}

fn put_code(env: Env, name: String, e: Expr) -> Env {
  let v = known(e, env)
  let seen =
    Seen(
      needs: need(e, env),
      may: case v {
        Ok(_) -> both
        Error(_) -> may(e, env)
      },
      is_bool: is_bool(e, env),
      is_state: False,
      from: Ok(#(e, env)),
    )
  put_as(env, name, v, seen)
}

fn holds(v: Val) -> May {
  let yes = ssr.truthy(v)
  May(yes, !yes)
}

fn is_bool_value(v: Val) -> Bool {
  case v {
    ssr.VBool(_) -> True
    _ -> False
  }
}

// --- What no state can change ---

/// The value of code that reads nothing the browser can change, or that doesn't come to it.
fn known(e: Expr, env: Env) -> Result(Val, Nil) {
  case e {
    Lit(v) -> Ok(ssr.from_json(v))
    Name(n, _) ->
      case dict.has_key(env.seen, n) {
        True -> dict.get(env.values, n)
        False -> run(e, env)
      }
    _ -> run(e, env)
  }
}

fn run(e: Expr, env: Env) -> Result(Val, Nil) {
  let hidden = fn() {
    list.any(lang.names(e), fn(n) {
      list.contains(ssr.plain_fns, n)
      && dict.has_key(env.seen, n)
      && !dict.has_key(env.values, n)
    })
  }
  case is_plain(e) && !{ env.hides_fns && hidden() } {
    False -> Error(Nil)
    True ->
      ffi.attempt(fn() { ssr.eval(e, env.values) }) |> result.replace_error(Nil)
  }
}

/// The functions of a file that are something else when they are asked again, or at another address.
pub fn loose(fns: List(#(String, List(Stmt)))) -> List(String) {
  loose_too(fns, [])
}

fn loose_too(
  fns: List(#(String, List(Stmt))),
  found: List(String),
) -> List(String) {
  let next =
    list.filter_map(fns, fn(f) {
      let names = lang.block_names(f.1, [])
      case
        !list.all(f.1, is_plain_stmt)
        || list.any(names, list.contains(found, _))
      {
        True -> Ok(f.0)
        False -> Error(Nil)
      }
    })
  case next == found {
    True -> found
    False -> loose_too(fns, next)
  }
}

/// Code that may run a second time: it renders nothing, asks nothing of the server's functions
/// and doesn't read the address, which the browser follows.
fn is_plain(e: Expr) -> Bool {
  case e {
    Lit(_) | Undefined -> True
    Name(n, _) -> !list.contains(ssr.server_fns, n) && n != "z_index_next"
    Member(Name("Page", _), _, _, _) -> False
    Member(of, _, _, _) -> is_plain(of)
    Unary(_, a) | Spread(a) -> is_plain(a)
    Index(a, b, _) | Binary(_, a, b) -> is_plain(a) && is_plain(b)
    Cond(a, b, c) -> is_plain(a) && is_plain(b) && is_plain(c)
    Call(f, args, _) -> is_plain(f) && list.all(args, is_plain)
    Fun(_, Gives(e), _) -> is_plain(e)
    Fun(_, Does(b), _) -> list.all(b, is_plain_stmt)
    CaseOf(s, bs) ->
      is_plain(s)
      && list.all(bs, fn(b) {
        is_plain(b.value) && result.unwrap(result.map(b.guard, is_plain), True)
      })
    ListOf(xs) -> list.all(xs, is_plain)
    Record(ps) -> list.all(ps, fn(p) { is_plain(p.1) })
    New(_, _, _) | Assign(_, _, _, _) | Step(_, _, _, _) | Markup(_) -> False
  }
}

fn is_plain_stmt(s: Stmt) -> Bool {
  case s {
    lang.Let(_, e, _) | lang.Return(Ok(e), _) | lang.Throw(e, _) -> is_plain(e)
    lang.Do(Assign(_, Name(_, _), e, _), _) -> is_plain(e)
    lang.Do(Step(_, _, Name(_, _), _), _) -> True
    lang.If(c, y, n, _) ->
      is_plain(c) && list.all(y, is_plain_stmt) && list.all(n, is_plain_stmt)
    lang.Return(Error(_), _) | lang.Break | lang.Continue -> True
    lang.Do(e, _) -> is_plain(e)
    lang.ForOf(_, e, b, _) | lang.While(e, b, _) ->
      is_plain(e) && list.all(b, is_plain_stmt)
    _ -> False
  }
}

/// Whether code may hold, and whether it may not, whatever the state is.
fn may(e: Expr, env: Env) -> May {
  case known(e, env) {
    Ok(v) -> holds(v)
    Error(_) ->
      case e {
        Unary("!", a) | Call(Name("not", _), [a], _) -> {
          let m = may(a, env)
          May(m.no, m.yes)
        }
        Binary("&&", a, b) -> {
          let a = may(a, env)
          let b = may(b, env)
          May(a.yes && b.yes, a.no || b.no)
        }
        Binary("||", a, b) -> {
          let a = may(a, env)
          let b = may(b, env)
          May(a.yes || b.yes, a.no && b.no)
        }
        Binary("??", a, b) -> either(may(a, env), may(b, env))
        // show == true, when it can't hold
        Binary("===", a, Lit(JBool(b)))
        | Binary("==", a, Lit(JBool(b)))
        | Binary("===", Lit(JBool(b)), a)
        | Binary("==", Lit(JBool(b)), a) -> {
          let m = may(a, env)
          case b {
            True -> May(m.yes, True)
            False -> May(m.no, True)
          }
        }
        Cond(c, a, b) -> {
          let c = may(c, env)
          case c.yes, c.no {
            True, True -> either(may(a, env), may(b, env))
            True, False -> may(a, env)
            _, _ -> may(b, env)
          }
        }
        CaseOf(subject, bs) ->
          list.fold(branches(subject, bs, env), May(False, False), fn(m, b) {
            either(m, may(b.0, b.1))
          })
        Name(n, _) ->
          dict.get(env.seen, n)
          |> result.map(fn(s) { s.may })
          |> result.unwrap(both)
        Markup(_) | ListOf(_) | Record(_) | Fun(_, _, _) -> May(True, False)
        _ -> both
      }
  }
}

fn either(a: May, b: May) -> May {
  May(a.yes || b.yes, a.no || b.no)
}

fn is_bool(e: Expr, env: Env) -> Bool {
  case e {
    Lit(JBool(_)) | Unary("!", _) -> True
    Binary(op, a, b) ->
      case op {
        "==" | "!=" | "===" | "!==" | "<" | ">" | "<=" | ">=" -> True
        "&&" | "||" | "??" -> is_bool(a, env) && is_bool(b, env)
        _ -> False
      }
    Cond(_, a, b) -> is_bool(a, env) && is_bool(b, env)
    Call(Name(n, _), _, _) ->
      list.contains(["not", "is_null", "allowed", "isNaN", "Boolean"], n)
      && !dict.has_key(env.seen, n)
    Name(n, _) ->
      dict.get(env.seen, n)
      |> result.map(fn(s) { s.is_bool })
      |> result.unwrap(False)
    _ -> False
  }
}

/// The branches of a `case` that some state can come to, each with the names it has.
fn branches(
  subject: Expr,
  bs: List(lang.Branch),
  env: Env,
) -> List(#(Expr, Env, Result(Expr, Nil))) {
  let v = known(subject, env)
  let is_bool = is_bool(subject, env)
  let left = may(subject, env)
  list.fold_until(bs, #([], left), fn(acc, b) {
    let #(found, left) = acc
    let hits =
      list.filter_map(b.patterns, fn(p) {
        case p, v {
          lang.IsAny, _ | lang.IsName(_), _ if left.yes || left.no ->
            Ok(#(p, True))
          lang.IsAny, _ | lang.IsName(_), _ -> Error(Nil)
          lang.IsLit(JNull), Ok(ssr.VNull)
          | lang.IsLit(JNull), Ok(ssr.VUndef)
          -> Ok(#(p, True))
          lang.IsLit(l), Ok(v) ->
            case ssr.strict(ssr.from_json(l), v) {
              True -> Ok(#(p, True))
              False -> Error(Nil)
            }
          lang.IsLit(l), Error(_) -> {
            let yes = ssr.truthy(ssr.from_json(l))
            case yes && left.yes || !yes && left.no {
              True -> Ok(#(p, False))
              False -> Error(Nil)
            }
          }
        }
      })
    case hits {
      [] -> list.Continue(acc)
      _ -> {
        let inner =
          list.fold(hits, env, fn(env, h) {
            case h.0 {
              lang.IsName(n) ->
                put_as(
                  env,
                  n,
                  v,
                  Seen(set.new(), left, is_bool, False, Error(Nil)),
                )
              _ -> env
            }
          })
        let guarded = case b.guard {
          Ok(g) -> may(g, inner)
          Error(_) -> May(True, False)
        }
        let found = [#(b.value, inner, b.guard), ..found]
        let found = case guarded.yes {
          True -> found
          // (its guard is still asked)
          False -> [#(Undefined, inner, b.guard), ..list.drop(found, 1)]
        }
        let sure = list.any(hits, fn(h) { h.1 }) && !guarded.no
        // true and false are all that a condition can be
        let left = case is_bool && !guarded.no {
          False -> left
          True ->
            list.fold(b.patterns, left, fn(left, p) {
              case p {
                lang.IsLit(JBool(True)) -> May(False, left.no)
                lang.IsLit(JBool(False)) -> May(left.yes, False)
                _ -> left
              }
            })
        }
        case sure || !left.yes && !left.no {
          True -> list.Stop(#(found, left))
          False -> list.Continue(#(found, left))
        }
      }
    }
  }).0
  |> list.reverse
}

// --- What code needs ---

fn all(xs: List(a), env: Env, one: fn(a, Env) -> Set(String)) -> Set(String) {
  list.fold(xs, set.new(), fn(acc, x) { set.union(acc, one(x, env)) })
}

fn need(e: Expr, env: Env) -> Set(String) {
  case e {
    Lit(_) | Undefined -> set.new()
    Name(n, _) -> need_name(n, env)
    Member(of, _, _, _) -> need(of, env)
    Index(a, b, _) | Assign(_, a, b, _) -> all([a, b], env, need)
    New(f, args, _) -> all([f, ..args], env, need)
    Call(Member(of, method, _, _), [f, ..args], _) ->
      case code_of(f, env) {
        Ok(#(ps, body, fenv)) if method == "reduce" ->
          each_row(of, env, fenv, fn(row, _) {
            called(ps, body, [Error(Nil), row], fenv)
          })
          |> set.union(all([of, ..args], env, need))
        Ok(#(ps, body, fenv)) ->
          each_row(of, env, fenv, fn(row, i) {
            case list.contains(by_row, method) {
              True -> called(ps, body, [row, i], fenv)
              False -> called(ps, body, [], fenv)
            }
          })
          |> set.union(all([of, ..args], env, need))
        Error(_) -> all([of, f, ..args], env, need)
      }
    Call(f, args, _) -> {
      let given = all(args, env, need)
      case code_of(f, env) {
        Ok(#(ps, body, fenv)) if env.depth < 30 -> {
          let values = case list.any(args, is_spread) {
            True -> []
            False -> list.map(args, known(_, env))
          }
          set.union(
            given,
            called(ps, body, values, Env(..fenv, depth: env.depth + 1)),
          )
        }
        _ -> set.union(given, need(f, env))
      }
    }
    Fun(ps, body, _) -> called(ps, body, [], env)
    Unary(_, a) | Spread(a) | Step(_, _, a, _) -> need(a, env)
    Binary("&&", a, b) ->
      case may(a, env).yes {
        True -> all([a, b], env, need)
        False -> need(a, env)
      }
    Binary("||", a, b) ->
      case may(a, env).no {
        True -> all([a, b], env, need)
        False -> need(a, env)
      }
    Binary(_, a, b) -> all([a, b], env, need)
    Cond(c, a, b) -> {
      let m = may(c, env)
      need(c, env) |> also(m.yes, a, env) |> also(m.no, b, env)
    }
    CaseOf(subject, bs) ->
      list.fold(branches(subject, bs, env), need(subject, env), fn(acc, b) {
        let acc = set.union(acc, need(b.0, b.1))
        case b.2 {
          Ok(g) -> set.union(acc, need(g, b.1))
          Error(_) -> acc
        }
      })
    ListOf(xs) -> all(xs, env, need)
    Record(ps) -> all(ps, env, fn(p, env) { need(p.1, env) })
    Markup(n) -> node(n, env)
  }
}

fn also(acc: Set(String), really: Bool, e: Expr, env: Env) -> Set(String) {
  case really {
    True -> set.union(acc, need(e, env))
    False -> acc
  }
}

fn is_spread(e: Expr) -> Bool {
  case e {
    Spread(_) -> True
    _ -> False
  }
}

fn need_name(n: String, env: Env) -> Set(String) {
  case dict.get(env.seen, n), dict.get(env.fns, n) {
    Ok(s), _ -> s.needs
    _, Ok(needs) -> needs
    _, _ -> set.new()
  }
}

/// A function that stands here, or that a name stands for.
fn code_of(e: Expr, env: Env) -> Result(#(List(String), lang.Body, Env), Nil) {
  case e {
    Fun(ps, body, _) -> Ok(#(ps, body, env))
    Name(n, _) ->
      case dict.get(env.seen, n) {
        Ok(Seen(from: Ok(#(e, from)), ..)) ->
          code_of(e, Env(..from, depth: env.depth + 1))
        _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// What a function needs that is called with these values; the others aren't known.
fn called(
  ps: List(String),
  body: lang.Body,
  args: List(Result(Val, Nil)),
  env: Env,
) -> Set(String) {
  let env =
    list.index_fold(ps, env, fn(env, p, i) {
      let v = list.drop(args, i) |> list.first |> result.flatten
      put(env, p, v, set.new())
    })
  case body {
    Gives(e) -> need(e, env)
    Does(b) -> flow(b, env, Place(True, False, [])).needs
  }
}

/// Methods that give their function one row after another.
const by_row = [
  "map", "filter", "find", "findIndex", "some", "every", "flatMap", "forEach",
]

/// What a function needs for the rows that a list can have.
fn each_row(
  of: Expr,
  env: Env,
  inner: Env,
  one: fn(Result(Val, Nil), Result(Val, Nil)) -> Set(String),
) -> Set(String) {
  let any = fn() { one(Error(Nil), Error(Nil)) }
  case env.depth > 30 || inner.depth > 30, rows(of, env, False) {
    True, _ | _, Error(_) -> any()
    _, Ok(#(_, [])) -> set.new()
    _, Ok(#(in_order, xs)) -> {
      // (no more than this, however many rows there are)
      let most = any()
      list.index_map(xs, fn(x, i) { #(x, i) })
      |> list.fold_until(set.new(), fn(acc, x) {
        let i = case in_order {
          True -> Ok(ssr.VInt(x.1))
          False -> Error(Nil)
        }
        let acc = set.union(acc, one(Ok(x.0), i))
        case set.size(acc) >= set.size(most) {
          True -> list.Stop(acc)
          False -> list.Continue(acc)
        }
      })
    }
  }
}

/// Every row that a list can have, whatever the state is, and whether they are these in this order.
/// `added`: it is given to `concat`, where what isn't a list is a row.
fn rows(e: Expr, env: Env, added: Bool) -> Result(#(Bool, List(Val)), Nil) {
  let some = fn(parts: List(#(Expr, Env))) {
    list.try_map(parts, fn(p) { rows(p.0, p.1, added) })
    |> result.map(fn(all) { #(False, list.flat_map(all, fn(r) { r.1 })) })
  }
  case known(e, env) {
    Ok(ssr.VList(xs)) -> Ok(#(True, xs))
    Ok(ssr.VJson(JArr(xs))) -> Ok(#(True, list.map(xs, ssr.from_json)))
    Ok(ssr.VNull) | Ok(ssr.VUndef) | Ok(ssr.VJson(JNull)) if !added ->
      Ok(#(False, []))
    Ok(_) -> Error(Nil)
    Error(_) ->
      case e {
        Name(n, _) ->
          case dict.get(env.seen, n) {
            Ok(Seen(from: Ok(#(e, from)), ..)) ->
              rows(e, from, added) |> result.map(fn(r) { #(False, r.1) })
            _ -> Error(Nil)
          }
        Call(Member(of, m, _, _), args, _) ->
          case m {
            "filter" | "slice" | "sort" | "reverse" -> some([#(of, env)])
            "concat" -> {
              use own <- result.try(rows(of, env, added))
              use more <- result.map(
                list.try_map(args, fn(a) { rows(a, env, True) }),
              )
              #(False, list.flat_map([own, ..more], fn(r) { r.1 }))
            }
            _ -> Error(Nil)
          }
        Cond(c, a, b) -> {
          let m = may(c, env)
          some(
            list.append(
              case m.yes {
                True -> [#(a, env)]
                False -> []
              },
              case m.no {
                True -> [#(b, env)]
                False -> []
              },
            ),
          )
        }
        CaseOf(subject, bs) ->
          some(list.map(branches(subject, bs, env), fn(b) { #(b.0, b.1) }))
        Binary("||", a, b) | Binary("??", a, b) -> some([#(a, env), #(b, env)])
        ListOf(xs) ->
          list.try_map(xs, fn(x) {
            case x {
              Spread(a) -> Ok(#(a, env))
              _ -> Error(Nil)
            }
          })
          |> result.try(some)
        _ -> Error(Nil)
      }
  }
}

// --- Statements ---

type Flow {
  Flow(env: Env, needs: Set(String), stops: Bool)
}

type Place {
  Place(
    /// Its lines run in the browser as they stand. Of a component's own only those that its markup needs do.
    all_run: Bool,
    /// The component may be made in the browser, with its first state
    starts: Bool,
    given: List(#(String, Result(JVal, Nil))),
  )
}

fn flow(b: List(Stmt), env: Env, at: Place) -> Flow {
  list.fold_until(b, Flow(env, set.new(), False), fn(acc, s) {
    let done = one(s, acc.env, at)
    let acc = Flow(..done, needs: set.union(acc.needs, done.needs))
    case acc.stops {
      True -> list.Stop(acc)
      False -> list.Continue(acc)
    }
  })
}

fn one(s: Stmt, env: Env, at: Place) -> Flow {
  let goes_on = fn(env, needs) { Flow(env, needs, False) }
  let first_state = fn(n, args) {
    goes_on(put_state(env, n), case at.starts {
      True -> all(args, env, need)
      False -> set.new()
    })
  }
  case s {
    lang.Let(n, Call(Name("state", _), args, _), _) if !at.all_run ->
      first_state(n, args)
    lang.Let(n, Call(Name("context", _), args, _), _) if !at.all_run ->
      first_state(n, args)
    lang.Let(n, Call(Name("live", _), _, _), _) if !at.all_run ->
      goes_on(put_state(env, n), set.new())
    lang.Let(n, Call(Name("prop", _), _, _), _) if !at.all_run ->
      goes_on(
        sent(env, n, result.flatten(list.key_find(at.given, n))),
        set.new(),
      )
    lang.Let(n, Call(Name("request", _), args, _), _) if !at.all_run ->
      goes_on(
        put_state(env, n),
        all(args, env, fn(a, env) {
          case a {
            Record(ps) ->
              need(Record(list.filter(ps, fn(p) { p.0 != "initial" })), env)
            _ -> need(a, env)
          }
        }),
      )
    lang.Let(n, Call(Name("derived", _), [e], _), p) if !at.all_run ->
      one(lang.Let(n, e, p), env, at)
    lang.Let(n, e, _) -> {
      let after = put_code(env, n, e)
      goes_on(after, case at.all_run {
        True -> need_name(n, after)
        False -> set.new()
      })
    }
    lang.Do(Assign(op, Name(n, _), e, _), _) -> {
      let needs = need(e, env)
      let after = case dict.get(env.seen, n), op {
        Ok(old), "=" if !old.is_state -> {
          let after = put_code(env, n, e)
          add_needs(after, n, old.needs)
        }
        Ok(old), _ if !old.is_state ->
          put(env, n, Error(Nil), set.union(needs, old.needs))
        _, _ -> env
      }
      goes_on(after, case at.all_run {
        True -> needs
        False -> set.new()
      })
    }
    lang.Do(Step(_, _, Name(n, _), _), _) ->
      case dict.get(env.seen, n) {
        Ok(old) if !old.is_state ->
          goes_on(put(env, n, Error(Nil), old.needs), set.new())
        _ -> goes_on(env, set.new())
      }
    // (the browser follows a title that state changes)
    lang.Do(Call(Member(Name("Page", _), kind, _, _), [e], _), _)
      if !at.all_run
    ->
      goes_on(env, case kind == "title" || kind == "head", known(e, env) {
        True, Error(_) -> need(e, env)
        _, _ -> set.new()
      })
    lang.Do(e, _) | lang.Throw(e, _) ->
      goes_on(env, case at.all_run {
        True -> need(e, env)
        False -> set.new()
      })
    lang.Head(_, e, _) -> goes_on(env, need(e, env))
    lang.Return(Ok(e), _) -> Flow(env, need(e, env), True)
    lang.Return(Error(_), _) -> Flow(env, set.new(), True)
    lang.If(c, yes, no, _) -> {
      let m = may(c, env)
      let run = Place(..at, all_run: True)
      let nothing = Flow(env, set.new(), True)
      let a = case m.yes {
        True -> flow(yes, env, run)
        False -> nothing
      }
      let b = case m.no {
        True -> flow(no, env, run)
        False -> nothing
      }
      let needs = need(c, env) |> set.union(a.needs) |> set.union(b.needs)
      let own =
        list.filter_map(list.append(yes, no), fn(s) {
          case s {
            lang.Let(n, _, _) -> Ok(n)
            _ -> Error(Nil)
          }
        })
      let after =
        list.unique(lang.assigned([s]))
        |> list.fold(env, fn(after, n) {
          case dict.get(env.seen, n) {
            Ok(old) if !old.is_state ->
              case m.yes && !a.stops, m.no && !b.stops, list.contains(own, n) {
                _, _, True | True, True, _ | False, False, _ ->
                  met(after, n, a.env, b.env, old)
                True, False, _ -> taken(after, n, a.env)
                False, True, _ -> taken(after, n, b.env)
              }
              |> add_needs(n, set.union(needs, old.needs))
            _ -> after
          }
        })
      let runs = at.all_run || lang.returns([s])
      Flow(
        after,
        case runs {
          True -> needs
          False -> set.new()
        },
        a.stops && b.stops,
      )
    }
    lang.Fn(_, _, _, _) | lang.Break | lang.Continue -> goes_on(env, set.new())
    lang.ForOf(_, _, _, _)
    | lang.For(_, _, _, _, _)
    | lang.While(_, _, _)
    | lang.Try(_, _, _, _, _) -> {
      // Everything that is named in it
      let needs = all(lang.stmt_names(s), env, need_name)
      let after =
        list.fold(lang.assigned([s]), env, fn(after, n) {
          case dict.get(env.seen, n) {
            Ok(old) if !old.is_state ->
              put(after, n, Error(Nil), set.union(needs, old.needs))
            _ -> after
          }
        })
      goes_on(after, case at.all_run || lang.returns([s]) {
        True -> needs
        False -> set.new()
      })
    }
  }
}

fn add_needs(env: Env, n: String, more: Set(String)) -> Env {
  case dict.get(env.seen, n) {
    Ok(s) ->
      Env(
        ..env,
        seen: dict.insert(
          env.seen,
          n,
          Seen(..s, needs: set.union(s.needs, more)),
        ),
      )
    Error(_) -> env
  }
}

/// A name as the only branch that can be taken leaves it.
fn taken(env: Env, n: String, branch: Env) -> Env {
  case dict.get(branch.seen, n) {
    Ok(s) -> put_as(env, n, dict.get(branch.values, n), s)
    Error(_) -> env
  }
}

/// A name after a condition that the state decides.
fn met(env: Env, n: String, a: Env, b: Env, old: Seen) -> Env {
  let sa = result.unwrap(dict.get(a.seen, n), old)
  let sb = result.unwrap(dict.get(b.seen, n), old)
  put_as(
    env,
    n,
    Error(Nil),
    Seen(
      set.union(sa.needs, sb.needs),
      either(sa.may, sb.may),
      sa.is_bool && sb.is_bool,
      False,
      Error(Nil),
    ),
  )
}

// --- Markup ---

fn node(n: Node, env: Env) -> Set(String) {
  case n {
    Text(_) -> set.new()
    Hole(e, _) -> need(e, env)
    Fragment(kids) -> all(kids, env, node)
    Element(_, attrs, kids, _) ->
      case ssr.permitted(attrs) {
        False -> set.new()
        True -> set.union(all(attrs, env, attr), all(kids, env, node))
      }
    Part(name, attrs, kids, _) ->
      case ssr.permitted(attrs) {
        False -> set.new()
        True -> {
          let used = used(name, attrs, env)
          list.filter(attrs, fn(a) { a.name == "key" || used(a.name) })
          |> all(env, attr)
          |> set.union(all(kids, env, node))
        }
      }
  }
}

fn attr(a: Attr, env: Env) -> Set(String) {
  case a.value {
    Value(e) -> need(e, env)
    _ -> set.new()
  }
}

/// Which of the values that a component is given here it uses.
fn used(name: String, attrs: List(Attr), env: Env) -> fn(String) -> Bool {
  case ffi.kv_get(shape_key <> name), env.depth > 20 {
    Ok(shape), False -> {
      let given =
        list.map(attrs, fn(a) {
          #(a.name, case a.value {
            Flag -> Ok(JBool(True))
            Plain(s) -> Ok(JStr(s))
            Value(e) ->
              case lang.is_event(a.name) {
                True -> Error(Nil)
                False ->
                  case known(e, env) {
                    Ok(ssr.VFun(_)) | Ok(ssr.VHtml(_)) | Error(_) -> Error(Nil)
                    Ok(v) -> Ok(ssr.to_json(v))
                  }
              }
          })
        })
      let names =
        walked(ffi.unsafe_coerce(shape), ssr.Block, given, True, env.depth + 1)
      set.contains(names, _)
    }
    _, _ -> fn(_) { True }
  }
}

/// The marks of ssr.render_view: only these are worked out in the browser.
fn marked(n: Node, active: List(String), env: Env) -> Set(String) {
  case n {
    Text(_) | Part(_, _, _, _) -> set.new()
    Hole(e, _) ->
      case ssr.is_active(n, active) {
        True -> need(e, env)
        False -> set.new()
      }
    Fragment(kids) -> all(kids, env, fn(k, env) { marked(k, active, env) })
    Element(_, attrs, kids, _) ->
      case ssr.permitted(attrs) {
        False -> set.new()
        True ->
          set.union(
            marked_attrs(attrs, active, env),
            all(kids, env, fn(k, env) { marked(k, active, env) }),
          )
      }
  }
}

fn marked_attrs(
  attrs: List(Attr),
  active: List(String),
  env: Env,
) -> Set(String) {
  list.filter(attrs, fn(a) { ssr.changes([a], active) }) |> all(env, attr)
}

fn around(n: Node, active: List(String), env: Env) -> Set(String) {
  case n, ssr.holds_children(n) {
    _, False ->
      case ssr.is_active(n, active) {
        True -> node(n, env)
        False -> set.new()
      }
    Fragment(kids), _ -> all(kids, env, fn(k, env) { around(k, active, env) })
    Element(_, attrs, kids, _), _ ->
      case ssr.permitted(attrs) {
        False -> set.new()
        True ->
          set.union(
            marked_attrs(attrs, active, env),
            all(kids, env, fn(k, env) { around(k, active, env) }),
          )
      }
    _, _ -> set.new()
  }
}
