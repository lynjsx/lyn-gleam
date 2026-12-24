# Mail

```gleam
// src/welcome.gleam
import lyn/batteries

pub fn send(email: String, name: String) -> Result(Int, String) {
  batteries.mail_queue(email, "Welcome, " <> name, "Good to have you here.\n")
}
```

| Function | |
| --- | --- |
| `mail_send(to, subject, text)` | Now; the visitor waits |
| `mail_queue(to, subject, text)` | In the background, tried again when it fails. Needs the database and `lyngl queue:work` |

Addresses and subjects with a line break are errors, so nobody adds recipients of their own.

## The server

```text
SMTP_HOST=smtp.example.com
SMTP_PORT=587
SMTP_TLS=starttls
SMTP_USERNAME=shop
SMTP_PASSWORD=…
MAIL_FROM=Tea shop <shop@example.com>
```

`SMTP_TLS` is `starttls`, `implicit` (port 465) or `none`. The server's certificate is checked; `SMTP_CA_FILE` names an authority of your
own. A password is never sent without TLS. Without `SMTP_HOST`, `mail_send` is an error in production, and only keeps the message while
developing.

Or in code:

```gleam
// src/post.gleam
import lyn/batteries
import lyn/env

pub fn configure() -> Nil {
  batteries.mail_use_smtp(batteries.Smtp(
    host: "smtp.example.com",
    port: 465,
    tls: "implicit",
    username: "shop",
    password: env.get("SMTP_PASSWORD", ""),
    ca_file: "",
  ))
  let assert Ok(_) = batteries.mail_default_from("shop@example.com", "Tea shop")
  Nil
}
```

## In tests

```gleam
// test/welcome_test.gleam
import lyn/batteries
import lyn/json

pub fn says_welcome_test() {
  batteries.mail_fake()
  let assert Ok(_) = batteries.mail_send("ann@example.com", "Welcome", "Hi")
  let assert [mail] = batteries.mail_sent()
  let assert "ann@example.com" = json.get_str(mail, "to", "")
  batteries.mail_reset()
}
```

`mail_use_log("/tmp/mail.txt")` writes messages to a file instead.

Messages are plain text. While developing, Studio's Activity tab shows [the last ones](studio.md#activity-what-the-app-does-when-nobody-looks).
