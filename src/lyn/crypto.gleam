//// Native BEAM Cryptography (CSPRNG, SHA-256, HMAC-SHA256, PBKDF2-SHA256, Ed25519, Base64URL, Constant-Time Compare).

import gleam/int
import gleam/string
import lyn/ffi

pub const default_pbkdf2_iterations = 600_000

pub fn random_bytes(n: Int) -> BitArray {
  ffi.random_bytes(n)
}

pub fn random_hex(n: Int) -> String {
  ffi.random_hex(n)
}

pub fn sha256_bin(data: BitArray) -> BitArray {
  ffi.sha256_bin(data)
}

pub fn sha256_hex(data: String) -> String {
  ffi.sha256_hex(data)
}

pub fn hmac_sha256_bin(key: BitArray, data: BitArray) -> BitArray {
  ffi.hmac_sha256_bin(key, data)
}

pub fn hmac_sha256_hex(key: String, data: String) -> String {
  ffi.hmac_sha256_hex(key, data)
}

pub fn hmac_sha256_b64url(key: String, data: String) -> String {
  ffi.hmac_sha256_b64url(key, data)
}

pub fn constant_time_eq(a: String, b: String) -> Bool {
  ffi.constant_time_eq(a, b)
}

pub fn b64_encode(bin: BitArray) -> String {
  ffi.b64_encode(bin)
}

pub fn b64_decode(s: String) -> Result(BitArray, String) {
  ffi.b64_decode(s)
}

pub fn b64url_encode(bin: BitArray) -> String {
  ffi.b64url_encode(bin)
}

pub fn b64url_decode(s: String) -> Result(BitArray, String) {
  ffi.b64url_decode(s)
}

pub fn hex_encode(bin: BitArray) -> String {
  ffi.hex_encode(bin)
}

pub fn hex_decode(s: String) -> Result(BitArray, String) {
  ffi.hex_decode(s)
}

pub fn ed25519_keygen() -> #(String, String) {
  ffi.ed25519_keygen()
}

pub fn ed25519_sign(msg: String, priv_b64: String) -> Result(String, String) {
  ffi.ed25519_sign(msg, priv_b64)
}

pub fn ed25519_verify(msg: String, sig_b64: String, pub_b64: String) -> Bool {
  ffi.ed25519_verify(msg, sig_b64, pub_b64)
}

/// Hash a password with PBKDF2-HMAC-SHA256 (H-14).
pub fn hash_password(password: String) -> String {
  hash_password_iters(password, default_pbkdf2_iterations)
}

pub fn hash_password_iters(password: String, iterations: Int) -> String {
  let salt = random_hex(16)
  let dk = ffi.pbkdf2_sha256_hex(password, salt, iterations, 32)
  "pbkdf2_sha256$" <> int.to_string(iterations) <> "$" <> salt <> "$" <> dk
}

/// Constant-time PBKDF2-HMAC-SHA256 verification (H-14).
pub fn verify_password(password: String, encoded: String) -> Bool {
  case string.split(encoded, "$") {
    ["pbkdf2_sha256", iter_s, salt, expected_dk] ->
      case int.parse(iter_s) {
        Ok(iters) if iters >= 1 -> {
          let actual = ffi.pbkdf2_sha256_hex(password, salt, iters, 32)
          constant_time_eq(actual, expected_dk)
        }
        _ -> False
      }
    _ -> False
  }
}

/// OAuth2 PKCE S256 code challenge (H-15).
pub fn pkce_s256_challenge(verifier: String) -> String {
  b64url_encode(sha256_bin(ffi.bin_from_utf8(verifier)))
}
