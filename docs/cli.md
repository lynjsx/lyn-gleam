# Command Line

`lyngl` works on the app in the current folder, or in the one you name as the last word.

```bash
lyngl new hello                       # a new app: layout, page, component with a server function
lyngl dev hello                       # development: reloads, Studio, source maps
lyngl dev hello --port 3000 --admin   # with the admin console
lyngl dev hello --reuse               # stops with 0 if this app's development server already runs on the port
lyngl serve hello --host 0.0.0.0      # production
lyngl check hello                     # compiles every .lyngl file, reports what is wrong
lyngl list hello                      # pages, endpoints, server functions
lyngl build hello                     # compiles the app, its pages and the SQLite driver
lyngl test hello                      # gleam test
```

`dev` and `serve` stop with an error when another program has the port. `lyngl new` also writes `.vscode/`, which uses `--reuse`:
[Debug in VS Code](hot-reloading.md#debug-in-vs-code).

## Making files

```bash
lyngl make:page Prices          # ui/pages/prices.lyngl
lyngl make:component Rating     # ui/components/rating.lyngl
lyngl make:crud Member          # list, form and server functions, with a migration
lyngl make:migration add_tags   # migrations/<time>_add_tags.sql
lyngl make:model Member         # src/models/member.gleam
lyngl ui:list                   # components to copy
lyngl ui:add DataTable          # ui/components/datatable.lyngl, public/ui.css
```

A file that is there already stays as it is.

## Database and background work

```bash
lyngl migrate                        # runs the new files of migrations/
lyngl migrate:rollback               # undoes the last batch
lyngl queue:work --queue default,mail
lyngl queue:work --once              # only the jobs that wait now
lyngl queue:status
lyngl schedule:work                  # runs scheduled tasks at their times
lyngl schedule:run                   # those of this minute, for cron
lyngl schedule:run --all             # every task, now
lyngl schedule:list
```

These start the app first (its `boot` function), because that is where jobs and tasks are registered.

## Services and editors

```bash
lyngl split:plan           # server functions by their @Service
lyngl service:keygen       # an Ed25519 key pair
lyngl lsp                  # the language server, for editors
```

## Checking in CI

```bash
gleam format --check src test
gleam build --warnings-as-errors
lyngl check
gleam test
```

Each ends with a code other than 0 when something is wrong.
