//// Lyn Studio (`/_lyn/studio`): the same page and the same API as in every Lyn port. The
//// page is priv/ui/studio.html with the component graph (priv/ui/studio-graph.js) put
//// in; this module answers its API.
////
//// Who gets in, in this order:
////  1. Development only: off in production unless the app turns it on, with a guard.
////  2. Host: localhost, *.localhost, an IP address, or a name the developer allowed
////     (LYN_STUDIO_HOSTS). DNS rebinding can't use any of those. With a guard and no
////     allowed names, Host isn't checked.
////  3. Not for another site's page: `Sec-Fetch-Site: cross-site`, or an Origin that isn't
////     this host, is refused.
////  4. With a guard, whom it lets in; without one only this computer
////     (`visitor.is_local`).
//// Then each action is a read, a studio call (X-Lyn-Studio: 1, and nothing says another
//// site sent it), a mutation (POST and a studio call) or a frame (Sec-Fetch-Site:
//// same-origin).

import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import lyn/activity
import lyn/auth
import lyn/batteries
import lyn/config
import lyn/crud
import lyn/db
import lyn/dev_json.{type Refused, Refused}
import lyn/env
import lyn/exact
import lyn/ffi
import lyn/graph
import lyn/html
import lyn/http.{type Request, type Response}
import lyn/json.{type JVal, JArr, JBool, JFloat, JInt, JNull, JObj, JStr}
import lyn/mask
import lyn/middleware.{type Middleware}
import lyn/port_info
import lyn/profiler
import lyn/project.{type ProjectConfig}
import lyn/routing.{type RouteTable}
import lyn/rpc.{type RouteAttrs}
import lyn/sandbox
import lyn/service
import lyn/source_file
import lyn/sql_guard
import lyn/ui_kit
import lyn/visitor

pub type StudioConfig {
  StudioConfig(
    profiler_id: String,
    /// "" when the Admin Console is off.
    admin_prefix: String,
    /// Names besides those of LYN_STUDIO_HOSTS.
    allowed_hosts: List(String),
    /// Decides who gets in, instead of "only this computer".
    guard: Option(fn(Request) -> Bool),
    /// Studio in production, too: only with a guard.
    in_production: Bool,
    middlewares: List(Middleware),
  )
}

pub fn default_config(profiler_id: String) -> StudioConfig {
  StudioConfig(
    profiler_id: profiler_id,
    admin_prefix: "",
    allowed_hosts: [],
    guard: None,
    in_production: False,
    middlewares: [],
  )
}

/// The names that Studio and hot reloading answer to besides localhost and IP addresses.
pub fn allowed_hosts(extra: List(String)) -> List(String) {
  // (LYN_ALLOWED_HOSTS is the older name)
  visitor.allowed_hosts(
    "LYN_STUDIO_HOSTS",
    list.append(extra, env.list("LYN_ALLOWED_HOSTS")),
  )
}

/// Whether Studio answers this request at all.
pub fn refuse(cfg: StudioConfig, req: Request) -> Result(Nil, String) {
  use <- bool.guard(
    env.is_production() && { !cfg.in_production || cfg.guard == None },
    Error("Lyn Studio is only available in development"),
  )
  let allowed = allowed_hosts(cfg.allowed_hosts)
  use _ <- result.try(
    visitor.check_host(req, allowed, cfg.guard == None)
    |> result.map_error(fn(name) {
      "Lyn Studio doesn't answer to the host name '"
      <> name
      <> "': only to localhost, *.localhost, IP addresses and the names you allow, so that a page on another site can't reach it through DNS rebinding. To open Studio at this name, add LYN_STUDIO_HOSTS="
      <> name
      <> " to .env."
    }),
  )
  use <- bool.guard(
    visitor.is_cross_site(req),
    Error(
      "Lyn dev tools do not answer requests from other sites. Open the URL directly.",
    ),
  )
  use <- bool.guard(
    visitor.has_foreign_origin(req),
    Error("Cross-origin requests to Lyn Studio are not allowed"),
  )
  case cfg.guard {
    Some(guard) ->
      case ffi.attempt(fn() { guard(req) }) {
        Ok(True) -> Ok(Nil)
        _ -> Error("Forbidden")
      }
    None ->
      case visitor.is_local(req) {
        True -> Ok(Nil)
        False ->
          Error(
            "Lyn Studio is restricted to localhost unless an explicit guard is configured"
            <> visitor.reason(req),
          )
      }
  }
}

pub fn handle(
  cfg: StudioConfig,
  project_cfg: ProjectConfig,
  routes: RouteTable,
  req: Request,
) -> Response {
  case refuse(cfg, req) {
    Error(why) -> error(403, why)
    Ok(_) -> {
      // (somebody uses Studio: what its Activity tab shows is kept for another day)
      activity.renew(project_cfg)
      case html.canonical_path(req.path) {
        "/_lyn/studio" | "/_lyn/studio/" -> page_response(req)
        "/_lyn/studio/api/" <> action ->
          answer(action, Context(cfg, project_cfg, routes, req))
        _ -> http.response_text("Not Found", 404)
      }
    }
  }
}

/// studio.html with studio-graph.js in its one placeholder.
pub fn page() -> String {
  port_info.page("studio.html", [
    #("__STUDIO_GRAPH_JS__", port_info.ui_file("studio-graph.js")),
  ])
}

fn page_response(req: Request) -> Response {
  case req.method {
    "GET" | "HEAD" ->
      http.response_html(page(), 200)
      |> http.set_header("Cache-Control", "no-store")
      |> http.set_header("X-Content-Type-Options", "nosniff")
      |> http.set_header("X-Frame-Options", "DENY")
      |> http.set_header("Referrer-Policy", "no-referrer")
      // The page's scripts are inline: an app's own policy mustn't apply to it
      |> http.set_header("Content-Security-Policy", "frame-ancestors 'none'")
    _ ->
      error(405, "Method Not Allowed") |> http.set_header("Allow", "GET, HEAD")
  }
}

fn ok(v: JVal) -> Result(Response, Refused) {
  Ok(http.response_json(v, 200))
}

fn error(status: Int, message: String) -> Response {
  // (every message, a refusal's too: a database or a mail server repeats the address and
  // the password that it was given)
  http.response_json(JObj([#("error", JStr(mask.message(message)))]), status)
}

fn private(res: Response) -> Response {
  res
  |> http.set_header("Cache-Control", "no-store")
  |> http.set_header("X-Content-Type-Options", "nosniff")
}

// --- The API ---

type Context {
  Context(
    cfg: StudioConfig,
    project: ProjectConfig,
    routes: RouteTable,
    req: Request,
  )
}

type Handler =
  fn(Context) -> Result(Response, Refused)

type Action {
  Read(Handler)
  /// Not for a GET of another site: an `<img>` on any page can send one to 127.0.0.1.
  /// Code from GitHub is fetched, and what the app sent to people is shown
  Call(Handler)
  Mutation(Handler)
  Frame(Handler)
}

fn action_of(name: String) -> Result(Action, Nil) {
  case name {
    "overview" -> Ok(Read(overview))
    "routes" -> Ok(Read(list_routes))
    "graph" -> Ok(Read(fn(c) { ok(graph.graph(c.project)) }))
    "services" -> Ok(Read(services))
    "middlewares" -> Ok(Read(middlewares))
    "impersonation" -> Ok(Read(impersonation))
    "impersonation/start" -> Ok(Mutation(impersonate))
    "impersonation/stop" -> Ok(Mutation(stop_impersonating))
    "env/reveal" -> Ok(Mutation(reveal))
    "db/tables" -> Ok(Read(tables))
    "db/rows" -> Ok(Read(rows))
    "db/query" -> Ok(Mutation(run_query))
    "migrations" -> Ok(Read(migrations))
    "migrations/run" -> Ok(Mutation(migrate))
    "migrations/rollback" -> Ok(Mutation(rollback))
    "queue" -> Ok(Read(queue))
    "queue/work" -> Ok(Mutation(queue_work))
    "queue/retry" -> Ok(Mutation(queue_retry))
    "queue/forget" -> Ok(Mutation(queue_forget))
    "live" -> Ok(Call(live))
    "live/send" -> Ok(Mutation(live_send))
    "schedules" -> Ok(Read(schedules))
    "schedules/run" -> Ok(Mutation(run_task))
    // (no mail is kept in production, and the feature isn't listed there)
    "mail" | "mail/" <> _ ->
      case env.is_production(), name {
        False, "mail" -> Ok(Call(mails))
        False, "mail/message" -> Ok(Call(mail_message))
        False, "mail/clear" -> Ok(Mutation(clear_mails))
        _, _ -> Error(Nil)
      }
    "cache" -> Ok(Read(cache))
    "cache/forget" -> Ok(Mutation(cache_forget))
    "cache/flush" ->
      Ok(
        Mutation(fn(_) {
          use _ <- result.try(from_app(batteries.cache_flush()))
          ok(JObj([#("ok", JBool(True))]))
        }),
      )
    "profiler" ->
      Ok(
        Read(fn(c) {
          ok(JObj([#("entries", JArr(profiler.entries(c.cfg.profiler_id)))]))
        }),
      )
    "profiler/clear" ->
      Ok(
        Mutation(fn(c) {
          profiler.clear(c.cfg.profiler_id)
          ok(JObj([#("ok", JBool(True))]))
        }),
      )
    "ui/catalog" -> Ok(Read(catalog))
    "ui/remote" -> Ok(Call(remote))
    "ui/remote/preview" -> Ok(Call(remote_preview))
    "ui/remote/demo" -> Ok(Frame(demo))
    "ui/remote/install" -> Ok(Mutation(remote_install))
    "ui/add" -> Ok(Mutation(add_component))
    "ui/crud" -> Ok(Mutation(crud_page))
    "ui/export" -> Ok(Mutation(export))
    "ui/install" -> Ok(Mutation(install))
    "diagnostics" -> Ok(Read(diagnostics))
    // (this port's own; the shared page doesn't ask for them yet)
    "schedule" ->
      Ok(Read(fn(_) { ok(JObj([#("tasks", batteries.schedule_list_jval())])) }))
    "env" ->
      Ok(
        Read(fn(_) {
          ok(
            JObj([
              #(
                "env",
                JArr(
                  list.map(env.masked_all(), fn(p) {
                    JObj([#("key", JStr(p.0)), #("value", JStr(p.1))])
                  }),
                ),
              ),
            ]),
          )
        }),
      )
    _ -> Error(Nil)
  }
}

fn answer(name: String, c: Context) -> Response {
  case action_of(name) {
    Error(_) -> private(error(404, "Unknown studio endpoint"))
    Ok(action) -> {
      let #(allowed, run) = case action {
        Read(run) -> #(Ok(Nil), run)
        Call(run) -> #(check_call(c.req), run)
        Mutation(run) -> #(check_mutation(c.req), run)
        Frame(run) -> #(check_frame(c.req), run)
      }
      case allowed {
        Error(res) -> private(res)
        Ok(_) ->
          case ffi.attempt(fn() { run(c) }) {
            Ok(Ok(res)) ->
              case action {
                // (it has its own headers)
                Frame(_) -> res
                _ -> private(res)
              }
            Ok(Error(Refused(status, message))) ->
              private(error(status, message))
            Error(message) -> private(error(500, message))
          }
      }
    }
  }
}

fn check_call(req: Request) -> Result(Nil, Response) {
  use <- bool.guard(
    http.header(req, "x-lyn-studio", "") != "1",
    Error(error(403, "Missing X-Lyn-Studio header")),
  )
  case visitor.is_own_page(req) {
    True -> Ok(Nil)
    False ->
      Error(error(403, "Cross-site requests to Lyn Studio are not allowed"))
  }
}

fn check_mutation(req: Request) -> Result(Nil, Response) {
  case req.method {
    "POST" -> check_call(req)
    _ ->
      Error(
        error(405, "Method Not Allowed") |> http.set_header("Allow", "POST"),
      )
  }
}

fn check_frame(req: Request) -> Result(Nil, Response) {
  case visitor.is_same_origin(req) {
    True -> Ok(Nil)
    False ->
      Error(http.response_text(
        "Lyn Studio only shows this page inside Studio itself (it needs a browser that sends Sec-Fetch-Site: same-origin).",
        403,
      ))
  }
}

fn bad(message: String) -> Refused {
  Refused(400, message)
}

fn failed(message: String) -> Refused {
  Refused(500, message)
}

/// What the app's database or cache answered, or why it didn't.
fn from_app(answer: Result(a, String)) -> Result(a, Refused) {
  result.map_error(answer, failed)
}

/// A field of the query.
fn asked(req: Request, key: String, default: String) -> String {
  case string.trim(http.query_param(req, key, "")) {
    "" -> default
    v -> v
  }
}

/// A file as the page shows it: from the project's folder.
fn shown(c: Context, path: String) -> JVal {
  JStr(project.rel_path(path, c.project.root_dir))
}

// --- Overview, routes, services, middlewares ---

fn overview(c: Context) -> Result(Response, Refused) {
  let started = ffi.now_us()
  let facts = project.facts(c.project.root_dir)
  let entries = profiler.entries(c.cfg.profiler_id)
  let failed =
    list.count(entries, fn(e) {
      json.get_int(e, "status", 200) >= 500 || json.get(e, "error") != JNull
    })
  // This is the first thing the page asks for: a database that can't be reached must not
  // hide the rest of Studio
  let configured = db.is_configured()
  let tables = case configured {
    True -> db.tables()
    False -> Error("")
  }
  let number = fn(items: List(a)) { JInt(list.length(items)) }
  ok(
    JObj([
      #("root", JStr(c.project.root_dir)),
      #("navigation", JStr(c.routes.navigation_mode)),
      #("filesCount", number(facts.files)),
      #("componentsCount", JInt(facts.components)),
      #("interactiveComponentsCount", JInt(facts.interactive)),
      #("staticComponentsCount", JInt(facts.components - facts.interactive)),
      #("pagesCount", number(c.routes.pages)),
      #("endpointsCount", number(c.routes.endpoints)),
      #("serverFunctionsCount", number(rpc.all_names())),
      #("dbConnected", JBool(result.is_ok(tables))),
      #("dbDriver", case configured {
        True -> JStr("sqlite")
        False -> JNull
      }),
      #("tablesCount", number(result.unwrap(tables, []))),
      #("recentRequests", number(entries)),
      #("recentErrors", JInt(failed)),
      #("lastCompile", profiler.last_compile(c.cfg.profiler_id)),
      #("refreshMs", JFloat(profiler.ms(ffi.now_us() - started))),
      #(
        "env",
        JArr(
          list.map(env.masked_all(), fn(p) {
            JObj([
              #("key", JStr(p.0)),
              #("value", JStr(p.1)),
              #("masked", JBool(p.1 != "")),
            ])
          }),
        ),
      ),
      #("framework", port_info.framework(c.project.extension)),
      #("features", dev_json.strings(port_info.studio_features())),
      #("text", port_info.studio_text()),
    ]),
  )
}

fn page_layouts(c: Context, page: routing.PageRoute) -> List(String) {
  case c.routes.root_layout {
    "" -> page.layouts
    root ->
      case list.contains(page.layouts, root) {
        True -> page.layouts
        False -> [root, ..page.layouts]
      }
  }
}

fn list_routes(c: Context) -> Result(Response, Refused) {
  let facts = project.facts(c.project.root_dir)
  let pages =
    list.map(c.routes.pages, fn(p) {
      JObj([
        #("method", JStr("GET")),
        #("path", JStr(p.pattern)),
        #("component", JStr(p.component_name)),
        #("layouts", dev_json.strings(page_layouts(c, p))),
        #("attributes", dev_json.strings(rpc.describe(p.attrs))),
      ])
    })
  let endpoints =
    list.map(c.routes.endpoints, fn(e) {
      JObj([
        #("method", JStr(e.method)),
        #("path", JStr(e.pattern)),
        #("function", JStr(e.name)),
        #("params", JArr(list.filter_map(e.segments, segment_param))),
        #("attributes", dev_json.strings(rpc.describe(e.attrs))),
      ])
    })
  let functions =
    list.map(rpc.all(), fn(f) {
      let params =
        list.map(f.params, fn(p) {
          JObj([
            #("name", JStr(p.name)),
            #("type", JStr(type_name(p))),
            #("optional", JBool(p.optional)),
          ])
        })
      let line =
        list.key_find(facts.functions, f.name)
        |> result.lazy_unwrap(fn() { line_in_gleam(c, f) })
      let callers =
        list.filter(facts.callers, fn(k) { k.0 == f.name })
        |> list.map(fn(k) { project.rel_path(k.1, c.project.root_dir) })
        |> list.unique
      JObj([
        #("function", JStr(f.name)),
        #("path", shown(c, f.source_file)),
        #("line", JInt(line)),
        #("callers", dev_json.strings(callers)),
        #("params", JArr(params)),
        #("signature", JStr(signature(f))),
        #("attributes", dev_json.strings(rpc.describe(f.attrs))),
      ])
    })
  ok(
    JObj([
      #("pages", JArr(pages)),
      #("endpoints", JArr(endpoints)),
      #("serverFunctions", JArr(functions)),
    ]),
  )
}

fn type_name(p: rpc.ParamSpec) -> String {
  case p.param_type {
    "" -> "Any"
    t -> t
  }
}

fn signature(f: rpc.RpcSpec) -> String {
  f.name
  <> "("
  <> string.join(
    list.map(f.params, fn(p) {
      p.name
      <> ": "
      <> type_name(p)
      <> case p.optional {
        True -> " = " <> json.encode(p.default)
        False -> ""
      }
    }),
    ", ",
  )
  <> ")"
}

/// The parameters in an endpoint's address. (Its function gets them with those of the
/// query and the body.)
fn segment_param(segment: routing.Segment) -> Result(JVal, Nil) {
  let param = fn(name, type_name) {
    Ok(
      JObj([
        #("name", JStr(name)),
        #("type", JStr(type_name)),
        #("optional", JBool(False)),
      ]),
    )
  }
  case segment {
    routing.LiteralSeg(_) -> Error(Nil)
    routing.ParamSeg(name, t) -> param(name, t)
    routing.CatchAllSeg(name) -> param(name, "string")
  }
}

/// Where the app's Gleam code registers a server function; 0 when it isn't found.
fn line_in_gleam(c: Context, f: rpc.RpcSpec) -> Int {
  let file = config.resolve(c.project.root_dir, f.source_file)
  case string.ends_with(file, ".gleam"), ffi.read_file_utf8(file) {
    True, Ok(text) ->
      exact.split(text, "\n")
      |> list.index_map(fn(line, i) { #(line, i + 1) })
      |> list.find(fn(l) { exact.contains(l.0, "\"" <> f.name <> "\"") })
      |> result.map(fn(l) { l.1 })
      |> result.unwrap(0)
    _, _ -> 0
  }
}

/// The annotations that guard a page, an endpoint or a function, as a `.lyngl` file has
/// them.
fn services(c: Context) -> Result(Response, Refused) {
  let services =
    list.map(service.all(), fn(s) {
      JObj([
        #("name", JStr(s.name)),
        #("url", JStr(s.url)),
        #("urls", dev_json.strings([s.url])),
        #("replicas", JInt(1)),
        #("prefixes", dev_json.strings(s.prefixes)),
        #("timeoutSeconds", JInt(s.timeout_seconds)),
        #("retries", JInt(s.retries)),
        #("signed", JBool(service.is_signed(s))),
      ])
    })
  ok(
    JObj([
      #("self", JStr(service.own_name(c.project.name))),
      #("services", JArr(services)),
    ]),
  )
}

const builtin_middlewares = [
  #(
    "Security headers",
    "(always on; app.enable_csp_nonce adds a Content-Security-Policy)",
    "X-Content-Type-Options, X-Frame-Options, Referrer-Policy and Cross-Origin-Opener-Policy on every response, HSTS over HTTPS in production",
  ),
  #(
    "Same-site check",
    "(always on)",
    "Requests that change something must come from this site (Sec-Fetch-Site, Origin, or the session's CSRF token)",
  ),
  #(
    "@Auth",
    "/// @Auth",
    "Requires a signed-in user (the sign-in page for pages, 401 for endpoints and server functions)",
  ),
  #(
    "@Can",
    "/// @Can(\"board\")",
    "Requires a gate (auth.define_gate) to say yes, 403 otherwise",
  ),
  #(
    "@Permission",
    "/// @Permission(\"posts.edit\")",
    "Requires a permission (permissions.define_role, and the Admin Console's roles)",
  ),
  #(
    "@RateLimit",
    "/// @RateLimit(60, 60)",
    "At most so many requests in so many seconds from one address, 429 with Retry-After otherwise",
  ),
  #(
    "@Middleware",
    "/// @Middleware(\"active\")",
    "Runs your own middleware (middleware.register_named) before a page, an endpoint or a server function",
  ),
]

fn middlewares(c: Context) -> Result(Response, Refused) {
  let row = fn(kind, method, target, symbol, attrs: RouteAttrs) {
    JObj([
      #("kind", JStr(kind)),
      #("method", JStr(method)),
      #("target", JStr(target)),
      #("symbol", JStr(symbol)),
      #("middlewares", dev_json.strings(rpc.describe(attrs))),
      #(
        "protected",
        JBool(
          attrs.require_auth || attrs.abilities != [] || attrs.permissions != [],
        ),
      ),
    ])
  }
  let global =
    list.map(c.cfg.middlewares, fn(m) {
      case ffi.function_name(m) {
        #(module, "") -> "a function in " <> module
        #(module, name) -> module <> "." <> name
      }
    })
  ok(
    JObj([
      #("global", dev_json.strings(global)),
      #(
        "builtin",
        JArr(
          list.map(builtin_middlewares, fn(b) {
            JObj([
              #("name", JStr(b.0)),
              #("usage", JStr(b.1)),
              #("description", JStr(b.2)),
            ])
          }),
        ),
      ),
      #(
        "routes",
        JArr(
          list.flatten([
            list.map(c.routes.pages, fn(p) {
              row("page", "GET", p.pattern, p.component_name, p.attrs)
            }),
            list.map(c.routes.endpoints, fn(e) {
              row("endpoint", e.method, e.pattern, e.name, e.attrs)
            }),
            list.map(rpc.all(), fn(f) {
              row("rpc", "RPC", f.name <> "()", f.name, f.attrs)
            }),
          ]),
        ),
      ),
    ]),
  )
}

// --- Trying the app as another account, and .env ---

fn who_is_it() -> List(#(String, JVal)) {
  [
    #("currentUser", case auth.user() {
      JObj(_) as user -> dev_json.cell(auth.without_secrets(user))
      _ -> JNull
    }),
    #("isImpersonating", JBool(auth.is_impersonating())),
    #("impersonatorId", dev_json.cell(auth.impersonator_id())),
  ]
}

fn impersonation(_: Context) -> Result(Response, Refused) {
  use found <- result.try(from_app(auth.read_accounts(50)))
  let accounts =
    found
    |> list.filter(fn(a) { result.is_ok(dev_json.id_text(json.get(a, "id"))) })
    |> list.map(dev_json.cell)
  ok(JObj(list.append(who_is_it(), [#("accounts", JArr(accounts))])))
}

/// (409, "the app decides itself who is signed in", isn't an answer of this port: the
/// account that Studio switches to comes before the app's own.)
fn impersonate(c: Context) -> Result(Response, Refused) {
  use body <- result.try(dev_json.body(c.req))
  use id <- result.try(dev_json.id(body, "id"))
  use email <- result.try(dev_json.trimmed(body, "email"))
  let id = result.unwrap(dev_json.id_text(id), "")
  use <- bool.guard(
    id == "" && email == "",
    Error(bad("Specify an account id or email to impersonate")),
  )
  use <- bool.guard(
    env.is_production(),
    Error(Refused(409, "Impersonation is only for development")),
  )
  // Nothing about the session changes before there is an account to change to
  use found <- result.try(from_app(auth.look_up_account(id, email)))
  case found {
    None ->
      Error(Refused(
        404,
        "No account with "
          <> case id {
          "" -> "the email '" <> email <> "'"
          _ -> "the id '" <> id <> "'"
        },
      ))
    Some(account) -> {
      auth.impersonate(account)
      ok(JObj([#("ok", JBool(True)), ..who_is_it()]))
    }
  }
}

fn stop_impersonating(_: Context) -> Result(Response, Refused) {
  auth.stop_impersonating()
  ok(JObj([#("ok", JBool(True)), ..who_is_it()]))
}

fn reveal(c: Context) -> Result(Response, Refused) {
  use body <- result.try(dev_json.body(c.req))
  use key <- result.try(dev_json.text(body, "key"))
  case env.file_value(key) {
    Error(_) -> Error(Refused(404, "Unknown .env variable"))
    Ok(value) -> ok(JObj([#("key", JStr(key)), #("value", JStr(value))]))
  }
}

// --- Database ---

fn need_db() -> Result(Nil, Refused) {
  case db.is_configured() {
    True -> Ok(Nil)
    False -> Error(bad("Database is not connected"))
  }
}

/// This port has one connection, `default`; the page may name it.
fn known_connection(name: String) -> Result(Nil, Refused) {
  case name {
    "" | "default" -> Ok(Nil)
    _ ->
      Error(Refused(
        404,
        "No connection is called \"" <> exact.slice(name, 0, 100) <> "\"",
      ))
  }
}

fn on_connection(c: Context) -> Result(Nil, Refused) {
  known_connection(http.query_param(c.req, "connection", ""))
}

/// The body of a mutation of the database: its connection is looked at before anything
/// else, then whether there is a database.
fn db_body(c: Context) -> Result(JVal, Refused) {
  use body <- result.try(dev_json.body(c.req))
  use name <- result.try(dev_json.text(body, "connection"))
  use _ <- result.try(known_connection(name))
  use _ <- result.map(need_db())
  body
}

fn column_json(c: db.Column) -> JVal {
  JObj([
    #("name", JStr(c.name)),
    #("type", JStr(c.column_type)),
    #("nullable", JBool(c.nullable)),
    #("default", case c.default {
      Ok(d) -> JStr(d)
      Error(_) -> JNull
    }),
    #("pk", JBool(c.pk > 0)),
  ])
}

/// How long a tool's query may take.
const read_ms = 30_000

fn count(table: String) -> Result(Int, String) {
  use #(rows, _) <- result.map(db.read(
    "SELECT COUNT(*) AS n FROM " <> db.quote_ident(table),
    1,
    read_ms,
  ))
  case rows {
    [row, ..] -> json.get_int(row, "n", 0)
    [] -> 0
  }
}

fn tables(c: Context) -> Result(Response, Refused) {
  use _ <- result.try(on_connection(c))
  case db.is_configured() {
    False -> ok(JObj([#("connected", JBool(False)), #("tables", JArr([]))]))
    True -> {
      use names <- result.try(db.tables() |> result.map_error(failed))
      ok(
        JObj([
          #("connected", JBool(True)),
          #("driver", JStr("sqlite")),
          #("tables", JArr(list.map(names, table_json))),
        ]),
      )
    }
  }
}

/// A table that can't be read (a missing extension, a damaged page) doesn't hide the
/// others.
fn table_json(name: String) -> JVal {
  let found = {
    use rows <- result.try(count(name))
    use columns <- result.map(db.columns(name))
    #(rows, columns)
  }
  case found {
    Ok(#(rows, columns)) ->
      JObj([
        #("name", JStr(name)),
        #("rows", JInt(rows)),
        #("columns", JArr(list.map(columns, column_json))),
      ])
    Error(why) ->
      JObj([
        #("name", JStr(name)),
        #("rows", JNull),
        #("columns", JArr([])),
        #("error", JStr(mask.message(why))),
      ])
  }
}

fn rows(c: Context) -> Result(Response, Refused) {
  use _ <- result.try(on_connection(c))
  use _ <- result.try(need_db())
  let table = http.query_param(c.req, "table", "")
  use names <- result.try(db.tables() |> result.map_error(failed))
  use <- bool.guard(
    !list.contains(names, table),
    Error(Refused(404, "Unknown table")),
  )
  let number = fn(key, default) {
    result.unwrap(
      int.parse(string.trim(http.query_param(c.req, key, ""))),
      default,
    )
  }
  let per_page = int.clamp(number("perPage", 25), 1, 100)
  use total <- result.try(count(table) |> result.map_error(failed))
  let last = int.max(1, { total + per_page - 1 } / per_page)
  // (a page past the end is empty; SQLite's numbers have 64 bits)
  let page = int.clamp(number("page", 1), 1, 1_000_000_000_000)
  use columns <- result.try(db.columns(table) |> result.map_error(failed))
  use #(items, _) <- result.try(
    db.read(
      "SELECT * FROM "
        <> db.quote_ident(table)
        <> " LIMIT "
        <> int.to_string(per_page)
        <> " OFFSET "
        <> int.to_string({ page - 1 } * per_page),
      per_page,
      read_ms,
    )
    |> result.map_error(failed),
  )
  ok(
    JObj([
      #("items", JArr(list.map(items, dev_json.cell))),
      #("total", JInt(total)),
      #("page", JInt(page)),
      #("perPage", JInt(per_page)),
      #("lastPage", JInt(last)),
      #("hasMore", JBool(page < last)),
      #("columns", JArr(list.map(columns, column_json))),
    ]),
  )
}

fn run_query(c: Context) -> Result(Response, Refused) {
  use body <- result.try(db_body(c))
  use sql <- result.try(dev_json.needed(
    body,
    "sql",
    400,
    "SQL query is required",
  ))
  use write <- result.try(dev_json.flag(body, "allowWrite"))
  let started = ffi.now_us()
  let ms = fn() { JFloat(profiler.ms(ffi.now_us() - started)) }
  case sql_guard.check(sql), write {
    Ok(_), _ -> {
      use #(rows, count) <- result.try(
        db.read(sql, 200, read_ms) |> result.map_error(failed),
      )
      ok(
        JObj([
          #("type", JStr("select")),
          #("rows", JArr(list.map(rows, dev_json.cell))),
          #("count", JInt(count)),
          #("durationMs", ms()),
        ]),
      )
    }
    Error(why), False ->
      Error(Refused(
        403,
        "Not run, because "
          <> why
          <> ". To run it anyway, enable \"Allow write queries\"",
      ))
    Error(_), True -> {
      use #(changed, left_open) <- result.try(
        db.execute_typed(sql) |> result.map_error(failed),
      )
      use <- bool.guard(
        left_open,
        Error(Refused(
          422,
          "This began a transaction and didn't end it, so what it did since then was rolled back",
        )),
      )
      ok(
        JObj([
          #("type", JStr("statement")),
          #("affected", JInt(changed)),
          #("durationMs", ms()),
        ]),
      )
    }
  }
}

fn migrations_folder(c: Context) -> String {
  config.resolve(c.project.root_dir, c.project.migrations_dir)
}

fn migration_list(c: Context) -> Result(JVal, Refused) {
  use status <- result.map(
    db.migration_status(db.migration_files(migrations_folder(c)))
    |> result.map_error(failed),
  )
  JArr(
    list.map(status, fn(m) {
      let #(state, batch, at) = case m.1 {
        Ok(#(batch, time)) -> #("ran", JInt(batch), JStr(ffi.iso_time(time)))
        Error(_) -> #("pending", JNull, JNull)
      }
      JObj([
        #("migration", JStr(m.0)),
        #("status", JStr(state)),
        #("batch", batch),
        #("ran_at", at),
      ])
    }),
  )
}

fn migrations(c: Context) -> Result(Response, Refused) {
  use _ <- result.try(on_connection(c))
  case db.is_configured() {
    False -> ok(JObj([#("connected", JBool(False)), #("migrations", JArr([]))]))
    True -> {
      use found <- result.try(migration_list(c))
      ok(
        JObj([
          #("connected", JBool(True)),
          #("directory", shown(c, migrations_folder(c))),
          #("migrations", found),
        ]),
      )
    }
  }
}

fn change_schema(
  c: Context,
  run: fn(List(#(String, String, String))) -> Result(List(String), String),
  key: String,
) -> Result(Response, Refused) {
  use _ <- result.try(db_body(c))
  use done <- result.try(
    // (one at a time: of two at once, the second finds nothing left to do)
    ffi.locked("lyn:migrations", fn() {
      run(db.migration_files(migrations_folder(c)))
    })
    |> result.map_error(failed),
  )
  use found <- result.try(migration_list(c))
  ok(
    JObj([
      #("ok", JBool(True)),
      #(key, dev_json.strings(done)),
      #("migrations", found),
    ]),
  )
}

fn migrate(c: Context) -> Result(Response, Refused) {
  change_schema(c, db.migrate, "applied")
}

fn rollback(c: Context) -> Result(Response, Refused) {
  change_schema(c, db.rollback, "rolledBack")
}

// --- Queue and cache ---

/// After a mutation: makes the queue's tables when there were none.
fn stats() -> Result(JVal, Refused) {
  batteries.queue_stats() |> result.map_error(failed)
}

/// What a job says of itself or of why it failed, without secrets. (Whole: a trace is
/// long.)
fn unsaid(record: JVal, keys: List(String)) -> JVal {
  use v, key <- list.fold(keys, record)
  case json.get(v, key) {
    JStr(text) -> json.set(v, key, JStr(mask.secrets(text)))
    _ -> v
  }
}

fn queue(_: Context) -> Result(Response, Refused) {
  let connected = db.is_configured()
  // (looking makes no tables)
  use there <- result.try(
    case connected {
      False -> Ok(False)
      True -> {
        use jobs <- result.try(db.is_there("_lyn_jobs"))
        use progress <- result.map(db.is_there("_lyn_job_progress"))
        jobs && progress
      }
    }
    |> result.map_error(failed),
  )
  use #(stats, jobs, waiting, progress) <- result.try(case connected, there {
    False, _ -> Ok(#(JNull, [], [], []))
    True, False ->
      Ok(
        #(
          JObj([
            #("pending", JInt(0)),
            #("delayed", JInt(0)),
            #("reserved", JInt(0)),
            #("failed", JInt(0)),
            #("queues", JObj([])),
          ]),
          [],
          [],
          [],
        ),
      )
    True, True -> {
      use stats <- result.try(
        batteries.queue_counts() |> result.map_error(failed),
      )
      use jobs <- result.try(
        batteries.queue_jobs(50) |> result.map_error(failed),
      )
      use lost <- result.try(
        batteries.queue_failed_jobs(50) |> result.map_error(failed),
      )
      use progress <- result.map(
        batteries.queue_progress_list(25) |> result.map_error(failed),
      )
      #(stats, jobs, lost, progress)
    }
  })
  ok(
    JObj([
      #("connected", JBool(connected)),
      #("initialized", JBool(there)),
      #("stats", stats),
      #("jobs", told_jobs(jobs, ["lastError"])),
      #("failed", told_jobs(waiting, ["error_message", "trace"])),
      #("progress", told_jobs(progress, ["message", "error"])),
    ]),
  )
}

fn told_jobs(records: List(JVal), secret: List(String)) -> JVal {
  JArr(list.map(records, fn(r) { dev_json.cell(unsaid(r, secret)) }))
}

fn queue_work(c: Context) -> Result(Response, Refused) {
  use body <- result.try(dev_json.body(c.req))
  use _ <- result.try(need_db())
  use named <- result.try(dev_json.text(body, "queue"))
  use most <- result.try(dev_json.number(body, "maxJobs", 25, 1, 100))
  let named =
    exact.split(named, ",")
    |> list.map(string.trim)
    |> list.filter(fn(q) { q != "" })
  use queues <- result.try(case named {
    [] -> batteries.queue_names() |> result.map_error(failed)
    _ -> Ok(named)
  })
  use ran <- result.try(
    batteries.queue_try_work(queues, most) |> result.map_error(failed),
  )
  use stats <- result.try(stats())
  ok(JObj([#("ok", JBool(True)), #("processed", JInt(ran)), #("stats", stats)]))
}

/// The failed job that is meant: an id, or 0 for all of them.
fn failed_jobs(c: Context) -> Result(Int, Refused) {
  use body <- result.try(dev_json.body(c.req))
  use _ <- result.try(need_db())
  use all <- result.try(dev_json.flag(body, "all"))
  use id <- result.try(dev_json.row_id(body, "id"))
  case all, id {
    True, _ -> Ok(0)
    False, 0 -> Error(bad("Specify a failed job id or all=true"))
    False, _ -> Ok(id)
  }
}

fn no_failed_job(id: Int) -> Refused {
  Refused(
    404,
    "There is no failed job "
      <> int.to_string(id)
      <> ": it was retried or removed already",
  )
}

fn about_failed(
  c: Context,
  key: String,
  all: fn() -> Result(Int, String),
  one: fn(Int) -> Result(Bool, String),
) -> Result(Response, Refused) {
  use id <- result.try(failed_jobs(c))
  // (makes the queue's tables when there were none)
  use _ <- result.try(stats())
  use done <- result.try(case id {
    0 -> all() |> result.map_error(failed)
    _ ->
      case one(id) {
        Ok(True) -> Ok(1)
        Ok(False) -> Error(no_failed_job(id))
        Error(why) -> Error(failed(why))
      }
  })
  use stats <- result.try(stats())
  let answer = [#("ok", JBool(True)), #(key, JInt(done)), #("stats", stats)]
  ok(
    JObj(case key == "retried" && id != 0 {
      True -> list.append(answer, [#("jobId", dev_json.cell(JInt(id)))])
      False -> answer
    }),
  )
}

fn queue_retry(c: Context) -> Result(Response, Refused) {
  about_failed(c, "retried", batteries.queue_retry_all, batteries.queue_retry)
}

fn queue_forget(c: Context) -> Result(Response, Refused) {
  about_failed(c, "removed", batteries.queue_forget_all, batteries.queue_forget)
}

/// The keys of the cache, not the values: those may be what one visitor saw.
fn cache(_: Context) -> Result(Response, Refused) {
  let #(listed, entries, problem) = case batteries.cache_entries(200) {
    Ok(entries) -> #(True, entries, JNull)
    Error(why) -> #(False, [], JStr(mask.message(why)))
  }
  ok(
    JObj([
      #("store", JStr(batteries.cache_store())),
      #("listed", JBool(listed)),
      #(
        "entries",
        JArr(
          list.map(entries, fn(e) {
            JObj([
              #("key", JStr(e.key)),
              #("bytes", JInt(e.bytes)),
              #("expiresAt", case e.expires_at {
                Ok(at) -> JInt(at)
                Error(_) -> JNull
              }),
            ])
          }),
        ),
      ),
      #("now", JInt(ffi.now_sec())),
      #("error", problem),
    ]),
  )
}

fn cache_forget(c: Context) -> Result(Response, Refused) {
  use body <- result.try(dev_json.body(c.req))
  use key <- result.try(dev_json.text(body, "key"))
  case key {
    "" -> Error(Refused(422, "Missing key"))
    _ -> {
      use _ <- result.try(from_app(batteries.cache_try_forget(key)))
      ok(JObj([#("ok", JBool(True))]))
    }
  }
}

// --- Activity: live channels, scheduled tasks, mail ---

/// What is kept of a payload's JSON text here.
const payload_bytes = 8192

const max_payload = 65_536

fn live(_: Context) -> Result(Response, Refused) {
  let transport = batteries.live_transport()
  let found = {
    use events <- result.try(batteries.live_events(50))
    use seen <- result.map(batteries.live_seen_channels(1000))
    #(events, seen)
  }
  let registered = batteries.live_patterns()
  let #(events, seen, problem) = case found {
    Ok(#(events, seen)) -> #(
      JArr(list.map(events, live_event)),
      list.filter(seen, fn(name) { !list.contains(registered, name) }),
      JNull,
    )
    Error(why) -> #(JNull, [], JStr(mask.message(why)))
  }
  let channel = fn(name, pattern) {
    JObj([
      #("name", JStr(name)),
      #("pattern", JBool(pattern)),
      // (every page asks again and again, or has a stream that ends: nobody is counted)
      #("subscribers", JNull),
    ])
  }
  ok(
    JObj([
      #("transport", JStr(transport)),
      #("scope", case transport {
        "database" -> JStr("shared")
        _ -> JStr("process")
      }),
      #("history", JStr("all")),
      #("payloads", JBool(True)),
      #("error", problem),
      #(
        "channels",
        JArr(
          list.append(
            list.map(registered, fn(name) {
              channel(name, batteries.live_is_pattern(name))
            }),
            list.map(seen, channel(_, False)),
          )
          |> list.take(200),
        ),
      ),
      #("events", events),
    ]),
  )
}

fn live_event(e: batteries.LiveEvent) -> JVal {
  JObj([
    #("id", JInt(e.id)),
    #("channel", JStr(e.channel)),
    #("event", JStr(e.event)),
    #("payload", JStr(mask.start(e.payload, payload_bytes).0)),
    #("createdAt", JInt(e.created_at)),
  ])
}

/// Published as the app does it, so the pages that listen get it.
fn live_send(c: Context) -> Result(Response, Refused) {
  use body <- result.try(dev_json.body(c.req))
  use channel <- result.try(dev_json.trimmed(body, "channel"))
  use payload <- result.try(dev_json.text(body, "payload"))
  use <- bool.guard(channel == "", Error(bad("A channel is required")))
  use <- bool.guard(
    batteries.live_is_pattern(channel),
    Error(Refused(
      422,
      "\""
        <> exact.slice(channel, 0, 100)
        <> "\" stands for many channels: write the name of one",
    )),
  )
  use <- bool.guard(
    ffi.bin_size(<<payload:utf8>>) > max_payload,
    Error(Refused(422, "\"payload\" is longer than 64 KiB")),
  )
  use value <- result.try(case string.trim(payload) {
    "" -> Ok(JNull)
    text ->
      json.parse(text)
      |> result.replace_error(Refused(422, "\"payload\" isn't valid JSON"))
  })
  use _ <- result.try(
    batteries.live_try_publish(channel, "update", value)
    |> result.map_error(failed),
  )
  ok(
    JObj([
      #("ok", JBool(True)),
      #("registered", JBool(batteries.live_is_registered(channel))),
    ]),
  )
}

fn schedules(c: Context) -> Result(Response, Refused) {
  let tasks = batteries.schedule_list()
  // What is known of runs is in Studio's own files, which production doesn't have
  let known = case env.is_production() {
    True -> list.map(tasks, fn(_) { #(JNull, JNull) })
    False ->
      activity.runs(activity.dir(c.project), list.map(tasks, fn(t) { t.name }))
  }
  let shared = !env.is_production() && activity.tells_runs()
  let now = ffi.now_sec()
  ok(
    JObj([
      #("scope", case shared {
        True -> JStr("shared")
        False -> JStr("process")
      }),
      #(
        "tasks",
        JArr(
          list.map2(tasks, known, fn(t, k) {
            JObj([
              #("id", JStr(t.name)),
              #("name", JStr(t.name)),
              #("description", case t.description {
                "" -> JNull
                text -> JStr(text)
              }),
              #("expression", JStr(t.expression)),
              // (the clock of this computer, which has no name here)
              #("timezone", JNull),
              #("problem", case batteries.cron_problem(t.expression) {
                "" -> JNull
                why -> JStr(mask.message(why))
              }),
              #("nextRun", case batteries.cron_next(t.expression, now) {
                Ok(at) -> JInt(at)
                Error(_) -> JNull
              }),
              #("running", k.0),
              #("lastRun", k.1),
            ])
          }),
        ),
      ),
    ]),
  )
}

/// How long the page waits for the end of a task.
const run_ms = 30_000

/// An error besides Erlang's: None for how long it took when that isn't known.
@external(erlang, "lyn_run_now_ffi", "run")
fn run_now(
  root: String,
  task: String,
  wait_ms: Int,
) -> #(String, Option(Float), String)

fn run_task(c: Context) -> Result(Response, Refused) {
  use body <- result.try(dev_json.body(c.req))
  use id <- result.try(asked_id(body))
  use <- bool.guard(
    !list.any(batteries.schedule_list(), fn(t) { t.name == id }),
    Error(Refused(404, "No task has this id")),
  )
  let #(status, ms, error) = run_now(c.project.root_dir, id, run_ms)
  ok(
    JObj([
      #("ok", JBool(status == "ran" || status == "running")),
      #("status", JStr(status)),
      #("durationMs", case ms {
        Some(n) -> JFloat(n)
        None -> JNull
      }),
      #("error", case error {
        "" -> JNull
        why -> JStr(mask.message(why))
      }),
    ]),
  )
}

fn asked_id(body: JVal) -> Result(String, Refused) {
  use id <- result.try(dev_json.id(body, "id"))
  dev_json.id_text(id) |> result.replace_error(bad("An id is required"))
}

fn mails(c: Context) -> Result(Response, Refused) {
  ok(
    JObj([
      #("scope", JStr("shared")),
      #("messages", JArr(activity.mails(activity.dir(c.project)))),
    ]),
  )
}

fn mail_message(c: Context) -> Result(Response, Refused) {
  case http.query_param(c.req, "id", "") {
    "" -> Error(bad("An id is required"))
    id ->
      case activity.mail(activity.dir(c.project), id) {
        Ok(message) -> ok(message)
        Error(_) -> Error(Refused(404, "This mail is no longer kept"))
      }
  }
}

fn clear_mails(c: Context) -> Result(Response, Refused) {
  activity.clear_mails(activity.dir(c.project))
  ok(JObj([#("ok", JBool(True))]))
}

// --- UI kit, shared components, CRUD generator ---

fn components(c: Context) -> List(#(String, JVal)) {
  [
    #("componentsDir", shown(c, ui_kit.components_dir(c.project))),
    #("componentsNamespace", JStr(ui_kit.components_module(c.project))),
  ]
}

fn catalog(c: Context) -> Result(Response, Refused) {
  let kit =
    list.map(ui_kit.catalog(), fn(k) {
      JObj([
        #("name", JStr(k.name)),
        #("version", JStr("1.0.0")),
        #("category", JStr(k.category)),
        #("description", JStr(k.description)),
        #("tags", dev_json.strings(k.tags)),
        #("installed", JBool(ui_kit.is_installed(c.project, k.name))),
      ])
    })
  let tables = case db.is_configured() {
    True ->
      result.unwrap(db.tables(), [])
      // (the framework's own)
      |> list.filter(fn(t) {
        !string.starts_with(t, "_lyn_") && !string.starts_with(t, "lyn_")
      })
    False -> []
  }
  let files =
    project.discover_lyngl_files(c.project)
    |> list.map(project.rel_path(_, c.project.root_dir))
  ok(
    JObj(
      list.append([#("catalog", JArr(kit)), ..components(c)], [
        #("tables", dev_json.strings(tables)),
        #("files", dev_json.strings(files)),
      ]),
    ),
  )
}

/// GitHub's trouble, a wrong name or a file that doesn't compile: said to the developer.
fn kit(outcome: Result(a, String)) -> Result(a, Refused) {
  result.map_error(outcome, bad)
}

fn remote(c: Context) -> Result(Response, Refused) {
  use found <- result.try(
    kit(ui_kit.remote_list(
      asked(c.req, "repo", port_info.components_repo),
      asked(c.req, "branch", "main"),
      c.project,
      asked(c.req, "refresh", "0") == "1",
    )),
  )
  ok(list.fold(components(c), found, fn(v, p) { json.set(v, p.0, p.1) }))
}

fn previewed(
  c: Context,
  file: String,
  branch: String,
) -> Result(ui_kit.Preview, Refused) {
  kit(ui_kit.remote_preview(
    file,
    asked(c.req, "repo", port_info.components_repo),
    branch,
  ))
}

fn remote_preview(c: Context) -> Result(Response, Refused) {
  case asked(c.req, "file", "") {
    "" -> Error(bad("File parameter is required"))
    file -> {
      use found <- result.try(previewed(c, file, asked(c.req, "branch", "main")))
      ok(ui_kit.preview_json(found))
    }
  }
}

/// A remote component with its demo as a page, for the sandboxed frame in Studio's page.
/// Their code never runs in this program: see `lyn/sandbox`.
fn demo(c: Context) -> Result(Response, Refused) {
  let made = {
    let file = asked(c.req, "file", "")
    let demo = asked(c.req, "demo", "")
    use <- bool.guard(
      file == "" || demo == "",
      Error(bad("Both file and demo parameters are required")),
    )
    use component <- result.try(previewed(
      c,
      file,
      asked(c.req, "branch", "main"),
    ))
    // (the demo as it is at the component's commit, wherever the branch points by now)
    use demo <- result.try(previewed(c, demo, component.commit))
    let title = source_file.name(file) <> " Demo"
    sandbox.render(component.source, demo.source, title, sandbox.usual)
    |> result.map_error(failed)
  }
  let res = case made {
    Ok(page) -> http.response_html(page, 200)
    Error(Refused(status, message)) ->
      http.response_text(mask.message(message), status)
  }
  Ok(list.fold(sandbox.headers, res, fn(r, h) { http.set_header(r, h.0, h.1) }))
}

fn remote_install(c: Context) -> Result(Response, Refused) {
  use body <- result.try(dev_json.body(c.req))
  use file <- result.try(dev_json.needed(
    body,
    "file",
    400,
    "Component file is required",
  ))
  use repo <- result.try(dev_json.trimmed(body, "repo"))
  use branch <- result.try(dev_json.trimmed(body, "branch"))
  use force <- result.try(dev_json.flag(body, "force"))
  // The commit the developer looked at, not whatever the branch points to by now
  use commit <- result.try(dev_json.text(body, "commit"))
  use <- bool.guard(
    commit != "" && !ui_kit.is_commit(commit),
    Error(Refused(
      422,
      "\"commit\" must be a full commit id (40 or 64 hexadecimal digits)",
    )),
  )
  let or = fn(value, default) {
    case value {
      "" -> default
      _ -> value
    }
  }
  use done <- result.try(
    kit(ui_kit.remote_install(
      file,
      or(repo, port_info.components_repo),
      or(branch, "main"),
      commit,
      c.project,
      force,
    )),
  )
  written(c, done.path, [
    #("commit", JStr(done.commit)),
    #("sha256", JStr(done.sha256)),
  ])
}

fn written(
  c: Context,
  path: String,
  more: List(#(String, JVal)),
) -> Result(Response, Refused) {
  ok(
    JObj([
      #("ok", JBool(True)),
      #("path", shown(c, path)),
      #("namespace", JStr(ui_kit.components_module(c.project))),
      ..more
    ]),
  )
}

fn add_component(c: Context) -> Result(Response, Refused) {
  use body <- result.try(dev_json.body(c.req))
  use name <- result.try(dev_json.needed(
    body,
    "name",
    400,
    "Component name is required",
  ))
  use force <- result.try(dev_json.flag(body, "force"))
  use path <- result.try(kit(ui_kit.add(name, c.project, force)))
  written(c, path, [])
}

fn crud_page(c: Context) -> Result(Response, Refused) {
  use body <- result.try(dev_json.body(c.req))
  use model <- result.try(dev_json.needed(
    body,
    "model",
    400,
    "Model or table name is required",
  ))
  use _ <- result.try(case db.is_configured() {
    True -> from_app(db.tables())
    False -> Ok([])
  })
  use fields <- result.try(dev_json.trimmed(body, "fields"))
  use virtual <- result.try(dev_json.flag(body, "virtual"))
  use with_auth <- result.try(dev_json.flag(body, "auth"))
  use force <- result.try(dev_json.flag(body, "force"))
  use done <- result.try(
    kit(crud.generate(
      model,
      c.project,
      crud.Options(
        fields: fields,
        virtual: virtual,
        auth: with_auth,
        public: False,
        overwrite: force,
      ),
    )),
  )
  ok(
    JObj([
      #("ok", JBool(True)),
      #("path", JStr(done.path)),
      #("component", JStr(done.component)),
      #("table", JStr(done.table)),
      #("route", JStr(done.route)),
      #("mode", JStr(done.mode)),
    ]),
  )
}

/// Only the project's own `.lyngl` files.
fn export(c: Context) -> Result(Response, Refused) {
  use body <- result.try(dev_json.body(c.req))
  use file <- result.try(dev_json.trimmed(body, "file"))
  use given <- result.try(
    list.try_map(["name", "version", "author", "description"], fn(key) {
      use text <- result.map(dev_json.trimmed(body, key))
      #(key, text)
    }),
  )
  let file = ffi.regex_replace_all(file, "\\A[/\\\\]+", "")
  use <- bool.guard(
    file == "" || exact.contains(file, "..") || exact.contains(file, "\u{0000}"),
    Error(bad("A source file of the project is required")),
  )
  let path = c.project.root_dir <> "/" <> file
  use <- bool.guard(
    !list.contains(project.discover_lyngl_files(c.project), path)
      || ffi.is_symlink(path),
    Error(Refused(
      404,
      "Only source files (.lyngl, .lgleam) inside configured project sources can be exported",
    )),
  )
  use bundle <- result.try(kit(ui_kit.export(path, given)))
  ok(JObj([#("ok", JBool(True)), #("bundle", bundle)]))
}

fn install(c: Context) -> Result(Response, Refused) {
  use body <- result.try(dev_json.body(c.req))
  use bundle <- result.try(dev_json.needed(
    body,
    "bundle",
    400,
    "Paste a .lyn-ui.json bundle to install",
  ))
  use force <- result.try(dev_json.flag(body, "force"))
  use path <- result.try(kit(ui_kit.install(bundle, c.project, force)))
  written(c, path, [])
}

/// What is wrong in the project's files, lyn.json too.
fn diagnostics(c: Context) -> Result(Response, Refused) {
  let problem = fn(message, file, line, column) {
    JObj([
      #("message", JStr(message)),
      #("file", shown(c, file)),
      #("line", JInt(line)),
      #("column", JInt(column)),
    ])
  }
  let settings = case config.check(config.load(c.project.root_dir)) {
    Ok(_) -> []
    Error(problems) ->
      list.map(problems, problem(_, c.project.root_dir <> "/lyn.json", 0, 0))
  }
  let code = case project.check(c.project) {
    Ok(_) -> []
    Error(errors) ->
      list.map(errors, fn(e) { problem(e.message, e.file, e.line, e.col) })
  }
  let problems = list.append(settings, code)
  let files =
    project.discover_lyngl_files(c.project)
    |> list.map(project.rel_path(_, c.project.root_dir))
  ok(
    JObj([
      #("files", JInt(list.length(files))),
      #("checked", JArr(checked(files, problems))),
      #("problems", JArr(problems)),
    ]),
  )
}

/// Each file with the number of its problems, and any other that a problem names
/// (lyn.json): most problems first, then by name.
fn checked(files: List(String), problems: List(JVal)) -> List(JVal) {
  let named = list.map(problems, json.get_str(_, "file", ""))
  list.unique(list.append(files, named))
  |> list.map(fn(file) { #(file, list.count(named, fn(n) { n == file })) })
  |> list.sort(fn(a, b) {
    int.compare(b.1, a.1) |> order.break_tie(string.compare(a.0, b.0))
  })
  |> list.map(fn(f) {
    JObj([
      #("file", JStr(f.0)),
      #("errors", JInt(f.1)),
      // (the compiler gives none)
      #("warnings", JInt(0)),
    ])
  })
}
