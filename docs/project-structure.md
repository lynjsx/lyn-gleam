# Project structure and lyn.json

Every Lyn port (PHP, Go, Python, Ruby, Gleam and the rest) uses the same project layout and the same `lyn.json` keys, so a Lyn app looks
the same whatever language runs it. This page is the same in every port; only the code-entry file and the module syntax change. In
lyn-gleam the code entry is `src/boot.gleam`: Gleam compiles only what is in `src/`, so the app's code can't be in `app/` as in other ports.

## The layout

`lyngl new my-app` creates:

```text
my-app/
├── lyn.json              the project's settings (below)
├── .env                  APP_ENV, APP_KEY (random), APP_NAME; never committed
├── .gitignore            .env, the cache, build/, database/*.sqlite
├── gleam.toml            the app's Gleam package, and manifest.toml
├── ui/
│   ├── pages/            pages: ui/pages/index.lyngl is /, ui/pages/layout.lyngl wraps them
│   └── components/       components the pages use
├── public/               static files (images, CSS, favicon), served as they are
├── database/
│   ├── app.sqlite        the default SQLite database (created on first use, gitignored)
│   └── migrations/       migrations, run in file-name order
├── src/                  server code in Gleam, with the bootstrap: src/boot.gleam
└── test/                 the app's tests: lyngl test
```

Other folders under `ui/` are yours: `ui/admin/` for functions of the Admin Console, `ui/billing/` for a team's feature. Every source
file under a source folder belongs to the project.

## File extensions

A source file ends in `.lyngl` or in `.lgleam`: `card.lyngl` and `card.lgleam` are the same kind of file. Use the one you like, or both in
one project; components, pages, layouts and hot reloading work across them. To switch, rename the files: nothing in them changes, and
addresses stay the same (`ui/pages/about.lgleam` is still `/about`).

`"extension"` in lyn.json says which one the generators write (`lyngl make:page`, `make:component`, `make:crud`, `ui:add`, `ui:install`,
Studio's UI kit). `lyngl new my-app --ext=lgleam` starts an app with it. A component can't be in two files, so having `Card` in both
`card.lyngl` and `card.lgleam` is an error that names both files; the generators refuse or replace the file that is there, whichever
extension it has.

Every Lyn port has two extensions: its own `.lyn…` one, and `l` with the language's (`.lphp`, `.lpy`, `.lgo`).

## lyn.json

```json
{
  "name": "My App",
  "sources": ["ui"],
  "pages": "ui/pages",
  "components": "ui/components",
  "extension": "lyngl",
  "public": "public",
  "cache": ".lyn-cache",
  "navigation": "spa",
  "bootstrap": "src/boot.gleam",
  "database": "database/app.sqlite",
  "migrations": "database/migrations",
  "port": 8080
}
```

Every key may be left out, or be `null`; the default is used then. `lyngl new` writes them all so they are easy to find and change. Paths
are relative to the folder lyn.json is in (absolute paths work too, except for `bootstrap`).

A key with a wrong value (`"port": "http"`, a number where a folder goes) is named once on the command line (or in the server's log) and
its default is used: the other keys still count. `lyngl check` and `lyngl build` fail until it is right. Only a wrong `sources` or
`bootstrap`, or a file that isn't a JSON object, stops the app: without its bootstrap it would run without its sign-in and access rules.
Keys Lyn doesn't know are ignored. lyn.json may be saved with Windows line endings and a byte order mark.

| Key | Meaning | Default |
| --- | --- | --- |
| `name` | The app's name: the Admin Console's title (`<name> Admin`) | none (`Lyn Admin`) |
| `sources` | The source folders. A source file names its module itself, so this is a list; an object (`{"ui": "…"}`, as ports with namespaces write it) is read as its keys | `["ui"]`, and `"src"` when it has source files |
| `pages` | The pages folder; `false` for none | `ui/pages` |
| `components` | The components folder: where `lyngl ui:add`, Studio's UI kit and the generators put components | `ui/components` |
| `extension` | What the generators write: `"lyngl"` or `"lgleam"`. Both are read, whatever it says: [File extensions](#file-extensions) | `lyngl` |
| `public` | Static files, served as they are (never dotfiles) | `public` |
| `cache` | Compiled files, sign-ins, and what [Studio](studio.md#what-is-kept-for-these-pages) keeps while developing | `.lyn-cache` |
| `navigation` | `"spa"`: links load the next page in the background and keep shared layouts alive; `"mpa"`: every link loads a whole page | `"spa"` |
| `bootstrap` | The Gleam file every entry point runs first (`pub fn boot(app_id: String, project_dir: String) -> Nil`): sign-in, jobs, endpoints, another database | `src/boot.gleam` when that file exists |
| `database` | The default SQLite database: used when the bootstrap connects no database. Opened on the first query | none |
| `migrations` | The migrations folder: `lyngl migrate`, `lyngl make:migration`, Studio's Migrations tab | `database/migrations` |
| `port` | The port `lyngl dev` and `lyngl serve` listen on unless `--port` is given | `8080` |

lyn-gleam: `"ssr"` is accepted as another name for `"mpa"`. `DB_DSN` in `.env` (`sqlite:/srv/data/app.sqlite`) names another database
than `database`. SQLite is the only driver: an app with a `DB_DSN` for MySQL or PostgreSQL doesn't start instead of writing to an empty
file; use a Gleam package for those in the bootstrap.

## Folder names and case

The standard folders are lowercase: `ui/pages`, `ui/components`. Gleam's own rule for modules fits: `module app/components`, and a
component's file is named after it in snake case (`ui/components/data_grid.lyngl` has `DataGrid`).

## Compatibility

Projects made before this layout keep working unchanged:

- `"boot_module": "my_app"` still names the bootstrap, and `"title"` the app.
- `migrations/` is still read when there is no `database/migrations/`, and `data/` when there is no `database/`, or no database in it
  (what `env.data_dir` gives).
- Source files in `src/` are still found when `sources` isn't set.
- Each older name prints one line that says the new one, once per start: `lyn.json: "title" is now "name"`,
  `lyn.json: "boot_module": "my_app" is now "bootstrap": "src/my_app.gleam"`,
  `The migrations folder is now database/migrations (migrations/ is still read)`. With both names in lyn.json, the new one counts.

`lyngl new` only writes the standard layout.

## What `lyngl new` writes

`lyn.json` with every key above, `.env` with a random `APP_KEY`, `.gitignore`, `gleam.toml` and `manifest.toml`, `src/boot.gleam`,
`ui/pages/layout.lyngl`, `ui/pages/index.lyngl`, `ui/components/greeter.lyngl`, `public/style.css`, a first test in `test/` and
`database/migrations/` (with a `.gitkeep`). `.env` can be read by its owner only. The presets add:

| | |
| --- | --- |
| `lyngl new my-shop` | `/register`, `/login`, `/dashboard`, `src/accounts.gleam` and the migration of `users` |
| `--saas` | the same, `/projects` (everybody sees their own), `/settings` and `src/projects.gleam` |
| `--api` | `/api/items`: `src/items.gleam` and its migration |
| `--minimal` | nothing |

No account is there from the start. Whoever signs up has the role `member`; the role `admin` may do everything.

The app's name comes from its folder: `lyngl new my-shop` names it "My Shop" in `lyn.json` and `.env`. `lyngl new` makes a new folder, or
fills one that is empty or has only `.git` in it; it never writes into a folder that has files.

## Upgrading an existing project

The old layout keeps working; what an app [from 0.4](#what-an-app-from-04-can-notice) or [from 0.3](#what-an-app-from-03-can-notice) can notice is below. To use the standard layout:

1. Write `"bootstrap": "src/my_app.gleam"` instead of `"boot_module": "my_app"`. The file may keep its name; `src/boot.gleam` is found
   without the key.
2. Move `migrations/` to `database/migrations/`. The names of the files stay, so what ran already doesn't run again.
3. Move the database: with the server stopped, move all of `data/` to `database/` (`-wal` and `-shm` files too), and add
   `/database/*.sqlite*` to `.gitignore`. Or leave it, and name it: `"database": "data/app.sqlite"`.
4. Rename `"title"` to `"name"`, set `"sources": ["ui"]`, and add the keys you want: `components`, `database`, `migrations`, `port`.
5. `"navigation": "ssr"` may become `"mpa"`; both work.

## What an app from 0.4 can notice

- **A page without a title** has the app's name (lyn.json's `name`, else `.env`'s `APP_NAME`, else the folder's). It was "Lyn-Gleam App".
- **Commands** refuse options that they don't have (they were taken and did nothing), and a folder without an app: `lyngl check` in an empty
  folder was "0 errors". In a folder below the app's they work on the app.
- **`lyngl make:crud`**: new pages of tables with a `_` are at `/log-entries` instead of `/log_entries`. While a migration that makes the
  table waits, a second one is refused. Pages that are there stay as they are.
- **New migrations** are called `2026_12_22_101500_…`, as in the other ports, instead of `20261222_101500_…`, and two made in one second run in
  the order in which they were made. Files that are there keep their names, and new ones run after them.

## What an app from 0.3 can notice

**Settings**

- `APP_ENV` with a name that Lyn doesn't know counts as production, and the terminal says so once: `staging`, or a misspelled `prodution`.
  It counted as development. If you develop with a name of your own, write `local`. Known are `development`, `dev`, `local`, `test`,
  `testing`, `production` and `prod`.
- A variable of the process wins over the same one in `.env`. Until 0.3.3 `.env` won, although the guide said otherwise. Look for names
  that are in both.
- `NAME=value # why` and `NAME="value" # why` have a comment; it was a part of the value. Put a value with ` #` in it into quotes.
- An `.env` that is there and can't be read stops the app. It was ignored.
- An `.env` with a byte order mark is read whole (its first name was lost), and one with a letter that isn't UTF-8, too (it was ignored):
  a line that isn't UTF-8 is read as Latin-1.
- `LYN_STUDIO_HOSTS` is the name for `LYN_ALLOWED_HOSTS`, which is still read.

**Pages**

- Two pages at one address (`about.lyngl` and `about/index.lyngl`, `[id].lyngl` and `[slug].lyngl`, a file and an `@Route`), and two
  layouts or two pages for what isn't found in one folder, are an error of `lyngl check` that names both files, and the app doesn't start.
  One of them was never shown. `lyngl check` before you update a server.
- A redirect whose address begins with a blank is refused with a 400. Characters outside ASCII in an address go out percent-encoded.
- `email`, `url`, `in` and `max` of `validate` look at the value as it is: `"ann@x.example\n"` isn't a valid address any more. Trim what
  people type before you check and store it.

**Errors**

- While developing, only a browser on the computer that runs `lyngl dev` reads what went wrong. Everybody else (a phone, a tunnel, a
  colleague) gets a page or JSON that says only that something did; the terminal has the details. An error names the line of the file.
- A `Forwarded` header that can't be read, or names nobody, counts as a visitor from elsewhere; so do headers whose name ends in
  `-Real-IP`, `-Connecting-IP` or `-Client-IP`.

- `queue_job_progress` says `The job failed`, while developing too. The reason is in Studio and in the terminal.

**Text**

- What visitors type is escaped sign by sign. A quote with an accent mark after it (U+0301) went into an attribute as it was. In your own
  code, use `lyn/exact` where you look for a quote, a slash or a dot in text from outside: `gleam/string` takes a sign and the mark after
  it for one character, and doesn't find the sign.

**Studio and the Admin Console**

- `lyngl dev` turns the [Admin Console](admin.md) on for every app. It was off without `enable_admin` or `--admin`, and always asked for a
  sign-in; without a `users` table, `use_accounts` or a rule it is open now, at this computer only.
- It checks the host name in development also when it has a password: put a tunnel's name into `LYN_ADMIN_HOSTS`.
- While its accounts can't be read nobody comes in: a page that says so (403), and 503 from its API.
- Permission keys ignore upper and lower case, `a|b` and `a,b` mean either one, and roles made in the console count in every check.

**Tasks, live values and limits**

- A scheduled task whose time can't be read never runs, and says so; the app and the other tasks go on. The app stopped at the start.
- When the clocks go back, a task of every few minutes runs in both hours, and one with a fixed hour once. When they go forward, a time
  that is left out runs right after it.
- A task whose claim fails counts as failed; it was skipped. `lyngl schedule:run` ends with 1 when a task failed.
- The numbers of live events begin at the clock's milliseconds, so they don't start over with a new database or server.
- Another database file that takes the place of the open one is used without a restart; the old one was used until the server ended.
- Limits count an IPv6 visitor by the network (`/64`), not by the single address.

**Gleam code**

- Gone, without having been in a guide: `http.host_name`, `http.bare_host`, `batteries.uikit_list`, `uikit_source` and `uikit_css`,
  `admin.is_developer`, `admin.is_local_name`, `dev.render_error_page`, `dev.profiler_*`, `studio.refuse_request` and `refuse_visitor`.
- `db.QueryLog.duration_ms` is a `Float`. `AdminConfig` and `StudioConfig` have more fields: write
  `AdminConfig(..admin.default_config(), title: "…")`.

**Text typed before the page has started.** What a visitor typed or chose in an `<input>` (also a checkbox or a radio button) or a
`<textarea>` before the page's JavaScript ran, or what the browser filled in after a reload, now stays in markup that the browser renders
again, when the server wrote the field for the value the state has. The state doesn't know it until an event reports it. A `<textarea>` with
a `value` inside a condition or a list was empty as soon as the page had loaded; it keeps its text now.
