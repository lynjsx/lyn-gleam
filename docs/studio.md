# Lyn Studio

`lyngl dev` serves development tools at `/_lyn/studio`: the same page, with the same API, in every Lyn port.

| Tab | What it shows and does |
| --- | --- |
| Overview | Counts of files, components, pages, endpoints and functions, the last compile, the database, `.env` (values masked; one at a time after a click), the cache's keys |
| Routes | Pages with their layouts, endpoints, server functions with their callers, services; a playground that calls a function through `/_lyn/rpc` |
| Components | [The component graph](#components-the-component-graph) |
| Auth | Try the app as another account, each route's guards, the middleware |
| Database | Tables with their columns and rows (secret columns too: it is your development database), an SQL field, migrations: run and undo |
| Queue | Waiting, running and failed jobs: run some, try again, remove |
| Profiler | The last requests with their time, SQL statements, parameters and answer, secrets masked |
| UI Kit | Adds the kit's components; shows and installs components of a GitHub repository (`lynjsx/gleam-components` unless you name another); makes a CRUD page for a table; writes a component as a file for other projects and installs one |
| Diagnostics | What `lyngl check` finds |

- **SQL** runs one `SELECT` that only reads, until you tick "Allow write queries".
- **Try as** (Auth) signs only your own browser in as one of the first 50 rows of the `users` table. An app that keeps its accounts
  elsewhere names them: `auth.use_accounts(fn(limit) { … })`. It is for development, and ends with "Stop" or another sign-in.
- **Installed components** are recorded in `lyn-ui.lock.json` with their repository, commit and SHA-256. Commit that file: a download that
  differs from it is refused.
- **Live Demo** of a component on GitHub is somebody else's code, so it doesn't run in the dev server. An Erlang of its own compiles and
  shows it, without your `.env`, environment, database and functions, in a new folder that is removed afterwards, with limits on time,
  output and memory; on macOS also without connections and without your files. That is a layer, not a container: Studio asks before it runs
  one from a repository other than the default one. The page is shown in a sandboxed frame.

`/_lyn/studio/api/schedule` lists the scheduled tasks and `/_lyn/studio/api/env` the masked settings as JSON; the page has no tab for the
tasks. `lyngl schedule:list` shows them too.

## Who can open it

Studio, hot reloading and source maps are for you, at this computer. In production they don't exist.

- The name in the address bar is `localhost`, one that ends in `.localhost`, or an IP address. Another name of yours, such as
  `myapp.test`, goes into `LYN_STUDIO_HOSTS` (`LYN_ALLOWED_HOSTS` is its older name) or `app.allow_studio_hosts`.
- Pages of other sites are refused, and changes need `POST` and the header `X-Lyn-Studio: 1`, which only Studio's own page sends.
- So are visitors of a tunnel or proxy that says whom it connects for, as ngrok and cloudflared do, whatever name they use. They connect
  from this computer too, so Lyn also reads the address they pass on (`X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`,
  `True-Client-IP`, `X-Client-IP`, `X-Cluster-Client-IP`, `Fly-Client-IP`, `Forwarded`, and names that end in one of these) and the name in
  `X-Forwarded-Host`. The answer is a 403 that says which header it was.
- `app.guard_studio(app_id, guard, in_production)` lets your own function decide instead of "this computer". With `True` at the end,
  Studio is there in production too, for those it lets in.

### Tunnels and proxies

**What passes on no address opens these tools to everybody it lets in**, because Lyn can't tell its visitors from you. Never put one of
these in front of a development server that others can reach:

- a raw TCP forward: `ssh -R`, `ngrok tcp`, or a port forwarded in a router
- a proxy that isn't set to pass the address on, such as nginx with only `proxy_pass`

A proxy on this computer has to send the name you browse to and the visitor's address. In nginx:

```nginx
proxy_set_header Host $host;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
```

Apache passes the address on by itself; add `ProxyPreserveHost On`.

To use Studio on another machine, bring its port to yours with `ssh -L 8080:127.0.0.1:8080 user@machine`, and open
`http://localhost:8080/_lyn/studio`.

## Components: the component graph

The Components screen draws the project from the compiler's own reading of the `.lyngl` files:

- Every component as a box: pages (with their route), layouts and components, in columns from the pages to what they
  render. A page is the first component of a file under `ui/pages` (its address comes from the file, or from
  `/// @Route("/path")`), or any component with `@Route`; a layout is the first component of a `layout.lyngl`. The
  page for what isn't found (`not_found.lyngl`) is a page without a route.
- **Renders**: an arrow from a component to each component tag in its markup, also inside `{…}`, loops and attribute
  values, labelled with the attributes it passes (`title, count, children`). A layout's dashed arrow points to the pages
  it wraps: the layout of `ui/pages` outermost, then those of the folders.
- **Contexts**: the shared values of `let cart = context("cart", [])` as round boxes. An orange arrow goes from each
  component that writes one (code that assigns to its variable, as `onClick={() => cart = [...cart, sku]}`, or
  `context_set("cart", …)` while the server renders the page), a dotted one to each component that only reads it. The
  app's Gleam code that calls `context_set("…", …)` is listed as a writer too.
- Click a box for its details: the props with their types and defaults as written, what it renders and with which
  attributes, who renders it (and a required prop they leave out), the layouts around it, and its contexts. Clicking a
  context lists who writes and who reads it.
- The list on the left filters by name, route or file; scroll to zoom and drag to move. Components that nothing
  renders, and files that couldn't be read, are listed when nothing is selected: a file with a syntax error is
  reported and the rest of the graph is still drawn.

`GET /_lyn/studio/api/graph` answers the same data as JSON, with the same guards as the rest of Studio:

```
{ components: [{ id, name, file, line, kind, route, layouts,
                 props: [{ name, type, required, default }],
                 renders: [{ component, tag, props, line }],
                 contexts: [{ id, key, kind, access, variable }] }],
  contexts: [{ id, key, kind, default, readers, writers }],
  problems: [{ file, line, message }] }
```

A component's `id` is its full name (`shop/components.Card`), `file` is the path from the app's folder, and a tag that
names no component has `component: null`. Every context has the kind `client` (its `id` is `client:cart`): Lyn-Gleam
has no separate context on the server, `context_set` gives the shared one its value before the page is sent. Every
Lyn port answers in this shape and draws it with the same view.
