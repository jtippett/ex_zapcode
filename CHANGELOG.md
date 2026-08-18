# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres
to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Security

- **Guest code can no longer crash the node.** Several shapes of ordinary guest
  TypeScript aborted the whole BEAM with SIGBUS: a native stack overflow on a
  dirty scheduler thread is an uncatchable signal, so one tenant's bad script
  killed every process on the node. Confirmed vectors, all now returning a
  tagged `ExZapcode.Exception` instead:

  - deeply nested data — `a = [a]` in a loop (aborted at ~800 levels)
  - deeply nested source — `((((…1…))))` (aborted at ~380 levels), as well as
    deep brackets, blocks, prefix-operator runs, chained conditionals, and long
    `a + b + c` / `a.b.c` chains
  - array callbacks nested inside one another (`map` calling `map`)

  Guest work now also runs on a dedicated native thread with a 32 MB stack —
  reused per scheduler, so the cost is ~3 µs per call — which contains any
  recursion the interpreter's own guards do not cover, including the upstream
  parser's.

- **`:max_memory` is now enforced.** It was a declared-but-unread field: a
  template-literal doubling loop reached **10.5 GB** resident against a 64 MB
  limit. Live memory is now measured — not accumulated as a high-water mark, so
  building and discarding large values repeatedly still runs — and over-limit
  runs fail with `:memory_limit`. The same loop now peaks at 48 MB.

- `load_snapshot/1` no longer returns `{:ok, ref}` for bytes that are not a
  snapshot. The payload is decoded during loading rather than deferred, so
  empty, corrupt and truncated input is reported as an error.

### Fixed

- **A method call reached through more than one step no longer overwrites the
  variable it started from.** `o.a.r(1)` recorded `o` as the receiver's home
  while the receiver was actually `o.a`, so returning from `r` wrote `o.a` back
  over `o` — silently, as `{:ok, ...}`. A namespaced call surface therefore
  worked exactly once per run: `apis.pet.request(...)` turned `apis` into the
  `pet` namespace, and the next call failed with "cannot read properties of
  undefined". Receiver provenance is now a path (`o` → `a`) tracked per stack
  slot, so mutation through a property or an index lands where it belongs:
  `o.a.push(1)` and `xs[i].push(v)` now persist instead of clobbering `o` /
  `xs`.

- **Awaiting inside a builtin call can now be snapshotted.** A method call
  evaluates the method value first and its arguments second, so
  `xs.concat(await f())`, `Math.max(await f(), 2)`, `console.log(await f())`
  and `Promise.all([f(1), f(2)])` all suspend with the method value on the
  operand stack — which was unserializable. Every such run failed outright with
  `:snapshot_error`. The pending receiver is captured too, so the call resumes
  against the right object rather than quietly losing `this`. `Promise.all`
  over external calls now works, resolving serially.

- A generator parked mid-yield is now admitted like any other constructed
  value, closing the one path by which something reachable could nest one level
  past the cap.

### Added

- Two error types: `:nesting_limit` (data or source nested too deeply) and
  `:source_too_large` (source over 1 MiB). See the Limits section of the README
  for the full set of caps.

- `ExZapcode.Fetch` — a batteries-included, SSRF-safe `fetch` tool for guest
  code, built on the optional `req` dependency. Required host allowlist
  (wildcards supported, `:any` still blocks private/loopback addresses),
  HTTPS-only by default, per-hop redirect revalidation, response-size cap,
  method allowlist, and decoded-JSON response bodies. Policy refusals and
  transport errors surface to the guest as `{ ok: false, error }` responses it
  can react to.

### Changed

- **`:max_allocations` default raised from `1_000_000` to `50_000_000`.** It
  counts values pushed onto the operand stack — roughly one per evaluated
  subexpression — so it bounds *work*, not bytes. At the old default it was the
  first limit an ordinary run hit, reporting `:allocation_limit` for what was
  really a long-running or memory-hungry job. Now that `:max_memory` is
  genuinely enforced and the wall clock is checked every instruction, this is a
  backstop rather than the binding limit, and a runaway loop reports
  `:timeout`.

- **Snapshot format changed; snapshots taken by earlier versions will not
  load.** Builtin method values and the pending receiver are now part of the
  captured state.

- Values that cannot cross into the sandbox (a pid, a ref, a function) now
  return `{:error, %ExZapcode.Exception{type: :type_error}}` instead of raising
  `ArgumentError` from the NIF.

## 0.1.1 - 2026-07-08

## 0.1.0

Initial release.

- Elixir NIF wrapper around `zapcode-core` (a minimal secure TypeScript-subset
  interpreter in Rust). Runs against [our fork](https://github.com/jtippett/zapcode),
  which fixes several upstream v1.5.3 correctness bugs: array & object spread
  (were silently-wrong / crashing), in-place array mutation (`push` et al. never
  persisted), `switch` (a bare `break` looped forever), and destructuring
  parameters. Regex — previously a silent no-op — is now rejected with a clear
  error. Net goal: **no silent wrong answers**.
- Interactive `start`/`resume` execution model with a suspend-at-external-call
  tool bridge — the tool runs on a normal BEAM process, not inside the NIF.
- Durable suspend/resume: `dump_snapshot/1` serializes a paused run to a binary
  and `load_snapshot/1` restores it for `resume/2` — in another process or after
  a restart. Unlike `ExMonty`, `dump_snapshot/1` is non-destructive.
- `ExZapcode.Sandbox.run/2` high-level driver and `ExZapcode.eval/2`, mirroring
  the `ExMonty` return contract (`{:ok, value, output} | {:error, %Exception{}}`).
- Resource limits: wall-clock time, memory, stack depth, allocations.
- Full value marshalling between TypeScript and Elixir terms.
- Precompiled NIFs for macOS and Linux (`aarch64`/`x86_64`) via
  `rustler_precompiled`.
