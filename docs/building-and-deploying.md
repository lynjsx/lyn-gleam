# Building and Deploying

## Build

```bash
lyngl build /srv/shop
# Built 12 pages into /srv/shop/.lyn-cache
```

This compiles the Gleam code, the pages and the SQLite driver. On the server:

| Needed | |
| --- | --- |
| Erlang/OTP 27 or newer | to run |
| The lyn-gleam folder with its `build/` and `priv/` | `bin/lyngl` starts the app |
| Your app with its `build/` | |
| The SQLite library | `libsqlite3-0` on Debian and Ubuntu |

Build on a machine like the server: the SQLite driver is a program for one system. With `LYN_PREBUILT=1`, `lyngl` never builds, so the server
needs neither Gleam nor a C compiler. (The other small C program, `priv/native/lyn_helper`, is [for Studio](studio.md#the-small-c-program); a
production server does without it.)

## Run

```bash
APP_ENV=production APP_KEY=… LYN_PREBUILT=1 lyngl serve /srv/shop --port 8080
# Lyn-Gleam listening on http://127.0.0.1:8080 (production)
```

As a systemd service:

```ini
[Service]
ExecStart=/opt/lyn-gleam/bin/lyngl serve /srv/shop --port 8080
Environment=APP_ENV=production LYN_PREBUILT=1 LYN_DATA_DIR=/var/lib/shop LYN_TRUSTED_PROXIES=127.0.0.1
EnvironmentFile=/etc/shop.env
Restart=always
User=shop

[Install]
WantedBy=multi-user.target
```

The database of lyn.json is in the app's folder; `DB_DSN=sqlite:/var/lib/shop/app.sqlite` puts it elsewhere.

`/etc/shop.env` holds `APP_KEY=…` (from `openssl rand -hex 32`), readable by root only. The user `shop` must be able to write to
`LYN_DATA_DIR` and `.lyn-cache`. A second service runs `lyngl queue:work /srv/shop`, a third `lyngl schedule:work /srv/shop`.

Put a web server in front for HTTPS. With Caddy:

```text
shop.example.com {
    reverse_proxy 127.0.0.1:8080
}
```

## What production mode changes

| | Development | Production |
| --- | --- | --- |
| Studio, reloading, source maps | on, for this computer | 404 |
| Errors | The message and its line, for this computer | "Something went wrong"; details on stderr |
| `APP_KEY` | made up when missing | needed for tokens, OAuth and signed links |
| Mail without a server | kept in memory | an error |
| Admin console | on; offers the administrators as buttons, for this computer | off until the app or `LYN_ADMIN_PASSWORD` turns it on, and asks for a password |

## Limits of the server

| Variable | Default | |
| --- | --- | --- |
| `LYN_MAX_BODY` | 12582912 | Bytes of one request |
| `LYN_MAX_CONNECTIONS` | 1000 | At the same time |
| `LYN_HEAD_TIMEOUT_MS` | 10000 | For the whole head of a request |

## Several servers

Sessions, rate limits and the memory cache belong to one server. Behind a load balancer, send each visitor to the same one, and use
[Redis](cache.md#redis) for the cache.
