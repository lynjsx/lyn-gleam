//// RouteTable (Pages, Layouts, NotFound, JSON/Multipart Endpoints),
//// Segment Specificity Matching, `<lyn-slot>` Layout Wrapping & Attribute Guards.

import gleam/float
import gleam/int
import gleam/list
import gleam/order
import gleam/string
import lyn/auth
import lyn/db
import lyn/dev
import lyn/exact
import lyn/ffi
import lyn/guard
import lyn/html
import lyn/http.{type Request, type Response}
import lyn/json.{type JVal, JBool, JFloat, JInt, JObj, JStr}
import lyn/rpc.{type ParamSpec, type RouteAttrs}
import lyn/runtime
import lyn/source_file
import lyn/trace

pub type Segment {
  LiteralSeg(String)
  ParamSeg(name: String, param_type: String)
  CatchAllSeg(name: String)
}

pub type PageRoute {
  PageRoute(
    pattern: String,
    segments: List(Segment),
    specificity: String,
    component_name: String,
    layouts: List(String),
    attrs: RouteAttrs,
    query_params: List(ParamSpec),
    source_file: String,
  )
}

pub type EndpointRoute {
  EndpointRoute(
    method: String,
    pattern: String,
    segments: List(Segment),
    specificity: String,
    name: String,
    attrs: RouteAttrs,
    handler: fn(Request, List(#(String, JVal))) -> Response,
    source_file: String,
  )
}

pub type RouteTable {
  RouteTable(
    pages: List(PageRoute),
    endpoints: List(EndpointRoute),
    root_layout: String,
    not_found: String,
    navigation_mode: String,
    /// The title of a page that sets none.
    app_name: String,
  )
}

pub fn new_table() -> RouteTable {
  RouteTable(
    pages: [],
    endpoints: [],
    root_layout: "",
    not_found: "",
    navigation_mode: "spa",
    app_name: "",
  )
}

pub fn normalize_pattern(pat: String) -> String {
  let p = string.trim(pat)
  let p = case p == "" || !string.starts_with(p, "/") {
    True -> "/" <> p
    False -> p
  }
  case exact.length(p) > 1 && string.ends_with(p, "/") {
    True -> exact.slice(p, 0, exact.length(p) - 1)
    False -> p
  }
}

/// The same text for two patterns that match the same addresses: `/posts/[id]` and
/// `/posts/[slug]`. (With another type, `/posts/{id}` with an Int, only some match.)
pub fn shape(pattern: String, param_types: List(#(String, String))) -> String {
  parse_segments(normalize_pattern(pattern), param_types)
  |> list.map(fn(segment) {
    case segment {
      LiteralSeg(text) -> "/" <> text
      ParamSeg(_, param_type) ->
        case string.lowercase(param_type) {
          "int" | "integer" -> "/{int}"
          "float" | "double" -> "/{float}"
          "bool" | "boolean" -> "/{bool}"
          _ -> "/{}"
        }
      CatchAllSeg(_) -> "/{...}"
    }
  })
  |> string.concat
}

pub fn parse_segments(
  pattern: String,
  param_types: List(#(String, String)),
) -> List(Segment) {
  let trimmed =
    pattern
    |> string.trim
    |> trim_slashes
  case trimmed == "" {
    True -> []
    False ->
      trimmed
      |> exact.split("/")
      |> list.map(fn(seg) {
        let is_param =
          { string.starts_with(seg, "{") && string.ends_with(seg, "}") }
          || { string.starts_with(seg, "[") && string.ends_with(seg, "]") }
        case is_param {
          True -> {
            let inner = exact.slice(seg, 1, exact.length(seg) - 2)
            case string.starts_with(inner, "...") {
              True -> CatchAllSeg(exact.drop_start(inner, 3))
              False -> {
                let pt = case list.key_find(param_types, inner) {
                  Ok(t) -> t
                  Error(_) -> "string"
                }
                ParamSeg(inner, pt)
              }
            }
          }
          False -> LiteralSeg(seg)
        }
      })
  }
}

fn trim_slashes(s: String) -> String {
  let s1 = case string.starts_with(s, "/") {
    True -> trim_slashes(exact.drop_start(s, 1))
    False -> s
  }
  case string.ends_with(s1, "/") {
    True -> trim_slashes(exact.slice(s1, 0, exact.length(s1) - 1))
    False -> s1
  }
}

fn specificity_key(segs: List(Segment), pat: String) -> String {
  let bits =
    segs
    |> list.map(fn(s) {
      case s {
        LiteralSeg(_) -> "0"
        ParamSeg(_, _) -> "1"
        CatchAllSeg(_) -> "2"
      }
    })
    |> string.concat
  bits <> "|" <> pat
}

pub fn file_path_to_pattern(rel_path: String) -> String {
  let no_ext = source_file.without_extension(rel_path)
  let segs =
    no_ext
    |> exact.split("/")
    |> list.filter(fn(s) { s != "" })
  let segs = case list.reverse(segs) {
    [last, ..rest] ->
      case string.lowercase(last) == "index" {
        True -> list.reverse(rest)
        False -> segs
      }
    [] -> []
  }
  case segs {
    [] -> "/"
    _ -> "/" <> string.join(segs, "/")
  }
}

pub fn add_page(
  tbl: RouteTable,
  pattern: String,
  component_name: String,
  layouts: List(String),
  attrs: RouteAttrs,
  query_params: List(ParamSpec),
  param_types: List(#(String, String)),
  source_file: String,
) -> RouteTable {
  let pat = normalize_pattern(pattern)
  let segs = parse_segments(pat, param_types)
  let route =
    PageRoute(
      pattern: pat,
      segments: segs,
      specificity: specificity_key(segs, pat),
      component_name: component_name,
      layouts: layouts,
      attrs: attrs,
      query_params: query_params,
      source_file: source_file,
    )
  let kept = list.filter(tbl.pages, fn(p) { p.pattern != pat })
  let sorted =
    list.sort([route, ..kept], fn(a, b) {
      cmp_spec(a.segments, a.specificity, b.segments, b.specificity)
    })
  RouteTable(..tbl, pages: sorted)
}

pub fn add_endpoint(
  tbl: RouteTable,
  method: String,
  pattern: String,
  name: String,
  attrs: RouteAttrs,
  param_types: List(#(String, String)),
  handler: fn(Request, List(#(String, JVal))) -> Response,
  source_file: String,
) -> RouteTable {
  let meth = string.uppercase(method)
  let pat = normalize_pattern(pattern)
  let segs = parse_segments(pat, param_types)
  let ep =
    EndpointRoute(
      method: meth,
      pattern: pat,
      segments: segs,
      specificity: specificity_key(segs, pat),
      name: name,
      attrs: attrs,
      handler: handler,
      source_file: source_file,
    )
  let kept =
    list.filter(tbl.endpoints, fn(e) {
      !{ e.method == meth && e.pattern == pat }
    })
  let sorted =
    list.sort([ep, ..kept], fn(a, b) {
      cmp_spec(a.segments, a.specificity, b.segments, b.specificity)
    })
  RouteTable(..tbl, endpoints: sorted)
}

fn cmp_spec(
  s1: List(Segment),
  k1: String,
  s2: List(Segment),
  k2: String,
) -> order.Order {
  case int.compare(list.length(s2), list.length(s1)) {
    order.Eq -> string.compare(k1, k2)
    other -> other
  }
}

pub fn cast_url_param(raw: String, param_type: String) -> Result(JVal, Nil) {
  case string.lowercase(param_type) {
    "int" | "integer" ->
      case int.parse(raw) {
        Ok(i) -> Ok(JInt(i))
        Error(_) -> Error(Nil)
      }
    "float" | "double" ->
      case float.parse(raw) {
        Ok(f) -> Ok(JFloat(f))
        Error(_) ->
          case int.parse(raw) {
            Ok(i) -> Ok(JFloat(int.to_float(i)))
            Error(_) -> Error(Nil)
          }
      }
    "bool" | "boolean" ->
      case string.lowercase(raw) {
        "true" | "1" -> Ok(JBool(True))
        "false" | "0" -> Ok(JBool(False))
        _ -> Error(Nil)
      }
    _ -> Ok(JStr(raw))
  }
}

pub fn match_segments(
  segs: List(Segment),
  path: String,
) -> Result(List(#(String, JVal)), Nil) {
  let p_segs =
    path
    |> trim_slashes
    |> exact.split("/")
    |> list.filter(fn(s) { s != "" })
  do_match_segs(segs, p_segs, [])
}

fn do_match_segs(
  segs: List(Segment),
  p_segs: List(String),
  acc: List(#(String, JVal)),
) -> Result(List(#(String, JVal)), Nil) {
  case segs, p_segs {
    [], [] -> Ok(list.reverse(acc))
    [CatchAllSeg(name)], rest ->
      Ok(list.reverse([#(name, JStr(string.join(rest, "/"))), ..acc]))
    [LiteralSeg(lit), ..st], [p, ..pt] ->
      case lit == p {
        True -> do_match_segs(st, pt, acc)
        False -> Error(Nil)
      }
    [ParamSeg(name, pt_type), ..st], [p, ..pt] ->
      case cast_url_param(html.url_decode(p), pt_type) {
        Ok(v) -> do_match_segs(st, pt, [#(name, v), ..acc])
        Error(_) -> Error(Nil)
      }
    _, _ -> Error(Nil)
  }
}

// --- Attribute Wrapper (RateLimit, Auth, Can, Permission, Named Middleware) ---

pub fn wrap_attrs(
  scope: String,
  attrs: RouteAttrs,
  req: Request,
  is_page: Bool,
  core: fn(Request) -> Response,
) -> Response {
  case
    guard.check(
      scope,
      attrs.rate_limit,
      attrs.require_auth,
      attrs.abilities,
      attrs.permissions,
      req,
    )
  {
    Ok(_) -> guard.with_middlewares(attrs.middlewares, req, core)
    Error(guard.Refusal(status: 401, ..)) if is_page ->
      http.response_redirect(auth.login_redirect(), 302)
    Error(refusal) ->
      http.response_json(
        JObj([#("error", JStr(refusal.message))]),
        refusal.status,
      )
      |> guard.retry_header(refusal)
  }
}

/// Another site may not make a visitor's browser change something here (CSRF). Passes:
/// our own pages, programs that aren't browsers, a Bearer token without cookies, a
/// valid `X-CSRF-Token` (or `_csrf` field), and endpoints added with `csrf: False`.
fn refuse_cross_site(attrs: RouteAttrs, req: Request) -> Bool {
  let changes = !list.contains(["GET", "HEAD", "OPTIONS"], req.method)
  let token = case http.header(req, "x-csrf-token", "") {
    "" ->
      case list.key_find(req.fields, "_csrf") {
        Ok(t) -> t
        Error(_) -> ""
      }
    t -> t
  }
  let bearer_only =
    req.cookies == []
    && string.starts_with(
      string.lowercase(http.header(req, "authorization", "")),
      "bearer ",
    )
  changes
  && attrs.csrf
  && !bearer_only
  && http.is_cross_site(req)
  && !auth.verify_csrf(token)
}

fn cross_site_response() -> Response {
  http.response_json(
    JObj([
      #("ok", JBool(False)),
      #("error", JStr("Cross-site request refused")),
    ]),
    403,
  )
}

// --- Dispatch Endpoints & Pages ---

pub fn handle_endpoint(tbl: RouteTable, req: Request) -> Result(Response, Nil) {
  let canonical = html.canonical_path(req.path)
  let #(matched, wrong_methods) =
    list.fold(tbl.endpoints, #(Error(Nil), []), fn(acc, ep) {
      case acc.0 {
        Ok(_) -> acc
        Error(_) ->
          case match_segments(ep.segments, canonical) {
            Error(_) -> acc
            Ok(params) ->
              case ep.method == req.method {
                True -> {
                  let res = case refuse_cross_site(ep.attrs, req) {
                    True -> cross_site_response()
                    False -> run_endpoint(ep, req, params)
                  }
                  #(Ok(res), acc.1)
                }
                False -> #(Error(Nil), [ep.method, ..acc.1])
              }
          }
      }
    })
  case matched {
    Ok(res) -> Ok(res)
    Error(_) ->
      case wrong_methods {
        [] -> Error(Nil)
        ms -> {
          let allow = string.join(list.unique(ms), ", ")
          Ok(
            http.response_json(
              JObj([#("error", JStr("Method not allowed"))]),
              405,
            )
            |> http.set_header("Allow", allow),
          )
        }
      }
  }
}

/// Runs an endpoint for a request, with the values of its path: its guards, then its
/// handler.
pub fn run_endpoint(
  ep: EndpointRoute,
  req: Request,
  params: List(#(String, JVal)),
) -> Response {
  trace.answered("endpoint", ep.pattern, ep.name, params)
  let merged = merge_req_params(params, req)
  wrap_attrs(ep.name, ep.attrs, req, False, fn(r) { ep.handler(r, merged) })
}

fn merge_req_params(
  path_params: List(#(String, JVal)),
  req: Request,
) -> List(#(String, JVal)) {
  let with_q =
    list.fold(req.query, path_params, fn(acc, pair) {
      case list.key_find(acc, pair.0) {
        Ok(_) -> acc
        Error(_) -> list.append(acc, [#(pair.0, JStr(pair.1))])
      }
    })
  let with_fields =
    list.fold(req.fields, with_q, fn(acc, pair) {
      list.key_set(acc, pair.0, JStr(pair.1))
    })
  let ct = string.lowercase(http.header(req, "content-type", ""))
  case exact.contains(ct, "application/json") {
    True ->
      case json.parse(http.body_text(req)) {
        Ok(JObj(pairs)) ->
          list.fold(pairs, with_fields, fn(acc, p) {
            list.key_set(acc, p.0, p.1)
          })
        _ -> with_fields
      }
    False -> with_fields
  }
}

pub fn handle_page(
  tbl: RouteTable,
  req: Request,
  hmr_path: String,
  rpc_path: String,
  csp_nonce: String,
) -> Response {
  let canonical = html.canonical_path(req.path)
  let found =
    list.find_map(tbl.pages, fn(p) {
      case match_segments(p.segments, canonical) {
        Error(_) -> Error(Nil)
        Ok(path_params) -> {
          let props =
            list.fold(req.query, path_params, fn(acc, q) {
              case list.key_find(acc, q.0) {
                Ok(_) -> acc
                Error(_) -> list.append(acc, [#(q.0, JStr(q.1))])
              }
            })
          let props =
            list.fold(p.query_params, props, fn(acc, qp) {
              case list.key_find(req.query, qp.name) {
                Ok(raw_v) ->
                  case cast_url_param(raw_v, qp.param_type) {
                    Ok(cv) -> list.key_set(acc, qp.name, cv)
                    Error(_) -> acc
                  }
                Error(_) ->
                  case list.key_find(acc, qp.name), qp.optional {
                    Error(_), True -> list.key_set(acc, qp.name, qp.default)
                    _, _ -> acc
                  }
              }
            })
          trace.answered("page", p.pattern, p.component_name, path_params)
          Ok(#(p, props))
        }
      }
    })
  case found {
    Ok(#(page, props)) -> {
      let effective_layouts = case
        tbl.root_layout != "" && !list.contains(page.layouts, tbl.root_layout)
      {
        True -> [tbl.root_layout, ..page.layouts]
        False -> page.layouts
      }
      render_page(
        tbl,
        page.component_name,
        props,
        effective_layouts,
        page.attrs,
        req,
        200,
        hmr_path,
        rpc_path,
        csp_nonce,
      )
    }
    Error(_) -> render_not_found(tbl, req, hmr_path, rpc_path, csp_nonce)
  }
}

fn render_not_found(
  tbl: RouteTable,
  req: Request,
  hmr_path: String,
  rpc_path: String,
  csp_nonce: String,
) -> Response {
  case
    tbl.not_found != "" && runtime.component_get(tbl.not_found) != Error(Nil)
  {
    True -> {
      let lays = case tbl.root_layout != "" {
        True -> [tbl.root_layout]
        False -> []
      }
      render_page(
        tbl,
        tbl.not_found,
        [],
        lays,
        rpc.empty_attrs(),
        req,
        404,
        hmr_path,
        rpc_path,
        csp_nonce,
      )
    }
    False -> http.response_text("404 Not Found", 404)
  }
}

pub fn render_page(
  tbl: RouteTable,
  comp_name: String,
  props: List(#(String, JVal)),
  layouts: List(String),
  attrs: RouteAttrs,
  req: Request,
  default_status: Int,
  hmr_path: String,
  rpc_path: String,
  csp_nonce: String,
) -> Response {
  runtime.page_begin_request(req.path, req.host)
  wrap_attrs(comp_name, attrs, req, True, fn(_r) {
    case runtime.render_component(comp_name, props) {
      runtime.RenderRedirect(loc, st) -> http.response_redirect(loc, st)
      runtime.RenderNotFound(_) ->
        case tbl.not_found != "" && tbl.not_found != comp_name {
          True -> render_not_found(tbl, req, hmr_path, rpc_path, csp_nonce)
          False -> http.response_text("404 Not Found", 404)
        }
      runtime.RenderError(msg) -> render_failed(req, comp_name, msg)
      runtime.RenderOk(page_html) -> {
        let page_title = runtime.page_get_title()
        let inner_slot = case list.last(layouts) {
          Ok(l) -> l
          Error(_) -> ""
        }
        let body0 =
          "<lyn-slot data-pe-slot=\""
          <> html.escape(inner_slot)
          <> "\">"
          <> page_html
          <> "</lyn-slot>"
        case wrap_layouts(req, list.reverse(layouts), body0, []) {
          Error(resp) -> resp
          Ok(#(final_body, chain)) -> {
            let final_title = case page_title, runtime.page_get_title() {
              "", "" -> tbl.app_name
              "", of_layout -> of_layout
              title, _ -> title
            }
            let doc =
              runtime.document(
                final_body,
                final_title,
                runtime.page_get_heads(),
                runtime.collected_js(),
                runtime.has_interactive(),
                runtime.has_live(),
                tbl.navigation_mode,
                rpc_path,
                "/_lyn/lyn.js",
                hmr_path,
                chain,
                csp_nonce,
              )
            http.response_html(doc, default_status)
          }
        }
      }
    }
  })
}

fn render_failed(req: Request, component: String, msg: String) -> Response {
  let message = "Render error in " <> component <> ": " <> dev.told(msg)
  ffi.write_stderr("[lyn] " <> message <> "\n")
  trace.failed(message)
  dev.failed(req, message, db.captured_queries())
}

fn wrap_layouts(
  req: Request,
  rev_layouts: List(String),
  body: String,
  chain: List(String),
) -> Result(#(String, List(String)), Response) {
  case rev_layouts {
    [] -> Ok(#(body, chain))
    [lay_name, ..rest] ->
      case runtime.component_get(lay_name) {
        Error(_) -> wrap_layouts(req, rest, body, chain)
        Ok(_) ->
          case runtime.render_component(lay_name, [#("children", JStr(body))]) {
            runtime.RenderOk(wrapped) -> {
              let next_body = case rest {
                [outer, ..] ->
                  "<lyn-slot data-pe-slot=\""
                  <> html.escape(outer)
                  <> "\">"
                  <> wrapped
                  <> "</lyn-slot>"
                [] -> wrapped
              }
              wrap_layouts(req, rest, next_body, [lay_name, ..chain])
            }
            runtime.RenderRedirect(loc, st) ->
              Error(http.response_redirect(loc, st))
            runtime.RenderNotFound(m) -> Error(http.response_text(m, 404))
            runtime.RenderError(m) -> Error(render_failed(req, lay_name, m))
          }
      }
  }
}
