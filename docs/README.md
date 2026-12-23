# Documentation

The guides for Lyn Gleam 0.3.3. New here? Read [Getting Started](getting-started.md), then [Components](components.md) and
[Pages](pages.md), and look at [Limits](limits.md) for what it doesn't do.

## Start

| Guide | About |
| --- | --- |
| [Getting Started](getting-started.md) | Install, a first page, `.env` |
| [Project Structure and lyn.json](project-structure.md) | The folders, every key, moving an older project |
| [Snippets](snippets.md) | Short recipes to copy |
| [Command Line](cli.md) | Every `lyngl` command, and checks for CI |

## Pages and components

| Guide | About |
| --- | --- |
| [Components](components.md) | Markup, state, events, server functions, drag and drop |
| [Pages, Layouts and Navigation](pages.md) | URLs, parameters, titles, layouts, 404 |
| [Shared Context](context.md) | State that several components share |
| [The Language of `.lyngl`](browser-stdlib.md) | What markup and handlers can use |
| [UI Components](ui-components.md) | `Card`, `DataTable`, `Modal`, `Toast` and others to copy, sharing your own |

## Server

| Guide | About |
| --- | --- |
| [JSON Endpoints and Validation](endpoints.md) | Requests, responses, `validate`, CORS |
| [Database](database.md) | SQLite, queries, transactions, migrations, models |
| [Cache](cache.md) | Memory, Redis, tags |
| [Uploads and Storage](uploads-and-storage.md) | Checking files, local disk and S3, signed links |
| [Mail](mail.md) | SMTP, sending in the background, tests |
| [Auth, Permissions and Middleware](auth-and-middleware.md) | Sign-in, guards, roles, sessions, tokens, OAuth |
| [Admin Console](admin.md) | `/_lyn/admin`: functions with forms, who gets in, roles and groups |
| [Security](security.md) | What to check first, headers, proxies, secrets |

## Live and background

| Guide | About |
| --- | --- |
| [Live Updates](live.md) | `live()`, channels, who may listen |
| [Jobs and Schedules](queue-and-schedule.md) | Background jobs with progress, cron |
| [Microservices](microservices.md) | Signed requests between services |

## Working with it

| Guide | About |
| --- | --- |
| [Hot Reloading](hot-reloading.md) | What `lyngl dev` picks up |
| [Lyn Studio](studio.md) | Routes, the component graph, database, jobs, live events, tasks, mail, requests and the UI kit while developing |
| [Editors](editors.md) | The language server, VS Code, Neovim, Helix |
| [Testing](testing.md) | A test client, and the browser code in Node.js |
| [Building and Deploying](building-and-deploying.md) | What to copy, production mode |
| [Limits](limits.md) | What this version doesn't do |
