# Limits

What version 0.5.0 doesn't do, or does differently than you may expect.

## The language of `.lyngl`

- It looks like Gleam, and it isn't Gleam: expressions are JavaScript's, and Gleam's compiler doesn't see them. Types are checked for the
  arguments of pages and server functions, when they arrive. Keep larger pieces of logic in `src/`.
- `import` takes components. Gleam modules are reached with `call("name", …)`.
- No `let [a, b] = …` or `let { a } = …`, and no `<div {...attributes}>`.
- Props don't follow the parent's state: use [`context()`](context.md).
- Component names, and names of server functions, are unique in an app, whatever their module.

## Server

- SQLite only.
- Page guards are asked for the page's address. They are errors in places where nobody would ask them.
- Changes in Gleam code need a restart of `lyngl dev`.
- Live updates ask the server from time to time; there are no WebSockets.
- No HTTP/2, compression or range requests. A web server in front can add the first two.
- Mail is plain text without attachments.
- There is no online library of UI components for Gleam yet: Studio's Online Explorer shows other GitHub repositories.
- Uploads are held in memory while they arrive.
- OAuth: Lyn makes and checks the request. Your code asks the provider for the token.

## One server

Sessions, rate limits, revoked tokens and the memory cache are in one server's memory. Sessions are kept over a restart.

## Studio

- One database, so no list of connections, and no Workflows or Traces: Lyn Gleam doesn't have those.
- Live demos of components from GitHub run only where the system has a sandbox for them, and Linux needs a C compiler once:
  [Lyn Studio](studio.md#live-demos-of-components-from-github).

## Not tested

Windows, Erlang older than 27, and real S3, SMTP and Redis services: the tests use stand-ins on the same computer.
