//// Turns `.lyngl` files into what the server runs and what the browser gets, and says
//// what is wrong in them: names that aren't defined, functions that only one side has,
//// components and attributes that don't exist.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import lyn/admin_item.{type Options}
import lyn/dev
import lyn/exact
import lyn/ffi
import lyn/http.{type Request}
import lyn/json.{type JVal, JArr, JInt, JNull, JObj, JStr}
import lyn/lang.{
  type CompileError, type Def, type Expr, type Node, type Stmt, Assign, Attr,
  Binary, Call, CaseOf, Cond, Does, Element, Flag, Fragment, Fun, Gives, Hole,
  Index, ListOf, Lit, Markup, Member, Name, New, Part, Plain, Record, Spread,
  Step, Text, Unary, Undefined, Value,
}
import lyn/routing.{type RouteTable}
import lyn/rpc.{type ParamSpec, type RouteAttrs, ParamSpec, RouteAttrs}
import lyn/runtime.{ComponentEntry}
import lyn/sent
import lyn/ssr
import lyn/trace

pub type CompiledComponent {
  CompiledComponent(
    /// With its module: shop/parts.Price
    name: String,
    params: List(ParamSpec),
    /// The file's own functions
    helpers: ssr.Env,
    /// Those of them whose value isn't the same each time
    loose: List(String),
    setup: List(Stmt),
    view: Node,
    mode: ssr.Mode,
    is_interactive: Bool,
    has_state: Bool,
    /// It has live values, or a component inside it has
    shows_live: Bool,
    minified_js: String,
    source_map: String,
    /// Its form inside markup that the browser renders, or why it has none
    nested_js: Result(String, String),
    uses: List(Use),
    routes: List(String),
    attrs: RouteAttrs,
    file: String,
    source: String,
    line: Int,
  )
}

/// A component's tag in the markup of another one.
pub type Use {
  Use(name: String, given: List(String), in_block: Bool, at: Int)
}

pub type CompiledServerFn {
  CompiledServerFn(
    name: String,
    params: List(ParamSpec),
    helpers: ssr.Env,
    body: List(Stmt),
    attrs: RouteAttrs,
    file: String,
    source: String,
    line: Int,
    /// What `@Admin(...)` says, when it is there
    admin: Option(Options),
    /// The first line of the comment above it
    doc: String,
  )
}

pub type CompiledFile {
  CompiledFile(
    file: String,
    module: String,
    components: List(CompiledComponent),
    server_fns: List(CompiledServerFn),
    /// Functions with `@Admin` and without `@Server`: only the Admin Console runs them
    admin_fns: List(CompiledServerFn),
  )
}

/// What the app's Gleam code offers to its pages.
pub type Known {
  Known(
    server_fns: List(String),
    /// Names for `call("…")`, when they are known
    call_fns: Result(List(String), Nil),
    /// Names for `@Middleware("…")` and `@Can("…")`, when they are known
    middlewares: Result(List(String), Nil),
    gates: Result(List(String), Nil),
  )
}

// ============================================================================
// 1. Files
// ============================================================================

/// Compiles one file on its own. Components of other files aren't known then.
pub fn compile_source(
  source: String,
  path: String,
) -> Result(CompiledFile, CompileError) {
  case
    compile_all(
      [#(path, source)],
      Known(rpc.all_names(), Error(Nil), Error(Nil), Error(Nil)),
    )
  {
    Ok([f]) -> Ok(f)
    Ok(_) -> Error(lang.CompileError(path, 1, 1, "Nothing to compile"))
    Error([e, ..]) -> Error(e)
    Error([]) -> Error(lang.CompileError(path, 1, 1, "Nothing to compile"))
  }
}

/// Compiles the files of a project together: #(path, source).
pub fn compile_all(
  files: List(#(String, String)),
  known: Known,
) -> Result(List(CompiledFile), List(CompileError)) {
  let #(parsed, errs) =
    result.partition(list.map(files, fn(f) { lang.parse_file(f.1, f.0) }))
  case errs {
    [_, ..] -> Error(list.reverse(errs))
    [] -> {
      let parsed = list.reverse(parsed)
      let inline =
        list.flat_map(parsed, fn(f) {
          list.filter(f.defs, runs_on_server)
          |> list.map(fn(d: Def) { #(d.name, #(f, d.at)) })
        })
      let twice =
        same_names(inline, list.map(known.server_fns, fn(n) { #(n, Nil) }))
      let inline =
        list.flat_map(parsed, fn(f) { list.filter(f.defs, is_server_fn) })
        |> list.map(fn(d) { d.name })
      let known =
        Known(
          ..known,
          server_fns: list.unique(list.append(known.server_fns, inline)),
        )
      let #(compiled, errs) =
        list.fold(parsed, #([], []), fn(acc, f) {
          let #(c, es) = compile_file(f, known)
          #([c, ..acc.0], list.append(acc.1, es))
        })
      let compiled = list.reverse(compiled)
      case list.flatten([twice, errs, link(compiled)]) {
        [] -> Ok(with_live(compiled))
        errs -> Error(list.unique(errs))
      }
    }
  }
}

fn declares_live(s: Stmt) -> Bool {
  case s {
    lang.Let(_, Call(Name("live", _), _, _), _) -> True
    lang.If(_, yes, no, _) ->
      list.any(yes, declares_live) || list.any(no, declares_live)
    _ -> False
  }
}

/// Marks the components that show one with live values, however far inside.
fn with_live(files: List(CompiledFile)) -> List(CompiledFile) {
  let live_ones = fn(files: List(CompiledFile)) {
    list.flat_map(files, fn(f) { f.components })
    |> list.filter(fn(c) { c.shows_live })
    |> list.map(fn(c) { c.name })
  }
  let live = live_ones(files)
  let marked =
    list.map(files, fn(f) {
      let components =
        list.map(f.components, fn(c) {
          CompiledComponent(
            ..c,
            shows_live: c.shows_live
              || list.any(c.uses, fn(u) { list.contains(live, u.name) }),
          )
        })
      CompiledFile(..f, components: components)
    })
  // (until no more are found: a component may show itself)
  case live_ones(marked) == live {
    True -> files
    False -> with_live(marked)
  }
}

/// The browser calls a server function by its name alone, so a name is there once.
fn same_names(
  inline: List(#(String, #(lang.File, Int))),
  in_gleam: List(#(String, Nil)),
) -> List(CompileError) {
  list.index_map(inline, fn(d, i) {
    let #(name, #(f, at)) = d
    let other = case list.key_find(list.take(inline, i), name) {
      Ok(#(g, _)) -> Ok("in " <> g.path)
      Error(_) ->
        result.map(list.key_find(in_gleam, name), fn(_) { "in the Gleam code" })
    }
    result.map(other, fn(place) {
      lang.error_at(
        f.source,
        f.path,
        at,
        "There is already a server function " <> name <> " " <> place,
      )
    })
  })
  |> list.filter_map(fn(r) { r })
}

fn is_server_fn(d: Def) -> Bool {
  list.any(d.notes, fn(n) { n.0 == "@Server" })
}

/// `@Server`, or `@Admin`: no code of it goes to the browser.
fn runs_on_server(d: Def) -> Bool {
  is_server_fn(d)
  || list.any(d.notes, fn(n) { ffi.regex_match(n.0, "^@Admin\\b") })
}

/// A guard that guards nothing looks as if it did.
fn misplaced(d: Def, notes: Notes) -> Nil {
  let wrong = fn(text) { problem(d.at, text) }
  let on_server = notes.server || notes.admin != None
  let what = case notes.server {
    True -> "@Server"
    False -> "@Admin"
  }
  case is_component(d.name), on_server, notes.routes, d.notes {
    True, True, _, _ ->
      wrong(what <> " is for functions: " <> d.name <> " is a component")
    False, True, [_, ..], _ ->
      wrong("@Route is for pages: " <> d.name <> " is a server function")
    False, False, _, [note, ..] ->
      wrong(
        note.0
        <> " does nothing here: "
        <> d.name
        <> " is neither a page nor a server function (@Server)",
      )
    _, _, _, _ -> Nil
  }
}

fn is_component(name: String) -> Bool {
  let first = exact.slice(name, 0, 1)
  string.lowercase(first) != first
}

fn compile_file(
  f: lang.File,
  known: Known,
) -> #(CompiledFile, List(CompileError)) {
  let shared =
    list.filter(f.defs, fn(d) { !is_component(d.name) && !runs_on_server(d) })
  let empty = CompiledFile(f.path, f.module, [], [], [])
  let #(out, errs) =
    list.fold(f.defs, #(empty, []), fn(acc, d) {
      let #(out, errs) = acc
      let line = lang.line_of(f.source, d.at)
      let #(notes, noted) = annotations(d)
      let attrs = notes.attrs
      let #(next, found) =
        recording(fn() {
          list.each(noted, fn(e) { problem(e.0, e.1) })
          misplaced(d, notes)
          there_is(d, "middleware", attrs.middlewares, known.middlewares)
          there_is(d, "gate", attrs.abilities, known.gates)
          case is_component(d.name) {
            True -> {
              let c = component(f, d, shared, known)
              CompiledFile(..out, components: [
                CompiledComponent(
                  ..c,
                  routes: notes.routes,
                  attrs: attrs,
                  line: line,
                ),
                ..out.components
              ])
            }
            False -> {
              check_function(d, shared, known)
              let compiled = fn() {
                CompiledServerFn(
                  d.name,
                  specs(d),
                  helpers_of(shared),
                  d.body,
                  attrs,
                  f.path,
                  f.source,
                  line,
                  notes.admin,
                  d.doc,
                )
              }
              case notes.server, notes.admin {
                True, _ ->
                  CompiledFile(..out, server_fns: [compiled(), ..out.server_fns])
                False, Some(_) ->
                  CompiledFile(..out, admin_fns: [compiled(), ..out.admin_fns])
                False, None -> out
              }
            }
          }
        })
      let found =
        list.map(list.reverse(found.errors), fn(e) {
          lang.error_at(f.source, f.path, e.0, e.1)
        })
      #(next, list.append(errs, found))
    })
  #(
    CompiledFile(
      ..out,
      components: list.reverse(out.components),
      server_fns: list.reverse(out.server_fns),
      admin_fns: list.reverse(out.admin_fns),
    ),
    errs,
  )
}

/// Checks the tags of components against the components there are.
fn link(files: List(CompiledFile)) -> List(CompileError) {
  let all = list.flat_map(files, fn(f) { f.components })
  let by_name = dict.from_list(list.map(all, fn(c) { #(c.name, c) }))
  let twice =
    list.filter_map(all, fn(c) {
      case list.find(all, fn(o) { o.name == c.name }) {
        Ok(first) if first.file != c.file || first.line != c.line ->
          Error(Nil)
          |> result.or(
            Ok(lang.CompileError(
              c.file,
              c.line,
              1,
              c.name <> " is already in " <> first.file,
            )),
          )
        _ -> Error(Nil)
      }
    })
  let uses =
    list.flat_map(all, fn(c) {
      list.filter_map(c.uses, fn(u) {
        case use_problem(u, by_name, all) {
          "" -> Error(Nil)
          m -> Ok(lang.error_at(c.source, c.file, u.at, m))
        }
      })
    })
  list.append(twice, uses)
}

fn short(name: String) -> String {
  result.unwrap(list.last(exact.split(name, ".")), name)
}

fn module_of(name: String) -> String {
  exact.drop_end(name, exact.length(short(name)) + 1)
}

fn use_problem(
  u: Use,
  by_name: Dict(String, CompiledComponent),
  all: List(CompiledComponent),
) -> String {
  let tag = "<" <> short(u.name) <> ">"
  case dict.get(by_name, u.name) {
    Error(_) ->
      case list.find(all, fn(c) { short(c.name) == short(u.name) }) {
        Ok(c) ->
          tag
          <> " is in another module. Add: import "
          <> module_of(c.name)
          <> ".{"
          <> short(c.name)
          <> "}"
        Error(_) -> "There is no component " <> tag
      }
    Ok(c) -> {
      let names = list.map(c.params, fn(p) { p.name })
      let extra = list.filter(u.given, fn(n) { !list.contains(names, n) })
      let missing =
        list.filter(c.params, fn(p) {
          !p.optional && !list.contains(u.given, p.name)
        })
      case extra, missing, u.in_block, c.nested_js {
        ["children", ..], _, _, _ -> tag <> " doesn't take content"
        [n, ..], _, _, _ ->
          tag
          <> " has no attribute "
          <> n
          <> case list.filter(names, fn(n) { n != "children" }) {
            [] -> ""
            ns -> " (it has " <> string.join(ns, ", ") <> ")"
          }
        _, [p, ..], _, _ -> tag <> " needs the attribute " <> p.name
        _, _, True, Error(why) ->
          tag <> " can't be shown by the browser here: " <> why
        _, _, _, _ -> ""
      }
    }
  }
}

// ============================================================================
// 2. Annotations
// ============================================================================

/// What the annotations of a function say.
pub type Notes {
  Notes(
    routes: List(String),
    server: Bool,
    admin: Option(Options),
    attrs: RouteAttrs,
  )
}

pub fn no_notes() -> Notes {
  Notes([], False, None, rpc.empty_attrs())
}

fn annotations(d: Def) -> #(Notes, List(#(Int, String))) {
  list.fold(d.notes, #(no_notes(), []), fn(acc, n) {
    case annotation(n.0, acc.0) {
      Ok(next) -> #(next, acc.1)
      Error(msg) -> #(acc.0, [#(n.1, msg), ..acc.1])
    }
  })
}

/// A guard that nobody defined refuses everybody; better to hear it from the check.
fn there_is(
  d: Def,
  what: String,
  names: List(String),
  known: Result(List(String), Nil),
) -> Nil {
  case known {
    Error(_) -> Nil
    Ok(all) ->
      list.each(names, fn(n) {
        case list.contains(all, n) {
          True -> Nil
          False ->
            problem(
              d.at,
              "There is no " <> what <> " \"" <> n <> "\" in the app",
            )
        }
      })
  }
}

/// One annotation. An unknown or incomplete one is an error: a misspelled guard must
/// not leave the page open.
pub fn annotation(text: String, acc: Notes) -> Result(Notes, String) {
  let attrs = acc.attrs
  let name = case ffi.regex_find_all(text, "^@([A-Za-z_]*)") {
    [[n, ..], ..] -> n
    _ -> ""
  }
  let rest = string.trim(exact.drop_start(text, exact.length(name) + 1))
  let inner = case rest == "" {
    True -> Ok("")
    False ->
      case ffi.regex_find_all(rest, "^\\((.*)\\)$") {
        [[inner, ..], ..] -> Ok(inner)
        _ -> Error(Nil)
      }
  }
  let args = case rest == "" {
    True -> Ok([])
    False ->
      result.map(inner, fn(i) { list.map(exact.split(i, ","), string.trim) })
  }
  let words = case args {
    Ok(items) -> list.try_map(items, quoted)
    Error(_) -> Error(Nil)
  }
  let with = fn(a: RouteAttrs) { Ok(Notes(..acc, attrs: a)) }
  let wrong = fn(form) { Error("@" <> name <> " is written " <> form) }
  case name, args, words {
    "Route", _, Ok([path]) ->
      Ok(Notes(..acc, routes: list.append(acc.routes, [path])))
    "Route", _, Ok([_, _]) ->
      Error(
        "@Route gives a page its path. An endpoint is Gleam code: app.add_endpoint",
      )
    "Route", _, _ -> wrong("@Route(\"/path\")")
    "Server", Ok([]), _ -> Ok(Notes(..acc, server: True))
    "Server", _, _ -> wrong("@Server")
    "Admin", _, _ ->
      case inner {
        Error(_) ->
          wrong(
            "@Admin(group: \"Users\", type: \"table\", title: \"All Users\")",
          )
        Ok(inner) ->
          admin_item.parse(inner)
          |> result.map(fn(o) { Notes(..acc, admin: Some(o)) })
          |> result.map_error(fn(why) { "@Admin: " <> why })
      }
    "Auth", Ok([]), _ -> with(RouteAttrs(..attrs, require_auth: True))
    "Auth", _, _ -> wrong("@Auth")
    "Can", _, Ok([_, ..] as abilities) ->
      with(
        RouteAttrs(..attrs, abilities: list.append(attrs.abilities, abilities)),
      )
    "Can", _, _ -> wrong("@Can(\"ability\")")
    "Permission", _, Ok([_, ..] as perms) ->
      with(
        RouteAttrs(..attrs, permissions: list.append(attrs.permissions, perms)),
      )
    "Permission", _, _ -> wrong("@Permission(\"permission\")")
    "Middleware", _, Ok([_, ..] as names) ->
      with(
        RouteAttrs(..attrs, middlewares: list.append(attrs.middlewares, names)),
      )
    "Middleware", _, _ -> wrong("@Middleware(\"name\")")
    "RateLimit", Ok([hits, seconds]), _ ->
      case int.parse(hits), int.parse(seconds) {
        Ok(h), Ok(s) if h > 0 && s > 0 ->
          with(RouteAttrs(..attrs, rate_limit: Ok(#(h, s))))
        _, _ -> wrong("@RateLimit(30, 60)")
      }
    "RateLimit", _, _ -> wrong("@RateLimit(30, 60)")
    "Service", _, Ok([svc]) -> with(RouteAttrs(..attrs, service: svc))
    "Service", _, _ -> wrong("@Service(\"name\")")
    _, _, _ ->
      Error(
        "Unknown annotation @"
        <> name
        <> ". Known are @Route, @Server, @Admin, @Auth, @Can, @Permission, @Middleware, @RateLimit and @Service",
      )
  }
}

fn quoted(arg: String) -> Result(String, Nil) {
  case ffi.regex_find_all(arg, "^\"([^\"]+)\"$") {
    [[s, ..], ..] -> Ok(s)
    _ -> Error(Nil)
  }
}

fn specs(d: Def) -> List(ParamSpec) {
  list.map(d.params, fn(p) {
    case p.default {
      Error(_) -> ParamSpec(p.name, p.kind, False, JNull)
      Ok(e) ->
        case ffi.attempt(fn() { ssr.to_json(ssr.eval(e, dict.new())) }) {
          Ok(v) -> ParamSpec(p.name, p.kind, True, v)
          Error(_) -> {
            problem(d.at, "The default of " <> p.name <> " must be a constant")
            ParamSpec(p.name, p.kind, True, JNull)
          }
        }
    }
  })
}

// ============================================================================
// 3. What a piece of code turned out to need
// ============================================================================

/// Filled while code is translated: errors with their places, the helpers and the
/// computed values it uses, and whether it waits for the server.
type Found {
  Found(
    errors: List(#(Int, String)),
    helpers: List(String),
    computed: List(String),
    shared: List(String),
    uses: List(Use),
    waits: Bool,
  )
}

const found_key = "compiler:found"

const nothing = Found([], [], [], [], [], False)

fn found() -> Found {
  case ffi.pdict_get(found_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> nothing
  }
}

fn set_found(f: Found) -> Nil {
  ffi.pdict_put(found_key, f)
}

/// Runs body apart: what it finds is given back and not added to the rest.
fn recording(body: fn() -> a) -> #(a, Found) {
  let before = found()
  set_found(nothing)
  let out = body()
  let own = found()
  set_found(before)
  #(out, own)
}

fn add(f: Found) -> Nil {
  let b = found()
  set_found(Found(
    errors: list.append(f.errors, b.errors),
    helpers: list.append(f.helpers, b.helpers),
    computed: list.append(f.computed, b.computed),
    shared: list.append(f.shared, b.shared),
    uses: list.append(f.uses, b.uses),
    waits: f.waits || b.waits,
  ))
}

fn problem(at: Int, message: String) -> Nil {
  add(Found(..nothing, errors: [#(at, message)]))
}

fn helper(name: String) -> String {
  add(Found(..nothing, helpers: [name]))
  "_" <> name
}

// ============================================================================
// 4. Names
// ============================================================================

type Kind {
  State
  Prop
  /// A variable of the function it is in; True when it is a function that waits
  Local(waits: Bool)
  /// Another JavaScript expression stands for it
  Alias(String)
  /// Worked out from state, parameters and constants, on both sides
  Computed
  /// Only the server has it
  ServerOnly
  /// A function inside the component, for events
  Handler(waits: Bool)
  /// A function of the file without @Server, on both sides
  Shared
  Remote
}

type Scope {
  Scope(
    kinds: Dict(String, Kind),
    in_event: Bool,
    call_fns: Result(List(String), Nil),
  )
}

fn with(sc: Scope, names: List(String), kind: Kind) -> Scope {
  Scope(
    ..sc,
    kinds: list.fold(names, sc.kinds, fn(k, n) { dict.insert(k, n, kind) }),
  )
}

const declarations = ["state", "context", "live", "prop", "derived"]

const native_fns = [
  "String", "Number", "Boolean", "parseInt", "parseFloat", "isNaN",
  "encodeURIComponent",
]

const browser_names = [
  "window", "document", "location", "history", "navigator", "localStorage",
  "sessionStorage", "console", "setTimeout", "clearTimeout", "setInterval",
  "clearInterval", "requestAnimationFrame", "cancelAnimationFrame",
  "queueMicrotask", "fetch", "alert", "confirm", "prompt", "Math", "Object",
  "Array", "JSON", "Date", "Error", "Promise", "Map", "Set", "URL",
  "URLSearchParams", "FormData", "Blob", "File", "FileReader", "Intl", "RegExp",
  "AbortController", "Event", "CustomEvent", "Audio", "Image", "Notification",
  "IntersectionObserver", "ResizeObserver", "MutationObserver", "EventSource",
  "WebSocket", "structuredClone", "crypto", "performance", "decodeURIComponent",
  "encodeURI", "decodeURI", "isFinite", "Infinity", "NaN", "getComputedStyle",
  "matchMedia", "scrollTo", "atob", "btoa", "Symbol", "CSS", "BigInt",
]

/// Names that reach around what markup and state allow.
const banned = [
  "innerHTML", "outerHTML", "insertAdjacentHTML", "srcdoc", "__proto__",
  "prototype", "constructor", "eval", "Function", "setHTMLUnsafe",
]

fn undefined_name(n: String) -> String {
  "`" <> n <> "` isn't defined"
}

fn server_only(n: String) -> String {
  "`"
  <> n
  <> "` is worked out on the server. To use it in the browser write: let "
  <> n
  <> " = prop(…)"
}

const reserved = [
  "default", "delete", "new", "class", "enum", "export", "extends", "super",
  "this", "void", "with", "yield", "package", "private", "protected", "public",
  "static", "interface", "implements", "arguments", "eval", "switch", "do",
  "function", "var", "in", "instanceof", "typeof", "import", "await", "async",
  "finally",
]

/// A name of the app as a JavaScript name.
fn own(n: String) -> String {
  case list.contains(reserved, n) {
    True -> n <> "$"
    False -> n
  }
}

// ============================================================================
// 5. Browser code
// ============================================================================

fn text_js(s: String) -> String {
  json.encode_html_safe(JStr(s))
}

fn value_js(v: JVal) -> String {
  case v {
    json.JFloat(f) -> lang.js_number(f)
    _ -> json.encode_html_safe(v)
  }
}

fn js(e: Expr, sc: Scope) -> String {
  case e {
    Lit(v) -> value_js(v)
    Undefined -> "undefined"
    Name(n, at) -> name_js(n, at, sc)
    Member(Name("Page", _), name, _, at) -> {
      problem(at, "Page." <> name <> " is a function: Page." <> name <> "()")
      "null"
    }
    Member(of, name, maybe, at) -> {
      check_member(of, name, at)
      operand(of, sc)
      <> case maybe {
        True -> "?."
        False -> "."
      }
      <> name
    }
    Index(of, i, at) -> {
      check_key(i, at)
      operand(of, sc) <> "[" <> js(i, sc) <> "]"
    }
    Call(f, args, at) -> call_js(f, args, at, sc)
    New(Name(n, at), args, _) ->
      case list.contains(browser_names, n) && !dict.has_key(sc.kinds, n) {
        True -> "new " <> n <> "(" <> args_js(args, sc) <> ")"
        False -> {
          problem(at, undefined_name(n))
          "null"
        }
      }
    New(of, args, _) -> "new " <> js(of, sc) <> "(" <> args_js(args, sc) <> ")"
    Fun(ps, body, _) -> {
      let inner = with(sc, ps, Local(False))
      let #(code, own_found) =
        recording(fn() {
          case body {
            Gives(Record(_) as r) -> "(" <> js(r, inner) <> ")"
            Gives(e) -> js(e, inner)
            Does(b) -> "{" <> block_js(b, inner) <> "}"
          }
        })
      add(Found(..own_found, waits: False))
      waiting(own_found.waits)
      <> "("
      <> string.join(list.map(ps, own), ",")
      <> ")=>"
      <> code
    }
    Unary("typeof", a) -> "typeof " <> operand(a, sc)
    Unary(op, a) -> op <> operand(a, sc)
    Binary("<>", a, b) -> "\"\"+" <> operand(a, sc) <> "+" <> operand(b, sc)
    Binary(op, a, b) -> {
      let left = operand(a, sc)
      left <> op <> operand(b, sc)
    }
    Cond(c, a, b) -> {
      let c = operand(c, sc)
      let a = operand(a, sc)
      c <> "?" <> a <> ":" <> operand(b, sc)
    }
    CaseOf(subject, branches) -> case_js(subject, branches, sc)
    ListOf(xs) -> "[" <> args_js(xs, sc) <> "]"
    Spread(a) -> "..." <> operand(a, sc)
    Record(ps) ->
      "{"
      <> string.join(
        list.map(ps, fn(p) {
          case p.0 {
            "..." -> "..." <> operand(p.1, sc)
            "__proto__" -> "[\"__proto__\"]:null"
            k -> text_js(k) <> ":" <> operand_value(p.1, sc)
          }
        }),
        ",",
      )
      <> "}"
    Assign(op, target, value, at) ->
      case target_js(target, at, sc), op {
        "", _ -> "null"
        t, _ -> t <> op <> js(value, sc)
      }
    Step(op, prefix, target, at) ->
      case target_js(target, at, sc), prefix {
        "", _ -> "null"
        t, True -> op <> t
        t, False -> t <> op
      }
    Markup(n) -> node_js(n, sc)
  }
}

fn waiting(waits: Bool) -> String {
  case waits {
    True -> "async "
    False -> ""
  }
}

/// In parentheses when something around it could take it apart.
fn operand(e: Expr, sc: Scope) -> String {
  let code = js(e, sc)
  case e {
    Binary(_, _, _)
    | Cond(_, _, _)
    | Assign(_, _, _, _)
    | Fun(_, _, _)
    | Unary(_, _)
    | Record(_)
    | New(_, _, _)
    | Step(_, _, _, _) -> "(" <> code <> ")"
    Lit(JInt(_)) | Lit(json.JFloat(_)) -> "(" <> code <> ")"
    _ -> code
  }
}

fn operand_value(e: Expr, sc: Scope) -> String {
  case e {
    Assign(_, _, _, _) -> operand(e, sc)
    _ -> js(e, sc)
  }
}

fn args_js(args: List(Expr), sc: Scope) -> String {
  string.join(list.map(args, js(_, sc)), ",")
}

fn check_member(of: Expr, name: String, at: Int) -> Nil {
  let writes = case of, name {
    Name("document", _), "write" | Name("document", _), "writeln" -> True
    _, _ -> False
  }
  case writes || list.contains(banned, name) {
    True -> problem(at, "." <> name <> " isn't allowed")
    False -> Nil
  }
}

fn check_key(i: Expr, at: Int) -> Nil {
  case i {
    Lit(JStr(k)) -> check_member(Undefined, k, at)
    _ -> Nil
  }
}

fn name_js(n: String, at: Int, sc: Scope) -> String {
  case dict.get(sc.kinds, n) {
    Ok(Local(_)) -> own(n)
    Ok(Alias(code)) -> code
    Ok(State) -> "__s." <> n
    Ok(Prop) -> "__p." <> n
    Ok(Computed) -> {
      add(Found(..nothing, computed: [n]))
      own(n)
    }
    Ok(Shared) -> {
      add(Found(..nothing, shared: [n]))
      "$" <> n
    }
    Ok(Handler(_)) -> "((...a)=>" <> own(n) <> "(__s,__p,...a))"
    Ok(Remote) -> "(()=>window.__lyn.callServer(" <> text_js(n) <> ",[]))"
    Ok(ServerOnly) -> {
      problem(at, server_only(n))
      "null"
    }
    Error(_) ->
      case n {
        "navigate" -> "window.__lyn.navigate"
        "uploadFile" -> helper(n)
        _ ->
          case
            list.contains(native_fns, n) || list.contains(browser_names, n),
            list.contains(ssr.plain_fns, n)
          {
            True, _ -> n
            _, True -> helper(n)
            _, _ -> {
              problem(
                at,
                case
                  list.contains(ssr.server_fns, n),
                  list.contains(declarations, n)
                {
                  True, _ ->
                    "`" <> n <> "` runs on the server only, not in the browser"
                  _, True ->
                    "`"
                    <> n
                    <> "(…)` belongs in a `let` at the top of the component"
                  _, _ -> undefined_name(n)
                },
              )
              "null"
            }
          }
      }
  }
}

fn target_js(target: Expr, at: Int, sc: Scope) -> String {
  let no = fn(message) {
    problem(at, message)
    ""
  }
  case target {
    Name(n, _) ->
      case dict.get(sc.kinds, n) {
        Ok(Local(_)) -> own(n)
        Ok(State) if sc.in_event -> "__s." <> n
        Ok(State) ->
          no("State changes in events, not while the markup is made: " <> n)
        Ok(Computed) | Ok(ServerOnly) if sc.in_event ->
          no(
            "`"
            <> n
            <> "` isn't state, so changing it shows nothing. Write: let "
            <> n
            <> " = state(…)",
          )
        Ok(Computed) -> own(n)
        Ok(Prop) ->
          no("`" <> n <> "` is given from outside and can't be changed here")
        Ok(_) -> no("`" <> n <> "` can't be given a value")
        Error(_) -> no(undefined_name(n))
      }
    Member(of, name, _, at) -> {
      check_member(of, name, at)
      operand(of, sc) <> "." <> name
    }
    Index(of, Lit(_) as i, at) -> {
      check_key(i, at)
      operand(of, sc) <> "[" <> js(i, sc) <> "]"
    }
    Index(of, i, _) -> {
      let key = helper("key")
      operand(of, sc) <> "[" <> key <> "(" <> js(i, sc) <> ")]"
    }
    _ -> no("This can't be given a value")
  }
}

fn call_js(f: Expr, args: List(Expr), at: Int, sc: Scope) -> String {
  case f {
    Member(Name("Page", _), "path", _, _) -> "(window.location.pathname||\"/\")"
    Member(Name("Page", _), "redirect", _, _) if sc.in_event ->
      "window.__lyn.navigate(" <> args_js(args, sc) <> ")"
    Member(Name("Page", _), "title", _, _) if sc.in_event ->
      "document.title=" <> args_js(args, sc)
    Member(Name("Page", _), name, _, _) -> {
      problem(at, "Page." <> name <> "() belongs at the top of the component")
      "null"
    }
    Member(of, name, maybe, at) -> {
      check_member(of, name, at)
      // these two change the list itself, which rendering must not do
      let copy = case sc.in_event, name {
        False, "sort" | False, "reverse" -> ".slice()"
        _, _ -> ""
      }
      operand(of, sc)
      <> copy
      <> case maybe {
        True -> "?."
        False -> "."
      }
      <> name
      <> "("
      <> args_js(args, sc)
      <> ")"
    }
    Name(n, at) -> {
      let args_code = args_js(args, sc)
      let more = case args_code {
        "" -> ""
        a -> "," <> a
      }
      case dict.get(sc.kinds, n) {
        Ok(Remote) ->
          case sc.in_event {
            True ->
              waited(
                "window.__lyn.callServer("
                <> text_js(n)
                <> ",["
                <> args_code
                <> "])",
              )
            False -> {
              problem(
                at,
                "`"
                  <> n
                  <> "` is a server function: call it in an event, or load the value at the top of the component",
              )
              "null"
            }
          }
        Ok(Handler(waits)) -> {
          case sc.in_event {
            True -> Nil
            False ->
              problem(
                at,
                "`"
                  <> n
                  <> "` runs in events: onClick={"
                  <> n
                  <> "}, or onClick={() => "
                  <> n
                  <> "(…)}",
              )
          }
          let code = own(n) <> "(__s,__p" <> more <> ")"
          case waits {
            True -> waited(code)
            False -> code
          }
        }
        Ok(Local(True)) -> waited(own(n) <> "(" <> args_code <> ")")
        Ok(Prop) ->
          case lang.is_event(n) {
            True -> "(__p." <> n <> "&&__p." <> n <> "(__s,__p" <> more <> "))"
            False -> "__p." <> n <> "(" <> args_code <> ")"
          }
        Error(_) if n == "uploadFile" ->
          waited(helper(n) <> "(" <> args_code <> ")")
        Error(_) if n == "setTimeout" || n == "setInterval" -> {
          case args {
            [Lit(JStr(_)), ..] -> problem(at, n <> " takes a function")
            _ -> Nil
          }
          n <> "(" <> args_code <> ")"
        }
        _ -> name_js(n, at, sc) <> "(" <> args_code <> ")"
      }
    }
    _ -> operand(f, sc) <> "(" <> args_js(args, sc) <> ")"
  }
}

fn waited(code: String) -> String {
  add(Found(..nothing, waits: True))
  "(await " <> code <> ")"
}

fn case_js(subject: Expr, branches: List(lang.Branch), sc: Scope) -> String {
  let s = js(subject, sc)
  let v = "_c" <> int.to_string(exact.length(s) % 97) <> "_"
  let #(code, inner) =
    recording(fn() {
      list.fold_right(branches, "null", fn(rest, b) {
        let named =
          list.filter_map(b.patterns, fn(p) {
            case p {
              lang.IsName(n) -> Ok(n)
              _ -> Error(Nil)
            }
          })
        let sc2 = with(sc, named, Alias(v))
        let tests =
          list.map(b.patterns, fn(p) {
            case p {
              lang.IsAny | lang.IsName(_) -> "true"
              lang.IsLit(JNull) -> v <> "==null"
              lang.IsLit(l) -> v <> "===" <> value_js(l)
            }
          })
        let test_ = case list.contains(tests, "true") {
          True -> "true"
          False -> string.join(tests, "||")
        }
        let test_ = case b.guard, test_ {
          Ok(g), "true" -> operand(g, sc2)
          Ok(g), t -> "(" <> t <> ")&&" <> operand(g, sc2)
          Error(_), t -> t
        }
        case test_ {
          "true" -> operand(b.value, sc2)
          t -> "(" <> t <> ")?" <> operand(b.value, sc2) <> ":" <> rest
        }
      })
    })
  add(inner)
  let call =
    "(" <> waiting(inner.waits) <> "(" <> v <> ")=>" <> code <> ")(" <> s <> ")"
  case inner.waits {
    True -> "(await " <> call <> ")"
    False -> call
  }
}

// --- Statements ---

fn block_js(b: List(Stmt), sc: Scope) -> String {
  let #(parts, _) =
    list.fold(b, #([], sc), fn(acc, s) {
      let #(code, sc) = stmt_js(s, acc.1)
      #([code, ..acc.0], sc)
    })
  string.concat(list.reverse(parts))
}

fn stmt_js(s: Stmt, sc: Scope) -> #(String, Scope) {
  let same = fn(code) { #(code, sc) }
  let body = fn(b, sc) { "{" <> block_js(b, sc) <> "}" }
  case s {
    lang.Let(n, e, _) -> #(
      "let " <> own(n) <> "=" <> js(e, sc) <> ";",
      with(sc, [n], Local(False)),
    )
    lang.Do(e, _) ->
      case e, sc.in_event {
        Call(Member(Name("Page", _), name, _, _), _, _), False
          if name != "path"
        -> same("")
        Call(Name("context_set", _), _, _), False -> same("")
        Record(_), _ -> same("(" <> js(e, sc) <> ");")
        _, _ -> same(js(e, sc) <> ";")
      }
    lang.If(Lit(json.JBool(True)), yes, [], _) -> same(body(yes, sc))
    lang.If(c, yes, no, _) ->
      same(
        "if("
        <> js(c, sc)
        <> ")"
        <> body(yes, sc)
        <> case no {
          [] -> ""
          _ -> "else" <> body(no, sc)
        },
      )
    lang.Return(Ok(e), _) -> same("return " <> js(e, sc) <> ";")
    lang.Return(Error(_), _) -> same("return;")
    lang.ForOf(n, e, b, _) ->
      same(
        "for(const "
        <> own(n)
        <> " of "
        <> js(e, sc)
        <> ")"
        <> body(b, with(sc, [n], Local(False))),
      )
    lang.For(first, c, step, b, _) -> {
      let #(start, inner) = case first {
        [f] -> stmt_js(f, sc)
        _ -> #(";", sc)
      }
      same(
        "for("
        <> start
        <> js(c, inner)
        <> ";"
        <> js(step, inner)
        <> ")"
        <> body(b, inner),
      )
    }
    lang.While(c, b, _) -> same("while(" <> js(c, sc) <> ")" <> body(b, sc))
    lang.Try(b, name, caught, last, _) ->
      same(
        "try"
        <> body(b, sc)
        <> case name, caught, last {
          "", [], [_, ..] -> ""
          "", _, _ -> "catch(_)" <> body(caught, sc)
          n, _, _ ->
            "catch("
            <> own(n)
            <> ")"
            <> body(caught, with(sc, [n], Local(False)))
        }
        <> case last {
          [] -> ""
          _ -> "finally" <> body(last, sc)
        },
      )
    lang.Throw(e, _) -> same("throw " <> js(e, sc) <> ";")
    lang.Fn(n, ps, b, _) -> {
      let inner = with(with(sc, [n], Local(False)), ps, Local(False))
      let #(code, own_found) = recording(fn() { body(b, inner) })
      add(Found(..own_found, waits: False))
      #(
        "const "
          <> own(n)
          <> "="
          <> waiting(own_found.waits)
          <> "("
          <> string.join(list.map(ps, own), ",")
          <> ")=>"
          <> code
          <> ";",
        with(sc, [n], Local(own_found.waits)),
      )
    }
    lang.Head(_, _, at) -> {
      problem(at, "This belongs at the top of the component")
      same("")
    }
    lang.Break -> same("break;")
    lang.Continue -> same("continue;")
  }
}

// --- Markup ---

fn node_js(n: Node, sc: Scope) -> String {
  case n {
    Text(t) -> text_js(t)
    Hole(e, _) -> operand_value(e, sc)
    Fragment(kids) -> "__pe.frag(" <> nodes_js(kids, sc) <> ")"
    Element(tag, attrs, kids, _) -> {
      let kids_js = case tag, value_of(attrs) {
        // its text, which the server writes between the tags
        "textarea", Ok(e) -> [js(e, sc)]
        _, _ -> list.map(kids, node_js(_, sc))
      }
      permission_js(
        attrs,
        "__pe.h("
          <> string.join(
          [text_js(tag), attrs_js(attrs, False, sc), ..kids_js],
          ",",
        )
          <> ")",
      )
    }
    Part(name, attrs, kids, at) -> {
      add(Found(..nothing, uses: [part_use(name, attrs, kids, True, at)]))
      let key =
        list.find_map(attrs, fn(a) {
          case a {
            Attr("key", Value(e), _) -> Ok(js(e, sc))
            Attr("key", Plain(s), _) -> Ok(text_js(s))
            _ -> Error(Nil)
          }
        })
      let inside = case kids {
        [] -> "undefined"
        _ -> "__pe.frag(" <> nodes_js(kids, sc) <> ")"
      }
      permission_js(
        attrs,
        "__pe.c(window.__lynC["
          <> text_js(name)
          <> "],"
          <> attrs_js(attrs, True, sc)
          <> ","
          <> inside
          <> case key {
          Ok(k) -> "," <> k
          Error(_) -> ""
        }
          <> ")",
      )
    }
  }
}

fn nodes_js(kids: List(Node), sc: Scope) -> String {
  string.join(list.map(kids, node_js(_, sc)), ",")
}

fn value_of(attrs: List(lang.Attr)) -> Result(Expr, Nil) {
  list.find_map(attrs, fn(a) {
    case a {
      Attr("value", Value(e), _) -> Ok(e)
      _ -> Error(Nil)
    }
  })
}

fn part_use(
  name: String,
  attrs: List(lang.Attr),
  kids: List(Node),
  in_block: Bool,
  at: Int,
) -> Use {
  let given =
    list.map(attrs, fn(a) { a.name })
    |> list.filter(fn(n) { n != "key" && n != "permission" })
  let given = case kids {
    [] -> given
    _ -> ["children", ..given]
  }
  Use(name, given, in_block, at)
}

fn permission_js(attrs: List(lang.Attr), code: String) -> String {
  list.fold(attrs, code, fn(code, a) {
    case a {
      Attr("permission", Plain(p), _) ->
        "("
        <> helper("allowed")
        <> "("
        <> text_js(p)
        <> ")?"
        <> code
        <> ":null)"
      _ -> code
    }
  })
}

fn attrs_js(attrs: List(lang.Attr), part: Bool, sc: Scope) -> String {
  let pairs =
    list.filter_map(attrs, fn(a) {
      let key = text_js(a.name) <> ":"
      case a.name, a.value {
        "permission", _ -> Error(Nil)
        "key", _ if part -> Error(Nil)
        _, Flag -> Ok(key <> "true")
        _, Plain(s) -> Ok(key <> text_js(s))
        n, Value(e) ->
          case lang.is_event(n) {
            True -> Ok(key <> event_js(n, e, a.at, sc))
            False -> Ok(key <> operand_value(e, sc))
          }
      }
    })
  case pairs, part {
    [], False -> "null"
    _, _ -> "{" <> string.join(pairs, ",") <> "}"
  }
}

/// What an event runs: a function of the state, the parameters and the event.
fn event_js(name: String, e: Expr, at: Int, sc: Scope) -> String {
  let sc = Scope(..sc, in_event: True)
  case e {
    Fun([_, _, ..], _, _) -> {
      problem(at, name <> " gives its function one value, the event")
      "null"
    }
    Fun(ps, body, _) -> {
      let inner = with(sc, ps, Local(False))
      let #(code, own_found) =
        recording(fn() {
          case body {
            Gives(e) -> "return " <> js(e, inner) <> ";"
            Does(b) -> block_js(b, inner)
          }
        })
      add(Found(..own_found, waits: False))
      let arg = case ps {
        [p, ..] -> own(p)
        [] -> "_e"
      }
      waiting(own_found.waits) <> "(__s,__p," <> arg <> ")=>{" <> code <> "}"
    }
    Name(n, at) ->
      case dict.get(sc.kinds, n) {
        Ok(Handler(_)) -> "(__s,__p,e)=>" <> own(n) <> "(__s,__p,e)"
        Ok(Prop) -> "(__s,__p,e)=>__p." <> n <> "&&__p." <> n <> "(__s,__p,e)"
        Ok(Remote) ->
          "(__s,__p,e)=>window.__lyn.callServer(" <> text_js(n) <> ",[])"
        Ok(Local(_)) -> "(__s,__p,e)=>" <> own(n) <> "(e)"
        _ -> {
          problem(at, "`" <> n <> "` isn't a function for " <> name)
          "null"
        }
      }
    Cond(c, a, b) ->
      js(c, Scope(..sc, in_event: False))
      <> "?"
      <> event_js(name, a, at, sc)
      <> ":"
      <> event_js(name, b, at, sc)
    Lit(JNull) | Undefined -> "null"
    _ -> {
      problem(at, name <> " takes a function: " <> name <> "={e => …}")
      "null"
    }
  }
}

// ============================================================================
// 6. What the server can run
// ============================================================================

/// Checks code that runs while the page is made. `vars` are the variables that a
/// statement here may change.
fn check(e: Expr, sc: Scope) -> Nil {
  let all = fn(es) { list.each(es, check(_, sc)) }
  case e {
    Lit(_) | Undefined -> Nil
    Name(n, at) ->
      case dict.get(sc.kinds, n) {
        Ok(Handler(_)) ->
          problem(at, "`" <> n <> "` runs in events, in the browser")
        Ok(Remote) ->
          problem(
            at,
            "`"
              <> n
              <> "` is a server function: call it in an event, or load the value at the top of the component",
          )
        Ok(_) -> Nil
        Error(_) ->
          case
            list.contains(ssr.plain_fns, n) || list.contains(ssr.server_fns, n),
            list.contains(declarations, n),
            list.contains(browser_names, n) || n == "navigate"
          {
            True, _, _ -> Nil
            _, True, _ ->
              problem(
                at,
                "`"
                  <> n
                  <> "(…)` belongs in a `let` at the top of the component",
              )
            _, _, True ->
              problem(
                at,
                "`" <> n <> "` is in the browser only: use it in an event",
              )
            _, _, _ -> problem(at, undefined_name(n))
          }
      }
    Member(Name("Page", _), name, _, at) ->
      problem(at, "Page." <> name <> " is a function: Page." <> name <> "()")
    Member(of, name, _, at) -> {
      check_member(of, name, at)
      check(of, sc)
    }
    Index(a, b, at) -> {
      check_key(b, at)
      all([a, b])
    }
    Call(Member(Name("Page", _), "path", _, _), [], _) -> Nil
    Call(Member(Name("Page", _), name, _, at), _, _) ->
      problem(at, "Page." <> name <> "() belongs at the top of the component")
    Call(Member(of, name, _, at), args, _) -> {
      let lib = case of {
        Name(n, _) ->
          case dict.has_key(sc.kinds, n) {
            True -> Error(Nil)
            False -> list.key_find(ssr.libraries, n)
          }
        _ -> Error(Nil)
      }
      case lib {
        Ok(names) ->
          case list.contains(names, name) {
            True -> Nil
            False ->
              problem(at, "." <> name <> "() isn't known while rendering")
          }
        Error(_) -> {
          let _ = check(of, sc)
          case
            list.contains(ssr.list_methods, name)
            || list.contains(ssr.text_methods, name)
          {
            True -> Nil
            False ->
              problem(
                at,
                "." <> name <> "() can't be called while the page is rendered",
              )
          }
        }
      }
      all(args)
    }
    Call(Name("call", _) as f, args, at) -> {
      let _ = check(f, sc)
      case args, sc.call_fns {
        [Lit(JStr(n)), ..], Ok(names) ->
          case list.contains(names, n) {
            True -> Nil
            False -> problem(at, "No function is registered as \"" <> n <> "\"")
          }
        [], _ -> problem(at, "call needs a function's name")
        _, _ -> Nil
      }
      all(args)
    }
    Call(f, args, _) -> all([f, ..args])
    New(_, _, _) -> Nil
    Fun(ps, Gives(e), _) -> check(e, with(sc, ps, Local(False)))
    Fun(ps, Does(b), _) -> check_block(b, with(sc, ps, Local(False)), [])
    Unary(_, a) | Spread(a) -> check(a, sc)
    Binary(_, a, b) -> all([a, b])
    Cond(a, b, c) -> all([a, b, c])
    CaseOf(s, bs) -> {
      let _ = check(s, sc)
      list.each(bs, fn(b) {
        let names =
          list.filter_map(b.patterns, fn(p) {
            case p {
              lang.IsName(n) -> Ok(n)
              _ -> Error(Nil)
            }
          })
        let sc = with(sc, names, Local(False))
        let _ = case b.guard {
          Ok(g) -> check(g, sc)
          Error(_) -> Nil
        }
        check(b.value, sc)
      })
    }
    ListOf(xs) -> all(xs)
    Record(ps) -> all(list.map(ps, fn(p) { p.1 }))
    Assign(_, _, _, at) | Step(_, _, _, at) ->
      problem(at, "A value can't be changed in the middle of markup")
    Markup(n) -> check_node(n, sc)
  }
}

fn check_node(n: Node, sc: Scope) -> Nil {
  case n {
    Text(_) | Hole(Name("children", _), _) -> Nil
    Hole(e, _) -> check(e, sc)
    Fragment(kids) -> list.each(kids, check_node(_, sc))
    Element(_, attrs, kids, _) | Part(_, attrs, kids, _) -> {
      list.each(attrs, fn(a) {
        case a.value {
          Value(e) ->
            case lang.is_event(a.name) {
              True -> Nil
              False -> check(e, sc)
            }
          _ -> Nil
        }
      })
      list.each(kids, check_node(_, sc))
    }
  }
}

fn check_block(b: List(Stmt), sc: Scope, vars: List(String)) -> Nil {
  list.fold(b, #(sc, vars), fn(acc, s) {
    let #(sc, vars) = acc
    check_stmt(s, sc, vars)
    case s {
      lang.Let(n, _, _) -> #(with(sc, [n], Local(False)), [n, ..vars])
      _ -> acc
    }
  })
  Nil
}

fn check_stmt(s: Stmt, sc: Scope, vars: List(String)) -> Nil {
  let changes = fn(n, at) {
    case list.contains(vars, n), dict.get(sc.kinds, n) {
      True, _ -> Nil
      _, Ok(State) ->
        problem(at, "State changes in events; its first value is in state(…)")
      _, Ok(_) -> problem(at, "`" <> n <> "` can't be changed here")
      _, _ -> problem(at, undefined_name(n))
    }
  }
  case s {
    lang.Let(_, e, _) -> check(e, sc)
    lang.Do(Assign(_, Name(n, _), e, at), _) -> {
      changes(n, at)
      check(e, sc)
    }
    lang.Do(Step(_, _, Name(n, _), at), _) -> changes(n, at)
    lang.Do(Call(Member(Name("Page", _), name, _, at), args, _), _) -> {
      case list.contains(["title", "head", "redirect", "not_found"], name) {
        True -> Nil
        False -> problem(at, "Page." <> name <> "() doesn't exist")
      }
      list.each(args, check(_, sc))
    }
    lang.Do(Call(Name("context_set", _), args, _), _) ->
      list.each(args, check(_, sc))
    lang.Do(e, _) -> check(e, sc)
    lang.If(c, y, n, _) -> {
      check(c, sc)
      let _ = check_block(y, sc, vars)
      check_block(n, sc, vars)
    }
    lang.Return(Ok(e), _) -> check(e, sc)
    lang.ForOf(n, e, b, _) -> {
      check(e, sc)
      check_block(b, with(sc, [n], Local(False)), vars)
    }
    lang.While(c, b, _) -> {
      check(c, sc)
      check_block(b, sc, vars)
    }
    lang.For(first, c, step, b, at) -> {
      let names =
        list.filter_map(first, fn(s) {
          case s {
            lang.Let(n, _, _) -> Ok(n)
            _ -> Error(Nil)
          }
        })
      let inner = with(sc, names, Local(False))
      let vars = list.append(names, vars)
      let _ = check_block(first, sc, vars)
      check(c, inner)
      let _ = check_stmt(lang.Do(step, at), inner, vars)
      check_block(b, inner, vars)
    }
    lang.Try(_, _, _, _, at) ->
      problem(at, "`try` is for events; here the error page is shown")
    lang.Fn(_, _, _, at) ->
      problem(at, "Functions belong at the top of the component")
    lang.Head(_, e, _) -> check(e, sc)
    lang.Throw(e, _) -> check(e, sc)
    lang.Return(Error(_), _) | lang.Break | lang.Continue -> Nil
  }
}

/// A function of the file: one for both sides, or a server function.
fn check_function(d: Def, shared: List(Def), known: Known) -> Nil {
  let sc = base_scope(shared, Known(..known, server_fns: []))
  let ps = list.map(d.params, fn(p) { p.name })
  check_block(d.body, with(sc, ps, Local(False)), ps)
}

fn helpers_of(shared: List(Def)) -> ssr.Env {
  list.map(shared, fn(d) {
    ssr.Helper(
      d.name,
      list.map(d.params, fn(p) { #(p.name, p.default) }),
      d.body,
    )
  })
  |> ssr.helpers
}

fn base_scope(shared: List(Def), known: Known) -> Scope {
  Scope(dict.new(), False, known.call_fns)
  |> with(known.server_fns, Remote)
  |> with(list.map(shared, fn(d) { d.name }), Shared)
}

// ============================================================================
// 7. Components
// ============================================================================

/// A part of the setup that the browser can do again.
type Item {
  /// Gives values to names
  Works(defines: List(String), stmt: Stmt, returns: Bool)
  /// The first value of a state variable
  Starts(String, Expr)
}

type Plan {
  Plan(
    scope: Scope,
    items: List(Item),
    states: List(String),
    /// Names whose value changes in the browser
    active: List(String),
    contexts: List(#(String, String)),
    heads: List(#(String, Expr)),
    fns: List(#(String, List(String), List(Stmt), Int)),
    is_live: Bool,
    sends: Bool,
    /// An `if` that returns markup and only the server can decide
    server_choice: Result(Int, Nil),
  )
}

fn plan(d: Def, setup: List(Stmt), base: Scope) -> Plan {
  let ps = list.map(d.params, fn(p) { p.name })
  let start =
    Plan(
      scope: with(base, ps, Prop),
      items: [],
      states: [],
      active: ["Page.path"],
      contexts: [],
      heads: [],
      fns: [],
      is_live: False,
      sends: False,
      server_choice: Error(Nil),
    )
  // functions may use state that is declared after them
  let scope =
    list.fold(setup, start.scope, fn(sc, s) {
      case s {
        lang.Fn(n, _, _, _) -> with(sc, [n], Handler(False))
        _ -> sc
      }
    })
  let p = list.fold(setup, Plan(..start, scope: scope), plan_one)
  Plan(
    ..p,
    items: list.reverse(p.items),
    fns: list.reverse(p.fns),
    heads: list.reverse(p.heads),
    contexts: list.reverse(p.contexts),
    states: list.reverse(p.states),
  )
}

fn plan_one(p: Plan, s: Stmt) -> Plan {
  let sc = p.scope
  let state = fn(n, e) {
    Plan(
      ..p,
      scope: with(sc, [n], State),
      states: [n, ..p.states],
      active: [n, ..p.active],
      items: [Starts(n, e), ..p.items],
    )
  }
  let first = fn(args) {
    case args {
      [a, ..] -> a
      [] -> Undefined
    }
  }
  case s {
    lang.Let(n, Call(Name("state", _), args, at), _) -> {
      case args {
        [_] -> Nil
        _ -> problem(at, "state(…) takes the first value")
      }
      state(n, first(args))
    }
    lang.Let(n, Call(Name("live", _), args, at), _) -> {
      case args {
        [_, _, Lit(JStr(f))] | [_, _, Lit(JStr(f)), _] ->
          case dict.get(sc.kinds, f) {
            Ok(Remote) -> add(Found(..nothing, helpers: ["rpc:" <> f]))
            _ -> problem(at, "There is no server function \"" <> f <> "\"")
          }
        _ ->
          problem(
            at,
            "live(channels, first value, \"server_function\", [arguments])",
          )
      }
      Plan(..state(n, Undefined), is_live: True)
    }
    lang.Let(n, Call(Name("context", _), args, at), _) ->
      case args {
        [Lit(JStr(key)), ..rest] ->
          Plan(..state(n, first(rest)), contexts: [#(n, key), ..p.contexts])
        _ -> {
          problem(at, "context(\"name\", first value)")
          p
        }
      }
    lang.Let(n, Call(Name("prop", _), _, _), _) ->
      Plan(..p, scope: with(sc, [n], Prop), sends: True)
    lang.Let(n, Call(Name("derived", _), [e], _), at) ->
      plan_one(p, lang.Let(n, e, at))
    lang.Let(n, e, _) -> works(p, [n], s, lang.names(e))
    lang.Fn(n, ps, b, at) -> Plan(..p, fns: [#(n, ps, b, at), ..p.fns])
    lang.Head(kind, e, _) -> Plan(..p, heads: [#(kind, e), ..p.heads])
    lang.Do(Call(Member(Name("Page", _), kind, _, _), [e], _), _)
      if kind == "title" || kind == "head"
    ->
      case changes(lang.names(e), p.active), both_sides(lang.names(e), sc) {
        True, True -> Plan(..p, heads: [#(kind, e), ..p.heads])
        _, _ -> p
      }
    lang.Do(Call(_, _, _), _) -> p
    _ -> works(p, lang.assigned([s]), s, browser_names_of(s))
  }
}

/// The names a statement reads, without what only the server does in it.
fn browser_names_of(s: Stmt) -> List(String) {
  lang.stmt_names(without_page([s]))
}

fn without_page(b: List(Stmt)) -> Stmt {
  lang.If(
    Undefined,
    list.filter_map(b, fn(s) {
      case s {
        lang.Do(Call(Member(Name("Page", _), _, _, _), _, _), _) -> Error(Nil)
        lang.Do(Call(Name("context_set", _), _, _), _) -> Error(Nil)
        lang.If(c, y, n, at) ->
          Ok(lang.If(c, [without_page(y)], [without_page(n)], at))
        _ -> Ok(s)
      }
    }),
    [],
    0,
  )
}

fn changes(names: List(String), active: List(String)) -> Bool {
  list.any(names, list.contains(active, _))
}

fn both_sides(names: List(String), sc: Scope) -> Bool {
  list.all(names, fn(n) {
    case dict.get(sc.kinds, n) {
      Ok(ServerOnly) | Ok(Remote) -> False
      Ok(_) -> True
      Error(_) -> !list.contains(ssr.server_fns, n)
    }
  })
}

fn works(p: Plan, defines: List(String), s: Stmt, reads: List(String)) -> Plan {
  let returns = lang.returns([s])
  let has_effect = defines != [] || returns
  case both_sides(reads, p.scope), has_effect {
    _, False -> p
    True, True -> {
      let item = Works(defines, s, returns)
      // a variable that was the server's stays the server's
      let free =
        list.filter(defines, fn(n) {
          case s, dict.get(p.scope.kinds, n) {
            lang.Let(_, _, _), _ -> True
            _, Ok(Computed) -> True
            _, _ -> False
          }
        })
      let active = case
        changes(reads, p.active)
        || list.any(defines, list.contains(p.active, _))
      {
        True -> list.append(free, p.active)
        False -> p.active
      }
      Plan(
        ..p,
        scope: with(p.scope, free, Computed),
        items: [item, ..p.items],
        active: active,
      )
    }
    False, True ->
      Plan(
        ..p,
        scope: with(p.scope, defines, ServerOnly),
        server_choice: case returns, p.server_choice {
          True, Error(_) -> Ok(lang.stmt_at(s))
          _, c -> c
        },
      )
  }
}

/// The code that works out the names in `needed`, in the setup's order.
fn computed_js(p: Plan, needed: List(String), with_returns: Bool) -> String {
  let wanted =
    list.fold_right(p.items, #([], needed), fn(acc, item) {
      case item {
        Starts(_, _) -> acc
        Works(defines, s, returns) ->
          case
            { returns && with_returns }
            || list.any(defines, list.contains(acc.1, _))
          {
            True -> #([item, ..acc.0], list.append(browser_names_of(s), acc.1))
            False -> acc
          }
      }
    })
  list.map(wanted.0, fn(item) {
    case item {
      // a return in here counts only where the markup is made
      Works(_, s, _) -> stmt_js(s, p.scope).0
      Starts(_, _) -> ""
    }
  })
  |> string.concat
}

/// A function of state and parameters that gives what `body` writes.
fn reader(p: Plan, body: fn() -> String) -> String {
  let #(code, own_found) = recording(body)
  add(own_found)
  case computed_js(p, own_found.computed, False) {
    "" -> "(__s,__p)=>(" <> code <> ")"
    before -> "(__s,__p)=>{" <> before <> "return " <> code <> ";}"
  }
}

fn split_view(d: Def) -> #(List(Stmt), Result(#(Expr, Int), Nil)) {
  case list.reverse(d.body) {
    [lang.Return(Ok(e), at), ..before] -> #(list.reverse(before), Ok(#(e, at)))
    [lang.Do(Markup(_) as e, at), ..before]
    | [lang.Do(Cond(_, _, _) as e, at), ..before]
    | [lang.Do(CaseOf(_, _) as e, at), ..before] -> #(
      list.reverse(before),
      Ok(#(e, at)),
    )
    _ -> #(d.body, Error(Nil))
  }
}

fn component(
  f: lang.File,
  d: Def,
  shared: List(Def),
  known: Known,
) -> CompiledComponent {
  let name = lang.full_name(f.module, d.name)
  let #(setup, last) = split_view(d)
  let base = base_scope(shared, known)
  let setup = with_readers(d, setup, base)
  let view = case last {
    Ok(#(Markup(n), _)) -> n
    Ok(#(e, at)) -> Hole(e, at)
    Error(_) ->
      case lang.returns(d.body) {
        True -> Fragment([])
        False -> {
          problem(d.at, d.name <> " returns no markup: return (<div>…</div>)")
          Fragment([])
        }
      }
  }
  let p = waiting_fns(plan(d, setup, base))
  check_setup(d, setup, view, base)

  let early = list.any(setup, fn(s) { lang.returns([s]) })
  let early_active =
    list.any(p.items, fn(i) {
      case i {
        Works(_, s, True) ->
          changes(browser_names_of(s), p.active) || ssr.stmt_has_handlers(s)
        _ -> False
      }
    })
  let active_view = ssr.is_active(view, p.active)
  let is_interactive =
    p.states != [] || p.heads != [] || early_active || active_view
  let around = ssr.holds_children(view)
  let mode = case is_interactive, around {
    False, _ -> ssr.Static
    True, True -> ssr.Around(p.active)
    True, False ->
      case !early && !p.is_live && fine_enough(view, p.active) {
        True -> ssr.Fine(p.active)
        False -> ssr.Block
      }
  }
  case is_interactive, around && early_active, p.server_choice {
    True, True, _ ->
      problem(
        d.at,
        "A component with {children} chooses its markup with {a ? … : …}, not with an early return",
      )
    True, _, Ok(at) ->
      problem(
        at,
        "Only the server can decide this `if`, but the browser makes the markup again. Send what it needs: let … = prop(…)",
      )
    _, _, _ -> Nil
  }

  let #(minified_js, found_here) =
    recording(fn() {
      case is_interactive {
        True -> island_js(name, view, mode, p, shared, base)
        False -> ""
      }
    })
  add(Found(..nothing, errors: found_here.errors))
  let static_uses = case mode {
    ssr.Block -> []
    _ -> outside_uses(setup, view, mode)
  }
  let #(nested, nested_found) =
    recording(fn() { nested_form(name, d, view, p, shared, base) })
  let nested_js = case
    p.is_live,
    p.sends,
    around,
    list.reverse(nested_found.errors)
  {
    True, _, _, _ -> Error("it uses live(…)")
    _, True, _, _ -> Error("it uses prop(…); give the value as an attribute")
    _, _, _, [#(_, why), ..] -> Error(why)
    _, _, _, [] -> Ok(nested)
  }
  // inside a nested component, components are part of the block too
  CompiledComponent(
    name: name,
    params: specs(d),
    helpers: helpers_of(shared),
    loose: sent.loose(list.map(shared, fn(s) { #(s.name, s.body) })),
    setup: setup,
    view: view,
    mode: mode,
    is_interactive: is_interactive,
    has_state: p.states != [],
    shows_live: list.any(setup, declares_live),
    minified_js: minified_js,
    source_map: "",
    nested_js: nested_js,
    uses: list.unique(list.append(found_here.uses, static_uses)),
    routes: [],
    attrs: rpc.empty_attrs(),
    file: f.path,
    source: f.source,
    line: 1,
  )
  |> mapped(f, d, p)
}

/// Functions that only read and give a value back work on both sides, in markup too.
/// Each becomes a value that stands after the statements it reads from.
fn with_readers(d: Def, setup: List(Stmt), base: Scope) -> List(Stmt) {
  let defined =
    list.flat_map(setup, fn(s) {
      case s {
        lang.Let(n, _, _) -> [n]
        _ -> []
      }
    })
  let sc =
    base
    |> with(list.map(d.params, fn(p) { p.name }), Prop)
    |> with(defined, State)
  let candidates =
    list.filter(setup, fn(s) {
      case s {
        lang.Fn(n, _, b, _) ->
          lang.returns(b) && !list.contains(lang.block_names(b, []), n)
        _ -> False
      }
    })
  let readers = only_readers(candidates, setup, sc)
  place(list.filter(setup, fn(s) { !list.contains(readers, s) }), readers, [])
}

fn fn_names(b: List(Stmt)) -> List(String) {
  list.filter_map(b, fn(s) {
    case s {
      lang.Fn(n, _, _, _) -> Ok(n)
      _ -> Error(Nil)
    }
  })
}

fn only_readers(found: List(Stmt), setup: List(Stmt), sc: Scope) -> List(Stmt) {
  let inner =
    sc
    |> with(fn_names(setup), Handler(False))
    |> with(fn_names(found), Local(False))
  let good =
    list.filter(found, fn(s) {
      case s {
        lang.Fn(_, ps, b, _) -> {
          let #(_, own_found) =
            recording(fn() { check_block(b, with(inner, ps, Local(False)), ps) })
          own_found.errors == []
        }
        _ -> False
      }
    })
  case list.length(good) == list.length(found) {
    True -> good
    False -> only_readers(good, setup, sc)
  }
}

fn place(
  rest: List(Stmt),
  readers: List(Stmt),
  done: List(Stmt),
) -> List(Stmt) {
  let ahead =
    list.flat_map(list.append(rest, readers), fn(s) {
      case s {
        lang.Let(n, _, _) | lang.Fn(n, _, _, _) -> [n]
        _ -> lang.assigned([s])
      }
    })
  let ready = list.find(readers, fn(s) { !changes(lang.stmt_names(s), ahead) })
  case ready, rest {
    Ok(lang.Fn(n, ps, b, at) as s), _ ->
      place(rest, list.filter(readers, fn(r) { r != s }), [
        lang.Let(n, Fun(ps, Does(b), at), at),
        ..done
      ])
    _, [s, ..rest] -> place(rest, readers, [s, ..done])
    // those that need each other stay as they are
    _, [] -> list.append(list.reverse(done), readers)
  }
}

/// Finds out which functions wait for the server: those that call it, and their callers.
fn waiting_fns(p: Plan) -> Plan {
  let found_now =
    list.filter_map(p.fns, fn(f) {
      let #(n, ps, b, _) = f
      let sc = Scope(..with(p.scope, ps, Local(False)), in_event: True)
      let #(_, own_found) = recording(fn() { block_js(b, sc) })
      case own_found.waits, dict.get(p.scope.kinds, n) {
        True, Ok(Handler(False)) -> Ok(n)
        _, _ -> Error(Nil)
      }
    })
  case found_now {
    [] -> p
    names -> waiting_fns(Plan(..p, scope: with(p.scope, names, Handler(True))))
  }
}

fn check_setup(d: Def, setup: List(Stmt), view: Node, base: Scope) -> Nil {
  let ps = list.map(d.params, fn(p) { p.name })
  let sc = with(base, ps, Prop)
  let sc =
    list.fold(setup, sc, fn(sc, s) {
      case s {
        lang.Fn(n, _, _, _) -> with(sc, [n], Handler(False))
        _ -> sc
      }
    })
  let #(sc, _) =
    list.fold(setup, #(sc, []), fn(acc, s) {
      let #(sc, vars) = acc
      case s {
        lang.Let(n, Call(Name(kind, _), args, _), _) ->
          case list.contains(declarations, kind) {
            True -> {
              list.each(args, check(_, sc))
              let k = case kind {
                "prop" | "derived" -> Local(False)
                _ -> State
              }
              #(with(sc, [n], k), vars)
            }
            False -> {
              check_stmt(s, sc, vars)
              #(with(sc, [n], Local(False)), [n, ..vars])
            }
          }
        lang.Let(n, _, _) -> {
          check_stmt(s, sc, vars)
          #(with(sc, [n], Local(False)), [n, ..vars])
        }
        lang.Fn(_, _, _, _) -> acc
        _ -> {
          check_stmt(s, sc, vars)
          acc
        }
      }
    })
  check_node(view, sc)
}

/// Whether single texts and attributes are enough to show every change.
fn fine_enough(n: Node, active: List(String)) -> Bool {
  case n {
    Text(_) -> True
    Hole(e, _) as h ->
      case ssr.is_active(h, active) {
        True -> is_text(e)
        False -> True
      }
    Fragment(_) -> False
    Element(tag, attrs, kids, _) ->
      !{
        list.contains(["textarea", "select"], tag) && ssr.changes(attrs, active)
      }
      && !list.any(attrs, fn(a) { a.name == "onMount" })
      && list.all(kids, fine_child(_, active))
    Part(_, _, _, _) -> False
  }
}

fn fine_child(n: Node, active: List(String)) -> Bool {
  case n {
    Part(_, _, _, _) as part -> !ssr.is_active(part, active)
    _ -> fine_enough(n, active)
  }
}

/// Whether a value is surely shown as one piece of text.
fn is_text(e: Expr) -> Bool {
  case e {
    Lit(JStr(_)) | Lit(JInt(_)) | Lit(json.JFloat(_)) -> True
    Name(_, _) | Member(_, _, _, _) -> True
    Binary("<>", _, _) | Binary("+", _, _) | Binary("-", _, _) -> True
    Binary("*", _, _) | Binary("/", _, _) | Binary("%", _, _) -> True
    Cond(_, a, b) -> is_text(a) && is_text(b)
    CaseOf(_, bs) -> list.all(bs, fn(b) { is_text(b.value) })
    Call(Name(n, _), _, _) ->
      list.contains(
        [
          "String",
          "Number",
          "upper",
          "lower",
          "initials",
          "fmt",
          "fmtMoney",
          "fmtPhp",
          "str",
          "int",
        ],
        n,
      )
    Call(Member(_, n, _, _), _, _) ->
      list.contains(
        [
          "toUpperCase",
          "toLowerCase",
          "toFixed",
          "trim",
          "join",
          "charAt",
          "padStart",
          "padEnd",
          "path",
          "replace",
          "repeat",
        ],
        n,
      )
    _ -> False
  }
}

/// Components outside the blocks: each is an island of its own.
fn outside_uses(setup: List(Stmt), view: Node, mode: ssr.Mode) -> List(Use) {
  let active = case mode {
    ssr.Around(a) | ssr.Fine(a) -> a
    _ -> []
  }
  list.append(
    node_uses(view, active, mode != ssr.Static),
    list.flat_map(setup, stmt_uses),
  )
}

fn node_uses(n: Node, active: List(String), blocks: Bool) -> List(Use) {
  let skip =
    blocks
    && !ssr.holds_children(n)
    && ssr.is_active(n, active)
    && case n {
      Element(_, _, _, _) -> False
      _ -> True
    }
  case n {
    _ if skip -> []
    Text(_) -> []
    Hole(e, _) -> expr_uses(e)
    Fragment(kids) -> list.flat_map(kids, node_uses(_, active, blocks))
    Element(_, attrs, kids, _) ->
      list.append(
        list.flat_map(attrs, attr_uses),
        list.flat_map(kids, node_uses(_, active, blocks)),
      )
    Part(name, attrs, kids, at) -> [
      part_use(name, attrs, kids, False, at),
      ..list.append(
        list.flat_map(attrs, attr_uses),
        list.flat_map(kids, node_uses(_, active, blocks)),
      )
    ]
  }
}

fn attr_uses(a: lang.Attr) -> List(Use) {
  case a.value {
    Value(e) -> expr_uses(e)
    _ -> []
  }
}

fn expr_uses(e: Expr) -> List(Use) {
  case e {
    Markup(n) -> node_uses(n, [], False)
    Fun(_, Gives(e), _) | Unary(_, e) | Spread(e) | Member(e, _, _, _) ->
      expr_uses(e)
    Fun(_, Does(b), _) -> list.flat_map(b, stmt_uses)
    Binary(_, a, b) | Index(a, b, _) -> list.flat_map([a, b], expr_uses)
    Cond(a, b, c) -> list.flat_map([a, b, c], expr_uses)
    Call(f, args, _) -> list.flat_map([f, ..args], expr_uses)
    ListOf(xs) -> list.flat_map(xs, expr_uses)
    CaseOf(_, bs) -> list.flat_map(bs, fn(b) { expr_uses(b.value) })
    Record(ps) -> list.flat_map(ps, fn(p) { expr_uses(p.1) })
    _ -> []
  }
}

fn stmt_uses(s: Stmt) -> List(Use) {
  case s {
    lang.Let(_, e, _) | lang.Do(e, _) | lang.Return(Ok(e), _) -> expr_uses(e)
    lang.If(_, y, n, _) -> list.flat_map(list.append(y, n), stmt_uses)
    lang.ForOf(_, _, b, _) | lang.While(_, b, _) | lang.For(_, _, _, b, _) ->
      list.flat_map(b, stmt_uses)
    _ -> []
  }
}

// --- The browser's form of a component ---

/// The component on its own in the page.
fn island_js(
  name: String,
  view: Node,
  mode: ssr.Mode,
  p: Plan,
  shared: List(Def),
  base: Scope,
) -> String {
  let #(parts, needs) =
    recording(fn() {
      let body = case mode {
        ssr.Block -> ["blocks:{0:" <> view_js(view, p) <> "}"]
        ssr.Fine(active) -> marks_js(fine_marks(view, active, p))
        ssr.Around(active) -> marks_js(around_marks(view, active, p))
        ssr.Static -> []
      }
      let heads =
        list.map(p.heads, fn(h) {
          "{kind:"
          <> text_js(h.0)
          <> ",fn:"
          <> reader(p, fn() { js(h.1, p.scope) })
          <> "}"
        })
      let paths =
        exact.contains(string.concat(body), "window.location.pathname")
      [
        context_js(p),
        case p.is_live {
          True -> "live:true"
          False -> ""
        },
        case paths {
          True -> "nav:true"
          False -> ""
        },
        case heads {
          [] -> ""
          _ -> "page:[" <> string.join(heads, ",") <> "]"
        },
        ..body
      ]
      |> list.filter(fn(s) { s != "" })
    })
  add(needs)
  wrapped(
    "window.__lyn&&window.__lyn.register("
      <> text_js(name)
      <> ",{"
      <> string.join(parts, ",")
      <> "});",
    p,
    needs,
    shared,
    base,
  )
}

fn context_js(p: Plan) -> String {
  case p.contexts {
    [] -> ""
    cs ->
      "context:{"
      <> string.join(list.map(cs, fn(c) { c.0 <> ":" <> text_js(c.1) }), ",")
      <> "}"
  }
}

/// The whole markup as a function of state and parameters.
fn view_js(view: Node, p: Plan) -> String {
  let #(code, own_found) = recording(fn() { node_js(view, p.scope) })
  add(own_found)
  let before = computed_js(p, own_found.computed, True)
  "(__s,__p)=>{" <> before <> "return " <> code <> ";}"
}

/// The component inside the markup of another one.
fn nested_form(
  name: String,
  d: Def,
  view: Node,
  p: Plan,
  shared: List(Def),
  base: Scope,
) -> String {
  let #(parts, needs) =
    recording(fn() {
      let render = "render:" <> view_js(view, p)
      let starts =
        list.fold(p.items, [], fn(acc, i) {
          case i {
            Starts(n, e) -> [#(n, recording(fn() { js(e, p.scope) })), ..acc]
            _ -> acc
          }
        })
        |> list.reverse
      list.each(starts, fn(s) { add(s.1.1) })
      let needed = list.flat_map(starts, fn(s) { s.1.1.computed })
      let init = case starts {
        [] -> ""
        _ ->
          "init:(__p)=>{const __s={};"
          <> in_order(p, needed, starts)
          <> "return __s;}"
      }
      let defaults =
        list.filter_map(d.params, fn(q) {
          case q.default {
            Ok(e) -> Ok(text_js(q.name) <> ":" <> js(e, base))
            Error(_) -> Error(Nil)
          }
        })
      [
        "name:" <> text_js(name),
        render,
        init,
        context_js(p),
        case defaults {
          [] -> ""
          ds -> "d:()=>({" <> string.join(ds, ",") <> "})"
        },
      ]
      |> list.filter(fn(s) { s != "" })
    })
  add(needs)
  wrapped(
    "(window.__lynC=window.__lynC||{})["
      <> text_js(name)
      <> "]={"
      <> string.join(parts, ",")
      <> "};",
    p,
    needs,
    shared,
    base,
  )
}

/// The first values, with the values they are worked out from, in the setup's order.
fn in_order(
  p: Plan,
  needed: List(String),
  starts: List(#(String, #(String, Found))),
) -> String {
  let wanted =
    list.fold_right(p.items, needed, fn(acc, item) {
      case item {
        Works(defines, s, _) ->
          case list.any(defines, list.contains(acc, _)) {
            True -> list.append(browser_names_of(s), acc)
            False -> acc
          }
        _ -> acc
      }
    })
  list.map(p.items, fn(item) {
    case item {
      Starts(n, _) ->
        case list.key_find(starts, n) {
          Ok(#(code, _)) -> "__s." <> n <> "=" <> code <> ";"
          Error(_) -> ""
        }
      Works(defines, s, _) ->
        case list.any(defines, list.contains(wanted, _)) {
          True -> stmt_js(s, p.scope).0
          False -> ""
        }
    }
  })
  |> string.concat
}

/// The code with the functions and helpers it needs, in a scope of its own.
fn wrapped(
  code: String,
  p: Plan,
  needs: Found,
  shared: List(Def),
  base: Scope,
) -> String {
  let #(fns, fn_needs) =
    recording(fn() {
      list.map(p.fns, fn(f) {
        let #(n, ps, b, _) = f
        let sc = Scope(..with(p.scope, ps, Local(False)), in_event: True)
        let #(body, own_found) = recording(fn() { block_js(b, sc) })
        add(Found(..own_found, waits: False))
        waiting(own_found.waits)
        <> "function "
        <> own(n)
        <> "("
        <> string.join(["__s", "__p", ..list.map(ps, own)], ",")
        <> "){"
        <> computed_js(p, own_found.computed, False)
        <> body
        <> "}\n"
      })
    })
  add(fn_needs)
  let used_shared = list.unique(list.append(needs.shared, fn_needs.shared))
  let #(shared_js, shared_needs) =
    recording(fn() { shared_code(used_shared, [], shared, base) })
  add(Found(..shared_needs, shared: []))
  let helpers =
    list.flatten([needs.helpers, fn_needs.helpers, shared_needs.helpers])
    |> list.unique
    |> list.map(helper_js)
    |> string.concat
  let before = helpers <> shared_js <> string.concat(fns)
  case before {
    "" -> code
    _ -> "(()=>{\n" <> before <> code <> "\n})();"
  }
}

fn shared_code(
  names: List(String),
  done: List(String),
  shared: List(Def),
  base: Scope,
) -> String {
  case names {
    [] -> ""
    [n, ..rest] ->
      case list.contains(done, n), list.find(shared, fn(d) { d.name == n }) {
        False, Ok(d) -> {
          let ps = list.map(d.params, fn(q) { q.name })
          let #(code, own_found) =
            recording(fn() {
              block_js(lang.last_is_value(d.body), with(base, ps, Local(False)))
            })
          add(own_found)
          let params =
            list.map(d.params, fn(q) {
              case q.default {
                Ok(e) -> own(q.name) <> "=" <> js(e, base)
                Error(_) -> own(q.name)
              }
            })
          "const $"
          <> n
          <> "=("
          <> string.join(params, ",")
          <> ")=>{"
          <> code
          <> "};\n"
          <> shared_code(
            list.append(rest, own_found.shared),
            [n, ..done],
            shared,
            base,
          )
        }
        _, _ -> shared_code(rest, done, shared, base)
      }
  }
}

fn helper_js(name: String) -> String {
  case name {
    "allowed" ->
      "const _allowed=(k)=>{const m=document.querySelector('meta[name=\"lyn-permissions\"]');if(!m)return false;try{const n=(s)=>String(s).trim().toLowerCase();const l=JSON.parse(m.getAttribute('content')||'[]').map(n);return String(k).split(/[|,]/).map(n).some(r=>r!==''&&l.some(g=>g==='*'||g===r||(/[.:]\\*$/.test(g)&&r.startsWith(g.slice(0,-1)))));}catch(_){return false;}};\n"
    "fmt" ->
      "const _fmt=(n)=>(Number(n)||0).toLocaleString('en-US',{minimumFractionDigits:2,maximumFractionDigits:2});\n"
    "fmtMoney" ->
      "const _fmtMoney=(n)=>'$'+(Number(n)||0).toLocaleString('en-US',{minimumFractionDigits:0,maximumFractionDigits:0});\n"
    "fmtPhp" ->
      "const _fmtPhp=(n)=>'\\u20B1'+(Number(n)||0).toLocaleString('en-US',{minimumFractionDigits:2,maximumFractionDigits:2});\n"
    "initials" ->
      "const _initials=(s)=>String(s??'').trim().split(/\\s+/).map(w=>w[0]||'').join('').slice(0,2).toUpperCase()||'??';\n"
    "upper" -> "const _upper=(s)=>String(s??'').toUpperCase();\n"
    "lower" -> "const _lower=(s)=>String(s??'').toLowerCase();\n"
    "is_null" -> "const _is_null=(v)=>v==null;\n"
    "not" -> "const _not=(v)=>!v;\n"
    "str" -> "const _str=(v)=>String(v);\n"
    "int" -> "const _int=(v)=>parseInt(v,10);\n"
    "empty_obj" -> "const _empty_obj=()=>({});\n"
    "key" ->
      "const _key=(k)=>{if(['__proto__','prototype','constructor'].includes(String(k)))throw new Error('This key is not allowed');return k;};\n"
    "uploadFile" ->
      "async function _uploadFile(url,file){const fd=new FormData();fd.append('file',file);const h={'Accept':'application/json'};const cm=document.querySelector('meta[name=\"csrf-token\"]');if(cm&&cm.content)h['X-CSRF-TOKEN']=cm.content;const r=await fetch(url,{method:'POST',credentials:'same-origin',headers:h,body:fd});const d=await r.json();if(!r.ok)throw new Error(d.error||'Upload failed');return d;}\n"
    _ -> ""
  }
}

// --- Marks for single texts, attributes and blocks ---

type Marks {
  Marks(
    el: Int,
    part: Int,
    events: List(String),
    attrs: List(String),
    texts: List(String),
    blocks: List(String),
  )
}

const no_marks = Marks(0, 0, [], [], [], [])

fn marks_js(m: Marks) -> List(String) {
  let group = fn(name, open, close, xs) {
    case xs {
      [] -> ""
      _ -> name <> ":" <> open <> string.join(list.reverse(xs), ",") <> close
    }
  }
  [
    group("events", "[", "]", m.events),
    group("texts", "{", "}", m.texts),
    group("attrs", "[", "]", m.attrs),
    group("blocks", "{", "}", m.blocks),
  ]
}

/// The same walk as in ssr.render_view: both number the marks alike.
fn fine_marks(n: Node, active: List(String), p: Plan) -> Marks {
  fine_walk(n, active, p, no_marks)
}

fn fine_walk(n: Node, active: List(String), p: Plan, m: Marks) -> Marks {
  case n {
    Text(_) | Part(_, _, _, _) -> m
    Hole(e, _) ->
      case ssr.is_active(n, active) {
        False -> m
        True ->
          Marks(..m, part: m.part + 1, texts: [
            int.to_string(m.part) <> ":" <> reader(p, fn() { js(e, p.scope) }),
            ..m.texts
          ])
      }
    Fragment(kids) ->
      list.fold(kids, m, fn(m, k) { fine_walk(k, active, p, m) })
    Element(_, attrs, kids, _) ->
      list.fold(kids, element_marks(attrs, active, p, m), fn(m, k) {
        fine_walk(k, active, p, m)
      })
  }
}

fn element_marks(
  attrs: List(lang.Attr),
  active: List(String),
  p: Plan,
  m: Marks,
) -> Marks {
  case ssr.changes(attrs, active) {
    False -> m
    True -> {
      let el = "{el:" <> int.to_string(m.el)
      list.fold(attrs, Marks(..m, el: m.el + 1), fn(m, a) {
        case a.value {
          Value(e) ->
            case lang.is_event(a.name) {
              True -> {
                let #(code, own_found) =
                  recording(fn() { event_js(a.name, e, a.at, p.scope) })
                add(own_found)
                let code = case computed_js(p, own_found.computed, False) {
                  "" -> code
                  before ->
                    "(__s,__p,e)=>{"
                    <> before
                    <> "return ("
                    <> code
                    <> ")(__s,__p,e);}"
                }
                Marks(..m, events: [
                  el
                    <> ",event:"
                    <> text_js(string.lowercase(exact.drop_start(a.name, 2)))
                    <> ",fn:"
                    <> code
                    <> "}",
                  ..m.events
                ])
              }
              False ->
                case changes(lang.names(e), active) {
                  False -> m
                  True ->
                    Marks(..m, attrs: [
                      el
                        <> ",attr:"
                        <> text_js(a.name)
                        <> ",fn:"
                        <> reader(p, fn() { js(e, p.scope) })
                        <> "}",
                      ..m.attrs
                    ])
                }
            }
          _ -> m
        }
      })
    }
  }
}

fn around_marks(n: Node, active: List(String), p: Plan) -> Marks {
  around_walk(n, active, p, no_marks)
}

fn around_walk(n: Node, active: List(String), p: Plan, m: Marks) -> Marks {
  case n, ssr.holds_children(n) {
    _, False ->
      case ssr.is_active(n, active) {
        False -> m
        True ->
          Marks(..m, part: m.part + 1, blocks: [
            int.to_string(m.part)
              <> ":"
              <> reader(p, fn() { node_js(n, p.scope) }),
            ..m.blocks
          ])
      }
    Fragment(kids), True ->
      list.fold(kids, m, fn(m, k) { around_walk(k, active, p, m) })
    Element(_, attrs, kids, _), True ->
      list.fold(kids, element_marks(attrs, active, p, m), fn(m, k) {
        around_walk(k, active, p, m)
      })
    _, True -> m
  }
}

// --- Source maps ---

const vlq_chars =
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

pub fn encode_vlq(value: Int) -> String {
  case value < 0 {
    True -> do_encode_vlq(-value * 2 + 1, "")
    False -> do_encode_vlq(value * 2, "")
  }
}

fn do_encode_vlq(v: Int, acc: String) -> String {
  let digit = int.bitwise_and(v, 31)
  let next = int.bitwise_shift_right(v, 5)
  case next == 0 {
    True -> acc <> exact.slice(vlq_chars, digit, 1)
    False -> do_encode_vlq(next, acc <> exact.slice(vlq_chars, digit + 32, 1))
  }
}

/// Adds the source map: each function has a line of its own in the browser code, and
/// the map leads from it to the function in the file; the rest leads to the component.
fn mapped(
  c: CompiledComponent,
  f: lang.File,
  d: Def,
  p: Plan,
) -> CompiledComponent {
  case c.minified_js {
    "" -> c
    code -> {
      let start = lang.line_of(f.source, d.at)
      let lines =
        list.map(exact.split(code, "\n"), fn(line) {
          list.find_map(p.fns, fn(g) {
            let head = "function " <> own(g.0) <> "("
            case
              string.starts_with(line, head)
              || string.starts_with(line, "async " <> head)
            {
              True -> Ok(lang.line_of(f.source, g.3))
              False -> Error(Nil)
            }
          })
          |> result.unwrap(start)
        })
      let #(segments, _) =
        list.fold(lines, #([], 1), fn(acc, line) {
          #(["AA" <> encode_vlq(line - acc.1) <> "A", ..acc.0], line)
        })
      let map =
        JObj([
          #("version", JInt(3)),
          #("file", JStr(short(c.name) <> ".js")),
          #(
            "sources",
            JArr([
              JStr(result.unwrap(list.last(exact.split(f.path, "/")), f.path)),
            ]),
          ),
          #("sourcesContent", JArr([JStr(f.source)])),
          #("names", JArr([])),
          #("mappings", JStr(string.join(list.reverse(segments), ";"))),
        ])
      CompiledComponent(..c, source_map: json.encode(map))
    }
  }
}

// ============================================================================
// 8. Registration
// ============================================================================

/// The server functions that the browser code of these files calls.
pub fn called_functions(files: List(CompiledFile)) -> List(String) {
  list.flat_map(files, fn(f) { f.components })
  |> list.flat_map(fn(c) {
    let code = c.minified_js <> result.unwrap(c.nested_js, "")
    list.append(
      ffi.regex_find_all(code, "__lyn\\.callServer\\(\"([A-Za-z0-9_]+)\""),
      list.filter_map(c.setup, fn(s) {
        case s {
          lang.Let(_, Call(Name("live", _), [_, _, Lit(JStr(f)), ..], _), _) ->
            Ok([f])
          _ -> Error(Nil)
        }
      }),
    )
  })
  |> list.flatten
  |> list.unique
}

fn rpc_spec(sfn: CompiledServerFn) -> rpc.RpcSpec {
  rpc.RpcSpec(
    name: sfn.name,
    params: sfn.params,
    attrs: sfn.attrs,
    source_file: sfn.file,
    handler: fn(args, req) {
      ffi.attempt(fn() {
        ssr.run_function(
          sfn.helpers,
          list.map(sfn.params, fn(p) { p.name }),
          sfn.body,
          with_defaults(sfn.params, args),
        )
      })
      |> result.map_error(fn(m) { #(500, failure(sfn, m, req)) })
    },
  )
}

/// The functions of these files as the Admin Console lists them.
pub fn admin_functions(files: List(CompiledFile)) -> List(admin_item.Function) {
  use f <- list.flat_map(files)
  let entry = fn(server) {
    fn(sfn: CompiledServerFn) {
      admin_item.Function(rpc_spec(sfn), sfn.admin, sfn.doc, sfn.line, server)
    }
  }
  list.append(
    list.map(f.server_fns, entry(True)),
    list.map(f.admin_fns, entry(False)),
  )
}

pub fn register_compiled_file(
  compiled: CompiledFile,
  routes: RouteTable,
) -> RouteTable {
  // (never `admin_fns`: what isn't registered can't be called at /_lyn/rpc)
  list.each(compiled.server_fns, fn(sfn) {
    case rpc.get(sfn.name) {
      Ok(spec) if spec.source_file != sfn.file -> Nil
      _ -> rpc.register(rpc_spec(sfn))
    }
  })
  list.fold(compiled.components, routes, fn(tbl, comp) {
    sent.register(comp.name, shape(comp))
    runtime.component_register(ComponentEntry(
      name: comp.name,
      renderer: fn(props, ctx) { render_compiled_component(comp, props, ctx) },
      minified_js: comp.minified_js,
      source_map: comp.source_map,
      is_interactive: comp.is_interactive,
      source_file: comp.file,
      nested: fn(props, ctx) {
        let #(env, ctx) = bound(comp, props, ctx)
        ssr.render_inside(comp.helpers, comp.setup, comp.view, env, ctx)
        |> placed(comp)
      },
      nested_js: result.unwrap(comp.nested_js, ""),
      parts: list.unique(list.map(comp.uses, fn(u) { u.name })),
      has_state: comp.has_state,
      shows_live: comp.shows_live,
    ))
    let ptypes = list.map(comp.params, fn(p) { #(p.name, p.param_type) })
    list.fold(comp.routes, tbl, fn(t, r) {
      routing.add_page(
        t,
        r,
        comp.name,
        [],
        comp.attrs,
        comp.params,
        ptypes,
        comp.file,
      )
    })
  })
}

/// What went wrong is for the log, and while developing for the developer at this
/// computer.
fn failure(sfn: CompiledServerFn, message: String, req: Request) -> String {
  let message =
    sfn.name <> ": " <> where(sfn.file, sfn.source) <> ": " <> dev.told(message)
  ffi.write_stderr("[lyn] a server function failed: " <> message <> "\n")
  trace.failed(message)
  case dev.is_developer(req) {
    True -> message
    False -> dev.says_nothing
  }
}

/// The file and line of what the server ran last in this file.
fn where(file: String, source: String) -> String {
  file <> ":" <> int.to_string(lang.line_of(source, ssr.place()))
}

fn placed(
  rendered: #(runtime.RenderSignal, runtime.RenderCtx),
  comp: CompiledComponent,
) -> #(runtime.RenderSignal, runtime.RenderCtx) {
  case rendered {
    #(runtime.RenderError(m), ctx) -> #(
      runtime.RenderError(
        where(comp.file, comp.source) <> ", " <> short(comp.name) <> ": " <> m,
      ),
      ctx,
    )
    _ -> rendered
  }
}

fn with_defaults(params: List(ParamSpec), args: List(JVal)) -> List(JVal) {
  case params, args {
    [], _ -> []
    [_, ..ps], [a, ..rest] -> [a, ..with_defaults(ps, rest)]
    [p, ..ps], [] -> [p.default, ..with_defaults(ps, [])]
  }
}

/// The parameters' values: those given, else their defaults.
fn bound(
  comp: CompiledComponent,
  props: List(#(String, JVal)),
  ctx: runtime.RenderCtx,
) -> #(List(#(String, ssr.Val)), runtime.RenderCtx) {
  list.fold(comp.params, #([], ctx), fn(acc, p) {
    let v = case list.key_find(props, p.name) {
      Ok(v) -> v
      Error(_) -> p.default
    }
    case p.name {
      "children" -> #(
        [#("children", ssr.VHtml(json.as_str(v))), ..acc.0],
        acc.1,
      )
      n -> #([#(n, ssr.from_json(v)), ..acc.0], runtime.ctx_prop(acc.1, n, v))
    }
  })
}

pub fn render_compiled_component(
  comp: CompiledComponent,
  props: List(#(String, JVal)),
  ctx0: runtime.RenderCtx,
) -> #(runtime.RenderSignal, runtime.RenderCtx) {
  let #(env, ctx) = bound(comp, props, ctx0)
  ssr.render_component(comp.helpers, comp.setup, comp.view, comp.mode, env, ctx)
  |> only_needed(comp)
  |> placed(comp)
}

fn shape(comp: CompiledComponent) -> sent.Shape {
  sent.Shape(
    params: list.map(comp.params, fn(p) { #(p.name, p.default) }),
    helpers: comp.helpers,
    loose: comp.loose,
    setup: comp.setup,
    view: comp.view,
  )
}

/// The browser gets the values that this page can show, and no others.
fn only_needed(
  rendered: #(runtime.RenderSignal, runtime.RenderCtx),
  comp: CompiledComponent,
) -> #(runtime.RenderSignal, runtime.RenderCtx) {
  case rendered {
    #(runtime.RenderOk(_), ctx) if comp.is_interactive -> {
      let names = sent.needed(shape(comp), comp.mode, ctx.props)
      let props = list.filter(ctx.props, fn(p) { list.contains(names, p.0) })
      #(rendered.0, runtime.RenderCtx(..ctx, props: props))
    }
    _ -> rendered
  }
}
