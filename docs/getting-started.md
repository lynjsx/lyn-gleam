# Getting Started

A component is a function in a `.lyngl` file that returns markup. The server renders it to HTML; the parts that react to state are compiled
to a small piece of JavaScript. Everything else of your app is ordinary Gleam in `src/`.

## Requirements

- **Gleam 1.x** and **Erlang/OTP 27 or newer**.
- **A C compiler and SQLite 3 with its header** (`libsqlite3-dev` on Debian and Ubuntu; macOS has them with the Xcode command line tools),
  if you use the database. Its driver is compiled the first time.
- **Node.js** for Lyn's browser tests only. Apps don't need it.

## Install

The package isn't on Hex. Clone the repository and put its `bin` folder on your `PATH`:

```bash
git clone https://github.com/lynjsx/lyn-gleam
export PATH="$PWD/lyn-gleam/bin:$PATH"
lyngl version
# lyn-gleam 0.3.3
```

## Make an app

```bash
lyngl new hello
lyngl dev hello
# Lyn-Gleam listening on http://127.0.0.1:8080 (dev)
# Studio: http://127.0.0.1:8080/_lyn/studio  Admin: http://127.0.0.1:8080/_lyn/admin
```

## The first page

`ui/pages/index.lyngl` is the page `/`. Replace it with this one:

```gleam
// ui/pages/index.lyngl
module hello/pages

/// @Server
pub fn greet(name: String) -> String {
  case name.trim() {
    "" -> "Hello from the server"
    clean -> "Hello, " <> clean
  }
}

pub fn Home() {
  Page.title("Hello")
  let name = state("")
  let reply = state("")
  let count = state(0)

  return (
    <main>
      <h1>Hello</h1>
      <p>Clicked <b>{count}</b></p>
      <button onClick={fn() { count = count + 1 }}>Add one</button>

      <input value={name} placeholder="Your name" onInput={fn(e) { name = e.target.value }} />
      <button onClick={fn() { reply = greet(name) }}>Greet</button>
      <p>{reply}</p>
    </main>
  )
}
```

Save it, and the open page shows it. What happens here:

- `Home` starts with a capital, so it is a **component**. The first component of a file in `ui/pages` is the page.
- `state(0)` makes a value that lives in the browser. Assigning to it in an event handler updates the markup that uses it.
- `greet` has `/// @Server`: a handler that calls it makes an HTTP request (`POST /_lyn/rpc`) and waits for the answer. There is no `await`
  to write.
- `Add one` makes no request at all.

## Add Gleam code

`src/boot.gleam` runs once, before the first request: lyn.json names it as `"bootstrap"`. Let it register a function:

```gleam
// src/boot.gleam
import gleam/list
import lyn/json.{JArr, JStr}
import lyn/ssr

pub fn boot(_app_id: String, _project_dir: String) -> Nil {
  ssr.register_fn("teas", fn(_args) {
    JArr(list.map(["Assam", "Sencha"], JStr))
  })
}
```

A page reads it with `call`:

```gleam
// ui/pages/teas.lyngl
module hello/pages

pub fn Teas() {
  let teas = prop(call("teas"))
  return <ul>{teas.map(t => <li key={t}>{t}</li>)}</ul>
}
```

`lyngl dev` runs `gleam build` by itself when it starts. Start it again after changing Gleam code.

## Project layout and lyn.json

```text
hello/
  lyn.json              configuration
  gleam.toml            the app's Gleam package
  .env                  secrets and settings of this computer (don't commit it)
  src/                  Gleam: boot.gleam, endpoints, jobs
  ui/
    components/         components
    pages/              one file per page
  public/               files served as they are: /app.css is public/app.css
  database/
    app.sqlite          the database, made on first use (don't commit it)
    migrations/         SQL files for lyngl migrate
```

It is the same in every Lyn port: [Project structure and lyn.json](project-structure.md) has every key of `lyn.json`, what older projects
have instead, and how to move one.

## Environment variables

`.env` in the app's folder is loaded first. A variable that the process already has wins over the file. `NAME=value # why` has a comment;
a value with ` #` in it needs quotes: `NAME="a #1"`. An `.env` that is there and can't be read, or
is UTF-16, stops the app. A line that isn't UTF-8 is read as Latin-1.

```text
APP_ENV=development
APP_KEY=6f1c…64 hex characters…
```

```gleam
// src/settings.gleam
import lyn/env

pub fn shop_name() -> String {
  env.get("SHOP_NAME", "Tea shop")
}

pub fn is_live() -> Bool {
  env.is_production()
}
```

| Variable | Used for |
| --- | --- |
| `APP_ENV` | `production` turns on [production mode](building-and-deploying.md#what-production-mode-changes). `lyngl serve` sets it when it isn't set |
| `APP_KEY` | Signs tokens, OAuth state and storage links. At least 32 bytes in production: `openssl rand -hex 32` |
| `APP_NAME` | The app's name, for your own code |
| `DB_DSN` | Another database than lyn.json's: `sqlite:/srv/data/app.sqlite` |
| `LYN_DATA_DIR` | Where `env.data_dir` points, instead of `database` in the project |
| `LYN_SESSION_LIFETIME` | Seconds without a request after which a session ends (43200) |
| `LYN_SESSION_FILE` | Where sign-ins are kept over a restart (`.lyn-cache/sessions`) |
| `LYN_TRUSTED_PROXIES` | Proxies whose `X-Forwarded-For` is believed: addresses or CIDR ranges, with commas |
| `LYN_ALLOWED_ORIGINS` | Other origins whose pages may post here |
| `LYN_STUDIO_HOSTS`, `LYN_ADMIN_HOSTS` | More host names under which [Studio](studio.md#who-can-open-it) and the [Admin Console](admin.md#who-gets-in) answer you |
| `LYN_ADMIN_USER` or `LYN_ADMIN_EMAIL`, `LYN_ADMIN_PASSWORD` or `LYN_ADMIN_PASSWORD_HASH` | [An account for the console](admin.md#who-gets-in) |
| `LYN_SERVICE_NAME` | This app's name between [services](microservices.md) |
| `LYN_MAX_BODY`, `LYN_MAX_CONNECTIONS`, `LYN_HEAD_TIMEOUT_MS` | [Limits of the server](building-and-deploying.md#limits-of-the-server) |
| `SMTP_HOST` and others | [Mail](mail.md) |

## Check the code

```bash
lyngl check hello
# OK: Checked 3 source files (3 components), 0 errors.
```

`lyngl check` finds mistakes in markup, unknown names, guards that nobody defined, and code the browser can't run. Gleam's own compiler checks
`src/`.

## Next

- [Components](components.md): state, handlers, server functions
- [Pages](pages.md): URLs, layouts, navigation
- [Snippets](snippets.md): short recipes to copy
- [Building and Deploying](building-and-deploying.md)
- [Limits](limits.md)
