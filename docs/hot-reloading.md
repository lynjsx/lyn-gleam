# Hot Reloading

`lyngl dev` watches the app. Save a file, and the open pages show the change; they keep their state and the scroll position.

| Change | What happens |
| --- | --- |
| `.lyngl` and `.lgleam` files | Compiled again, and open pages are updated in place |
| Stylesheets in `public/` | Only the stylesheets are loaded again |
| `lyn.json`, `.env`, Gleam code in `src/` | Start `lyngl dev` again. Sign-ins are kept |

A file with an error shows the message on the page, with its file and line. Save the fix, and the page comes back. Only a browser on the
computer that runs `lyngl dev` reads what went wrong: on a phone, or through a tunnel, the page only says that something did, and the
terminal has the details. Passwords and keys in a message are masked everywhere.

Pages ask `/_lyn/hmr` twice a second. It answers this computer only, and is a 404 in production. On a phone, or through a
tunnel, load the page again yourself: [Who can open it](studio.md#who-can-open-it).
