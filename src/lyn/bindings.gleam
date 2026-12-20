//// Which value a name stands for at the top of a component, before the rest of the
//// compiler looks at it.
////
//// A `state(…)` variable that the component's body gives a value is computed, like one
//// that starts without `state(…)`: what the body says is worked out again in the browser.
////
//// Gleam's `let` can take a name again. Each `let` then becomes a variable of its own,
//// and the last one keeps the name:
////
////     let level = state("low")                         let level$1 = "low"
////     let level = case n > 2 {                    =>   let level = case n > 2 {
////       True -> "high"                                   True -> "high"
////       False -> level                                   False -> level$1
////     }                                                }

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/lang.{
  type Attr, type Body, type Expr, type Node, type Stmt, Assign, Attr, Binary,
  Branch, Call, CaseOf, Cond, Does, Element, Fragment, Fun, Gives, Hole, Index,
  ListOf, Lit, Markup, Member, Name, New, Part, Record, Spread, Step, Text,
  Unary, Undefined, Value,
}

/// The statements with one variable for each value, and the computed state variables
/// with the place where the body changes each.
pub fn settle(
  setup: List(Stmt),
  declarations: List(String),
) -> #(List(Stmt), List(#(String, Int))) {
  let #(plain, computed) = computed_state(setup, declarations, [], [])
  // a name that stays state can't be taken again, which the compiler says
  let state =
    list.filter_map(plain, fn(s) {
      case s {
        lang.Let(n, Call(Name(kind, _), _, _), _)
          if kind == "state" || kind == "context" || kind == "live"
        -> Ok(n)
        _ -> Error(Nil)
      }
    })
  #(one_each(plain, state), computed)
}

fn computed_state(
  setup: List(Stmt),
  declarations: List(String),
  done: List(Stmt),
  found: List(#(String, Int)),
) -> #(List(Stmt), List(#(String, Int))) {
  case setup {
    [] -> #(list.reverse(done), found)
    [lang.Let(n, Call(Name("state", _), [first], _), at) as s, ..rest] -> {
      let declared_again =
        list.any(list.append(done, rest), fn(s) {
          case s {
            lang.Let(m, e, _) -> m == n && declares(e, declarations)
            _ -> False
          }
        })
      case
        declared_again || declares(first, declarations),
        changed_at(n, rest, True)
      {
        False, Ok(place) ->
          computed_state(rest, declarations, [lang.Let(n, first, at), ..done], [
            #(n, place),
            ..found
          ])
        _, _ -> computed_state(rest, declarations, [s, ..done], found)
      }
    }
    [s, ..rest] -> computed_state(rest, declarations, [s, ..done], found)
  }
}

fn declares(e: Expr, declarations: List(String)) -> Bool {
  case e {
    Call(Name(n, _), _, _) -> list.contains(declarations, n)
    _ -> False
  }
}

/// Where these statements give the variable a value. A `let` in a block is another variable.
fn changed_at(n: String, b: List(Stmt), top: Bool) -> Result(Int, Nil) {
  case b {
    [] -> Error(Nil)
    [lang.Let(m, _, at), ..] if m == n ->
      case top {
        True -> Ok(at)
        False -> Error(Nil)
      }
    [s, ..rest] -> {
      let within = fn(blocks) {
        list.find_map(blocks, fn(b) { changed_at(n, b, False) })
      }
      case s {
        lang.Do(Assign(_, Name(m, _), _, at), _)
          | lang.Do(Step(_, _, Name(m, _), at), _)
          if m == n
        -> Ok(at)
        lang.If(_, yes, no, _) -> within([yes, no])
        lang.ForOf(m, _, b, _) if m != n -> within([b])
        lang.While(_, b, _) -> within([b])
        lang.For(first, _, step, b, _) ->
          within([list.flatten([first, [lang.Do(step, 0)], b])])
        _ -> Error(Nil)
      }
      |> result.lazy_or(fn() { changed_at(n, rest, top) })
    }
  }
}

/// The name as it is in the file.
pub fn written(n: String) -> String {
  case string.split_once(n, "$") {
    Ok(#(name, _)) -> name
    Error(_) -> n
  }
}

// --- One variable for each `let` ---

type Renames =
  Dict(String, String)

fn one_each(setup: List(Stmt), but: List(String)) -> List(Stmt) {
  let lets =
    list.fold(setup, dict.new(), fn(acc, s) {
      case s {
        lang.Let(n, _, _) ->
          dict.insert(acc, n, result.unwrap(dict.get(acc, n), 0) + 1)
        _ -> acc
      }
    })
    |> dict.drop(but)
  case list.any(dict.values(lets), fn(n) { n > 1 }) {
    False -> setup
    True -> {
      let #(out, _, _) =
        list.fold(setup, #([], dict.new(), dict.new()), fn(acc, s) {
          let #(out, now, seen) = acc
          case s {
            lang.Let(n, e, at) -> {
              let nth = result.unwrap(dict.get(seen, n), 0) + 1
              let name = case dict.get(lets, n) {
                Ok(all) if nth < all -> n <> "$" <> int.to_string(nth)
                _ -> n
              }
              #(
                [lang.Let(name, expr(e, now), at), ..out],
                dict.insert(now, n, name),
                dict.insert(seen, n, nth),
              )
            }
            // the component's functions run later, and see the last value
            lang.Fn(_, _, _, _) -> #([s, ..out], now, seen)
            _ -> #(list.append(block([s], now), out), now, seen)
          }
        })
      list.reverse(out)
    }
  }
}

fn without(r: Renames, names: List(String)) -> Renames {
  dict.drop(r, names)
}

fn block(b: List(Stmt), r: Renames) -> List(Stmt) {
  let #(out, _) =
    list.fold(b, #([], r), fn(acc, s) {
      let #(out, r) = acc
      let #(s, r) = stmt(s, r)
      #([s, ..out], r)
    })
  list.reverse(out)
}

fn stmt(s: Stmt, r: Renames) -> #(Stmt, Renames) {
  let e = expr(_, r)
  case s {
    lang.Let(n, v, at) -> #(lang.Let(n, e(v), at), without(r, [n]))
    lang.Fn(n, ps, b, at) -> {
      let r = without(r, [n])
      #(lang.Fn(n, ps, block(b, without(r, ps)), at), r)
    }
    lang.Do(v, at) -> #(lang.Do(e(v), at), r)
    lang.If(c, yes, no, at) -> #(
      lang.If(e(c), block(yes, r), block(no, r), at),
      r,
    )
    lang.Return(v, at) -> #(lang.Return(result.map(v, e), at), r)
    lang.ForOf(n, v, b, at) -> #(
      lang.ForOf(n, e(v), block(b, without(r, [n])), at),
      r,
    )
    lang.For(first, c, step, b, at) -> {
      let own =
        list.filter_map(first, fn(s) {
          case s {
            lang.Let(n, _, _) -> Ok(n)
            _ -> Error(Nil)
          }
        })
      let inner = without(r, own)
      #(
        lang.For(
          block(first, r),
          expr(c, inner),
          expr(step, inner),
          block(b, inner),
          at,
        ),
        r,
      )
    }
    lang.While(c, b, at) -> #(lang.While(e(c), block(b, r), at), r)
    lang.Try(b, n, caught, last, at) -> #(
      lang.Try(
        block(b, r),
        n,
        block(caught, without(r, [n])),
        block(last, r),
        at,
      ),
      r,
    )
    lang.Throw(v, at) -> #(lang.Throw(e(v), at), r)
    lang.Head(kind, v, at) -> #(lang.Head(kind, e(v), at), r)
    lang.Break | lang.Continue -> #(s, r)
  }
}

fn expr(x: Expr, r: Renames) -> Expr {
  let e = expr(_, r)
  case x {
    Lit(_) | Undefined -> x
    Name(n, at) -> Name(result.unwrap(dict.get(r, n), n), at)
    Member(of, name, maybe, at) -> Member(e(of), name, maybe, at)
    Index(a, b, at) -> Index(e(a), e(b), at)
    Call(f, args, at) -> Call(e(f), list.map(args, e), at)
    New(f, args, at) -> New(e(f), list.map(args, e), at)
    Fun(ps, b, at) -> Fun(ps, body(b, without(r, ps)), at)
    Unary(op, a) -> Unary(op, e(a))
    Binary(op, a, b) -> Binary(op, e(a), e(b))
    Cond(a, b, c) -> Cond(e(a), e(b), e(c))
    CaseOf(of, branches) ->
      CaseOf(
        e(of),
        list.map(branches, fn(b) {
          let own =
            list.filter_map(b.patterns, fn(p) {
              case p {
                lang.IsName(n) -> Ok(n)
                _ -> Error(Nil)
              }
            })
          let r = without(r, own)
          Branch(b.patterns, result.map(b.guard, expr(_, r)), expr(b.value, r))
        }),
      )
    ListOf(xs) -> ListOf(list.map(xs, e))
    Spread(a) -> Spread(e(a))
    Record(ps) -> Record(list.map(ps, fn(p) { #(p.0, e(p.1)) }))
    Assign(op, to, v, at) -> Assign(op, e(to), e(v), at)
    Step(op, prefix, of, at) -> Step(op, prefix, e(of), at)
    Markup(n) -> Markup(node(n, r))
  }
}

fn body(b: Body, r: Renames) -> Body {
  case b {
    Gives(x) -> Gives(expr(x, r))
    Does(b) -> Does(block(b, r))
  }
}

fn node(n: Node, r: Renames) -> Node {
  let kids = fn(k) { list.map(k, node(_, r)) }
  let attrs = fn(a) { list.map(a, attr(_, r)) }
  case n {
    Text(_) -> n
    Hole(x, at) -> Hole(expr(x, r), at)
    Fragment(k) -> Fragment(kids(k))
    Element(tag, a, k, at) -> Element(tag, attrs(a), kids(k), at)
    Part(name, a, k, at) -> Part(name, attrs(a), kids(k), at)
  }
}

fn attr(a: Attr, r: Renames) -> Attr {
  case a.value {
    Value(x) -> Attr(..a, value: Value(expr(x, r)))
    _ -> a
  }
}
