//// LynProject: `lyn.json` configuration, recursive `.lyngl` discovery,
//// file-based + `@Route` compilation & incremental mtime caching, and
//// generic BEAM `boot_module` dynamic loader (zero demos inside `src/`).

import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/auth
import lyn/compiler.{type CompiledFile}
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/json.{JArr, JObj}
import lyn/lang.{type CompileError}
import lyn/middleware
import lyn/routing.{type RouteTable, RouteTable}
import lyn/rpc
import lyn/ssr

pub type ProjectConfig {
  ProjectConfig(
    root_dir: String,
    sources: List(String),
    pages_dir: String,
    public_dir: String,
    cache_dir: String,
    navigation: String,
    boot_module: String,
  )
}

const mtime_prefix = "proj_mtime:"

pub fn load_config(root_dir: String) -> ProjectConfig {
  let root = strip_trailing_slash(root_dir)
  let cfg_path = root <> "/lyn.json"
  let parsed = case ffi.read_file_utf8(cfg_path) {
    Ok(raw) ->
      case json.parse(raw) {
        Ok(v) -> v
        Error(_) -> JObj([])
      }
    Error(_) -> JObj([])
  }
  let sources = case json.get(parsed, "sources") {
    JArr(items) ->
      items
      |> list.map(json.as_str)
      |> list.filter(fn(s) { s != "" })
    _ -> ["ui/pages", "ui/components", "src"]
  }
  let pages_dir = json.get_str(parsed, "pages", "ui/pages")
  let public_dir = json.get_str(parsed, "public", "public")
  let cache_dir = json.get_str(parsed, "cache", ".lyn-cache")
  let navigation = json.get_str(parsed, "navigation", "spa")
  let boot_module = json.get_str(parsed, "boot_module", "")
  ProjectConfig(
    root_dir: root,
    sources: sources,
    pages_dir: pages_dir,
    public_dir: public_dir,
    cache_dir: cache_dir,
    navigation: navigation,
    boot_module: boot_module,
  )
}

fn strip_trailing_slash(s: String) -> String {
  case exact.length(s) > 1 && string.ends_with(s, "/") {
    True -> strip_trailing_slash(exact.drop_end(s, 1))
    False -> s
  }
}

pub fn resolve_path(root: String, rel: String) -> String {
  case string.starts_with(rel, "/") {
    True -> rel
    False -> root <> "/" <> rel
  }
}

/// Recursively discover all `*.lyngl` files under configured source dirs.
pub fn discover_lyngl_files(cfg: ProjectConfig) -> List(String) {
  let dirs =
    list.map(cfg.sources, fn(s) { resolve_path(cfg.root_dir, s) })
    |> list.unique
  let pages_abs = resolve_path(cfg.root_dir, cfg.pages_dir)
  let all_dirs = case list.contains(dirs, pages_abs) {
    True -> dirs
    False -> [pages_abs, ..dirs]
  }
  all_dirs
  |> list.flat_map(fn(d) { walk_lyngl([d], []) })
  |> list.unique
  |> list.sort(string.compare)
}

fn walk_lyngl(queue: List(String), acc: List(String)) -> List(String) {
  case queue {
    [] -> acc
    [dir, ..rest] ->
      case ffi.is_dir(dir) {
        False -> walk_lyngl(rest, acc)
        True ->
          case ffi.list_dir(dir) {
            Error(_) -> walk_lyngl(rest, acc)
            Ok(names) -> {
              let #(nq, na) =
                list.fold(names, #(rest, acc), fn(st, name) {
                  let #(q, a) = st
                  let skip =
                    list.contains(
                      [
                        "node_modules", "vendor", ".git", "build", ".lyn-cache",
                        "storage", "data",
                      ],
                      name,
                    )
                  case skip {
                    True -> st
                    False -> {
                      let full = dir <> "/" <> name
                      case ffi.is_dir(full) {
                        True -> #(list.append(q, [full]), a)
                        False ->
                          case string.ends_with(name, ".lyngl") {
                            True -> #(q, [full, ..a])
                            False -> st
                          }
                      }
                    }
                  }
                })
              walk_lyngl(nq, na)
            }
          }
      }
  }
}

/// Compiles all `.lyngl` files of a project, without running it.
pub fn check(cfg: ProjectConfig) -> Result(#(Int, Int), List(CompileError)) {
  use compiled <- result.map(compile(cfg))
  #(
    list.length(compiled),
    list.length(list.flat_map(compiled, fn(f) { f.components })),
  )
}

/// As check, with the text that an editor has for one of the files.
pub fn check_text(
  cfg: ProjectConfig,
  file: String,
  text: String,
) -> Result(Nil, List(CompileError)) {
  compile_with(cfg, fn(f) {
    case f == file {
      True -> Ok(text)
      False -> ffi.read_file_utf8(f)
    }
  })
  |> result.replace(Nil)
}

fn compile(
  cfg: ProjectConfig,
) -> Result(List(CompiledFile), List(CompileError)) {
  compile_with(cfg, ffi.read_file_utf8)
}

fn compile_with(
  cfg: ProjectConfig,
  read: fn(String) -> Result(String, String),
) -> Result(List(CompiledFile), List(CompileError)) {
  let files = discover_lyngl_files(cfg)
  let #(sources, errs) =
    result.partition(
      list.map(files, fn(f) {
        read(f)
        |> result.map(fn(src) { #(f, src) })
        |> result.map_error(lang.CompileError(f, 1, 1, _))
      }),
    )
  case errs {
    [] -> {
      use compiled <- result.try(compiler.compile_all(
        list.reverse(sources),
        known(cfg),
      ))
      case idle_guards(cfg, compiled) {
        [] -> Ok(compiled)
        errs -> Error(errs)
      }
    }
    _ -> Error(errs)
  }
}

/// A request asks the guards of its page. Those on a layout, or on a component that
/// other pages use as a tag, would look as if they protected something.
fn idle_guards(
  cfg: ProjectConfig,
  files: List(CompiledFile),
) -> List(CompileError) {
  let pages = resolve_path(cfg.root_dir, cfg.pages_dir)
  use f <- list.flat_map(files)
  let first = case is_page_file(f.file, pages), f.components {
    True, [c, ..] -> c.name
    _, _ -> ""
  }
  use c <- list.filter_map(f.components)
  case c.attrs == rpc.empty_attrs() || c.routes != [] || c.name == first {
    True -> Error(Nil)
    False ->
      Ok(lang.CompileError(
        f.file,
        c.line,
        1,
        c.name
          <> " isn't a page, so its guards are never asked: put them on the pages and server functions",
      ))
  }
}

/// Layouts, the page for what isn't found, and files that start with _ have no address.
pub fn is_page_file(file: String, pages: String) -> Bool {
  let base = string.lowercase(basename_no_ext(file))
  is_under_dir(file, pages)
  && !list.contains(["layout", "not_found", "notfound", "404"], base)
  && !string.starts_with(base, "_")
}

/// The functions that the project's Gleam code gives to its pages: those registered
/// now, and those whose registration is in the source (for a check without running it).
fn known(cfg: ProjectConfig) -> compiler.Known {
  let sources =
    gleam_files([cfg.root_dir <> "/src"], [])
    |> list.filter_map(ffi.read_file_utf8)
  let named = fn(pattern) {
    list.flat_map(sources, ffi.regex_find_all(_, pattern)) |> list.flatten
  }
  // a name that isn't written there, as in a loop over names: which ones exist shows only when the app runs
  let names = fn(function, now) {
    let start = function <> "\\(\\s*"
    case list.any(sources, ffi.regex_match(_, start <> "[^\"\\s]")) {
      True -> Error(Nil)
      False -> Ok(list.unique(list.append(now, named(start <> "\"([^\"]+)\""))))
    }
  }
  compiler.Known(
    server_fns: list.unique(
      list.flatten([
        // those of the pages are found while compiling
        rpc.all()
          |> list.filter(fn(r) { !string.ends_with(r.source_file, ".lyngl") })
          |> list.map(fn(r) { r.name }),
        named("rpc\\w*\\(\\s*\"([A-Za-z0-9_]+)\""),
        named("RpcSpec\\(\\s*(?:name:\\s*)?\"([A-Za-z0-9_]+)\""),
      ]),
    ),
    call_fns: names("register_fn", ssr.registered_fns()),
    middlewares: names("register_named", middleware.names()),
    gates: names("define_gate", auth.gate_names()),
  )
}

pub fn gleam_files(dirs: List(String), acc: List(String)) -> List(String) {
  case dirs {
    [] -> acc
    [dir, ..rest] -> {
      let all =
        result.unwrap(ffi.list_dir(dir), [])
        |> list.map(fn(n) { dir <> "/" <> n })
      let #(inner, files) = list.partition(all, ffi.is_dir)
      gleam_files(
        list.append(rest, inner),
        list.append(acc, list.filter(files, string.ends_with(_, ".gleam"))),
      )
    }
  }
}

/// Compile & register all `.lyngl` files into a RouteTable (preserving existing REST endpoints).
/// Uses per-file mtime cache so hot-mode checks are O(stat) when unchanged.
pub fn refresh(
  proj_id: String,
  cfg: ProjectConfig,
  existing_routes: RouteTable,
  force: Bool,
) -> Result(#(RouteTable, Bool), List(CompileError)) {
  let files = discover_lyngl_files(cfg)
  // a component's attributes matter to the files that use it, so files compile together
  let stamp = list.map(files, fn(f) { #(f, ffi.file_mtime(f)) })
  let key = mtime_prefix <> proj_id
  let same = case force, ffi.kv_get(key) {
    False, Ok(v) -> ffi.unsafe_coerce(v) == stamp
    _, _ -> False
  }
  case same {
    True -> Ok(#(existing_routes, False))
    False -> {
      case compile(cfg) {
        Error(errs) -> Error(errs)
        Ok(compiled_list) -> {
          ffi.kv_put(key, stamp)
          let pages_abs = resolve_path(cfg.root_dir, cfg.pages_dir)
          // Start fresh page table while preserving all REST endpoints
          let tbl0 =
            RouteTable(
              pages: [],
              endpoints: existing_routes.endpoints,
              root_layout: "",
              not_found: "",
              navigation_mode: cfg.navigation,
            )
          // Pass 1: Register all compiled components + explicit @Route pages + collect dir layouts
          let #(tbl1, dir_layouts, root_layout, not_found) =
            list.fold(compiled_list, #(tbl0, [], "", ""), fn(acc, cf) {
              let #(t, dls, rl, nf) = acc
              let t2 = compiler.register_compiled_file(cf, t)
              case is_under_dir(cf.file, pages_abs), cf.components {
                True, [first, ..] -> {
                  let rel = rel_path(cf.file, pages_abs)
                  let base = string.lowercase(basename_no_ext(rel))
                  let dir = parent_dir(rel)
                  case base {
                    "layout" ->
                      case dir == "" {
                        True -> #(t2, dls, first.name, nf)
                        False -> #(
                          t2,
                          list.key_set(dls, dir, first.name),
                          rl,
                          nf,
                        )
                      }
                    "not_found" | "notfound" | "404" -> #(
                      t2,
                      dls,
                      rl,
                      first.name,
                    )
                    _ -> #(t2, dls, rl, nf)
                  }
                }
                _, _ -> #(t2, dls, rl, nf)
              }
            })
          // Pass 2: Register file-based routes for files under pages_dir (unless layout/not_found or already @Route)
          let tbl2 =
            list.fold(compiled_list, tbl1, fn(t, cf) {
              case is_under_dir(cf.file, pages_abs), cf.components {
                True, [first, ..] -> {
                  let rel = rel_path(cf.file, pages_abs)
                  case is_page_file(cf.file, pages_abs) {
                    False -> t
                    True -> {
                      let layouts = collect_layouts_for(rel, dir_layouts)
                      let ptypes =
                        list.map(first.params, fn(p) { #(p.name, p.param_type) })
                      case first.routes != [] {
                        True ->
                          // Ensure explicit @Route pages under pages_dir inherit directory layouts
                          list.fold(first.routes, t, fn(tt, r) {
                            routing.add_page(
                              tt,
                              r,
                              first.name,
                              layouts,
                              first.attrs,
                              first.params,
                              ptypes,
                              cf.file,
                            )
                          })
                        False -> {
                          let pat = routing.file_path_to_pattern(rel)
                          routing.add_page(
                            t,
                            pat,
                            first.name,
                            layouts,
                            first.attrs,
                            first.params,
                            ptypes,
                            cf.file,
                          )
                        }
                      }
                    }
                  }
                }
                _, _ -> t
              }
            })
          let tbl3 =
            RouteTable(..tbl2, root_layout: root_layout, not_found: not_found)
          rpc.set_exposed(
            cfg.root_dir,
            compiler.called_functions(compiled_list),
          )
          // Optionally cache compiled JS under cache_dir
          write_build_cache(cfg, compiled_list)
          Ok(#(tbl3, True))
        }
      }
    }
  }
}

pub fn is_under_dir(file: String, dir: String) -> Bool {
  let pfx = strip_trailing_slash(dir) <> "/"
  string.starts_with(file, pfx)
}

pub fn rel_path(file: String, dir: String) -> String {
  let pfx = strip_trailing_slash(dir) <> "/"
  case string.starts_with(file, pfx) {
    True -> exact.drop_start(file, exact.length(pfx))
    False -> file
  }
}

pub fn basename_no_ext(path: String) -> String {
  let name = case exact.split(path, "/") |> list.reverse {
    [last, ..] -> last
    [] -> path
  }
  case string.ends_with(name, ".lyngl") {
    True -> exact.drop_end(name, 6)
    False -> name
  }
}

pub fn parent_dir(rel: String) -> String {
  case exact.split(rel, "/") |> list.reverse {
    [_file] -> ""
    [_file, ..rest] -> string.join(list.reverse(rest), "/")
    [] -> ""
  }
}

pub fn collect_layouts_for(
  rel: String,
  dir_layouts: List(#(String, String)),
) -> List(String) {
  let parts = case exact.split(rel, "/") |> list.reverse {
    [_file, ..rest] -> list.reverse(rest)
    [] -> []
  }
  collect_layout_prefixes(parts, "", dir_layouts, [])
}

fn collect_layout_prefixes(
  parts: List(String),
  cur: String,
  dir_layouts: List(#(String, String)),
  acc: List(String),
) -> List(String) {
  case parts {
    [] -> list.reverse(acc)
    [seg, ..rest] -> {
      let next = case cur == "" {
        True -> seg
        False -> cur <> "/" <> seg
      }
      let acc2 = case list.key_find(dir_layouts, next) {
        Ok(name) -> [name, ..acc]
        Error(_) -> acc
      }
      collect_layout_prefixes(rest, next, dir_layouts, acc2)
    }
  }
}

fn write_build_cache(cfg: ProjectConfig, files: List(CompiledFile)) -> Nil {
  let cache_abs = resolve_path(cfg.root_dir, cfg.cache_dir)
  case ffi.mkdir_p(cache_abs) {
    Error(_) -> Nil
    Ok(_) ->
      list.each(files, fn(cf) {
        list.each(cf.components, fn(comp) {
          case comp.is_interactive && comp.minified_js != "" {
            True -> {
              let _ =
                ffi.write_file_utf8(
                  cache_abs <> "/" <> comp.name <> ".js",
                  comp.minified_js,
                )
              case comp.source_map != "" {
                True -> {
                  let _ =
                    ffi.write_file_utf8(
                      cache_abs <> "/" <> comp.name <> ".js.map",
                      comp.source_map,
                    )
                  Nil
                }
                False -> Nil
              }
            }
            False -> Nil
          }
        })
      })
  }
}

/// Generic BEAM dynamic project boot loader.
/// If a project defines `boot_module` in `lyn.json` (and has a `gleam.toml`),
/// ensures its BEAM artifacts are built, adds all `build/dev/erlang/*/ebin` dirs
/// to the Erlang code path, and invokes `<boot_module>:boot(app_id, root_dir)`.
pub fn load_project_boot(
  app_id: String,
  cfg: ProjectConfig,
) -> Result(Nil, String) {
  case cfg.boot_module == "" {
    True -> Ok(Nil)
    False -> {
      let toml = cfg.root_dir <> "/gleam.toml"
      let build_erlang = cfg.root_dir <> "/build/dev/erlang"
      // `gleam build` is quick when nothing changed, and without it the app would run
      // on old code. A server without the gleam tool runs what was built before.
      let built = has_beam_for(build_erlang, cfg.boot_module)
      let can_build =
        ffi.file_exists(toml)
        && { ffi.has_program("gleam") || !built }
        && env.get("LYN_PREBUILT", "") != "1"
      let build_res = case can_build {
        False -> Ok(Nil)
        True -> {
          let #(code, out) = ffi.run_in(cfg.root_dir, "gleam", ["build"])
          case code == 0 {
            True -> Ok(Nil)
            False ->
              Error(
                "Failed to compile project boot module ("
                <> cfg.boot_module
                <> "): "
                <> out,
              )
          }
        }
      }
      case build_res {
        Error(e) -> Error(e)
        Ok(_) -> {
          load_all_ebin_dirs(build_erlang)
          ffi.call_dynamic_boot(cfg.boot_module, app_id, cfg.root_dir)
        }
      }
    }
  }
}

fn has_beam_for(build_erlang: String, mod_name: String) -> Bool {
  case ffi.is_dir(build_erlang) {
    False -> False
    True ->
      case ffi.list_dir(build_erlang) {
        Error(_) -> False
        Ok(pkgs) ->
          list.any(pkgs, fn(p) {
            ffi.file_exists(
              build_erlang <> "/" <> p <> "/ebin/" <> mod_name <> ".beam",
            )
          })
      }
  }
}

fn load_all_ebin_dirs(build_erlang: String) -> Nil {
  case ffi.list_dir(build_erlang) {
    Error(_) -> Nil
    Ok(pkgs) ->
      list.each(pkgs, fn(p) {
        let ebin = build_erlang <> "/" <> p <> "/ebin"
        case ffi.is_dir(ebin) {
          True -> {
            let _ = ffi.load_beam_dir(ebin)
            Nil
          }
          False -> Nil
        }
      })
  }
}

pub fn format_compile_errors(errs: List(CompileError)) -> String {
  errs
  |> list.map(fn(e) {
    e.file <> ":" <> int.to_string(e.line) <> ": " <> e.message
  })
  |> string.join("\n")
}
