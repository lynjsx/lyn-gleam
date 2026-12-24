//// Granular RBAC Permissions Engine (Roles, Groups, Wildcards, SSR Stripping & Client Meta).

import gleam/list
import gleam/string
import lyn/auth
import lyn/exact
import lyn/ffi
import lyn/json.{type JVal, JNull}
import lyn/rbac

const active_key = "rbac_active"

const roles_prefix = "rbac_role:"

const user_roles_prefix = "rbac_urole:"

const user_perms_prefix = "rbac_uperm:"

const role_resolver_key = "rbac_role_resolver"

const unlimited_key = "rbac:unlimited"

pub fn reset() -> Nil {
  ffi.kv_del(active_key)
  ffi.kv_clear_prefix(roles_prefix)
  ffi.kv_clear_prefix(user_roles_prefix)
  ffi.kv_clear_prefix(user_perms_prefix)
  ffi.kv_del(role_resolver_key)
}

pub fn is_active() -> Bool {
  case ffi.kv_get(active_key) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> False
  }
}

pub fn define_role(role: String, perms: List(String)) -> Nil {
  ffi.kv_put(active_key, True)
  ffi.kv_put(roles_prefix <> role, perms)
}

pub fn assign_role(user_id: String, role: String) -> Nil {
  ffi.kv_put(active_key, True)
  let cur: List(String) = case ffi.kv_get(user_roles_prefix <> user_id) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
  case list.contains(cur, role) {
    True -> Nil
    False -> ffi.kv_put(user_roles_prefix <> user_id, [role, ..cur])
  }
}

pub fn grant_user(user_id: String, perm: String) -> Nil {
  ffi.kv_put(active_key, True)
  let cur: List(String) = case ffi.kv_get(user_perms_prefix <> user_id) {
    Ok(v) -> ffi.unsafe_coerce(v)
    Error(_) -> []
  }
  case list.contains(cur, perm) {
    True -> Nil
    False -> ffi.kv_put(user_perms_prefix <> user_id, [perm, ..cur])
  }
}

pub fn configure_role_resolver(resolver: fn(JVal) -> List(String)) -> Nil {
  ffi.kv_put(active_key, True)
  ffi.kv_put(role_resolver_key, resolver)
}

/// What the user holds: what the code gives (`define_role`, `assign_role`, `grant_user`,
/// the role resolver), and what the roles made in the Admin Console give.
pub fn effective_permissions_for(u: JVal) -> List(String) {
  case u == JNull, is_unlimited(u) {
    True, _ -> []
    _, True -> ["*"]
    False, False -> {
      let uid = json.get_str(u, "id", "")
      let direct_roles: List(String) = case
        ffi.kv_get(user_roles_prefix <> uid)
      {
        Ok(v) -> ffi.unsafe_coerce(v)
        Error(_) -> []
      }
      let resolved_roles: List(String) = case ffi.kv_get(role_resolver_key) {
        Ok(rv) -> {
          let res_fn: fn(JVal) -> List(String) = ffi.unsafe_coerce(rv)
          res_fn(u)
        }
        Error(_) ->
          case json.get_str(u, "role", "") {
            "" -> []
            r -> [r]
          }
      }
      let all_roles = list.unique(list.append(direct_roles, resolved_roles))
      let role_perms =
        list.flat_map(all_roles, fn(r) {
          case ffi.kv_get(roles_prefix <> r) {
            Ok(v) -> ffi.unsafe_coerce(v)
            Error(_) -> []
          }
        })
      let direct_perms: List(String) = case
        ffi.kv_get(user_perms_prefix <> uid)
      {
        Ok(v) -> ffi.unsafe_coerce(v)
        Error(_) -> []
      }
      list.unique(list.flatten([role_perms, direct_perms, rbac.grants(u)]))
    }
  }
}

pub fn effective_permissions() -> List(String) {
  effective_permissions_for(auth.user())
}

/// `*` is everything, `tasks.*` every key that starts with `tasks.` (`tasks:*` too).
/// Upper and lower case are the same.
pub fn matches_perm(granted: String, required: String) -> Bool {
  let g = rbac.key(granted)
  let r = rbac.key(required)
  g != ""
  && r != ""
  && {
    g == "*"
    || g == r
    || {
      { string.ends_with(g, ".*") || string.ends_with(g, ":*") }
      && string.starts_with(r, exact.drop_end(g, 1))
    }
  }
}

/// This user may do everything until the request ends: the account of LYN_ADMIN_* in the
/// Admin Console, which no table and no role of the app knows.
pub fn without_limits(u: JVal) -> Nil {
  ffi.pdict_put(unlimited_key, u)
}

fn is_unlimited(u: JVal) -> Bool {
  case ffi.pdict_get(unlimited_key) {
    Ok(v) -> ffi.unsafe_coerce(v) == u
    Error(_) -> False
  }
}

/// Called when a request begins: nothing of the one before counts.
pub fn begin_request() -> Nil {
  ffi.pdict_del(unlimited_key)
  rbac.forget_grants()
}

/// Without any roles configured, nobody has a permission.
pub fn allowed_for(required: String, u: JVal) -> Bool {
  let granted = effective_permissions_for(u)
  list.any(rbac.split_keys(required), fn(r) {
    list.any(granted, matches_perm(_, r))
  })
}

pub fn allowed(required: String) -> Bool {
  allowed_for(required, auth.user())
}
