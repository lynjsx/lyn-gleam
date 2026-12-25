# Lyn Gleam (`.lyngl`)

Write a web app in Gleam: pages, the parts that react in the browser, and server functions, together in `.lyngl` files. The server renders
HTML. Event handlers are translated to JavaScript, and a handler that calls a server function makes the HTTP request for you. The database,
mail, jobs and endpoints are plain Gleam.

**[Lyn Gleam on lynjsx.com](https://lynjsx.com/gleam)** · [Guides](https://lynjsx.com/gleam/docs) · [Live demos](https://lynjsx.com/gleam/demo)

Version 0.5.1 is an early release. Read [Limits](docs/limits.md) and [Security](docs/security.md#check-these-first) before you put an app
online.

Lyn Gleam belongs to the [LynJSX](https://lynjsx.com) family, with the same ideas for other languages.

## An example

```gleam
// ui/pages/index.lyngl
module notes/pages

import notes/components.{DeliveryQuote}

pub fn Notes() {
  Page.title("Notes")
  let notes = live("notes", call("notes_list"), "notes_list")
  let draft = state("")
  let error = state("")

  fn add(e) {
    e.preventDefault();
    try {
      notes = notes_add(draft);
      draft = "";
      error = "";
    } catch (err) {
      error = err.message;
    }
  }

  return (
    <main>
      <h1>Notes</h1>
      <form onSubmit={add}>
        <input value={draft} onInput={fn(e) { draft = e.target.value }} />
        <button>Add</button>
      </form>
      <p class="error">{error}</p>
      <ul>{notes.map(n => <li key={n.id}>{n.body}</li>)}</ul>
      <DeliveryQuote />
    </main>
  )
}
```

```gleam
// ui/components/delivery_quote.lyngl
module notes/components

/// @Server
pub fn quote_delivery(items: Int) -> String {
  case items >= 5 {
    True -> "Free delivery in 2 days"
    False -> "Delivery in 2 days for $4"
  }
}

pub fn DeliveryQuote() {
  let items = state(1)
  let answer = state("")

  if answer != "" {
    return <p>{answer} <button onClick={fn() { answer = "" }}>Change</button></p>
  }

  return (
    <p>
      {items} items
      <button onClick={fn() { items = items + 1 }}>More</button>
      <button onClick={fn() { answer = quote_delivery(items) }}>Ask</button>
    </p>
  )
}
```

```gleam
// src/boot.gleam
import gleam/result
import lyn/batteries
import lyn/db
import lyn/json.{JArr, JNull, JObj}
import lyn/rpc
import lyn/ssr
import lyn/validation

pub fn boot(_app_id: String, _project_dir: String) -> Nil {
  let assert Ok(_) =
    db.execute(
      "CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)",
      [],
    )
  batteries.live_channel("notes", fn(_user, _params) { True })

  ssr.register_fn("notes_list", fn(_args) { all() })
  rpc.register(rpc.RpcSpec(
    name: "notes_list",
    params: [],
    attrs: rpc.empty_attrs(),
    source_file: "src/boot.gleam",
    handler: fn(_args, _req) { Ok(all()) },
  ))
  rpc.register(rpc.RpcSpec(
    name: "notes_add",
    params: [rpc.ParamSpec("body", "String", False, JNull)],
    attrs: rpc.empty_attrs(),
    source_file: "src/boot.gleam",
    handler: fn(args, _req) { add(args) },
  ))
}

fn all() {
  db.query("SELECT id, body FROM notes ORDER BY id DESC LIMIT 50", [])
  |> result.unwrap([])
  |> JArr
}

fn add(args) {
  let assert [body] = args
  case validation.validate(JObj([#("note", body)]), [#("note", "required|max:140")]) {
    Error([#(_, message), ..]) -> Error(#(422, message))
    _ -> {
      let _ = db.execute("INSERT INTO notes (body) VALUES (?)", [body])
      let _ = batteries.live_publish("notes", "added", JNull)
      Ok(all())
    }
  }
}
```

```json
{ "name": "Notes", "bootstrap": "src/boot.gleam", "database": "database/notes.sqlite" }
```

- `quote_delivery` and `notes_add` run on the server. The handlers call them as if they were local, without `await`.
- `if answer != ""` follows the state in the browser.
- `live(…)` asks again when something is published on `notes`, so a note added in one window shows up in the others.
- The page works as HTML before any script runs.

## Quickstart

```bash
# Ubuntu (its own Erlang is too old, and it has no Gleam)
sudo add-apt-repository -y ppa:rabbitmq/rabbitmq-erlang
sudo apt-get install -y git curl erlang gcc libc6-dev libsqlite3-dev
curl -fsSL https://github.com/gleam-lang/gleam/releases/download/v1.19.2/gleam-v1.19.2-$(uname -m)-unknown-linux-musl.tar.gz |
  sudo tar xz -C /usr/local/bin gleam
# macOS (with Apple's command line tools: xcode-select --install)
brew install gleam
```

```bash
git clone https://github.com/lynjsx/lyn-gleam
export PATH="$PWD/lyn-gleam/bin:$PATH"
lyngl new hello
cd hello
lyngl migrate
lyngl dev
```

Open http://127.0.0.1:8080, and make your account at http://127.0.0.1:8080/register. http://127.0.0.1:8080/_lyn/studio is Studio.
`lyngl new` also takes `--minimal`, `--api` and `--saas`: [Getting Started](docs/getting-started.md) goes on from here.

To look at one of the example apps:

```bash
cd ..
lyngl dev lyn-gleam/examples/kanban --port 8764
```

| Example | |
| --- | --- |
| [`examples/site`](examples/site) | A small tea shop: pages, a layout, a cart |
| [`examples/kanban`](examples/kanban) | A project board with SQLite, drag and drop, uploads, jobs |
| [`examples/roster`](examples/roster) | Shift planning for a hospital |
| [`examples/coop`](examples/coop) | A portal for a cooperative: members, loans, a shop |

## What is in it

| Part | | Guide |
| --- | --- | --- |
| Components | `state()`, `if` and `case` that follow it, derived values, `context()`, drag and drop. Pages without interactive parts load no script | [Components](docs/components.md) |
| Pages | Files as URLs, parameters, nested layouts, titles, 404 | [Pages](docs/pages.md) |
| Server functions | Called from handlers, with checked arguments, `@Auth`, `@Permission` and `@RateLimit` | [Components](docs/components.md#server-functions) |
| Endpoints | `app.add_endpoint`, uploads, `validate`, CORS | [Endpoints](docs/endpoints.md) |
| Database | SQLite: queries, transactions, migrations, models | [Database](docs/database.md) |
| Auth | Passwords, sessions, tokens, OAuth, roles and permissions in markup: `<button permission="tasks.delete">` | [Auth](docs/auth-and-middleware.md) |
| Live updates | `live()` with channels that are closed until you open them | [Live Updates](docs/live.md) |
| Background work | Jobs with progress, a cron-like schedule | [Jobs](docs/queue-and-schedule.md) |
| Storage, mail, cache | Local disk and S3, SMTP, memory and Redis | [Storage](docs/uploads-and-storage.md), [Mail](docs/mail.md), [Cache](docs/cache.md) |
| Admin console | `/_lyn/admin`: your functions with their forms, tables and charts, each with its permission; roles and groups | [Admin Console](docs/admin.md) |
| Tools | A test client, a language server, Studio with a component graph, SQL, live events, tasks, mail, a profiler and a UI kit, hot reloading | [Testing](docs/testing.md), [Editors](docs/editors.md), [Studio](docs/studio.md), [Deploying](docs/building-and-deploying.md) |

All guides: [docs/README.md](docs/README.md). For AI assistants there is [llms.txt](llms.txt).

## Working on Lyn Gleam

```bash
gleam test                        # needs Node.js and a C compiler with SQLite; also compiles the code in the guides
gleam format --check src test
npm ci && npm run build           # only after changing runtime/
```

Report security problems as described in [SECURITY.md](SECURITY.md). Lyn Gleam is under the license in [LICENSE](LICENSE).
