//// Embedded Browser Runtime (`/_lyn/lyn.js`), Stdlib Tree-Shaker (`gleam.json`),
//// Request-Scoped Page/Context State, and Component Registry & Hydration Serializer.

import gleam/int
import gleam/list
import gleam/string
import lyn/auth
import lyn/batteries
import lyn/crypto
import lyn/ffi
import lyn/html
import lyn/http.{type Request, type Response}
import lyn/json.{type JVal, JArr, JInt, JObj, JStr}
import lyn/permissions

pub type RenderSignal {
  RenderOk(String)
  RenderRedirect(location: String, status: Int)
  RenderNotFound(message: String)
  RenderError(message: String)
}

pub type RenderCtx {
  RenderCtx(
    name: String,
    id: String,
    state: List(#(String, JVal)),
    props: List(#(String, JVal)),
    live: List(#(String, JVal)),
    has_live: Bool,
  )
}

pub type ComponentEntry {
  ComponentEntry(
    name: String,
    renderer: fn(List(#(String, JVal)), RenderCtx) -> #(RenderSignal, RenderCtx),
    minified_js: String,
    source_map: String,
    is_interactive: Bool,
    source_file: String,
    /// Renders it inside markup that the browser renders again
    nested: fn(List(#(String, JVal)), RenderCtx) -> #(RenderSignal, RenderCtx),
    /// What the browser needs for that, and the components inside it
    nested_js: String,
    parts: List(String),
    has_state: Bool,
  )
}

// --- Browser Runtime Asset Loader & Tree-Shaker ---

const rt_loaded_key = "rt:loaded"

const rt_version_key = "rt:version"

const rt_file_prefix = "rt:file:"

const rt_stdlib_key = "rt:stdlib"

fn ensure_runtime_loaded() -> Nil {
  case ffi.kv_get(rt_loaded_key) {
    Ok(_) -> Nil
    Error(_) -> {
      let dist = ffi.priv_dir() <> "/runtime"
      let names = [
        "lyn", "nav", "hmr", "blocks", "components", "context", "live", "call",
        "server",
      ]
      let all_src =
        list.map(names, fn(n) {
          let src = case ffi.read_file_utf8(dist <> "/" <> n <> ".js") {
            Ok(s) -> s
            Error(e) ->
              // pages without it would look fine and do nothing
              panic as { "Lyn's browser code is missing: " <> e }
          }
          ffi.kv_put(rt_file_prefix <> n, src)
          src
        })
      let ver = string.slice(crypto.sha256_hex(string.concat(all_src)), 0, 12)
      ffi.kv_put(rt_version_key, ver)
      let stdlib = case ffi.read_file_utf8(dist <> "/gleam.json") {
        Ok(raw) ->
          case json.parse(raw) {
            Ok(v) -> v
            Error(_) -> JObj([])
          }
        Error(_) -> JObj([])
      }
      ffi.kv_put(rt_stdlib_key, stdlib)
      ffi.kv_put(rt_loaded_key, True)
    }
  }
}

pub fn runtime_version() -> String {
  ensure_runtime_loaded()
  case ffi.kv_get(rt_version_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> "1"
  }
}

pub fn runtime_source(name: String) -> String {
  ensure_runtime_loaded()
  case ffi.kv_get(rt_file_prefix <> name) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> ""
  }
}

pub fn handle_runtime_request(req: Request) -> Response {
  ensure_runtime_loaded()
  let part = http.query_param(req, "part", "")
  let name_res = case part {
    "" -> Ok("lyn")
    "nav" -> Ok("nav")
    "hmr" -> Ok("hmr")
    _ -> Error(Nil)
  }
  case name_res {
    Error(_) -> http.response_text("Not Found", 404)
    Ok(name) -> {
      let js = runtime_source(name)
      case js == "" {
        True -> http.response_text("Runtime asset missing", 500)
        False -> {
          let req_v = http.query_param(req, "v", "")
          let ver = runtime_version()
          let cc = case req_v == ver && ver != "" {
            True -> "public, max-age=31536000, immutable"
            False -> "no-cache"
          }
          http.Response(
            status: 200,
            headers: [
              #("Content-Type", "application/javascript; charset=utf-8"),
              #("Cache-Control", cc),
              #("X-Content-Type-Options", "nosniff"),
            ],
            body: ffi.bin_from_utf8(js),
          )
        }
      }
    }
  }
}

pub fn tree_shake_stdlib(js: String) -> String {
  ensure_runtime_loaded()
  let matches =
    ffi.regex_find_all(
      js,
      "__pe\\.(?:gleam|tcl|swift|php)\\.([A-Za-z_][A-Za-z0-9_]*)",
    )
  let names =
    matches
    |> list.filter_map(fn(g) {
      case g {
        [fn_name, ..] -> Ok(fn_name)
        _ -> Error(Nil)
      }
    })
    |> list.unique
  case names {
    [] -> ""
    _ -> {
      let stdlib: JVal = case ffi.kv_get(rt_stdlib_key) {
        Ok(v) -> ffi.unsafe_coerce(v)
        Error(_) -> JObj([])
      }
      let funcs = json.get(stdlib, "functions")
      let helpers = json.get(stdlib, "helpers")
      let needs = json.get(stdlib, "needs")
      let #(all_fns, all_helpers) =
        collect_stdlib_deps(names, funcs, helpers, needs, [], [])
      let helper_js =
        list.filter_map(all_helpers, fn(h) {
          case json.get_str(helpers, h, "") {
            "" -> Error(Nil)
            code -> Ok(code)
          }
        })
      let fn_js =
        list.filter_map(all_fns, fn(f) {
          case json.get_str(funcs, f, "") {
            "" -> Error(Nil)
            code -> Ok(f <> ":" <> code)
          }
        })
      case fn_js {
        [] -> ""
        _ -> {
          let pfx = string.join(helper_js, "\n")
          let body =
            "__pe.php.extend(({php,entriesOf,valuesOf,keysOf,isArrayLike,isPlainObject,raw,setKey,toNumber,typeName,utf8Length,ownKeys,delKey,orderedObject,nextIndex,castKey,toJson,parseJson,isIntNumber})=>{"
            <> pfx
            <> "return{"
            <> string.join(fn_js, ",")
            <> "};});"
          body
        }
      }
    }
  }
}

fn collect_stdlib_deps(
  queue: List(String),
  funcs: JVal,
  helpers: JVal,
  needs: JVal,
  seen_fns: List(String),
  seen_helpers: List(String),
) -> #(List(String), List(String)) {
  case queue {
    [] -> #(list.reverse(seen_fns), list.reverse(seen_helpers))
    [cur, ..rest] ->
      case list.contains(seen_fns, cur) || !json.has_key(funcs, cur) {
        True ->
          collect_stdlib_deps(
            rest,
            funcs,
            helpers,
            needs,
            seen_fns,
            seen_helpers,
          )
        False -> {
          let deps =
            json.get_arr(needs, cur)
            |> list.map(json.as_str)
          let new_helpers =
            list.filter(deps, fn(d) {
              json.has_key(helpers, d) && !list.contains(seen_helpers, d)
            })
          let new_fns =
            list.filter(deps, fn(d) {
              json.has_key(funcs, d) && !list.contains(seen_fns, d)
            })
          collect_stdlib_deps(
            list.append(rest, new_fns),
            funcs,
            helpers,
            needs,
            [cur, ..seen_fns],
            list.append(new_helpers, seen_helpers),
          )
        }
      }
  }
}

pub fn inline_prelude(component_js: String, force_live: Bool) -> String {
  ensure_runtime_loaded()
  let pieces = []
  let pieces = case
    string.contains(component_js, "__pe.h(")
    || string.contains(component_js, "__pe.frag(")
    || string.contains(component_js, "blocks:")
  {
    True -> list.append(pieces, [runtime_source("blocks")])
    False -> pieces
  }
  let pieces = case string.contains(component_js, "__pe.c(") {
    True -> list.append(pieces, [runtime_source("components")])
    False -> pieces
  }
  let pieces = case
    string.contains(component_js, "context:")
    || string.contains(component_js, "\"context\"")
  {
    True -> list.append(pieces, [runtime_source("context")])
    False -> pieces
  }
  let pieces = case
    force_live
    || string.contains(component_js, "live:true")
    || string.contains(component_js, "live: true")
  {
    True -> list.append(pieces, [runtime_source("live")])
    False -> pieces
  }
  let pieces = case
    string.contains(component_js, "calls:")
    || string.contains(component_js, "s.__call(")
  {
    True -> list.append(pieces, [runtime_source("call")])
    False -> pieces
  }
  let pieces = case
    force_live
    || string.contains(component_js, "callServer(")
    || string.contains(component_js, "serverValue(")
  {
    True -> list.append(pieces, [runtime_source("server")])
    False -> pieces
  }
  let ext = tree_shake_stdlib(component_js)
  let pieces = case ext != "" {
    True -> list.append(pieces, [ext])
    False -> pieces
  }
  pieces
  |> list.filter(fn(s) { s != "" })
  |> string.join("\n")
}

// --- Request-Scoped Page & Context State (Process Dictionary — Concurrency-Safe!) ---

const page_path_key = "page:path"

const page_host_key = "page:host"

const page_title_key = "page:title"

const page_heads_key = "page:heads"

const ctx_map_key = "context:map"

const comp_seq_key = "comp:seq"

const comp_js_key = "comp:js"

const comp_inter_key = "comp:interactive"

const comp_live_key = "comp:live"

pub fn page_begin_request(path: String, host: String) -> Nil {
  ffi.pdict_put(page_path_key, path)
  ffi.pdict_put(page_host_key, host)
  ffi.pdict_put(page_title_key, "")
  ffi.pdict_put(page_heads_key, [])
  ffi.pdict_put(ctx_map_key, [])
  ffi.pdict_put(comp_seq_key, 0)
  ffi.pdict_put(comp_js_key, [])
  ffi.pdict_put(comp_inter_key, False)
  ffi.pdict_put(comp_live_key, False)
}

pub fn page_title(t: String) -> Nil {
  ffi.pdict_put(page_title_key, t)
}

pub fn page_get_title() -> String {
  case ffi.pdict_get(page_title_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> ""
  }
}

pub fn page_head(tag: String) -> Nil {
  case tag == "" {
    True -> Nil
    False -> {
      let cur: List(String) = case ffi.pdict_get(page_heads_key) {
        Ok(v) -> ffi.unsafe_coerce(v)
        Error(_) -> []
      }
      case list.contains(cur, tag) {
        True -> Nil
        False -> ffi.pdict_put(page_heads_key, list.append(cur, [tag]))
      }
    }
  }
}

pub fn page_get_heads() -> List(String) {
  case ffi.pdict_get(page_heads_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
}

pub fn page_path() -> String {
  case ffi.pdict_get(page_path_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> "/"
  }
}

pub fn context_get(key: String) -> Result(JVal, Nil) {
  let cur: List(#(String, JVal)) = case ffi.pdict_get(ctx_map_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
  list.key_find(cur, key)
}

pub fn context_set(key: String, val: JVal) -> Nil {
  let cur: List(#(String, JVal)) = case ffi.pdict_get(ctx_map_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
  ffi.pdict_put(ctx_map_key, list.key_set(cur, key, val))
}

// --- Component Registry & Hydration Rendering ---

const comp_reg_prefix = "component:"

pub fn component_reset() -> Nil {
  ffi.kv_clear_prefix(comp_reg_prefix)
}

pub fn component_register(entry: ComponentEntry) -> Nil {
  ffi.kv_put(comp_reg_prefix <> entry.name, entry)
}

pub fn component_get(name: String) -> Result(ComponentEntry, Nil) {
  case ffi.kv_get(comp_reg_prefix <> name) {
    Ok(v) -> Ok(ffi.unsafe_coerce(v))
    Error(_) -> Error(Nil)
  }
}

pub fn component_all_names() -> List(String) {
  ffi.kv_keys_prefix(comp_reg_prefix)
  |> list.map(fn(k) { string.drop_start(k, string.length(comp_reg_prefix)) })
  |> list.sort(string.compare)
}

pub fn ctx_new(name: String, id: String) -> RenderCtx {
  RenderCtx(name: name, id: id, state: [], props: [], live: [], has_live: False)
}

pub fn ctx_state(ctx: RenderCtx, key: String, val: JVal) -> RenderCtx {
  RenderCtx(..ctx, state: list.key_set(ctx.state, key, val))
}

pub fn ctx_prop(ctx: RenderCtx, key: String, val: JVal) -> RenderCtx {
  RenderCtx(..ctx, props: list.key_set(ctx.props, key, val))
}

pub fn ctx_context(
  ctx: RenderCtx,
  state_key: String,
  ctx_key: String,
  default_val: JVal,
) -> #(JVal, RenderCtx) {
  let val = case context_get(ctx_key) {
    Ok(existing) -> existing
    Error(_) -> {
      context_set(ctx_key, default_val)
      default_val
    }
  }
  #(val, ctx_state(ctx, state_key, val))
}

pub fn ctx_live(
  ctx: RenderCtx,
  state_key: String,
  channels: List(String),
  initial: JVal,
  rpc_name: String,
  rpc_args: List(JVal),
) -> RenderCtx {
  let cur = batteries.live_current_cursor()
  let spec =
    JObj([
      #("channels", JArr(list.map(channels, fn(c) { JStr(c) }))),
      #("rpc", JStr(rpc_name)),
      #("args", JArr(rpc_args)),
      #("cursor", JInt(cur)),
    ])
  RenderCtx(
    ..ctx,
    state: list.key_set(ctx.state, state_key, initial),
    live: list.key_set(ctx.live, state_key, spec),
    has_live: True,
  )
}

pub fn reactive_text(idx: Int, val: String) -> String {
  let s = int.to_string(idx)
  "<!--pe:t:" <> s <> "-->" <> html.escape(val) <> "<!--/pe:t:" <> s <> "-->"
}

pub fn reactive_block(idx: Int, inner_html: String) -> String {
  let s = int.to_string(idx)
  "<!--pe:b:" <> s <> "-->" <> inner_html <> "<!--/pe:b:" <> s <> "-->"
}

pub fn collected_js() -> String {
  let cur: List(#(String, String)) = case ffi.pdict_get(comp_js_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
  cur
  |> list.reverse
  |> list.filter(fn(p) { p.1 != "" })
  |> list.map(fn(p) {
    // One whose code throws is reported by its name, and the others still work
    "window.__lyn&&window.__lyn.guard("
    <> json.encode(JStr(p.0))
    <> ",()=>{"
    <> p.1
    <> "\n});"
  })
  |> string.join("\n")
}

pub fn has_interactive() -> Bool {
  case ffi.pdict_get(comp_inter_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> False
  }
}

pub fn has_live() -> Bool {
  case ffi.pdict_get(comp_live_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> False
  }
}

pub fn render_component(
  comp_name: String,
  props: List(#(String, JVal)),
) -> RenderSignal {
  case component_get(comp_name) {
    Error(_) -> RenderError("Unknown component: " <> comp_name)
    Ok(entry) -> {
      let seq: Int = case ffi.pdict_get(comp_seq_key) {
        Ok(v) -> ffi.unsafe_coerce(v)
        Error(_) -> 0
      }
      let next_seq = seq + 1
      ffi.pdict_put(comp_seq_key, next_seq)
      let pe_id = "p" <> int.to_string(next_seq)
      let ctx0 = ctx_new(comp_name, pe_id)
      let #(sig, final_ctx) = entry.renderer(props, ctx0)
      case sig {
        RenderRedirect(_, _) | RenderNotFound(_) | RenderError(_) -> sig
        RenderOk(raw_html) ->
          case entry.is_interactive {
            False -> RenderOk(raw_html)
            True -> {
              ffi.pdict_put(comp_inter_key, True)
              case final_ctx.has_live {
                True -> ffi.pdict_put(comp_live_key, True)
                False -> Nil
              }
              case entry.minified_js != "" {
                True -> {
                  let cur_js: List(#(String, String)) = case
                    ffi.pdict_get(comp_js_key)
                  {
                    Ok(v) -> ffi.unsafe_coerce(v)
                    Error(_) -> []
                  }
                  case list.key_find(cur_js, comp_name) {
                    Ok(_) -> Nil
                    Error(_) ->
                      ffi.pdict_put(comp_js_key, [
                        #(comp_name, entry.minified_js),
                        ..with_parts(entry.parts, cur_js)
                      ])
                  }
                }
                False -> Nil
              }
              let base_payload = [
                #("state", JObj(final_ctx.state)),
                #("props", JObj(final_ctx.props)),
              ]
              let payload = case final_ctx.live {
                [] -> base_payload
                ls -> list.append(base_payload, [#("live", JObj(ls))])
              }
              let state_json = json.encode_html_safe(JObj(payload))
              let wrapped = inject_root_attrs(raw_html, pe_id, comp_name)
              RenderOk(
                wrapped
                <> "<script type=\"application/json\" data-pe-state=\""
                <> html.escape(pe_id)
                <> "\">"
                <> state_json
                <> "</script>",
              )
            }
          }
      }
    }
  }
}

/// The browser code of the components that another one shows, each once.
fn with_parts(
  names: List(String),
  js: List(#(String, String)),
) -> List(#(String, String)) {
  list.fold(names, js, fn(js, name) {
    let key = name <> " (part)"
    case list.key_find(js, key), component_get(name) {
      Error(_), Ok(entry) ->
        with_parts(entry.parts, [#(key, entry.nested_js), ..js])
      _, _ -> js
    }
  })
}

/// A component inside a block of another one: the browser takes it over with the block,
/// with the state it has here.
pub fn render_nested(
  comp_name: String,
  props: List(#(String, JVal)),
) -> RenderSignal {
  case component_get(comp_name) {
    Error(_) -> RenderError("Unknown component: " <> comp_name)
    Ok(entry) ->
      case entry.nested(props, ctx_new(comp_name, "")), entry.has_state {
        #(RenderOk(inner), ctx), True -> {
          let state = json.encode_html_safe(JObj(ctx.state))
          let mark = " data-pe-s=\"" <> html.escape(state) <> "\""
          RenderOk(mark_root(inner, mark))
        }
        #(signal, _), _ -> signal
      }
  }
}

fn inject_root_attrs(
  raw_html: String,
  pe_id: String,
  comp_name: String,
) -> String {
  mark_root(
    raw_html,
    " data-pe-id=\""
      <> html.escape(pe_id)
      <> "\" data-pe-comp=\""
      <> html.escape(comp_name)
      <> "\"",
  )
}

fn mark_root(raw_html: String, attrs: String) -> String {
  let trimmed = string.trim(raw_html)
  case is_single_root_element(trimmed) {
    True ->
      case ffi.regex_find_all(trimmed, "^(<[A-Za-z][A-Za-z0-9\\-]*)") {
        [[tag_open, ..], ..] ->
          tag_open
          <> attrs
          <> string.drop_start(trimmed, string.length(tag_open))
        _ ->
          "<div style=\"display:contents\""
          <> attrs
          <> ">"
          <> trimmed
          <> "</div>"
      }
    False ->
      "<div style=\"display:contents\"" <> attrs <> ">" <> trimmed <> "</div>"
  }
}

fn is_single_root_element(s: String) -> Bool {
  case
    string.starts_with(s, "<")
    && !string.starts_with(s, "<!")
    && !string.starts_with(s, "</")
  {
    False -> False
    True -> {
      // Fast balanced-depth check for outermost element
      let len = string.length(s)
      walk_root_depth(s, 0, len, 0)
    }
  }
}

fn walk_root_depth(s: String, i: Int, len: Int, depth: Int) -> Bool {
  case i >= len {
    True -> False
    False ->
      case find_char_from(s, "<", i) {
        Error(_) -> False
        Ok(lt) ->
          case string.slice(s, lt, 4) == "<!--" {
            True ->
              case find_substr_from(s, "-->", lt + 4) {
                Ok(ce) -> walk_root_depth(s, ce + 3, len, depth)
                Error(_) -> False
              }
            False ->
              case find_char_from(s, ">", lt + 1) {
                Error(_) -> False
                Ok(gt) -> {
                  let tag = string.slice(s, lt, gt - lt + 1)
                  case string.starts_with(tag, "</") {
                    True -> {
                      let nd = depth - 1
                      case nd == 0 {
                        True ->
                          string.trim(string.slice(s, gt + 1, len - gt - 1))
                          == ""
                        False ->
                          case nd < 0 {
                            True -> False
                            False -> walk_root_depth(s, gt + 1, len, nd)
                          }
                      }
                    }
                    False -> {
                      let self_close = string.ends_with(tag, "/>")
                      let is_void = is_void_open_tag(tag)
                      let nd = case self_close || is_void {
                        True -> depth
                        False -> depth + 1
                      }
                      case nd == 0 {
                        True ->
                          string.trim(string.slice(s, gt + 1, len - gt - 1))
                          == ""
                        False -> walk_root_depth(s, gt + 1, len, nd)
                      }
                    }
                  }
                }
              }
          }
      }
  }
}

fn is_void_open_tag(tag: String) -> Bool {
  let inner = string.drop_start(tag, 1)
  let name =
    inner
    |> string.split(" ")
    |> list.first
    |> fn(r) {
      case r {
        Ok(n) -> string.replace(string.replace(n, ">", ""), "/", "")
        Error(_) -> ""
      }
    }
    |> string.lowercase
  list.contains(
    [
      "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta",
      "param", "source", "track", "wbr",
    ],
    name,
  )
}

fn find_char_from(s: String, needle: String, start: Int) -> Result(Int, Nil) {
  let sub = string.slice(s, start, string.length(s) - start)
  case string.split_once(sub, needle) {
    Ok(#(before, _)) -> Ok(start + string.length(before))
    Error(_) -> Error(Nil)
  }
}

fn find_substr_from(s: String, needle: String, start: Int) -> Result(Int, Nil) {
  find_char_from(s, needle, start)
}

// --- Full HTML Document Assembler ---

pub fn document(
  body_html: String,
  title: String,
  head_tags: List(String),
  component_js: String,
  interactive: Bool,
  live: Bool,
  navigation: String,
  rpc_path: String,
  runtime_path: String,
  hmr_path: String,
  layout_chain: List(String),
  csp_nonce: String,
) -> String {
  let ver = runtime_version()
  let nonce_attr = case csp_nonce == "" {
    True -> ""
    False -> " nonce=\"" <> html.escape(csp_nonce) <> "\""
  }
  let eff_title = case title == "" {
    True -> "Lyn-Gleam App"
    False -> title
  }
  let base_heads = [
    "<meta charset=\"utf-8\">",
    "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">",
    "<title>" <> html.escape(eff_title) <> "</title>",
    "<style" <> nonce_attr <> ">lyn-slot{display:contents}</style>",
    "<meta name=\"lyn-rpc\" content=\"" <> html.escape(rpc_path) <> "\">",
    "<meta name=\"lyn-navigation\" content=\""
      <> html.escape(navigation)
      <> "\">",
  ]
  let base_heads = case layout_chain {
    [] -> base_heads
    lc ->
      list.append(base_heads, [
        "<meta name=\"lyn-layouts\" content=\""
        <> html.escape(string.join(lc, ","))
        <> "\">",
      ])
  }
  let base_heads = case hmr_path == "" {
    True -> base_heads
    False ->
      list.append(base_heads, [
        "<meta name=\"lyn-hmr\" content=\"" <> html.escape(hmr_path) <> "\">",
      ])
  }
  let csrf = auth.csrf_token()
  let base_heads = case csrf == "" {
    True -> base_heads
    False ->
      list.append(base_heads, [
        "<meta name=\"csrf-token\" content=\"" <> html.escape(csrf) <> "\">",
      ])
  }
  let base_heads = case permissions.is_active() {
    False -> base_heads
    True -> {
      let p_json =
        json.encode(
          JArr(list.map(permissions.effective_permissions(), fn(p) { JStr(p) })),
        )
      list.append(base_heads, [
        "<meta name=\"lyn-permissions\" content=\""
        <> html.escape(p_json)
        <> "\">",
      ])
    }
  }
  let all_heads = list.append(base_heads, head_tags)

  let needs_rt = interactive || navigation == "spa" || hmr_path != ""
  let s1 = case needs_rt {
    True ->
      "\n<script src=\""
      <> html.escape(runtime_path)
      <> "?v="
      <> html.escape(ver)
      <> "\" data-lyn-runtime"
      <> nonce_attr
      <> "></script>"
    False -> ""
  }
  let s2 = case navigation == "spa" {
    True ->
      "\n<script src=\""
      <> html.escape(runtime_path)
      <> "?part=nav&amp;v="
      <> html.escape(ver)
      <> "\" data-lyn-runtime"
      <> nonce_attr
      <> "></script>"
    False -> ""
  }
  let s3 = case hmr_path != "" {
    True ->
      "\n<script data-lyn-runtime"
      <> nonce_attr
      <> ">window.__lyn&&(window.__lyn.hmrPoll=true,window.__lyn.hmrInterval=2000);</script>"
      <> "\n<script src=\""
      <> html.escape(runtime_path)
      <> "?part=hmr&amp;v="
      <> html.escape(ver)
      <> "\" data-lyn-runtime"
      <> nonce_attr
      <> "></script>"
    False -> ""
  }
  let s4 = case component_js != "" {
    True -> {
      let prelude = inline_prelude(component_js, live)
      let full = case prelude == "" {
        True -> component_js
        False -> prelude <> "\n" <> component_js
      }
      let safe =
        full
        |> string.replace("</script", "<\\/script")
        |> string.replace("</SCRIPT", "<\\/SCRIPT")
      "\n<script data-lyn-components"
      <> nonce_attr
      <> ">\n"
      <> safe
      <> "\n</script>"
    }
    False -> ""
  }
  "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n"
  <> string.join(all_heads, "\n")
  <> "\n</head>\n<body>\n"
  <> body_html
  <> s1
  <> s2
  <> s3
  <> s4
  <> "\n</body>\n</html>"
}
