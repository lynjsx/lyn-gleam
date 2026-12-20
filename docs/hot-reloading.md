# Hot Reloading

`lyngl dev` watches the app. Save a file, and the open pages show the change; they keep their state and the scroll position.

| Change | What happens |
| --- | --- |
| `.lyngl` files | Compiled again, and open pages are updated in place |
| Stylesheets in `public/` | Only the stylesheets are loaded again |
| `lyn.json`, `.env`, Gleam code in `src/` | Start `lyngl dev` again. Sign-ins are kept |

A file with an error shows the message on the page, with its file and line. Save the fix, and the page comes back.

Pages ask `/_lyn/hmr` twice a second. It answers this computer only, and is a 404 in production.

## Debug in VS Code

`lyngl new` writes a `.vscode` folder. Open the app's folder in VS Code, set a breakpoint in an event of a `.lyngl` file, and press F5:

| Option | What it does |
| --- | --- |
| **Lyn: browser only** | Starts `lyngl dev --reuse`, opens Chrome at `http://127.0.0.1:8080`, and stops at breakpoints in events |

- `lyngl dev` sends the browser a map from the code of each event to its lines in the `.lyngl` file. It has the text of the events, and nothing
  else of the file. `lyngl serve` sends no map.
- `lyngl` has to be on the `PATH` that VS Code has. Start VS Code with `code .` from a terminal where `lyngl help` works.
- A development server of this project that runs already is used. If another program has port 8080, the task stops with a message: change the
  port in both files.
- With DevTools open in that Chrome window, both DevTools and VS Code stop at a breakpoint. Use one of them.
- Breakpoints in code that runs on the server don't work: VS Code has no debugger that knows Gleam or `.lyngl` files. `echo value` in a Gleam
  function of `src/` shows a value in the terminal.

For a project without these files, make `.vscode/launch.json`:

```json
{
  "version": "0.2.0",
  "configurations": [
    {
      "name": "Lyn: browser only",
      "type": "chrome",
      "request": "launch",
      "url": "http://127.0.0.1:8080",
      "webRoot": "${workspaceFolder}",
      "preLaunchTask": "lyngl dev",
      "skipFiles": ["**/_lyn/**"]
    }
  ]
}
```

and `.vscode/tasks.json`:

```json
{
  "version": "2.0.0",
  "tasks": [
    {
      "label": "lyngl dev",
      "type": "shell",
      "command": "lyngl dev --reuse",
      "options": { "cwd": "${workspaceFolder}" },
      "isBackground": true,
      "problemMatcher": {
        "owner": "lyn",
        "pattern": { "regexp": "^(__lyn_none__)(\\d+)(.*)$", "file": 1, "line": 2, "message": 3 },
        "background": {
          "activeOnStart": true,
          "beginsPattern": "^__lyn_none__$",
          "endsPattern": "Lyn-Gleam (listening|already running) on"
        }
      }
    }
  ]
}
```

and put `"debug.allowBreakpointsEverywhere": true` in `.vscode/settings.json`, so that VS Code lets you set breakpoints in `.lyngl` files.
