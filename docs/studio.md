# Lyn Studio

`lyngl dev` serves development tools at `/_lyn/studio`:

| Screen | Shows |
| --- | --- |
| Overview | Counts of pages, components and functions, and the environment with secrets masked |
| Routes | Pages, endpoints and server functions |
| Database | Tables and their rows |
| Jobs | Waiting, running, done and failed |
| Profiler | The last requests: status, time, SQL statements, errors |

It answers only this computer, under the name `localhost` or its address, and not a page of another site. Another name you use for it goes
into `LYN_ALLOWED_HOSTS`. In production it doesn't exist.
