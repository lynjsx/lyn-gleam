//// The language of `.lyngl` files: what a file says, as data. The server runs it
//// (`lyn/ssr`), the compiler turns it into browser code and checks it (`lyn/compiler`).
////
//// Places in the source are kept as the number of bytes that come after them.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/exact
import lyn/ffi
import lyn/json.{type JVal, JBool, JNull, JStr}

pub type CompileError {
  CompileError(file: String, line: Int, col: Int, message: String)
}

pub type File {
  File(
    path: String,
    source: String,
    /// `module shop/pages`, or "" without one
    module: String,
    imports: List(Import),
    defs: List(Def),
  )
}

pub type Import {
  Import(module: String, names: List(String), alias: String, at: Int)
}

pub type Param {
  Param(name: String, kind: String, default: Result(Expr, Nil))
}

pub type Def {
  Def(
    name: String,
    params: List(Param),
    body: List(Stmt),
    notes: List(#(String, Int)),
    /// The first line of the comment right above it
    doc: String,
    at: Int,
  )
}

pub type Expr {
  Lit(JVal)
  Undefined
  Name(String, Int)
  Member(Expr, String, maybe: Bool, at: Int)
  Index(Expr, Expr, Int)
  Call(Expr, List(Expr), Int)
  New(Expr, List(Expr), Int)
  Fun(List(String), Body, Int)
  Unary(String, Expr)
  Binary(String, Expr, Expr)
  Cond(Expr, Expr, Expr)
  CaseOf(Expr, List(Branch))
  ListOf(List(Expr))
  Spread(Expr)
  /// Pairs; a spread has the key "..."
  Record(List(#(String, Expr)))
  Assign(String, Expr, Expr, Int)
  Step(String, prefix: Bool, target: Expr, at: Int)
  Markup(Node)
}

pub type Branch {
  Branch(patterns: List(Pattern), guard: Result(Expr, Nil), value: Expr)
}

pub type Pattern {
  IsLit(JVal)
  IsAny
  IsName(String)
}

pub type Body {
  Gives(Expr)
  Does(List(Stmt))
}

pub type Stmt {
  Let(String, Expr, Int)
  Do(Expr, Int)
  If(Expr, List(Stmt), List(Stmt), Int)
  Return(Result(Expr, Nil), Int)
  ForOf(String, Expr, List(Stmt), Int)
  For(List(Stmt), Expr, Expr, List(Stmt), Int)
  While(Expr, List(Stmt), Int)
  Try(List(Stmt), String, List(Stmt), List(Stmt), Int)
  Throw(Expr, Int)
  Fn(String, List(String), List(Stmt), Int)
  /// `Page.title_reactive { … }` and `Page.head_reactive { … }`
  Head(String, Expr, Int)
  Break
  Continue
}

pub type Node {
  Text(String)
  Hole(Expr, Int)
  Fragment(List(Node))
  Element(tag: String, attrs: List(Attr), children: List(Node), at: Int)
  /// A component's tag, with the component's full name
  Part(name: String, attrs: List(Attr), children: List(Node), at: Int)
}

pub type Attr {
  Attr(name: String, value: AttrValue, at: Int)
}

pub type AttrValue {
  Flag
  Plain(String)
  Value(Expr)
}

// --- Scanning (src/lyn_lang_ffi.erl) ---

@external(erlang, "lyn_lang_ffi", "skip")
fn skip(src: String) -> #(Bool, String)

@external(erlang, "lyn_lang_ffi", "name")
fn take_name(src: String) -> #(String, String)

@external(erlang, "lyn_lang_ffi", "word")
fn take_word(src: String) -> #(String, String)

@external(erlang, "lyn_lang_ffi", "number")
fn take_number(src: String) -> Result(#(JVal, String), Nil)

@external(erlang, "lyn_lang_ffi", "text")
fn take_text(src: String) -> #(String, String)

@external(erlang, "lyn_lang_ffi", "until")
fn take_until(src: String, mark: String) -> Result(#(String, String), Nil)

@external(erlang, "lyn_lang_ffi", "quoted")
fn take_quoted(src: String, quote: String) -> Result(#(String, String), Nil)

@external(erlang, "lyn_lang_ffi", "arrow")
fn take_arrow(src: String) -> Result(#(List(String), String), Nil)

@external(erlang, "lyn_lang_ffi", "type_text")
fn take_type(src: String) -> Result(#(String, String), Nil)

/// The line of a place in the source.
@external(erlang, "lyn_lang_ffi", "line_of")
pub fn line_of(source: String, at: Int) -> Int

/// Where a statement stands, or 0 when that isn't kept.
pub fn stmt_at(s: Stmt) -> Int {
  case s {
    If(_, _, _, at)
    | ForOf(_, _, _, at)
    | While(_, _, at)
    | For(_, _, _, _, at)
    | Let(_, _, at)
    | Do(_, at)
    | Return(_, at)
    | Throw(_, at)
    | Fn(_, _, _, at)
    | Head(_, _, at)
    | Try(_, _, _, _, at) -> at
    Break | Continue -> 0
  }
}

/// A number as JavaScript writes it.
@external(erlang, "lyn_lang_ffi", "js_number")
pub fn js_number(n: Float) -> String

@external(erlang, "lyn_lang_ffi", "fixed")
pub fn fixed(n: Float, decimals: Int) -> String

// --- Parsing ---

type Problem {
  Problem(at: Int, message: String)
}

type Parsed(a) =
  Result(#(a, String), Problem)

/// How a component's tag reads in full, in this file
type Names =
  fn(String) -> String

fn at(rest: String) -> Int {
  bit_array.byte_size(bit_array.from_string(rest))
}

fn fail(rest: String, message: String) -> Result(a, Problem) {
  Error(Problem(at(rest), message))
}

fn ws(src: String) -> String {
  skip(src).1
}

/// What comes next, for a message.
fn seen(rest: String) -> String {
  case ws(rest) {
    "" -> "the end of the file"
    r ->
      case take_name(r) {
        #("", _) -> "`" <> exact.slice(r, 0, 1) <> "`"
        #(n, _) -> "`" <> n <> "`"
      }
  }
}

fn expect(src: String, mark: String, what: String) -> Result(String, Problem) {
  let src = ws(src)
  case string.starts_with(src, mark) {
    True -> Ok(exact.drop_start(src, exact.length(mark)))
    False -> fail(src, "Expected " <> what <> ", found " <> seen(src))
  }
}

pub fn parse_file(source: String, path: String) -> Result(File, CompileError) {
  case top(source, File(path, source, "", [], []), [], "") {
    Ok(f) -> Ok(File(..f, defs: list.reverse(f.defs)))
    Error(Problem(at, message)) -> Error(error_at(source, path, at, message))
  }
}

pub fn error_at(
  source: String,
  path: String,
  at: Int,
  message: String,
) -> CompileError {
  CompileError(path, line_of(source, at), 1, message)
}

fn drop_slashes(s: String) -> String {
  case s {
    "/" <> rest -> drop_slashes(rest)
    _ -> s
  }
}

/// `doc` is the first line of the comment that ends right above `src`.
fn top(
  src: String,
  file: File,
  notes: List(#(String, Int)),
  doc: String,
) -> Result(File, Problem) {
  let next = string.trim_start(src)
  let doc = case doc != "" && has_blank_line(src, next) {
    True -> ""
    False -> doc
  }
  let src = next
  case src {
    "" ->
      case notes {
        [] -> Ok(file)
        [#(_, at), ..] ->
          Error(Problem(at, "This annotation belongs to nothing"))
      }
    "//" <> rest -> {
      let #(line, after) = case exact.split_once(rest, "\n") {
        Ok(pair) -> pair
        Error(_) -> #(rest, "")
      }
      let text = string.trim(drop_slashes(exact.replace(line, "\r", "")))
      case string.starts_with(text, "@") {
        True -> {
          let #(text, after) = whole_note(text, after)
          top(after, file, [#(text, at(src)), ..notes], doc)
        }
        False if doc == "" -> top(after, file, notes, text)
        False -> top(after, file, notes, doc)
      }
    }
    "/*" <> inside -> {
      let comment = result.unwrap(exact.split_once(inside, "*/"), #(inside, ""))
      case ffi.regex_find_all(comment.0, "(?m)^[\\s*]*(@[A-Z][A-Za-z]*)") {
        // ignoring it would leave a page open that looks guarded
        [[name, ..], ..] ->
          fail(src, "Write annotations in a line of their own: /// " <> name)
        _ -> top(ws(src), file, notes, doc)
      }
    }
    _ -> {
      let #(word, rest) = take_name(src)
      case word {
        "module" -> {
          use #(name, rest) <- result.try(path_name(rest))
          case file.module, file.defs {
            "", [] -> top(rest, File(..file, module: name), notes, "")
            _, _ -> fail(src, "`module` comes once, at the top of the file")
          }
        }
        "import" -> {
          use #(imp, rest) <- result.try(import_line(rest))
          top(rest, File(..file, imports: [imp, ..file.imports]), notes, "")
        }
        "pub" -> {
          let #(next, after) = take_name(ws(rest))
          case next {
            "fn" -> def(src, after, file, notes, doc)
            _ -> fail(src, "Expected `pub fn`")
          }
        }
        "fn" -> def(src, rest, file, notes, doc)
        _ ->
          fail(
            src,
            "Expected `module`, `import` or `pub fn`, found " <> seen(src),
          )
      }
    }
  }
}

/// Whether a line without anything stands between a comment and what follows it.
fn has_blank_line(src: String, next: String) -> Bool {
  exact.contains(exact.drop_end(src, exact.length(next)), "\n")
}

/// An annotation goes on in the comment lines below it while a parenthesis is open.
fn whole_note(text: String, after: String) -> #(String, String) {
  case is_open(text), ffi.regex_find_all(after, "\\A[ \\t]*//+([^\\n]*)\\n?") {
    True, [[line, ..], ..] -> {
      let rest = case exact.split_once(after, "\n") {
        Ok(#(_, rest)) -> rest
        Error(_) -> ""
      }
      whole_note(text <> " " <> string.trim(line), rest)
    }
    _, _ -> #(text, after)
  }
}

/// Whether more parentheses open in it than close, not counting those in texts.
fn is_open(note: String) -> Bool {
  let bare = ffi.regex_replace_all(note, "\"(?:[^\"\\\\]|\\\\.)*\"?", "")
  let count = fn(mark) { list.length(exact.split(bare, mark)) }
  count("(") > count(")")
}

/// What an annotation has between its parentheses: values, and after them values with
/// a name (`"Users", type: "table", order: 2`). Only constants.
pub fn arguments(
  text: String,
) -> Result(#(List(JVal), List(#(String, JVal))), String) {
  argument(ws(text), [], [])
}

fn argument(
  src: String,
  values: List(JVal),
  named: List(#(String, JVal)),
) -> Result(#(List(JVal), List(#(String, JVal))), String) {
  let #(name, rest) = take_name(src)
  let after_name = ws(rest)
  let is_named = name != "" && string.starts_with(after_name, ":")
  let next = fn(from, use_it) {
    use #(value, rest) <- result.try(
      expr(from, fn(n) { n }) |> result.map_error(fn(p: Problem) { p.message }),
    )
    use value <- result.try(constant(value))
    let rest = ws(rest)
    case rest {
      "" | "," <> _ -> {
        use #(values, named) <- result.try(use_it(value))
        argument(ws(exact.drop_start(rest, 1)), values, named)
      }
      _ -> Error("expected `,`, found " <> seen(rest))
    }
  }
  case src, is_named {
    "", _ -> Ok(#(list.reverse(values), list.reverse(named)))
    _, True ->
      next(exact.drop_start(after_name, 1), fn(v) {
        case list.key_find(named, name) {
          Ok(_) -> Error("`" <> name <> "` is there twice")
          Error(_) -> Ok(#(values, [#(name, v), ..named]))
        }
      })
    _, False ->
      next(src, fn(v) {
        case named {
          [] -> Ok(#([v, ..values], named))
          _ -> Error("a value without a name comes first")
        }
      })
  }
}

fn constant(e: Expr) -> Result(JVal, String) {
  case e {
    Lit(v) -> Ok(v)
    Unary("-", Lit(json.JInt(n))) -> Ok(json.JInt(0 - n))
    Unary("-", Lit(json.JFloat(n))) -> Ok(json.JFloat(0.0 -. n))
    ListOf(items) -> list.try_map(items, constant) |> result.map(json.JArr)
    Record(pairs) ->
      list.try_map(pairs, fn(p) {
        use v <- result.try(constant(p.1))
        case p.0 {
          "..." -> Error("only constants can stand here, not `..`")
          _ -> Ok(#(p.0, v))
        }
      })
      |> result.map(json.JObj)
    Name(n, _) ->
      Error(
        "only constants can stand here, not `"
        <> n
        <> "`: write texts in quotes",
      )
    _ ->
      Error(
        "only constants can stand here: texts, numbers, True, False, lists and records",
      )
  }
}

fn path_name(src: String) -> Parsed(String) {
  let #(nl, src) = skip(src)
  let #(first, rest) = take_name(src)
  case nl || first == "" {
    True -> fail(src, "Expected a name such as `shop/pages`")
    False -> Ok(path_more(rest, first))
  }
}

fn path_more(src: String, acc: String) -> #(String, String) {
  case src {
    "/" <> rest ->
      case take_name(rest) {
        #("", _) -> #(acc, src)
        #(n, after) -> path_more(after, acc <> "/" <> n)
      }
    _ -> #(acc, src)
  }
}

/// The names between the braces of an import: over one line or several, with
/// comments between them.
fn import_names(
  src: String,
  name: String,
  names: List(String),
) -> Result(#(List(String), String), Nil) {
  let done = fn() {
    case name {
      "" -> names
      _ -> [name, ..names]
    }
  }
  case ws(src) {
    "" -> Error(Nil)
    "}" <> rest -> Ok(#(list.reverse(done()), rest))
    "," <> rest -> import_names(rest, "", done())
    more -> {
      let #(word, rest) = case take_name(more) {
        #("", _) -> #(exact.slice(more, 0, 1), exact.drop_start(more, 1))
        found -> found
      }
      import_names(rest, string.trim(name <> " " <> word), names)
    }
  }
}

fn import_line(src: String) -> Parsed(Import) {
  let place = at(src)
  use #(module, rest) <- result.try(path_name(src))
  let last = result.unwrap(list.last(exact.split(module, "/")), module)
  use #(names, rest) <- result.try(case rest {
    ".{" <> inner ->
      import_names(inner, "", [])
      |> result.replace_error(Problem(at(rest), "This `{` is never closed"))
    _ -> Ok(#([], rest))
  })
  let #(nl, next) = skip(rest)
  case nl, take_name(next) {
    False, #("as", after) ->
      case take_name(ws(after)) {
        #("", _) -> fail(after, "Expected a name after `as`")
        #(alias, after) -> Ok(#(Import(module, names, alias, place), after))
      }
    _, _ -> Ok(#(Import(module, names, last, place), rest))
  }
}

fn resolver(file: File) -> Names {
  fn(tag) {
    case exact.split_once(tag, ".") {
      Ok(#(alias, name)) ->
        case list.find(file.imports, fn(i) { i.alias == alias }) {
          Ok(i) -> i.module <> "." <> name
          Error(_) -> tag
        }
      Error(_) ->
        case list.find(file.imports, fn(i) { list.contains(i.names, tag) }) {
          Ok(i) -> i.module <> "." <> tag
          Error(_) -> full_name(file.module, tag)
        }
    }
  }
}

pub fn full_name(module: String, name: String) -> String {
  case module {
    "" -> name
    _ -> module <> "." <> name
  }
}

fn def(
  start: String,
  src: String,
  file: File,
  notes: List(#(String, Int)),
  doc: String,
) -> Result(File, Problem) {
  let names = resolver(file)
  let #(name, rest) = take_name(ws(src))
  case name {
    "" -> fail(src, "Expected the function's name")
    _ -> {
      use rest <- result.try(expect(rest, "(", "`(`"))
      use #(params, rest) <- result.try(params(rest, names, []))
      let rest = ws(rest)
      use rest <- result.try(case rest {
        "->" <> after ->
          take_type(ws(after))
          |> result.map(fn(p) { p.1 })
          |> result.replace_error(Problem(at(after), "Expected a type"))
        _ -> Ok(rest)
      })
      use rest <- result.try(expect(rest, "{", "`{`"))
      use #(body, rest) <- result.try(block(rest, names, []))
      use _ <- result.try(no_notes_inside(start, rest))
      top(
        rest,
        File(..file, defs: [
          Def(name, params, body, list.reverse(notes), doc, at(start)),
          ..file.defs
        ]),
        [],
        "",
      )
    }
  }
}

/// An annotation between the braces, or behind them, would guard nothing.
fn no_notes_inside(start: String, rest: String) -> Result(Nil, Problem) {
  let inside = exact.drop_end(start, exact.length(rest))
  let after = result.unwrap(exact.split_once(rest, "\n"), #(rest, "")).0
  case
    ffi.regex_find_all(
      inside <> after,
      "//+[ \\t]*@(Route|Server|Admin|Auth|Can|Permission|Middleware|RateLimit|Service)\\b",
    )
  {
    [[name, ..], ..] ->
      fail(
        start,
        "Write @"
          <> name
          <> " in a line of its own above the function: /// @"
          <> name,
      )
    _ -> Ok(Nil)
  }
}

fn params(src: String, names: Names, acc: List(Param)) -> Parsed(List(Param)) {
  let src = ws(src)
  case src {
    ")" <> rest -> Ok(#(list.reverse(acc), rest))
    "," <> rest -> params(rest, names, acc)
    _ -> {
      let #(name, rest) = take_name(src)
      case name {
        "" -> fail(src, "Expected a parameter's name, found " <> seen(src))
        _ -> {
          let rest = ws(rest)
          use #(kind, rest) <- result.try(case rest {
            ":" <> after ->
              take_type(ws(after))
              |> result.replace_error(Problem(at(after), "Expected a type"))
            _ -> Ok(#("any", rest))
          })
          let rest = ws(rest)
          case rest {
            "=" <> after -> {
              use #(value, rest) <- result.try(expr(after, names))
              params(rest, names, [
                Param(name, string.lowercase(kind), Ok(value)),
                ..acc
              ])
            }
            _ ->
              params(rest, names, [
                Param(name, string.lowercase(kind), Error(Nil)),
                ..acc
              ])
          }
        }
      }
    }
  }
}

/// The statements up to the `}` that ends them.
fn block(src: String, names: Names, acc: List(Stmt)) -> Parsed(List(Stmt)) {
  let src = ws(src)
  case src {
    "}" <> rest -> Ok(#(list.reverse(acc), rest))
    ";" <> rest -> block(rest, names, acc)
    "" -> fail(src, "A `}` is missing at the end")
    _ -> {
      use #(s, rest) <- result.try(stmt(src, names))
      block(rest, names, [s, ..acc])
    }
  }
}

fn body_of(src: String, names: Names) -> Parsed(List(Stmt)) {
  let src = ws(src)
  case src {
    "{" <> rest -> block(rest, names, [])
    ";" <> rest -> Ok(#([], rest))
    _ -> {
      use #(s, rest) <- result.try(stmt(src, names))
      Ok(#([s], rest))
    }
  }
}

fn stmt(src: String, names: Names) -> Parsed(Stmt) {
  let place = at(src)
  let #(word, rest) = take_name(src)
  case word {
    "let" | "const" | "var" -> {
      let rest = ws(rest)
      case take_name(rest) {
        #("", _) ->
          fail(
            rest,
            "Expected a name after `" <> word <> "`, found " <> seen(rest),
          )
        #(name, after) -> {
          let after = ws(after)
          use after <- result.try(case after {
            ":" <> t ->
              take_type(ws(t))
              |> result.map(fn(p) { ws(p.1) })
              |> result.replace_error(Problem(at(t), "Expected a type"))
            _ -> Ok(after)
          })
          case after {
            "==" <> _ -> fail(after, "Expected `=`")
            "=" <> value -> {
              use #(e, rest) <- result.try(expr(value, names))
              Ok(#(Let(name, e, place), rest))
            }
            _ if word == "let" -> Ok(#(Let(name, Undefined, place), after))
            _ -> fail(after, "`" <> name <> "` needs a value")
          }
        }
      }
    }
    "if" -> {
      use #(test_, rest) <- result.try(expr(rest, names))
      use #(yes, rest) <- result.try(body_of(rest, names))
      let next = case ws(rest) {
        ";" <> r -> ws(r)
        r -> r
      }
      case take_name(next) {
        #("else", after) -> {
          use #(no, rest) <- result.try(body_of(after, names))
          Ok(#(If(test_, yes, no, place), rest))
        }
        _ -> Ok(#(If(test_, yes, [], place), rest))
      }
    }
    "return" -> {
      let #(_, next) = skip(rest)
      case next {
        "}" <> _ | ";" <> _ | "" -> Ok(#(Return(Error(Nil), place), next))
        _ -> {
          use #(e, rest) <- result.try(expr(next, names))
          Ok(#(Return(Ok(e), place), rest))
        }
      }
    }
    "for" -> for_stmt(rest, names, place)
    "while" -> {
      use #(test_, rest) <- result.try(expr(rest, names))
      use #(body, rest) <- result.try(body_of(rest, names))
      Ok(#(While(test_, body, place), rest))
    }
    "try" -> {
      use rest <- result.try(expect(rest, "{", "`{`"))
      use #(body, rest) <- result.try(block(rest, names, []))
      let #(word, after) = take_name(ws(rest))
      use #(#(name, caught), rest) <- result.try(case word {
        "catch" -> {
          let after = ws(after)
          use #(name, after) <- result.try(case after {
            "(" <> inner -> {
              let #(name, r) = take_name(ws(inner))
              use r <- result.try(expect(r, ")", "`)`"))
              Ok(#(name, r))
            }
            _ -> Ok(#("", after))
          })
          use after <- result.try(expect(after, "{", "`{`"))
          use #(caught, rest) <- result.try(block(after, names, []))
          Ok(#(#(name, caught), rest))
        }
        "finally" -> Ok(#(#("", []), rest))
        _ -> fail(rest, "`try` needs a `catch`")
      })
      case take_name(ws(rest)) {
        #("finally", after) -> {
          use after <- result.try(expect(after, "{", "`{`"))
          use #(last, rest) <- result.try(block(after, names, []))
          Ok(#(Try(body, name, caught, last, place), rest))
        }
        _ -> Ok(#(Try(body, name, caught, [], place), rest))
      }
    }
    "throw" -> {
      use #(e, rest) <- result.try(expr(rest, names))
      Ok(#(Throw(e, place), rest))
    }
    "break" -> Ok(#(Break, rest))
    "continue" -> Ok(#(Continue, rest))
    "fn" ->
      case take_name(ws(rest)) {
        #("", _) -> {
          use #(e, rest) <- result.try(expr(src, names))
          Ok(#(Do(e, place), rest))
        }
        #(name, after) -> {
          use after <- result.try(expect(after, "(", "`(`"))
          use #(ps, after) <- result.try(params(after, names, []))
          use after <- result.try(expect(after, "{", "`{`"))
          use #(body, rest) <- result.try(block(after, names, []))
          Ok(#(Fn(name, list.map(ps, fn(p) { p.name }), body, place), rest))
        }
      }
    "function" | "class" | "switch" | "do" | "with" ->
      fail(src, "`" <> word <> "` isn't part of the language")
    "Page" ->
      case rest {
        ".title_reactive" <> after -> head_stmt("title", after, names, place)
        ".head_reactive" <> after -> head_stmt("head", after, names, place)
        _ -> do_stmt(src, names, place)
      }
    _ ->
      case src {
        "{" <> rest -> {
          use #(body, rest) <- result.try(block(rest, names, []))
          Ok(#(If(Lit(JBool(True)), body, [], place), rest))
        }
        _ -> do_stmt(src, names, place)
      }
  }
}

fn do_stmt(src: String, names: Names, place: Int) -> Parsed(Stmt) {
  use #(e, rest) <- result.try(expr(src, names))
  let #(nl, next) = skip(rest)
  case nl, next {
    True, _ | _, "" | _, ";" <> _ | _, "}" <> _ -> Ok(#(Do(e, place), rest))
    _, _ -> fail(next, "Unexpected " <> seen(next))
  }
}

fn head_stmt(
  kind: String,
  src: String,
  names: Names,
  place: Int,
) -> Parsed(Stmt) {
  use rest <- result.try(expect(src, "{", "`{`"))
  use #(e, rest) <- result.try(expr(rest, names))
  use rest <- result.try(expect(rest, "}", "`}`"))
  Ok(#(Head(kind, e, place), rest))
}

fn for_stmt(src: String, names: Names, place: Int) -> Parsed(Stmt) {
  use rest <- result.try(expect(src, "(", "`(`"))
  let start = ws(rest)
  let #(word, after) = take_name(start)
  let #(name, more) = take_name(ws(after))
  let #(of, list_src) = take_name(ws(more))
  case word, name, of {
    "const", n, "of" | "let", n, "of" | "var", n, "of" if n != "" -> {
      use #(items, rest) <- result.try(expr(list_src, names))
      use rest <- result.try(expect(rest, ")", "`)`"))
      use #(body, rest) <- result.try(body_of(rest, names))
      Ok(#(ForOf(n, items, body, place), rest))
    }
    _, _, "in" -> fail(start, "Loop over `Object.keys(…)` with `of`")
    _, _, _ -> {
      use #(first, rest) <- result.try(stmt(start, names))
      use rest <- result.try(expect(rest, ";", "`;`"))
      use #(test_, rest) <- result.try(expr(rest, names))
      use rest <- result.try(expect(rest, ";", "`;`"))
      use #(step, rest) <- result.try(expr(rest, names))
      use rest <- result.try(expect(rest, ")", "`)`"))
      use #(body, rest) <- result.try(body_of(rest, names))
      Ok(#(For([first], test_, step, body, place), rest))
    }
  }
}

// --- Expressions ---

fn expr(src: String, names: Names) -> Parsed(Expr) {
  use #(left, rest) <- result.try(conditional(src, names))
  let next = ws(rest)
  let op = case next {
    "===" <> _ | "==" <> _ | "=>" <> _ -> ""
    "=" <> _ -> "="
    "+=" <> _ -> "+="
    "-=" <> _ -> "-="
    "*=" <> _ -> "*="
    "/=" <> _ -> "/="
    "||=" <> _ -> "||="
    "&&=" <> _ -> "&&="
    "??=" <> _ -> "??="
    _ -> ""
  }
  case op, left {
    "", _ -> Ok(#(left, rest))
    _, Name(_, _) | _, Member(_, _, _, _) | _, Index(_, _, _) -> {
      use #(value, after) <- result.try(expr(
        exact.drop_start(next, exact.length(op)),
        names,
      ))
      Ok(#(Assign(op, left, value, at(src)), after))
    }
    _, _ -> fail(next, "Only a variable or a property can be given a value")
  }
}

fn conditional(src: String, names: Names) -> Parsed(Expr) {
  use #(test_, rest) <- result.try(binary(src, names, 0))
  case ws(rest) {
    "??" <> _ | "?." <> _ -> Ok(#(test_, rest))
    "?" <> after -> {
      use #(yes, rest) <- result.try(expr(after, names))
      use rest <- result.try(expect(rest, ":", "`:`"))
      use #(no, rest) <- result.try(expr(rest, names))
      Ok(#(Cond(test_, yes, no), rest))
    }
    _ -> Ok(#(test_, rest))
  }
}

/// An operator, how tightly it binds, and what follows it.
fn operator(src: String) -> Result(#(String, Int, String), Nil) {
  case src {
    "->" <> _
    | "||=" <> _
    | "&&=" <> _
    | "??=" <> _
    | "+=" <> _
    | "-=" <> _
    | "*=" <> _
    | "/=" <> _
    | "=>" <> _
    | "/>" <> _
    | "</" <> _ -> Error(Nil)
    "||" <> r -> Ok(#("||", 1, r))
    "??" <> r -> Ok(#("??", 1, r))
    "&&" <> r -> Ok(#("&&", 2, r))
    "===" <> r -> Ok(#("===", 3, r))
    "!==" <> r -> Ok(#("!==", 3, r))
    "==" <> r -> Ok(#("==", 3, r))
    "!=" <> r -> Ok(#("!=", 3, r))
    "|>" <> r -> Ok(#("|>", 5, r))
    "<>" <> r -> Ok(#("<>", 6, r))
    "<=" <> r -> Ok(#("<=", 4, r))
    ">=" <> r -> Ok(#(">=", 4, r))
    "<" <> r -> Ok(#("<", 4, r))
    ">" <> r -> Ok(#(">", 4, r))
    "++" <> _ | "--" <> _ -> Error(Nil)
    "+" <> r -> Ok(#("+", 7, r))
    "-" <> r -> Ok(#("-", 7, r))
    "*" <> r -> Ok(#("*", 8, r))
    "/" <> r -> Ok(#("/", 8, r))
    "%" <> r -> Ok(#("%", 8, r))
    _ -> Error(Nil)
  }
}

fn binary(src: String, names: Names, floor: Int) -> Parsed(Expr) {
  use #(left, rest) <- result.try(unary(src, names))
  binary_more(left, rest, names, floor)
}

fn binary_more(
  left: Expr,
  rest: String,
  names: Names,
  floor: Int,
) -> Parsed(Expr) {
  case operator(ws(rest)) {
    Ok(#(op, level, after)) if level > floor -> {
      use #(right, rest) <- result.try(binary(after, names, level))
      case op, right {
        "|>", Call(f, args, p) ->
          binary_more(Call(f, [left, ..args], p), rest, names, floor)
        "|>", Name(_, p) ->
          binary_more(Call(right, [left], p), rest, names, floor)
        "|>", _ -> fail(after, "`|>` is followed by a function")
        _, _ -> binary_more(Binary(op, left, right), rest, names, floor)
      }
    }
    _ -> Ok(#(left, rest))
  }
}

fn unary(src: String, names: Names) -> Parsed(Expr) {
  let src = ws(src)
  let place = at(src)
  let on = fn(op, rest) {
    use #(e, rest) <- result.try(unary(rest, names))
    Ok(#(Unary(op, e), rest))
  }
  case src {
    "!" <> rest -> on("!", rest)
    "++" <> rest | "--" <> rest -> {
      use #(e, after) <- result.try(unary(rest, names))
      Ok(#(Step(exact.slice(src, 0, 2), True, e, place), after))
    }
    "-" <> rest -> on("-", rest)
    "+" <> rest -> on("+", rest)
    _ ->
      case take_name(src) {
        #("typeof", rest) -> on("typeof", rest)
        #("await", _) ->
          fail(src, "`await` isn't needed: server functions are waited for")
        #("async", _) ->
          fail(src, "`async` isn't needed: server functions are waited for")
        #("new", rest) -> {
          use #(made, rest) <- result.try(primary(ws(rest), names))
          use #(made, rest) <- result.try(members_only(made, rest))
          case rest {
            "(" <> inner -> {
              use #(args, rest) <- result.try(items(inner, names, ")", []))
              postfix(New(made, args, place), rest, names)
            }
            _ -> postfix(New(made, [], place), rest, names)
          }
        }
        _ -> {
          use #(e, rest) <- result.try(primary(src, names))
          postfix(e, rest, names)
        }
      }
  }
}

fn members_only(e: Expr, src: String) -> Parsed(Expr) {
  case src {
    "." <> rest ->
      case take_name(rest) {
        #("", _) -> fail(rest, "Expected a name after `.`")
        #(n, after) -> members_only(Member(e, n, False, at(src)), after)
      }
    _ -> Ok(#(e, src))
  }
}

fn postfix(e: Expr, src: String, names: Names) -> Parsed(Expr) {
  let #(nl, next) = skip(src)
  let place = at(next)
  let member = fn(rest, maybe) {
    case take_name(rest) {
      #("", _) -> fail(rest, "Expected a name after `.`")
      #(n, after) -> postfix(Member(e, n, maybe, place), after, names)
    }
  }
  case next {
    "?." <> rest -> member(rest, True)
    "." <> rest -> member(rest, False)
    "(" <> rest if !nl -> {
      use #(args, rest) <- result.try(items(rest, names, ")", []))
      postfix(Call(e, args, place), rest, names)
    }
    "[" <> rest if !nl -> {
      use #(i, rest) <- result.try(expr(rest, names))
      use rest <- result.try(expect(rest, "]", "`]`"))
      postfix(Index(e, i, place), rest, names)
    }
    "++" <> rest if !nl -> Ok(#(Step("++", False, e, place), rest))
    "--" <> rest if !nl -> Ok(#(Step("--", False, e, place), rest))
    _ -> Ok(#(e, src))
  }
}

fn items(
  src: String,
  names: Names,
  end: String,
  acc: List(Expr),
) -> Parsed(List(Expr)) {
  let src = ws(src)
  case string.starts_with(src, end), src {
    True, _ -> Ok(#(list.reverse(acc), exact.drop_start(src, 1)))
    _, "..." <> rest | _, ".." <> rest -> {
      use #(e, rest) <- result.try(expr(rest, names))
      items_more(rest, names, end, [Spread(e), ..acc])
    }
    _, _ -> {
      use #(e, rest) <- result.try(expr(src, names))
      items_more(rest, names, end, [e, ..acc])
    }
  }
}

fn items_more(
  src: String,
  names: Names,
  end: String,
  acc: List(Expr),
) -> Parsed(List(Expr)) {
  let src = ws(src)
  case src {
    "," <> rest -> items(rest, names, end, acc)
    _ ->
      case string.starts_with(src, end) {
        True -> items(src, names, end, acc)
        False ->
          fail(src, "Expected `,` or `" <> end <> "`, found " <> seen(src))
      }
  }
}

fn primary(src: String, names: Names) -> Parsed(Expr) {
  let place = at(src)
  case take_arrow(src) {
    Ok(#(ps, rest)) -> {
      let next = ws(rest)
      case next {
        "{" <> inner -> {
          use #(body, rest) <- result.try(block(inner, names, []))
          Ok(#(Fun(ps, Does(body), place), rest))
        }
        _ -> {
          use #(e, rest) <- result.try(expr(next, names))
          Ok(#(Fun(ps, Gives(e), place), rest))
        }
      }
    }
    Error(_) ->
      case src {
        "" -> fail(src, "The file ends in the middle of an expression")
        "(" <> rest -> {
          use #(e, rest) <- result.try(expr(rest, names))
          use rest <- result.try(expect(rest, ")", "`)`"))
          Ok(#(e, rest))
        }
        "[" <> rest -> {
          use #(xs, rest) <- result.try(items(rest, names, "]", []))
          Ok(#(ListOf(xs), rest))
        }
        "{" <> rest -> {
          use #(pairs, rest) <- result.try(record(rest, names, []))
          Ok(#(Record(pairs), rest))
        }
        "\"" <> rest -> string_lit(src, rest, "\"")
        "'" <> rest -> string_lit(src, rest, "'")
        "`" <> _ -> fail(src, "Join text with `+` or `<>`")
        "<" <> _ -> {
          use #(n, rest) <- result.try(element(src, names))
          Ok(#(Markup(n), rest))
        }
        _ ->
          case take_number(src) {
            Ok(#(n, rest)) -> Ok(#(Lit(n), rest))
            Error(_) -> named(src, names, place)
          }
      }
  }
}

fn string_lit(src: String, rest: String, quote: String) -> Parsed(Expr) {
  case take_quoted(rest, quote) {
    Ok(#(s, rest)) -> Ok(#(Lit(JStr(s)), rest))
    Error(_) -> fail(src, "This text isn't closed")
  }
}

fn named(src: String, names: Names, place: Int) -> Parsed(Expr) {
  let #(name, rest) = take_name(src)
  case name {
    "" -> fail(src, "Expected a value, found " <> seen(src))
    "true" | "True" -> Ok(#(Lit(JBool(True)), rest))
    "false" | "False" -> Ok(#(Lit(JBool(False)), rest))
    "null" | "Nil" -> Ok(#(Lit(JNull), rest))
    "undefined" -> Ok(#(Undefined, rest))
    "case" -> {
      use #(subject, rest) <- result.try(expr(rest, names))
      use rest <- result.try(expect(rest, "{", "`{`"))
      use #(branches, rest) <- result.try(branches(rest, names, []))
      case branches {
        [] -> fail(src, "`case` needs a branch")
        _ -> Ok(#(CaseOf(subject, branches), rest))
      }
    }
    "fn" -> {
      use rest <- result.try(expect(rest, "(", "`(`"))
      use #(ps, rest) <- result.try(params(rest, names, []))
      use rest <- result.try(expect(rest, "{", "`{`"))
      use #(body, rest) <- result.try(block(rest, names, []))
      let ps = list.map(ps, fn(p) { p.name })
      Ok(#(Fun(ps, Does(last_is_value(body)), place), rest))
    }
    "function"
    | "let"
    | "const"
    | "var"
    | "if"
    | "else"
    | "return"
    | "for"
    | "while"
    | "class"
    | "switch"
    | "try"
    | "catch"
    | "throw"
    | "delete"
    | "this"
    | "super"
    | "yield"
    | "void"
    | "in"
    | "of"
    | "instanceof" -> fail(src, "`" <> name <> "` can't be used here")
    _ -> Ok(#(Name(name, place), rest))
  }
}

/// A function's last expression is its value, as in Gleam.
pub fn last_is_value(body: List(Stmt)) -> List(Stmt) {
  case list.reverse(body) {
    [Do(e, p), ..before] -> list.reverse([Return(Ok(e), p), ..before])
    _ -> body
  }
}

fn branches(
  src: String,
  names: Names,
  acc: List(Branch),
) -> Parsed(List(Branch)) {
  let src = ws(src)
  case src {
    "}" <> rest -> Ok(#(list.reverse(acc), rest))
    _ -> {
      use #(ps, rest) <- result.try(patterns(src, []))
      let #(word, after) = take_name(ws(rest))
      use #(guard, rest) <- result.try(case word {
        "if" -> {
          use #(g, rest) <- result.try(binary(after, names, 0))
          Ok(#(Ok(g), rest))
        }
        _ -> Ok(#(Error(Nil), rest))
      })
      use rest <- result.try(expect(rest, "->", "`->`"))
      let rest = ws(rest)
      use #(value, rest) <- result.try(case rest {
        "{" <> inner -> {
          use #(e, rest) <- result.try(expr(inner, names))
          use rest <- result.try(expect(rest, "}", "`}`"))
          Ok(#(e, rest))
        }
        _ -> expr(rest, names)
      })
      branches(rest, names, [Branch(ps, guard, value), ..acc])
    }
  }
}

fn patterns(src: String, acc: List(Pattern)) -> Parsed(List(Pattern)) {
  let src = ws(src)
  use #(p, rest) <- result.try(case src {
    "\"" <> r ->
      case take_quoted(r, "\"") {
        Ok(#(s, rest)) -> Ok(#(IsLit(JStr(s)), rest))
        Error(_) -> fail(src, "This text isn't closed")
      }
    "-" <> r ->
      case take_number(r) {
        Ok(#(json.JInt(n), rest)) -> Ok(#(IsLit(json.JInt(-n)), rest))
        Ok(#(json.JFloat(n), rest)) -> Ok(#(IsLit(json.JFloat(0.0 -. n)), rest))
        _ -> fail(src, "Expected a number")
      }
    _ ->
      case take_number(src) {
        Ok(#(n, rest)) -> Ok(#(IsLit(n), rest))
        Error(_) ->
          case take_name(src) {
            #("", _) -> fail(src, "Expected a pattern, found " <> seen(src))
            #("True", r) | #("true", r) -> Ok(#(IsLit(JBool(True)), r))
            #("False", r) | #("false", r) -> Ok(#(IsLit(JBool(False)), r))
            #("Nil", r) | #("null", r) -> Ok(#(IsLit(JNull), r))
            #("_" <> _, r) -> Ok(#(IsAny, r))
            #(n, r) -> Ok(#(IsName(n), r))
          }
      }
  })
  case ws(rest) {
    "|>" <> _ | "||" <> _ -> Ok(#(list.reverse([p, ..acc]), rest))
    "|" <> more -> patterns(more, [p, ..acc])
    _ -> Ok(#(list.reverse([p, ..acc]), rest))
  }
}

fn record(
  src: String,
  names: Names,
  acc: List(#(String, Expr)),
) -> Parsed(List(#(String, Expr))) {
  let src = ws(src)
  let more = fn(rest, pair) {
    let rest = ws(rest)
    case rest {
      "," <> after -> record(after, names, [pair, ..acc])
      "}" <> _ -> record(rest, names, [pair, ..acc])
      _ -> fail(rest, "Expected `,` or `}`, found " <> seen(rest))
    }
  }
  let value = fn(key, rest) {
    use rest <- result.try(expect(rest, ":", "`:`"))
    use #(e, rest) <- result.try(expr(rest, names))
    more(rest, #(key, e))
  }
  case src {
    "}" <> rest -> Ok(#(list.reverse(acc), rest))
    "..." <> rest | ".." <> rest -> {
      use #(e, rest) <- result.try(expr(rest, names))
      more(rest, #("...", e))
    }
    "\"" <> rest ->
      case take_quoted(rest, "\"") {
        Ok(#(k, rest)) -> value(k, rest)
        Error(_) -> fail(src, "This text isn't closed")
      }
    "'" <> rest ->
      case take_quoted(rest, "'") {
        Ok(#(k, rest)) -> value(k, rest)
        Error(_) -> fail(src, "This text isn't closed")
      }
    _ ->
      case take_name(src) {
        #("", _) ->
          case take_number(src) {
            Ok(#(json.JInt(n), rest)) -> value(int.to_string(n), rest)
            _ -> fail(src, "Expected a key, found " <> seen(src))
          }
        #(k, rest) ->
          case ws(rest) {
            "," <> _ | "}" <> _ -> more(rest, #(k, Name(k, at(src))))
            _ -> value(k, rest)
          }
      }
  }
}

// --- Markup ---

pub const void_tags = [
  "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta",
  "param", "source", "track", "wbr",
]

fn is_part(tag: String) -> Bool {
  let last = result.unwrap(list.last(exact.split(tag, ".")), "")
  let first = exact.slice(last, 0, 1)
  string.uppercase(first) == first && string.lowercase(first) != first
}

fn element(src: String, names: Names) -> Parsed(Node) {
  let place = at(src)
  let rest = exact.drop_start(src, 1)
  case rest {
    ">" <> inner -> {
      use #(kids, rest) <- result.try(children(inner, names, "", place, []))
      Ok(#(Fragment(kids), rest))
    }
    _ ->
      case take_word(rest) {
        #("", _) -> fail(src, "Expected a tag's name after `<`")
        #(tag, rest) ->
          case string.lowercase(tag) == "script" {
            True -> fail(src, "<" <> tag <> "> isn't allowed in markup")
            False -> {
              use #(#(attrs, closed), rest) <- result.try(
                attrs(rest, names, tag, []),
              )
              let made = fn(kids) {
                case is_part(tag) {
                  True -> Part(names(tag), attrs, kids, place)
                  False -> Element(tag, attrs, kids, place)
                }
              }
              case closed || list.contains(void_tags, tag) {
                True -> Ok(#(made([]), rest))
                False -> {
                  use #(kids, rest) <- result.try(
                    children(rest, names, tag, place, []),
                  )
                  Ok(#(made(kids), rest))
                }
              }
            }
          }
      }
  }
}

fn attrs(
  src: String,
  names: Names,
  tag: String,
  acc: List(Attr),
) -> Parsed(#(List(Attr), Bool)) {
  let src = ws(src)
  case src {
    "/>" <> rest -> Ok(#(#(list.reverse(acc), True), rest))
    ">" <> rest -> Ok(#(#(list.reverse(acc), False), rest))
    "" -> fail(src, "The tag <" <> tag <> "> isn't closed")
    _ ->
      case take_word(src) {
        #("", _) ->
          fail(src, "Unexpected " <> seen(src) <> " in <" <> tag <> ">")
        #(name, rest) -> {
          let place = at(src)
          use #(value, rest) <- result.try(case ws(rest) {
            "=" <> after ->
              case ws(after) {
                "\"" <> r -> plain(src, r, "\"")
                "'" <> r -> plain(src, r, "'")
                "{" <> r -> {
                  use #(e, r) <- result.try(expr(r, names))
                  use r <- result.try(expect(r, "}", "`}`"))
                  Ok(#(Value(e), r))
                }
                r -> fail(r, name <> "= is followed by \"text\" or {a value}")
              }
            _ -> Ok(#(Flag, rest))
          })
          use _ <- result.try(
            attr_allowed(tag, name, value)
            |> result.map_error(Problem(place, _)),
          )
          attrs(rest, names, tag, [Attr(name, value, place), ..acc])
        }
      }
  }
}

fn plain(src: String, rest: String, quote: String) -> Parsed(AttrValue) {
  case take_until(rest, quote) {
    Ok(#(s, rest)) -> Ok(#(Plain(decode(s)), rest))
    Error(_) -> fail(src, "This text isn't closed")
  }
}

pub fn is_event(name: String) -> Bool {
  case name {
    "on" <> rest -> {
      let first = exact.slice(rest, 0, 1)
      string.uppercase(first) == first && string.lowercase(first) != first
    }
    _ -> False
  }
}

pub const url_attrs = [
  "href", "xlink:href", "src", "action", "formaction", "poster", "cite",
  "srcset",
]

fn attr_allowed(
  tag: String,
  name: String,
  value: AttrValue,
) -> Result(Nil, String) {
  let low = string.lowercase(name)
  let is_url = list.contains(url_attrs, low) || low == "data"
  case is_event(name), value {
    True, Value(_) -> Ok(Nil)
    True, _ -> Error(name <> " takes a function: " <> name <> "={e => …}")
    False, _ ->
      case low, value {
        "dangerouslysetinnerhtml", _ | "srcdoc", _ | "innerhtml", _ ->
          Error(name <> " isn't allowed: markup comes from the template")
        "html", _ ->
          case is_part(tag) {
            True -> Ok(Nil)
            False ->
              Error("html isn't an attribute: markup comes from the template")
          }
        "on" <> _, _ if low != "on" ->
          case is_part(tag) {
            True -> Ok(Nil)
            False ->
              Error(
                "Write the event with a capital letter, with a function: onClick={e => …}",
              )
          }
        _, Plain(url) if is_url ->
          case safe_scheme(url) {
            True -> Ok(Nil)
            False -> Error("This address isn't allowed in " <> name)
          }
        _, _ -> Ok(Nil)
      }
  }
}

fn safe_scheme(url: String) -> Bool {
  let bare =
    string.lowercase(url)
    |> exact.signs
    |> list.filter(fn(c) { !list.contains([" ", "\t", "\n", "\r"], c) })
    |> string.concat
  !list.any(["javascript:", "vbscript:", "data:text"], fn(s) {
    string.starts_with(bare, s)
  })
}

fn children(
  src: String,
  names: Names,
  tag: String,
  open: Int,
  acc: List(Node),
) -> Parsed(List(Node)) {
  let add = fn(node, rest) { children(rest, names, tag, open, [node, ..acc]) }
  case src {
    "" -> Error(Problem(open, "<" <> tag <> "> is never closed"))
    "</" <> rest -> {
      let #(close, after) = take_word(ws(rest))
      case close == tag {
        False ->
          fail(
            src,
            "</" <> close <> "> doesn't close <" <> tag <> ">, which is open",
          )
        True -> {
          use rest <- result.try(expect(after, ">", "`>`"))
          Ok(#(list.reverse(acc), rest))
        }
      }
    }
    "<!--" <> rest ->
      case take_until(rest, "-->") {
        Ok(#(_, rest)) -> children(rest, names, tag, open, acc)
        Error(_) -> fail(src, "This comment isn't closed")
      }
    "<" <> _ -> {
      use #(n, rest) <- result.try(element(src, names))
      add(n, rest)
    }
    "{" <> rest ->
      case ws(rest) {
        "}" <> rest -> children(rest, names, tag, open, acc)
        inner -> {
          use #(e, rest) <- result.try(expr(inner, names))
          use rest <- result.try(expect(rest, "}", "`}`"))
          add(Hole(e, at(src)), rest)
        }
      }
    _ -> {
      let #(text, rest) = take_text(src)
      case squeeze(text) {
        "" -> children(rest, names, tag, open, acc)
        t -> add(Text(decode(t)), rest)
      }
    }
  }
}

/// Text between tags: spaces and line ends count as one space. A space alone counts when
/// it is within a line, `{first} {last}`, and is nothing where a line ends.
fn squeeze(text: String) -> String {
  let words =
    exact.signs(text)
    |> list.map(fn(c) {
      case c {
        "\n" | "\r\n" | "\t" | "\r" -> " "
        _ -> c
      }
    })
  case string.trim(text), ffi.regex_match(text, "[\\r\\n]") {
    "", True -> ""
    _, _ -> one_space(words, False, []) |> list.reverse |> string.concat
  }
}

fn one_space(
  chars: List(String),
  after_space: Bool,
  acc: List(String),
) -> List(String) {
  case chars {
    [] -> acc
    [" ", ..rest] if after_space -> one_space(rest, True, acc)
    [c, ..rest] -> one_space(rest, c == " ", [c, ..acc])
  }
}

pub fn decode(s: String) -> String {
  case exact.contains(s, "&") {
    False -> s
    True ->
      [
        #("&lt;", "<"),
        #("&gt;", ">"),
        #("&quot;", "\""),
        #("&#39;", "'"),
        #("&apos;", "'"),
        #("&nbsp;", "\u{00a0}"),
        #("&middot;", "·"),
        #("&mdash;", "—"),
        #("&ndash;", "–"),
        #("&hellip;", "…"),
        #("&times;", "×"),
        #("&larr;", "←"),
        #("&rarr;", "→"),
        #("&copy;", "©"),
        #("&amp;", "&"),
      ]
      |> list.fold(s, fn(s, pair) { exact.replace(s, pair.0, pair.1) })
  }
}

// --- Looking through the code ---

/// Every name that e reads, whatever it means there.
pub fn names(e: Expr) -> List(String) {
  expr_names(e, [])
}

fn many(es: List(Expr), acc: List(String)) -> List(String) {
  list.fold(es, acc, fn(acc, e) { expr_names(e, acc) })
}

fn expr_names(e: Expr, acc: List(String)) -> List(String) {
  case e {
    Lit(_) | Undefined -> acc
    Name(n, _) -> [n, ..acc]
    Member(Name("Page", _), "path", _, _) -> ["Page.path", ..acc]
    Member(of, _, _, _) -> expr_names(of, acc)
    Index(a, b, _) | Binary(_, a, b) | Assign(_, a, b, _) -> many([a, b], acc)
    Call(f, args, _) | New(f, args, _) -> many([f, ..args], acc)
    Fun(_, Gives(e), _) -> expr_names(e, acc)
    Fun(_, Does(b), _) -> block_names(b, acc)
    Unary(_, a) | Spread(a) | Step(_, _, a, _) -> expr_names(a, acc)
    Cond(a, b, c) -> many([a, b, c], acc)
    CaseOf(s, bs) ->
      list.fold(bs, expr_names(s, acc), fn(acc, b) {
        case b.guard {
          Ok(g) -> many([g, b.value], acc)
          Error(_) -> expr_names(b.value, acc)
        }
      })
    ListOf(xs) -> many(xs, acc)
    Record(ps) -> many(list.map(ps, fn(p) { p.1 }), acc)
    Markup(n) -> node_names(n, acc)
  }
}

pub fn stmt_names(s: Stmt) -> List(String) {
  block_names([s], [])
}

pub fn block_names(b: List(Stmt), acc: List(String)) -> List(String) {
  list.fold(b, acc, fn(acc, s) {
    case s {
      Let(_, e, _)
      | Do(e, _)
      | Throw(e, _)
      | Return(Ok(e), _)
      | Head(_, e, _) -> expr_names(e, acc)
      If(c, y, n, _) -> block_names(n, block_names(y, expr_names(c, acc)))
      ForOf(_, e, b, _) | While(e, b, _) -> block_names(b, expr_names(e, acc))
      For(i, c, st, b, _) -> block_names(b, many([c, st], block_names(i, acc)))
      Try(a, _, b, c, _) -> block_names(c, block_names(b, block_names(a, acc)))
      Fn(_, _, b, _) -> block_names(b, acc)
      Return(Error(_), _) | Break | Continue -> acc
    }
  })
}

pub fn node_names(n: Node, acc: List(String)) -> List(String) {
  case n {
    Text(_) -> acc
    Hole(e, _) -> expr_names(e, acc)
    Fragment(kids) -> list.fold(kids, acc, fn(acc, k) { node_names(k, acc) })
    Element(_, attrs, kids, _) | Part(_, attrs, kids, _) -> {
      let acc =
        list.fold(attrs, acc, fn(acc, a) {
          case a.value {
            Value(e) -> expr_names(e, acc)
            _ -> acc
          }
        })
      list.fold(kids, acc, fn(acc, k) { node_names(k, acc) })
    }
  }
}

/// The names these statements give a value to (not inside functions).
pub fn assigned(b: List(Stmt)) -> List(String) {
  list.flat_map(b, fn(s) {
    case s {
      Let(_, _, _) | Return(_, _) | Throw(_, _) | Fn(_, _, _, _) -> []
      Head(_, _, _) | Break | Continue -> []
      Do(Assign(_, Name(n, _), _, _), _) | Do(Step(_, _, Name(n, _), _), _) -> [
        n,
      ]
      Do(_, _) -> []
      If(_, y, n, _) -> list.append(assigned(y), assigned(n))
      ForOf(_, _, b, _) | While(_, b, _) | For(_, _, _, b, _) -> assigned(b)
      Try(a, _, c, f, _) -> list.flat_map([a, c, f], assigned)
    }
  })
}

/// Whether a return is somewhere in these statements (not inside functions).
pub fn returns(b: List(Stmt)) -> Bool {
  list.any(b, fn(s) {
    case s {
      Return(_, _) -> True
      If(_, y, n, _) -> returns(y) || returns(n)
      ForOf(_, _, b, _) | While(_, b, _) | For(_, _, _, b, _) -> returns(b)
      Try(a, _, c, f, _) -> returns(a) || returns(c) || returns(f)
      _ -> False
    }
  })
}
