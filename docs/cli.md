# Command Line

`lyngl` works on the app in the current folder, or in the one you name as the last word.

```bash
lyngl new hello                       # a new app: the standard folders, a page, a component with a server function
lyngl new hello --ext=lgleam         # the same with .lgleam files (see Project Structure)
lyngl dev hello                       # development: reloads, Studio, the Admin Console, source maps
lyngl dev hello --port 3000           # (lyn.json's "port" without it)
lyngl serve hello --host 0.0.0.0      # production
lyngl check hello                     # compiles every source file, reports what is wrong
lyngl list hello                      # pages, endpoints, server functions
lyngl build hello                     # compiles the app, its pages and the SQLite driver
lyngl test hello                      # gleam test
```

## Making files

```bash
lyngl make:page Prices          # ui/pages/prices.lyngl
lyngl make:component Rating     # ui/components/rating.lyngl
lyngl make:crud Member          # a page for a table: list, search, add, change, delete
lyngl make:crud Tea --fields name:string,price:float   # with a migration when there is no such table
lyngl make:migration add_tags   # database/migrations/<time>_add_tags.sql
lyngl make:model Member         # src/models/member.gleam
lyngl ui:list                   # components to copy
lyngl ui:add DataTable          # ui/components/datatable.lyngl, public/ui.css
lyngl ui:export ui/components/card.lyngl    # ui/components/card.lyn-ui.json, for other projects
lyngl ui:install card.lyn-ui.json           # such a file into this project
```

A file that is there already stays as it is; `make:crud`, `ui:add` and `ui:install` replace it with `--force`. `make:crud` also takes
`--virtual` (one long list instead of pages) and `--auth` (signed-in people only). Columns that hold secrets by
their names (`password_hash`, `remember_token`) or decide who may do what (`role`, `is_admin`) are left out, unless `--fields` names them.
Numbers beyond 9007199254740991, which a browser would round, are texts in the page, so ids of that size find their row. A page of v0.3.3 or older stays
as it is; make it again with `--force` if its table has such ids. Folders come from [lyn.json](project-structure.md).

## Database and background work

```bash
lyngl migrate                        # runs the new files of database/migrations/
lyngl migrate:rollback               # undoes the last batch
lyngl migrate:status                 # which ran, and which wait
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
