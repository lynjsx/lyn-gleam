//// The component graph that Lyn Studio draws (`GET /_lyn/studio/api/graph`): every
//// component with its props, the components it renders and the props it gives them,
//// the pages with their routes and layouts, and the contexts each component reads or
//// writes. It comes from the parser's own reading of the files (`lyn/lang`) and the
//// same rules for pages and layouts as `project.refresh`. A file that doesn't parse is
//// listed in `problems`; the rest is still drawn.

import gleam/bit_array
import gleam/dict
import gleam/int
import gleam/list
import gleam/order
import gleam/result
import gleam/string
import lyn/compiler
import lyn/ffi
import lyn/json.{type JVal, JArr, JBool, JInt, JNull, JObj, JStr}
import lyn/lang.{
  type Expr, type Node, type Stmt, Assign, Binary, Call, CaseOf, Cond, Does,
  Element, Fragment, Fun, Gives, Hole, Index, ListOf, Lit, Markup, Member, Name,
  New, Part, Record, Spread, Step, Text, Unary, Undefined, Value,
}
import lyn/project.{type ProjectConfig}
import lyn/routing

type Comp {
  Comp(
    id: String,
    name: String,
    /// The file's full path
    path: String,
    /// As Studio shows it: from the app's folder
    file: String,
    line: Int,
    def: lang.Def,
    source: String,
  )
}

/// What a component's code does, as far as the graph is concerned.
type Seen {
  Seen(
    /// Component tags: place, full name, attributes, content
    parts: List(#(Int, String, List(lang.Attr), List(Node))),
    /// Names that are given a new value
    assigned: List(String),
    /// `let v = context("key", first)`: variable, key, place of the `(`
    contexts: List(#(String, String, Int)),
    /// `context_set("key", value)` while the server renders
    sets: List(String),
    /// Permission keys: key, kind, how it is asked for, place
    permissions: List(#(String, String, String, Int)),
  )
}

/// A context in one component: its key, whether it writes it, and its variable.
type Use {
  Use(key: String, write: Bool, variable: String, default: Result(String, Nil))
}

pub fn graph(cfg: ProjectConfig) -> JVal {
  let shown = fn(path) { project.rel_path(path, cfg.root_dir) }
  let #(parsed, failed) =
    project.discover_lyngl_files(cfg)
    |> list.map(fn(path) {
      case ffi.read_file_utf8(path) {
        Error(e) -> Error(#(shown(path), 1, e))
        Ok(src) ->
          lang.parse_file(src, path)
          |> result.map_error(fn(e) { #(shown(path), e.line, e.message) })
      }
    })
    |> result.partition
  let comps =
    list.flat_map(parsed, fn(f: lang.File) {
      f.defs
      |> list.filter(fn(d) { is_component(d.name) })
      |> list.map(fn(d) {
        Comp(
          lang.full_name(f.module, d.name),
          d.name,
          f.path,
          shown(f.path),
          lang.line_of(f.source, d.at),
          d,
          f.source,
        )
      })
    })
    |> list.sort(fn(a, b) {
      string.compare(a.file, b.file)
      |> order.lazy_break_tie(fn() { int.compare(a.line, b.line) })
    })
  let ids = list.map(comps, fn(c) { c.id })

  // Pages and layouts, by the rules of project.refresh and routing
  let pages_abs = project.resolve_path(cfg.root_dir, cfg.pages_dir)
  let under =
    list.filter_map(parsed, fn(f: lang.File) {
      case
        project.is_under_dir(f.path, pages_abs),
        list.find(comps, fn(c) { c.path == f.path })
      {
        True, Ok(first) -> Ok(#(project.rel_path(f.path, pages_abs), first))
        _, _ -> Error(Nil)
      }
    })
  let base_of = fn(rel) { string.lowercase(project.basename_no_ext(rel)) }
  let layout_files = list.filter(under, fn(u) { base_of(u.0) == "layout" })
  let root_layout =
    list.find_map(layout_files, fn(u) {
      case project.parent_dir(u.0) {
        "" -> Ok({ u.1 }.id)
        _ -> Error(Nil)
      }
    })
  let dir_layouts =
    list.filter_map(layout_files, fn(u) {
      case project.parent_dir(u.0) {
        "" -> Error(Nil)
        dir -> Ok(#(dir, { u.1 }.id))
      }
    })
  let with_root = fn(layouts) {
    case root_layout {
      Ok(r) ->
        case list.contains(layouts, r) {
          True -> layouts
          False -> [r, ..layouts]
        }
      Error(_) -> layouts
    }
  }
  let not_found =
    list.filter_map(under, fn(u) {
      case list.contains(["not_found", "notfound", "404"], base_of(u.0)) {
        True -> Ok(#({ u.1 }.id, #(JNull, with_root([]))))
        False -> Error(Nil)
      }
    })
  let routed =
    list.filter_map(comps, fn(c) {
      case routes_of(c.def) {
        [r, ..] -> Ok(#(c.id, #(JStr(r), with_root([]))))
        [] -> Error(Nil)
      }
    })
  let file_pages =
    list.filter_map(under, fn(u) {
      let #(rel, first) = u
      case project.is_page_file(first.path, pages_abs) {
        False -> Error(Nil)
        True -> {
          let route = case routes_of(first.def) {
            [r, ..] -> r
            [] -> routing.file_path_to_pattern(rel)
          }
          let layouts = project.collect_layouts_for(rel, dir_layouts)
          Ok(#(first.id, #(JStr(route), with_root(layouts))))
        }
      }
    })
  let pages = dict.from_list(list.flatten([not_found, routed, file_pages]))
  let layout_ids =
    list.append(
      result.values([root_layout]),
      list.map(dir_layouts, fn(d) { d.1 }),
    )

  // What each component renders, and its contexts
  let seen =
    list.map(comps, fn(c) {
      let s = walk_block(c.def.body, empty_seen())
      #(c, s, context_uses(c, s))
    })
  let uses = list.map(seen, fn(cs) { #({ cs.0 }.id, cs.2) })

  let components =
    list.map(seen, fn(cs) {
      let #(c, s, own) = cs
      let #(kind, route, layouts) = case dict.get(pages, c.id) {
        Ok(#(route, layouts)) -> #("page", route, layouts)
        Error(_) ->
          case list.contains(layout_ids, c.id) {
            True -> #("layout", JNull, [])
            False -> #("component", JNull, [])
          }
      }
      JObj([
        #("id", JStr(c.id)),
        #("name", JStr(c.name)),
        #("file", JStr(c.file)),
        #("line", JInt(c.line)),
        #("kind", JStr(kind)),
        #("route", route),
        #("layouts", JArr(list.map(layouts, JStr))),
        #("props", JArr(props_of(c))),
        #("renders", JArr(renders_of(c, s, ids))),
        #(
          "contexts",
          JArr(
            list.map(own, fn(u) {
              JObj(
                list.append(
                  [
                    #("id", JStr("client:" <> u.key)),
                    #("key", JStr(u.key)),
                    #("kind", JStr("client")),
                    #("access", JStr(access(u.write))),
                  ],
                  case u.variable {
                    "" -> []
                    v -> [#("variable", JStr(v))]
                  },
                ),
              )
            }),
          ),
        ),
      ])
    })

  // The project's Gleam code can set a context before the page renders
  let gleam_sets =
    project.gleam_files([cfg.root_dir <> "/src"], [])
    |> list.flat_map(fn(path) {
      ffi.read_file_utf8(path)
      |> result.unwrap("")
      |> ffi.regex_find_all("context_set\\(\\s*\"([^\"]+)\"")
      |> list.filter_map(list.first)
      |> list.map(fn(key) { #(key, shown(path)) })
    })
  let keys =
    list.append(
      list.flat_map(uses, fn(cu) { list.map(cu.1, fn(u) { u.key }) }),
      list.map(gleam_sets, fn(g) { g.0 }),
    )
    |> list.unique
    |> list.sort(string.compare)
  let contexts =
    list.map(keys, fn(key) {
      let mine =
        list.filter_map(uses, fn(cu) {
          list.find(cu.1, fn(u) { u.key == key })
          |> result.map(fn(u) { #(cu.0, u) })
        })
      let default =
        list.find_map(mine, fn(m) { { m.1 }.default })
        |> result.map(JStr)
        |> result.unwrap(JNull)
      let who = fn(write) {
        list.filter_map(mine, fn(m) {
          case { m.1 }.write == write {
            True -> Ok(m.0)
            False -> Error(Nil)
          }
        })
      }
      let from_gleam =
        list.filter_map(gleam_sets, fn(g) {
          case g.0 == key {
            True -> Ok(g.1)
            False -> Error(Nil)
          }
        })
        |> list.unique
      JObj([
        #("id", JStr("client:" <> key)),
        #("key", JStr(key)),
        #("kind", JStr("client")),
        #("default", default),
        #("readers", JArr(list.map(who(False), JStr))),
        #("writers", JArr(list.map(list.append(who(True), from_gleam), JStr))),
      ])
    })

  let problems =
    failed
    |> list.sort(fn(a, b) {
      string.compare(a.0, b.0)
      |> order.lazy_break_tie(fn() { int.compare(a.1, b.1) })
    })
    |> list.map(fn(p) {
      JObj([
        #("file", JStr(p.0)),
        #("line", JInt(p.1)),
        #("message", JStr(p.2)),
      ])
    })

  JObj([
    #("components", JArr(components)),
    #("contexts", JArr(contexts)),
    #("problems", JArr(problems)),
  ])
}

/// The components that a file has, and the names of those it uses.
pub fn parts_of(f: lang.File) -> #(List(String), List(String)) {
  let comps = list.filter(f.defs, fn(d) { is_component(d.name) })
  let used =
    list.flat_map(comps, fn(d) {
      list.map(walk_block(d.body, empty_seen()).parts, fn(p) { p.1 })
    })
  #(list.map(comps, fn(d) { d.name }), list.unique(used))
}

fn access(write: Bool) -> String {
  case write {
    True -> "write"
    False -> "read"
  }
}

fn is_component(name: String) -> Bool {
  let first = string.slice(name, 0, 1)
  string.lowercase(first) != first
}

/// The paths of a component's `@Route` annotations.
fn routes_of(d: lang.Def) -> List(String) {
  let notes =
    list.fold(d.notes, compiler.no_notes(), fn(acc, n) {
      result.unwrap(compiler.annotation(n.0, acc), acc)
    })
  notes.routes
}

// --- Props ---

/// The parameters as the parser reads them, with their type and default as written.
fn props_of(c: Comp) -> List(JVal) {
  let written =
    case string.split_once(from(c.source, c.def.at), "(") {
      Ok(#(_, after)) -> arg_texts(after)
      Error(_) -> []
    }
    |> list.map(fn(text) {
      let #(head, default) = case string.split_once(text, "=") {
        Ok(#(h, d)) -> #(h, Ok(string.trim(d)))
        Error(_) -> #(text, Error(Nil))
      }
      let #(name, kind) = case string.split_once(head, ":") {
        Ok(#(n, t)) -> #(string.trim(n), string.trim(t))
        Error(_) -> #(string.trim(head), "")
      }
      #(name, #(kind, default))
    })
  list.map(c.def.params, fn(p) {
    let #(kind, default) =
      result.unwrap(list.key_find(written, p.name), #("", Error(Nil)))
    let default = case p.default, default {
      Error(_), _ -> JNull
      Ok(_), Ok(text) -> JStr(text)
      Ok(_), Error(_) -> JNull
    }
    JObj([
      #("name", JStr(p.name)),
      #("type", JStr(kind)),
      #("required", JBool(result.is_error(p.default))),
      #("default", default),
    ])
  })
}

// --- Renders ---

fn renders_of(c: Comp, s: Seen, ids: List(String)) -> List(JVal) {
  s.parts
  // a place counts the bytes after it: the first tag has the largest
  |> list.sort(fn(a, b) { int.compare(b.0, a.0) })
  |> list.map(fn(p) {
    let #(at, name, attrs, kids) = p
    // the attributes a component receives, as the compiler's check counts them
    let given =
      list.map(attrs, fn(a) { a.name })
      |> list.filter(fn(n) { n != "key" && n != "permission" })
    let given = case kids {
      [] -> given
      _ -> list.append(given, ["children"])
    }
    let tag = case
      ffi.regex_find_all(
        string.slice(from(c.source, at), 0, 200),
        "^<([A-Za-z_][A-Za-z0-9_.]*)",
      )
    {
      [[t, ..], ..] -> t
      _ -> name
    }
    JObj([
      #("component", case list.contains(ids, name) {
        True -> JStr(name)
        False -> JNull
      }),
      #("tag", JStr(tag)),
      #("props", JArr(list.map(given, JStr))),
      #("line", JInt(lang.line_of(c.source, at))),
    ])
  })
}

// --- Contexts ---

fn context_uses(c: Comp, s: Seen) -> List(Use) {
  let declared =
    list.reverse(s.contexts)
    |> list.map(fn(d) {
      let #(variable, key, at) = d
      let default = case string.split_once(from(c.source, at), "(") {
        Ok(#(_, after)) ->
          case arg_texts(after) {
            [_, first, ..] -> Ok(first)
            _ -> Error(Nil)
          }
        Error(_) -> Error(Nil)
      }
      Use(key, list.contains(s.assigned, variable), variable, default)
    })
  let set =
    list.reverse(s.sets) |> list.map(fn(key) { Use(key, True, "", Error(Nil)) })
  // one per key: it writes when any of its uses writes
  list.fold(list.append(declared, set), [], fn(acc, u) {
    case list.find(acc, fn(o: Use) { o.key == u.key }) {
      Error(_) -> list.append(acc, [u])
      Ok(_) ->
        list.map(acc, fn(o: Use) {
          case o.key == u.key {
            False -> o
            True ->
              Use(
                ..o,
                write: o.write || u.write,
                variable: case o.variable {
                  "" -> u.variable
                  v -> v
                },
                default: result.or(o.default, u.default),
              )
          }
        })
    }
  })
}

// --- Permission keys ---

/// The permission keys that the `.lyngl` files ask for: `permission="key"` on a tag,
/// `allowed("key")` and `/// @Permission("key")`, each with where it is, for the Admin
/// Console. A file that doesn't parse has none.
pub fn permission_keys(cfg: ProjectConfig) -> List(#(String, JVal)) {
  use path <- list.flat_map(project.discover_lyngl_files(cfg))
  let parsed =
    ffi.read_file_utf8(path)
    |> result.replace_error(Nil)
    |> result.try(fn(src) {
      lang.parse_file(src, path) |> result.replace_error(Nil)
    })
  let source = fn(kind, tag, component, line) {
    JObj([
      #("kind", JStr(kind)),
      #("tag", JStr(tag)),
      #("component", JStr(component)),
      #("file", JStr(project.rel_path(path, cfg.root_dir))),
      #("line", JInt(line)),
    ])
  }
  case parsed {
    Error(_) -> []
    Ok(file) ->
      list.flat_map(file.defs, fn(d) {
        let line_of = lang.line_of(file.source, _)
        let guards =
          list.fold(d.notes, compiler.no_notes(), fn(acc, n) {
            result.unwrap(compiler.annotation(n.0, acc), acc)
          }).attrs.permissions
        list.append(
          list.map(guards, fn(key) {
            #(
              key,
              source(
                "component_attr",
                "@Permission(...)",
                d.name,
                line_of(d.at),
              ),
            )
          }),
          walk_block(d.body, empty_seen()).permissions
            |> list.reverse
            |> list.map(fn(p) {
              let #(key, kind, tag, at) = p
              #(key, source(kind, tag, d.name, line_of(at)))
            }),
        )
      })
  }
}

// --- Walking a component's code ---

fn empty_seen() -> Seen {
  Seen([], [], [], [], [])
}

fn walk_block(b: List(Stmt), s: Seen) -> Seen {
  list.fold(b, s, fn(s, st) { walk_stmt(st, s) })
}

fn walk_stmt(st: Stmt, s: Seen) -> Seen {
  case st {
    lang.Let(n, e, _) -> {
      let s = case e {
        Call(Name("context", _), [Lit(JStr(key)), ..], at) ->
          Seen(..s, contexts: [#(n, key, at), ..s.contexts])
        _ -> s
      }
      walk_expr(e, s)
    }
    lang.Do(e, _) -> {
      let s = case e {
        Call(Name("context_set", _), [Lit(JStr(key)), ..], _) ->
          Seen(..s, sets: [key, ..s.sets])
        _ -> s
      }
      walk_expr(e, s)
    }
    lang.Throw(e, _) | lang.Return(Ok(e), _) | lang.Head(_, e, _) ->
      walk_expr(e, s)
    lang.If(c, y, n, _) -> walk_block(n, walk_block(y, walk_expr(c, s)))
    lang.ForOf(_, e, b, _) | lang.While(e, b, _) ->
      walk_block(b, walk_expr(e, s))
    lang.For(i, c, step, b, _) ->
      walk_block(b, walk_expr(step, walk_expr(c, walk_block(i, s))))
    lang.Try(a, _, b, c, _) -> walk_block(c, walk_block(b, walk_block(a, s)))
    lang.Fn(_, _, b, _) -> walk_block(b, s)
    lang.Return(Error(_), _) | lang.Break | lang.Continue -> s
  }
}

fn walk_exprs(es: List(Expr), s: Seen) -> Seen {
  list.fold(es, s, fn(s, e) { walk_expr(e, s) })
}

fn walk_expr(e: Expr, s: Seen) -> Seen {
  case e {
    Lit(_) | Undefined | Name(_, _) -> s
    Member(of, _, _, _) -> walk_expr(of, s)
    Index(a, b, _) | Binary(_, a, b) -> walk_exprs([a, b], s)
    Assign(_, target, value, _) -> walk_exprs([target, value], gives(target, s))
    Step(_, _, target, _) -> walk_expr(target, gives(target, s))
    Call(Name("allowed", _), [Lit(JStr(key)), ..], at) ->
      Seen(..s, permissions: [
        #(key, "jsx_flow", "allowed()", at),
        ..s.permissions
      ])
    Call(f, args, _) | New(f, args, _) -> walk_exprs([f, ..args], s)
    Fun(_, Gives(x), _) -> walk_expr(x, s)
    Fun(_, Does(b), _) -> walk_block(b, s)
    Unary(_, a) | Spread(a) -> walk_expr(a, s)
    Cond(a, b, c) -> walk_exprs([a, b, c], s)
    CaseOf(x, bs) ->
      list.fold(bs, walk_expr(x, s), fn(s, b) {
        let s = case b.guard {
          Ok(g) -> walk_expr(g, s)
          Error(_) -> s
        }
        walk_expr(b.value, s)
      })
    ListOf(xs) -> walk_exprs(xs, s)
    Record(ps) -> walk_exprs(list.map(ps, fn(p) { p.1 }), s)
    Markup(n) -> walk_node(n, s)
  }
}

fn gives(target: Expr, s: Seen) -> Seen {
  case target {
    Name(n, _) -> Seen(..s, assigned: [n, ..s.assigned])
    _ -> s
  }
}

fn walk_node(n: Node, s: Seen) -> Seen {
  case n {
    Text(_) -> s
    Hole(e, _) -> walk_expr(e, s)
    Fragment(kids) -> list.fold(kids, s, fn(s, k) { walk_node(k, s) })
    Element(tag, attrs, kids, _) ->
      walk_inside(attrs, kids, asks(tag, "jsx_tag", attrs, s))
    Part(name, attrs, kids, at) ->
      walk_inside(
        attrs,
        kids,
        asks(
          name,
          "jsx_component",
          attrs,
          Seen(..s, parts: [#(at, name, attrs, kids), ..s.parts]),
        ),
      )
  }
}

/// `permission="key"` on a tag.
fn asks(tag: String, kind: String, attrs: List(lang.Attr), s: Seen) -> Seen {
  list.fold(attrs, s, fn(s, a) {
    case a.name, a.value {
      "permission", lang.Plain(key) ->
        Seen(..s, permissions: [
          #(key, kind, "<" <> tag <> " permission>", a.at),
          ..s.permissions
        ])
      _, _ -> s
    }
  })
}

fn walk_inside(attrs: List(lang.Attr), kids: List(Node), s: Seen) -> Seen {
  let s =
    list.fold(attrs, s, fn(s, a) {
      case a.value {
        Value(e) -> walk_expr(e, s)
        _ -> s
      }
    })
  list.fold(kids, s, fn(s, k) { walk_node(k, s) })
}

// --- The source as written ---

/// The source from a place on (a place counts the bytes after it).
fn from(source: String, at: Int) -> String {
  let bits = bit_array.from_string(source)
  let size = bit_array.byte_size(bits)
  bit_array.slice(bits, size - at, at)
  |> result.try(bit_array.to_string)
  |> result.unwrap("")
}

/// The text of each argument, up to the `)` that closes the list (src starts after `(`).
fn arg_texts(src: String) -> List(String) {
  scan(src, 0, "", "", [])
}

fn scan(
  src: String,
  depth: Int,
  quote: String,
  cur: String,
  acc: List(String),
) -> List(String) {
  case string.pop_grapheme(src) {
    Error(_) -> list.reverse(push(cur, acc))
    Ok(#(c, rest)) ->
      case quote {
        "" ->
          case c {
            "\"" | "'" | "`" -> scan(rest, depth, c, cur <> c, acc)
            "(" | "[" | "{" -> scan(rest, depth + 1, "", cur <> c, acc)
            ")" | "]" | "}" if depth == 0 -> list.reverse(push(cur, acc))
            ")" | "]" | "}" -> scan(rest, depth - 1, "", cur <> c, acc)
            "," if depth == 0 -> scan(rest, 0, "", "", push(cur, acc))
            "/" ->
              case rest {
                "/" <> comment -> {
                  let after = case string.split_once(comment, "\n") {
                    Ok(#(_, after)) -> after
                    Error(_) -> ""
                  }
                  scan(after, depth, "", cur, acc)
                }
                _ -> scan(rest, depth, "", cur <> c, acc)
              }
            _ -> scan(rest, depth, "", cur <> c, acc)
          }
        q ->
          case c, string.pop_grapheme(rest) {
            "\\", Ok(#(next, after)) ->
              scan(after, depth, q, cur <> c <> next, acc)
            _, _ if c == q -> scan(rest, depth, "", cur <> c, acc)
            _, _ -> scan(rest, depth, q, cur <> c, acc)
          }
      }
  }
}

fn push(cur: String, acc: List(String)) -> List(String) {
  case string.trim(cur) {
    "" -> acc
    text -> [text, ..acc]
  }
}
