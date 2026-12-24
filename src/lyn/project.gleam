//// A Lyn project: finding its `.lyngl` files (recursively, in lyn.json's folders),
//// file-based + `@Route` compilation & incremental mtime caching, and
//// starting its own Gleam code (lyn.json's `bootstrap`).

import gleam/bool
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import lyn/admin_item
import lyn/auth
import lyn/compiler.{type CompiledFile}
import lyn/config
import lyn/crud_rows
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/lang.{type CompileError}
import lyn/middleware
import lyn/routing.{type RouteTable, RouteTable}
import lyn/rpc
import lyn/source_file
import lyn/ssr

pub type ProjectConfig =
  config.ProjectConfig

const mtime_prefix = "proj_mtime:"

const facts_prefix = "proj_facts:"

/// What the last compilation found, for Studio.
pub type Facts {
  Facts(
    files: List(String),
    components: Int,
    /// Those with browser code
    interactive: Int,
    /// The files' own server functions: name and line
    functions: List(#(String, Int)),
    /// Which files' browser code calls a server function
    callers: List(#(String, String)),
  )
}

pub fn facts(root_dir: String) -> Facts {
  case ffi.kv_get(facts_prefix <> root_dir) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> Facts([], 0, 0, [], [])
  }
}

fn facts_of(files: List(CompiledFile)) -> Facts {
  let components = list.flat_map(files, fn(f) { f.components })
  Facts(
    files: list.map(files, fn(f) { f.file }),
    components: list.length(components),
    interactive: list.count(components, fn(c) { c.is_interactive }),
    functions: list.flat_map(files, fn(f) {
      list.map(f.server_fns, fn(s) { #(s.name, s.line) })
    }),
    callers: list.flat_map(files, fn(f) {
      compiler.called_functions([f]) |> list.map(fn(name) { #(name, f.file) })
    }),
  )
}

pub fn load_config(root_dir: String) -> ProjectConfig {
  config.load(root_dir)
}

pub fn resolve_path(root: String, rel: String) -> String {
  config.resolve(root, rel)
}

/// The source files in the configured folders and those below them.
pub fn discover_lyngl_files(cfg: ProjectConfig) -> List(String) {
  let dirs =
    list.map(cfg.sources, fn(s) { resolve_path(cfg.root_dir, s) })
    |> list.unique
  let pages_abs = resolve_path(cfg.root_dir, cfg.pages_dir)
  let all_dirs = case pages_abs == "" || list.contains(dirs, pages_abs) {
    True -> dirs
    False -> [pages_abs, ..dirs]
  }
  all_dirs
  |> list.flat_map(fn(d) { walk_sources([d], []) })
  |> list.unique
  |> list.sort(string.compare)
}

fn walk_sources(queue: List(String), acc: List(String)) -> List(String) {
  case queue {
    [] -> acc
    [dir, ..rest] ->
      case ffi.is_dir(dir) {
        False -> walk_sources(rest, acc)
        True ->
          case ffi.list_dir(dir) {
            Error(_) -> walk_sources(rest, acc)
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
                          case source_file.is(name) {
                            True -> #(q, [full, ..a])
                            False -> st
                          }
                      }
                    }
                  }
                })
              walk_sources(nq, na)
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
      case list.append(idle_guards(cfg, compiled), crowded(cfg, compiled)) {
        [] -> Ok(compiled)
        errs -> Error(errs)
      }
    }
    _ -> Error(errs)
  }
}

/// Checks a file that isn't in the project yet as a part of it. Only what is wrong in
/// that file counts: a mistake in another one is no reason to refuse it.
pub fn check_new(
  cfg: ProjectConfig,
  file: String,
  source: String,
) -> Result(Nil, List(CompileError)) {
  let others =
    discover_lyngl_files(cfg)
    |> list.filter(fn(f) { f != file })
    |> list.filter_map(fn(f) {
      use text <- result.try(ffi.read_file_utf8(f) |> result.replace_error(Nil))
      lang.parse_file(text, f)
      |> result.replace(#(f, text))
      |> result.replace_error(Nil)
    })
  // (the last one, so that a name that is there twice is this file's mistake)
  case
    compiler.compile_all(list.append(others, [#(file, source)]), known(cfg))
  {
    Ok(compiled) -> own_mistakes(crowded(cfg, compiled), file)
    Error(errs) -> own_mistakes(errs, file)
  }
}

fn own_mistakes(
  errs: List(CompileError),
  file: String,
) -> Result(Nil, List(CompileError)) {
  case list.filter(errs, fn(e) { e.file == file }) {
    [] -> Ok(Nil)
    own -> Error(own)
  }
}

/// Two pages at one address, two layouts or two pages for what isn't found in one folder:
/// only one of them would ever be shown. Each error names both files.
fn crowded(
  cfg: ProjectConfig,
  files: List(CompiledFile),
) -> List(CompileError) {
  let pages = resolve_path(cfg.root_dir, cfg.pages_dir)
  let places =
    list.flat_map(files, fn(f) {
      let is_page = is_page_file(f.file, pages)
      let rel = rel_path(f.file, pages)
      use c, i <- list.index_map(f.components)
      let types = list.map(c.params, fn(p) { #(p.name, p.param_type) })
      let addresses = case c.routes, is_page && i == 0 {
        [], True -> [routing.file_path_to_pattern(rel)]
        routes, _ -> routes
      }
      let of_folder = case i == 0 && !is_page && is_under_dir(f.file, pages) {
        False -> []
        True ->
          case string.lowercase(basename_no_ext(rel)) {
            "layout" -> [
              #("layout in " <> parent_dir(rel), fn(first) {
                "This folder has a layout already: " <> first
              }),
            ]
            "not_found" | "notfound" | "404" -> [
              #("404 in " <> parent_dir(rel), fn(first) {
                "This folder has a page for what isn't found already: " <> first
              }),
            ]
            _ -> []
          }
      }
      list.map(addresses, fn(a) {
        #(routing.shape(a, types), fn(first) {
          c.name
          <> " has the address "
          <> routing.normalize_pattern(a)
          <> ", and so has the page in "
          <> first
        })
      })
      |> list.append(of_folder)
      |> list.map(fn(place) { #(place.0, #(f.file, c.name, c.line, place.1)) })
    })
    |> list.flatten
  use #(place, #(file, name, line, says)) <- list.filter_map(places)
  case list.key_find(places, place) {
    Ok(#(first_file, first, _, _)) if first != name || first_file != file ->
      Ok(lang.CompileError(
        file,
        line,
        1,
        says(rel_path(first_file, cfg.root_dir)),
      ))
    _ -> Error(Nil)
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
          |> list.filter(fn(r) { !source_file.is(r.source_file) })
          |> list.map(fn(r) { r.name }),
        named("rpc\\w*\\(\\s*\"([A-Za-z0-9_]+)\""),
        named("RpcSpec\\(\\s*(?:name:\\s*)?\"([A-Za-z0-9_]+)\""),
      ]),
    ),
    call_fns: names(
      "register_fn",
      list.append(crud_rows.names, ssr.registered_fns()),
    ),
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
  // (the size: a file's time has whole seconds, and an editor saves twice in one)
  let stamp =
    list.map(files, fn(f) { #(f, ffi.file_mtime(f), ffi.file_size(f)) })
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
              app_name: shown_name(cfg),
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
          ffi.kv_put(facts_prefix <> cfg.root_dir, facts_of(compiled_list))
          admin_item.set_functions(
            cfg.root_dir,
            compiler.admin_functions(compiled_list),
          )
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
  dir != "" && string.starts_with(file, config.strip_trailing_slash(dir) <> "/")
}

pub fn rel_path(file: String, dir: String) -> String {
  let pfx = config.strip_trailing_slash(dir) <> "/"
  case string.starts_with(file, pfx) {
    True -> exact.drop_start(file, exact.length(pfx))
    False -> file
  }
}

pub fn basename_no_ext(path: String) -> String {
  source_file.name(path)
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

/// Runs lyn.json's `bootstrap`: builds the project's Gleam code when it has a
/// `gleam.toml`, adds its compiled packages to the code path, and calls
/// `boot(app_id, project_dir)` of that module.
pub fn load_project_boot(
  app_id: String,
  cfg: ProjectConfig,
) -> Result(Nil, String) {
  use <- bool.guard(cfg.bootstrap == "", Ok(Nil))
  let module = config.module_of(cfg.bootstrap)
  let build_erlang = cfg.root_dir <> "/build/dev/erlang"
  // `gleam build` is quick when nothing changed, and without it the app would run
  // on old code. A server without the gleam tool runs what was built before.
  let built = beam_folder(build_erlang, module) != Error(Nil)
  let there = ffi.is_file(cfg.root_dir <> "/" <> cfg.bootstrap)
  use <- bool.guard(
    !built && !there,
    Error("lyn.json's bootstrap doesn't exist: " <> cfg.bootstrap),
  )
  let can_build =
    ffi.is_file(cfg.root_dir <> "/gleam.toml")
    && { ffi.has_program("gleam") || !built }
    && env.get("LYN_PREBUILT", "") != "1"
  use _ <- result.try(case can_build {
    False -> Ok(Nil)
    True ->
      case ffi.run_in(cfg.root_dir, "gleam", ["build"]) {
        #(0, _) -> Ok(Nil)
        #(_, out) -> Error("The app's Gleam code doesn't build:\n" <> out)
      }
  })
  load_all_ebin_dirs(build_erlang)
  case beam_folder(build_erlang, module) {
    Ok(ebin) -> ffi.call_dynamic_boot(ebin, module, app_id, cfg.root_dir)
    Error(_) ->
      Error(
        cfg.bootstrap
        <> " isn't compiled: the project needs a gleam.toml (`lyngl new` writes one)",
      )
  }
}

fn beam_folder(build_erlang: String, module: String) -> Result(String, Nil) {
  result.unwrap(ffi.list_dir(build_erlang), [])
  |> list.map(fn(package) { build_erlang <> "/" <> package <> "/ebin" })
  |> list.find(fn(ebin) { ffi.is_file(ebin <> "/" <> module <> ".beam") })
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

fn last_of(path: String) -> String {
  result.unwrap(list.last(exact.split(path, "/")), "")
}

/// lyn.json's name, else .env's APP_NAME, else the folder's.
fn shown_name(cfg: ProjectConfig) -> String {
  case cfg.name, env.get("APP_NAME", "") {
    "", "" ->
      last_of(case cfg.root_dir {
        "" | "." -> ffi.cwd()
        root -> root
      })
    "", name -> name
    name, _ -> name
  }
}

pub fn format_compile_errors(errs: List(CompileError)) -> String {
  errs
  |> list.map(fn(e) {
    e.file <> ":" <> int.to_string(e.line) <> ": " <> e.message
  })
  |> string.join("\n")
}
