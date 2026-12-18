# Cache

```gleam
// src/rates.gleam
import lyn/batteries
import lyn/json.{type JVal, JFloat, JObj}

/// Asked for once in ten minutes.
pub fn rates() -> JVal {
  case batteries.cache_get("rates") {
    Ok(saved) -> saved
    Error(_) -> {
      let fresh = slow_rates()
      batteries.cache_put("rates", fresh, 600, ["prices"])
      fresh
    }
  }
}

pub fn prices_changed() -> Nil {
  batteries.cache_flush_tag("prices")
}

fn slow_rates() -> JVal {
  JObj([#("eur", JFloat(1.08))])
}
```

| Function | |
| --- | --- |
| `cache_put(key, value, seconds, tags)` | `0` seconds: until it is removed |
| `cache_get(key)` | `Ok(value)` or `Error(Nil)` |
| `cache_forget(key)` | Removes one |
| `cache_flush_tag(tag)` | Removes all that have the tag |

## Redis

The cache is in the memory of the server. With several servers, share it:

```gleam
// src/shared_cache.gleam
import lyn/batteries
import lyn/env

pub fn connect() -> Nil {
  case env.get("REDIS_URL", "") {
    "" -> batteries.cache_use_memory()
    // redis://:password@127.0.0.1:6379/0
    url -> {
      let assert Ok(_) = batteries.cache_use_redis(url)
      Nil
    }
  }
}
```

Never cache something of one visitor under a key that others use.
