# Patches

`scripts/patches/nagios-nrpe/` is copied into `debian/patches/` at build
time by `scripts/build.sh` and applied on top of Debian's
`nagios-nrpe 4.2.0-1` source package (which itself carries
`02_nrpe.cfg_local-include_support_nrpe.d.patch` and
`07_warn_ssloption.patch`).

Naming scheme:

| Prefix | Meaning |
|--------|---------|
| `90_upstream_*` | Upstream/packaging fixes still needed on NRPE 4.2.0 |
| `9[1-8]_security_*` | Vendor security/robustness fixes (this project) |
| `99_update_default_cfg` | Shipped configuration defaults |
| `legacy_*` | EOL-only; applied **only** with a `debian.<codename>/` packaging overlay (jessie/stretch) |

## Remaining upstream/packaging fix

| Patch | What it fixes |
|-------|---------------|
| `90_upstream_configure_c99_vsnprintf` | The C99 `vsnprintf` configure probe lacks includes and uses a bare `main()` prototype. With GCC >= 14 the probe fails, silently falling back to the bundled `snprintf`. From Fedora's packaging. |

## Vendor security and robustness fixes

| Patch | What it fixes |
|-------|---------------|
| `91_security_buffer_length_ntohl` | v3/v4 `buffer_length` (32-bit) was read with `ntohs()` → truncated to 16 bits; the forced terminator landed at `buffer[-1]`. Now `ntohl()`. |
| `91_security_tls_hardening` | Code default `TLSv1_plus`+`ALL:!MD5:@STRENGTH:@SECLEVEL=0` → `TLSv1_2_plus`+`ALL:!eNULL:!LOW:!EXP:!RC4:!MD5:@STRENGTH:@SECLEVEL=0`; shipped cfg sets `ssl_version=TLSv1.2+`. `aNULL` kept: certificate-less mode needs ADH ciphers; tighten via `ssl_cipher_list` when `ssl_cert_file` is configured. |
| `91_security_failclosed_privdrop` | `drop_privileges()` only warned on unresolvable user/group or failed `setuid`/`setgid` → daemon and plugin children ran as root. Now fatal. |
| `91_security_acl_prefork` | `allowed_hosts` is now evaluated in the parent before the double-fork, so unauthenticated connection floods don't cost two forks each. DNS ACLs still resolve in the child. |
| `91_security_metachars_default` | Default `nasty_metachars` blacklist extended with `$ " # ~` (IFS expansion, quote injection, comment truncation, tilde expansion). |
| `93_security_config_include_depth` | `include=`/`include_dir=` recursed unboundedly → stack exhaustion on config cycles; now bounded at 8. Also: `stat()` failure left `buf` uninitialized; `include_dir=` empty path read `[-1]`. |
| `93_security_sendall_eagain` | `sendall()` broke on `EAGAIN` → non-blocking socket + stalled client = truncated response. Retries within `socket_timeout`. |
| `94_security_my_system_fixes` | In the 4.2.0 parent/child `my_system()` implementation: unchecked `asprintf()`/output allocation could leave `*output` NULL; the parent did not check `waitpid()`/`WIFEXITED()` for the command execution child, so abnormal child termination or wait failure could report `STATE_OK`. Allocation failures now use a small error string, and child signal/wait failure maps to `STATE_CRITICAL`. |
| `94_security_acl_ipv6_mask` | IPv6 prefix parsed with `atoi()` → `::/typo` silently became `::/0` (allow-all). Digit-validated, bad entries refused. |
| `94_security_inetd_acl` | `conn_check_peer()` only ran in the daemon accept loop → `allowed_hosts` was never enforced in inetd mode. Now enforced. |
| `94_security_privdrop_numeric_user` | `initgroups()` got the raw config string → numeric `nrpe_user`/missing `nrpe_group` failed under the fail-closed policy. Resolves via `getpwuid`, clears supplementary groups when unresolvable (no root-group residue). |
| `95_security_failclosed_paths` | `process_metachars` `strdup` unchecked → alloc failure silently **disabled metachar filtering** (now fatal); `fd_set` calloc unchecked; `conn_check_peer` skipped ACL for non-INET families (AF_UNIX under a super-server walked past `allowed_hosts` - now refused); close-then-return double-close; defensive `nptr`/`nptr6` init. |
| `95_security_privdrop_pw_init` | `pw` uninitialized on the numeric-UID path of `drop_privileges` - garbage pointer read by the initgroups resolver (fixes the numeric-user path). |
| `96_security_alloc_robustness` | `clean_environ` uninitialized `var` → first `realloc` freed a wild pointer; unchecked reallocs; `trim()` `isspace` on signed char (UB on high-bit bytes) + missing NULL guards; unchecked ACL token alloc; `check_nrpe` unchecked packet callocs, NULL-deref on malformed reply, and unterminated `%s` print of wire data. |
| `97_security_strtok_null` | With `--enable-command-args`, a request buffer of only `!` separators made `strtok()` return NULL → `strdup(NULL)` → NULL-deref crash of the connection child (found by libFuzzer; stock builds unaffected). |
| `98_security_acl_ipv4_octet` | `add_ipv4_to_acl()` accumulated octet digits into a signed `int` with no per-octet bound - `allowed_hosts=10.0.0.4294967297` overflowed and wrapped to `10.0.0.1/32`, silently permitting a different host than configured. Octets are now rejected as soon as the accumulated value exceeds 255. Also: the network-order address is assembled in unsigned arithmetic, and `/0` uses an explicit zero mask because upstream still shifts by 32 bits for that prefix. |

## Package defaults

| Patch | What it does |
|-------|--------------|
| `99_update_default_cfg` | Ships `dont_blame_nrpe=1` (paired with `--enable-command-args` added to `debian/rules` by `scripts/prepare/nagios-nrpe.sh`) and moves `include_dir=/etc/nagios/nrpe.d/` next to the related options. |

## legacy_* - EOL distribution compatibility

Applied **only** when `debian.<codename>/` overlay is in use
(jessie/stretch); never part of modern builds.

| Patch | What it does |
|-------|--------------|
| `legacy_compat` | Fixes `#include "dh.h"` resolving to the system `<openssl/dh.h>` - harmless on OpenSSL >= 1.1.0 (`AUTO_SSL_DH` skips it) but a link failure on 1.0.x, where the static `get_dh2048()` is actually compiled in. The TLS floor is **not** relaxed on EOL builds: 1.0.1/1.1.0 both implement TLS 1.2, so `ssl_version=TLSv1.2+` stays (admins can lower to `TLSv1+` for pre-1.2 clients). |

## Upstreamed in NRPE 4.2.0

The 4.1.3 → 4.2.0 update absorbed all former post-release upstream
backports. These patch files were removed because equivalent changes are
now in the upstream release:

- `90_upstream_debug_remote_port`
- `90_upstream_fix_ipv4_long_option`
- `90_upstream_memory_leaks`
- `90_upstream_openssl_engine_include`
- `90_upstream_reload_reset_config`
- `90_upstream_socket_nonblock_cloexec`
- `90_upstream_ssl_sendall_recvall`
- `92_upstream_813ca0d_fixes`

In particular, the full `813ca0d` `my_system()` parent/child rewrite is
upstream now. `94_security_my_system_fixes` was therefore rebased onto
that implementation instead of carrying the old surgical over-read fix.
One part of the old `92_upstream_813ca0d_fixes` patch is still required:
upstream still shifts by 32 bits for an IPv4 `/0` netmask, so the
explicit zero-mask guard is retained in `98_security_acl_ipv4_octet`.
