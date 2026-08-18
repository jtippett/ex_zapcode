# Zapcode Sandbox Hardening Plan — untrusted-code readiness

> Handoff for a dedicated session. Assumes zapcode / ex_zapcode context, zero
> context from the conversation that produced it. Everything needed is inline.

## Why this exists

`oapi_codemode` (github.com/jtippett/oapi_codemode) turns OpenAPI specs into an
LLM "search-and-execute" tool: the model writes TypeScript that filters a spec
and calls host callbacks, run in a sandbox. It needs a sandbox that (a) runs
adversarial LLM-written TS **without ever crashing the host node**, and (b)
enforces a **hard memory cap** — a host (ele) blocked rollout specifically on
the memory cap. `ex_zapcode` is the chosen executor **because it's the simplest
possible integration**: a pure hex dependency with `rustler_precompiled`
binaries — no Deno binary in the image, no container memory limits, no
subprocess, no C toolchain. The whole value of picking zapcode is that
simplicity, so the work below is the one-time engine cost that buys it.

**This hardens zapcode itself** (the fixes are engine-level and benefit every
zapcode consumer), so treat them as real engine changes with their own tests,
not oapi_codemode-specific patches.

## Source of these findings

An adversarial safety audit (read-only) of the engine, **with a reproduction
harness that confirmed the crashes** — every `[CONFIRMED SIGABRT]` below was
triggered against a real `zapcode-core` build. Findings describe the exact rev
that ships: `native/ex_zapcode/Cargo.toml` pins `zapcode-core` to git rev
`5c65842`, and the `~/Desktop/lib/zapcode` working tree HEAD **is** `5c65842`.
Line numbers are against that rev — reconfirm them before editing.

Host defaults today (`lib/ex_zapcode.ex:53`): `max_memory: 64MB`,
`max_stack_depth: 512`, `max_allocations: 1_000_000`, `max_duration: 5s`.

## Definition of done

1. Every P0 reproducer below runs as a regression test that returns a clean
   error (or bounded result) and **leaves the node alive** — no SIGABRT/SIGSEGV.
2. `memory_limit_bytes` is actually enforced; the string/spread OOM vectors are
   bounded; the advertised cap is real.
3. P2.1 (regex) and P2.2 (concurrency) each have an explicit decision —
   implemented or deliberately documented as a constraint.
4. A thin `OapiCodemode.Executor.ZapCode` can run the consumer contract (last
   section) against the hardened engine.

**The central mental model:** `max_stack_depth` bounds VM *call frames*, not
*data nesting*. `Value` is a recursive tree, and every operation that walks it
recurses on the **native Rust stack with no depth bound**. On a BEAM
dirty-scheduler thread a native stack overflow is an **uncatchable signal** —
rustler's `panic=catch` does not catch it, and one crash kills **every tenant
on the node**. That distinction is the whole P0 section.

---

## Priority 0 — node-crash safety (BLOCKING)

Each of these is an uncatchable whole-node crash reachable from a few lines of
guest code. Nothing else matters until these are closed.

### P0.1 — Unbounded recursion on value/data nesting  *(was F1 + F8; effort: medium)*

`Value` (`crates/zapcode-core/src/value.rs:6`) is a recursive enum
(`Array(Vec<Value>)`, `Object(IndexMap<_,Value>)`, `Spread(Box<Value>)`). Data
nesting depth is bounded by nothing. Every traversal that recurses per level is
unbounded:

- `encode_value` — `native/ex_zapcode/src/lib.rs:82-104` (NIF boundary). **[CONFIRMED SIGABRT]**
- `decode_value` — `lib.rs:137-150`.
- derived `Clone` on `Value` — `value.rs:6` (hit in snapshot capture, execution).
- **derived `Drop` on `Value` — uncatchable, and the worst one.** Dropping a
  deep tree recurses. **[CONFIRMED SIGABRT]** *even when the run errors with
  `AllocationLimitExceeded`* — the deep value in `vm.globals` is dropped on the
  error path and the recursive Drop overflows. **The allocation limit does not
  save you; cleanup itself crashes.**
- `Display`/`to_js_string` — `value.rs:139-142` (`String(arr)`, template
  literals, `console.log`).
- `value_to_json` (`JSON.stringify`) — `crates/zapcode-core/src/vm/builtins.rs:238-269`. **[CONFIRMED SIGABRT]**. (Authors already guard `JSON.parse` with `JSON_MAX_DEPTH=64` at `builtins.rs:272-283` — they know the hazard; stringify was left unguarded.)
- postcard serialization at snapshot capture — `crates/zapcode-core/src/snapshot.rs:57`.
- **External-fn boundary (was F8):** guest-controlled args are encoded via
  `encode_value` at suspend (`lib.rs:216-221`) and the snapshot clones+serializes
  the whole VM (`snapshot.rs:35-61`) — same recursion. Closed automatically by
  the construction-cap fix.

**Reproducer (regression test seed):**
```js
let a = []; let i = 0;
while (i < 50000) { a = [a]; i = i + 1; }
a            // -> encode overflow; also try: JSON.stringify(a); also: return via external fn
```

**Fix:** cap value **nesting depth at construction** (see the pattern note
below) so no traversal ever sees a deep tree. Backstops: (A) an **iterative
`Drop` for `Value`** walking with an explicit heap stack — most important
single backstop, because Drop is the uncatchable path and fires on the error
paths; (B) depth guards in `encode_value`/`decode_value` at the NIF boundary.

### P0.2 — Deeply nested source overflows parse/lower/compile  *(was F2; effort: low)*

Recursive descent with no depth guard: oxc `Parser::parse`
(`crates/zapcode-core/src/parser/mod.rs:18`), `AstLowerer::lower_expr`
(`parser/mod.rs:796`), `compile_expr` (`crates/zapcode-core/src/compiler/mod.rs:620`).
All run on the DirtyCpu thread. `code: String` at the NIF (`lib.rs:240`) is
unbounded.

**Reproducer:** source = `"[".repeat(100000) + "]".repeat(100000)` — **[CONFIRMED SIGABRT]** at parse. Also `((((...))))`, deep objects, long member/binary chains.

**Fix:** cheap byte-scan for max bracket/paren/brace nesting depth before
`parse`, reject over a limit (e.g. 256); depth counters in `lower_expr` and
`compile_expr` as backstop; cap total source length in `lib/ex_zapcode.ex`.

### P0.3 — Array-callback native recursion crashes on realistic BEAM stacks  *(was F3; effort: medium-high full / low interim)*

Chain: `execute_array_callback_method` (`vm/mod.rs:766`) → `call_element_callback`
(`:667`) → `call_function_internal` (`:581`) → `dispatch` → callback re-enters
`map/filter/reduce/forEach/sort/flatMap` → … Each level is a nested native
`execute` loop — genuine Rust-stack recursion.

`max_stack_depth=512` **is** enforced here (`push_call_frame` → `check_stack`,
`vm/mod.rs:311-312`) but 512 nested frames overflow a small thread stack
**before** the guard fires:

| thread stack | result |
|---|---|
| 8 MB / 2 MB | guard wins: recoverable `stack overflow (depth 513)` error |
| **1 MB** | **[CONFIRMED SIGABRT]** — native overflow before the guard |
| 512 KB / 256 KB | **[CONFIRMED SIGABRT]** |

**BEAM dirty-CPU scheduler stacks are commonly ~1 MB** (`+sssdcpu`), squarely
in the crashing range — so the depth-512 guard is miscalibrated for the ship
target.

**Reproducer:** `function f(n){ if(n<=0) return 0; return [1].reduce((a,b)=>f(n-1),0);} f(100000)`. `call_function_internal` is also used by `sort` comparators — audit all callers.

**Fix:** make synchronous array callbacks **iterative**, reusing the existing
`Continuation` machinery already used for async callbacks (`vm/mod.rs:440,689`,
`process_continuation`), so `call_function_internal` no longer recurses
natively. **Interim (low-effort):** lower the `max_stack_depth` default to a
value proven safe on the smallest supported dirty-scheduler stack (empirically
≤ ~200 for a 1 MB release stack) and/or pin the NIF to a known large-stack
thread, and verify the deployed `+sssdcpu` setting. Ship the interim first if
the iterative rewrite lags — but the rewrite is the real fix.

### The construction-cap pattern (closes P0.1 structurally)

Reject when an array/object/spread would exceed a max nesting depth (e.g. 128,
matching `JSON_MAX_DEPTH`). Enforce at **every builder**: `CreateArray` /
`CreateObject` / `Spread` (`vm/mod.rs:1419,1448,1611`), array
`push`/`unshift`/`concat`/`flat`, object property set. This makes a deep tree
*structurally impossible*, so encode, decode, clone, drop, display, json, and
postcard are all safe at once — far better than guarding each traversal.

---

## Priority 1 — real resource limits (the memory guarantee)

This is the requirement ele blocked on. The count-based limit today is evadable.

### P1.1 — `memory_limit_bytes` is a dead field  *(was F4; effort: folded into P1.2)*

Defined (`crates/zapcode-core/src/sandbox.rs:5`) and defaulted (`:14`) but
**never read** anywhere in `vm/` or `sandbox.rs`. `ResourceTracker` enforces
only `check_time`, `check_stack`, and `track_allocation` (a *count*). Meanwhile
`lib/ex_zapcode.ex:55` advertises `max_memory: 64MB` — a promise the engine
does not keep. **The advertised cap is fiction.**

### P1.2 — Allocation counter charges O(1) for O(n) growth → OOM  *(was F5; effort: medium; one part trivial)*

`track_allocation` (`sandbox.rs:52`) charges **+1 per call** regardless of
size, at only three sites (`vm/mod.rs:195` push, `:1420` CreateArray, `:1449`
CreateObject). Bypass vectors:

- **(a) Array doubling via spread** `a = [...a, ...a]`: `CreateArray` charges 1;
  spread flatten `arr.extend(items)` (`:1431`) charges 0/element. k iterations →
  2^k elements, ~k charged.
- **(b) Template-literal concat is uncapped AND uncharged:** `ConcatStrings`
  (`vm/mod.rs:2208-2216`) builds the joined string with no size check and no
  `track_allocation` — unlike `Add` (`:1260`) and `repeat` (`builtins.rs:494`)
  which cap single strings at 10 MB. **Cheapest single win: add the same
  10 MB-style cap to `ConcatStrings` (one line).**
- **(c) Array of many 10 MB strings:** the 10 MB cap is per-string, never
  aggregate; with `max_allocations=1,000,000` the ceiling is hundreds of GB.
- **(d) `Array(n).fill(x)` / `Array.from(...)`** (`builtins.rs:657,882`) build
  n-element Vecs charged O(1).

**Reproducers:** `let s="x"; while(true){ s = ` + "`${s}${s}`" + `; }` (uncapped concat);
`let a=[0]; while(true){ a=[...a,...a]; }` (spread doubling).

**Fix:** add `charge_bytes(&mut self, n) -> Result<()>` to `ResourceTracker`
that accumulates and compares to the now-live `memory_limit_bytes`. Call it at
every Value-producing site with the real output size: `CreateArray` (element
count), `CreateObject` (entry count), `ConcatStrings` (`vm/mod.rs:2214` — also
add the missing cap), `Add`/`repeat`/`padStart`/`padEnd`/`join`/`concat`/
`split`/`slice`/`flat`/`fill`/`from`, and spread flatten. Cleanest: route all
Value construction through one accounted allocator.

### P1.3 — Single O(n) native instruction between time checks  *(was F6; low; mostly subsumed)*

Time IS checked per instruction (`vm/mod.rs:363,597,1085`) so tight
`while(true){}` loops are bounded (confirmed `TimeLimitExceeded`). Residual: one
instruction doing O(n) native work (`sort` calling `to_js_string` per compare,
`fill`, huge spread) runs to completion between checks. Bounded where F5 caps
exist; subsumed by P1.2 byte accounting. Optionally add in-loop time checks to
`sort`/`fill`.

---

## Priority 2 — functional gaps for the oapi_codemode workload

Not safety, but each will bite the "filter these API paths, call a few
endpoints" use case. Each needs a decision.

### P2.1 — Regex is not executable (literals don't even parse)

`RegExpLiteral` returns `UnsupportedSyntax` (`parser/mod.rs:816`); compiler
"pushes as string" (`compiler/mod.rs:659-660`). So `/foo/.test(x)`,
`.match(/…/)`, `.replace(/…/g,…)` all hard-error. **LLM-written path-filtering
code reaches for regex constantly.** Decision: either implement regex execution
in the engine, **or** constrain codegen — the oapi_codemode tool descriptions
must instruct the model to use `.includes()`/`.startsWith()`/`.endsWith()` and
never regex. The constraint route is cheap and arguably yields more predictable
model output; recommended for MVP, with engine regex as a later enhancement.

### P2.2 — No concurrent external calls (Promise.all is serial)

`Instruction::CallExternal` immediately suspends with exactly **one** call
(`vm/mod.rs:1930-1945`); the VM cannot hold two external calls in flight.
`Promise.all` is a synchronous collector over already-resolved values
(`builtins.rs:1030-1058`), so `Promise.all([apis.a.request(...),
apis.b.request(...)])` runs **strictly sequentially** — correct results, zero
fan-out parallelism. Decision: accept serial API calls for MVP (correct, just
slower), **or** design a multi-pending-call suspend/resume protocol (substantial
engine work). Recommend accepting serial for now and documenting it; revisit if
fan-out latency becomes a real complaint.

### P2.3 — `apis.<name>.request(...)` is a namespaced method; the bridge only knows flat names

External functions are registered as flat top-level names; guest code can't
call a namespaced method that marshals to the host. The oapi_codemode contract
exposes `apis.<name>.request({...})`. Bridge options: register flat names like
`apis_<name>_request` and have the sandbox preamble build the `apis` object as a
thin JS shim over them, or add namespaced external-fn support to the registry.
The JS-shim route is simplest and keeps the engine unchanged.

### P2.4 — JSON parse/stringify perf and depth on multi-MB payloads

The search workload injects a ~4MB dereferenced OpenAPI spec as data. The JSON
path is a hand-rolled recursive-descent parser (`builtins.rs:215-399`) with
helpers (`split_json_top_level`, `find_json_colon`) that look O(n²)-prone on
large arrays/objects — real CPU cost that races the 5s time limit and the
allocation cap. Also `JSON_MAX_DEPTH=64` (`builtins.rs:272`): confirm a
dereferenced spec never nests deeper than 64 (usually fine, but a cyclic/
deeply-nested schema could exceed it). Action: benchmark a 4MB spec through
`JSON.parse` + a representative filter; raise `max_allocations`/`max_duration`
defaults for this workload if needed, and profile the parser if it's slow.

---

## Priority 3 — polish / ops

- **P3.1 — Distribution targets.** `rustler_precompiled` ships 4 targets
  (`lib/ex_zapcode/native.ex:14-19`): macOS arm64/x64, linux-gnu arm64/x64. **No
  musl/Alpine, no Windows.** If any host deploys on Alpine, add an
  `x86_64-unknown-linux-musl` / `aarch64-unknown-linux-musl` target or that host
  falls back to a source build (needs the Rust toolchain). Confirm ele's and
  gentility's deploy base images.
- **P3.2 — Fix the inaccurate docs.** `lib/ex_zapcode.ex` moduledoc (~`:13`)
  claims it "caps memory" — false until P1 lands. Correct it now (state it's a
  count/time cap) or when byte accounting ships.
- **P3.3 — `Object.freeze()` not implemented** (per README) — minor; note if the
  consumer needs it.
- **P3.4 — Recoverable panics (was F7; low).** All caught by rustler → BEAM
  error, none in Drop/non-BEAM threads (the only uncatchable "drop" is P0.1's
  recursive Drop): `lib.rs:94` map_put unwrap, `vm/mod.rs:234,240`
  `current_frame().expect`, function-table indexing, poisoned-mutex
  `lock_recover` (`lib.rs:40`, uses `into_inner()` — cannot wedge). Harden
  opportunistically; not blocking.

---

## Consumer contract — what `OapiCodemode.Executor.ZapCode` needs

So the hardening builds toward the right target. oapi_codemode defines an
`Executor` behaviour (`run(code, %{globals, callbacks}, opts)`); a thin
`Executor.ZapCode` will wrap `ExZapcode.Sandbox.run/2`. Requirements:

- **Two tools, one engine.** `search` runs guest code against the spec as data
  with **no** callbacks (pure exploration). `execute` runs guest code that calls
  `apis.<name>.request({method,path,query,body})` (needs the P2.3 bridge).
- **Credentials never enter the sandbox.** They're attached host-side, inside
  the external-function handler (Elixir), and must never be passed in `:inputs`
  or appear in any value the guest can read or in an error string it receives.
  `ExZapcode.Fetch` already demonstrates the host-holds-policy pattern — follow
  it.
- **Errors are data, not crashes.** A guest error (including a resource-limit
  hit) must come back as a structured `{:error, ...}` the model can read and
  self-correct from — which is exactly why P0 (no node crash) and P1 (clean
  limit errors) are prerequisites.
- **Result size cap.** Only the guest's return value enters model context; the
  executor token-caps it. The engine just needs to return it as a normal value.

---

## Suggested sequence

1. **P0.1 + P0.2** — kill the uncatchable crashes (construction-cap + iterative
   Drop + source guard). Highest leverage; one crash kills every tenant.
2. **P0.3** — iterative array callbacks (ship the `max_stack_depth` interim
   first if needed).
3. **P1** — real byte accounting (start with the trivial `ConcatStrings` cap).
4. **P2 decisions** — regex constraint (cheap) + accept-serial + the `apis`
   bridge shim.
5. **`Executor.ZapCode`** in oapi_codemode against the hardened, re-pinned
   engine; bump the `ex_zapcode` git rev, cut a release.

Each P0/P1 reproducer above is a ready-made regression test: it must return a
clean error and leave the node alive. Build that test corpus as you go.

---

*Full audit with the reproduction harness notes was produced against rev
`5c65842`; reconfirm line numbers before editing. The prior generic audit spec
in `RUST_NIF_AUDIT_STARTFILE.md` missed the two dominant issues — the
data-nesting-vs-call-frame distinction and the dead `memory_limit_bytes` field —
both confirmed with reproducers here.*

---

# Execution record — 2026-08-18

Worked against zapcode fork `5c65842` (branch `harden/sandbox-untrusted-code`,
commits `6b3cb64` + `d766f57`) and ex_zapcode `8c02bd2` (working tree).

## Evidence, measured on the real BEAM NIF before any change

`mix run` in a throwaway subprocess; exit 138 = SIGBUS = whole-node abort.

| vector | threshold before | after |
|---|---|---|
| `a = [a]` xN | survives 700, **aborts 800** | `:nesting_limit` at 64 |
| `((((…1…))))` xN | survives 256, **aborts 384** | `:nesting_limit` at 64 |
| nested array callbacks | aborts | `:stack_overflow` at 16 |
| `` s = `${s}${s}` `` loop | **10.5 GB** RSS vs a 64 MB cap | `:allocation_limit`, 48 MB peak |
| `a = [...a, ...a]` loop | **11.3 GB** RSS | `:memory_limit`, 144 MB peak |

## Status against the plan

- **P0.1 done.** Nesting capped at construction (`MAX_VALUE_DEPTH = 64`), so no
  traversal — clone, drop, display, stringify, postcard, the NIF encoders —
  ever sees a deep tree. *Iterative `Drop` was not implemented:* `impl Drop` on
  `Value` would forbid the move-out-of-enum patterns the whole VM is built on.
  The construction cap makes it unnecessary; recursive drop is now bounded at
  64 levels (~13 KB of stack).
- **P0.2 done, and the plan's proposed fix was insufficient.** A bracket-depth
  byte scan does not close it: `1+1+1…` and `o.a.a…` contain no brackets and
  still overflowed — in *zapcode's lowering*, which oxc feeds a deeply
  left-leaning AST. And `oxc_parser` 0.117 has no recursion guard of its own,
  so its recursion had to be bounded before it starts. Three guards now: a
  lexical pre-scan (strings/templates/comments aware) before parsing, depth
  counters in `AstLowerer` and the compiler, and a 1 MiB source cap.
- **P0.3 done, interim + real fix in one.** `MAX_NATIVE_CALL_DEPTH = 16` bounds
  nested native `execute` loops directly, which is the whole safety content of
  the iterative rewrite at a fraction of the risk. The rewrite remains worth
  doing for *capability* (unbounded nesting), not for safety.
  Calibration: a nested native call costs ~8 KB of release stack, ~170 KB
  unoptimised.
- **P1 done.** `memory_limit_bytes` is enforced by measuring live reachable
  state, not by accumulating a high-water mark — so a loop that builds and
  discards a large value still runs, and strings shared by `Arc` are charged
  once. Sized-before-built at the doubling sites; `ConcatStrings` gained the
  missing cap; `padStart`/`padEnd` were also unbounded and now are not.
  Overhead vs the unhardened engine: ~2% on an object pipeline, none on scalar
  loops.
- **P2.1 regex — decided: constrain codegen, do not implement.** Regex stays
  rejected at parse time; tool descriptions must steer the model to
  `.includes()`/`.startsWith()`/`.endsWith()`.
- **P2.2 serial external calls — decided: accept, and document.** Recorded in
  the README gap table.
- **P2.3 `apis.<name>.request` — decided: JS-shim in oapi_codemode.** Register
  flat names and build the `apis` object in the sandbox preamble; no engine
  change.
- **P2.4 measured, and the diagnosis was wrong.** The JSON parser is fine:
  3 MB parses in ~0.6 s and `Object.keys` adds ~0.15 s. The 7.5 s went
  somewhere else — see the closure finding below. Not a regression: the
  unhardened engine measures the same.
- **P3.1 targets — still open**, needs the deploy base images (see Open).
- **P3.2 done.** README and moduledoc now describe what is actually enforced.
- **P3.3 `Object.freeze`** — untouched; no consumer requirement surfaced.
- **P3.4 done, differently.** Guest work runs on a worker thread, so a native
  panic is caught at the boundary and returned as an error rather than
  unwinding through a scheduler.

## Findings beyond the plan

1. **Closures are broken — the one silent wrong answer.** `push_call_frame`
   injects captured variables into globals with `if !contains_key`, so a
   capture sticks at whatever the first closure captured:
   `add=k=>x=>x+k; f1=add(1); f2=add(1000); [f1(0),f2(0)]` → `[1,1]`.
   Pre-existing (reproduced at `5c65842`). Documented in the README; the fix
   needs saved/restored bindings per frame and changes the snapshot format, so
   it is its own piece of work.
2. **Closures copy the enclosing scope on every call — this is P2.4's real
   cause.** Filtering 1,200 keys beside a 3 MB parsed object: **7.5 s**. The
   same filter with that object never bound to a variable: **0.15 s**. With
   `for…of` instead of a callback: **0.29 s**. The compiler already knows a
   function's free variables; capturing only those (or sharing captures behind
   an `Arc`) should recover the 50x. Pre-existing.
3. **`load_snapshot` accepted garbage.** Empty bytes returned `{:ok, ref}`
   because postcard's outer wrapper decodes almost anything. Fixed: the payload
   is decoded during `load`.
4. **`a.push("x".repeat(3) + 1)` fails** with `__array__.push is not a
   function` — a nested method call in an argument clobbers the single
   `last_receiver` slot. Pre-existing, fails loudly, not fixed.
5. **`zapcode-js`, `zapcode-wasm` and `zapcode-py` do not compile** at
   `5c65842` — a missing `Value::Spread` match arm predates this work.

## Open

- **Pushing `harden/sandbox-untrusted-code`.** ex_zapcode currently builds
  against the local tree through a `[patch]` in
  `native/ex_zapcode/Cargo.toml`. That patch must be replaced by a rev pin,
  which needs the branch pushed first.
- **P3.1 musl/Windows targets** — needs the deploy base images to decide.
- **Crafted snapshots** remain able to abort the node: deserialization is
  recursive and ~40,000 levels (about 80 KB of adversarial bytes) overflows even
  the 32 MB worker stack. Corrupt input is caught; *crafted* input is not.
  Documented as trusted-input-only; closing it needs a depth-limited
  deserializer or authenticated snapshots.

---

# Follow-up record — adversarial review + fixes, 2026-08-18 (later same day)

An independent adversarial review (write-up: `SANDBOX_HARDENING_REVIEW.md`)
falsified three of the five claims above; the fixes landed the same day as
uncommitted working-tree changes on top of `d766f57` (engine) and in the
ex_zapcode tree (wrapper). All measurements reproduced through the real NIF.

## What the review broke

- **Claim 3 (syntax guard) — falsified, production-fatal.** Six recursion
  constructs the guard didn't count: brackets inside `${…}` (scanned as inert
  data), `1?.5:` ternary chains (`?.` misclassified; `?.` before a digit is a
  ternary plus a float per spec), `void`/`typeof`/`delete`/`new` runs, label
  runs, right-leaning `=>` / `**` / `=` chains — and **nested TS type
  arguments**, the killer: types recurse in oxc and are *erased* by the
  lowerer, so no backstop existed anywhere. 700 KB of `Array<Array<…>>`
  (under the 1 MiB cap) overflowed the 32 MB worker mid-parse: **SIGBUS, node
  death through the shipped NIF** (shell exit 138).
- **Claim 2 (memory accounting) — falsified twice.** (a) `stdout` was never
  charged and not an audit root: a `console.log(repeat(1MB))` loop grew to
  **3.6 GiB** against the 64 MiB cap and died by *timeout*, not
  `:memory_limit`. (b) Build-first-check-after builtins: `replaceAll` peaked
  **1.8 GiB**, `split("")` **1.76 GiB**, in one instruction each — the error
  came only after the bytes were resident. Same class: `replace`, string
  `concat` (also missing the per-string cap), `join`, `Array.from`.
- **Claim 4 (`MAX_NATIVE_CALL_DEPTH=16`) — falsified.** `generator_next` is a
  second native-recursion entry point, ungated: `g(500).next()` completed
  through the NIF and **aborted a 1 MB raw-engine stack at n=200**, while the
  512-frame guard never engaged.

Claims 1 (depth invariant) and 5 (worker thread) held, with notes in the
review: `store_generator` admits unchecked (chain capped at ~65 only by the
accidental capture-all-globals behaviour — the planned free-variable capture
fix would remove that backstop; worth a one-line admission check later), and
the worker design contains panics, not signals.

## The fixes (engine, `zapcode-core`)

- **`syntax_guard` rewritten conservative-complete.** `${…}` contents are now
  scanned in normal mode (nested templates included); `<` counts type/JSX
  nesting via a shared *expression-descent* counter with `=>`, `**`, and `=`,
  reset only at `; , ( ) [ ] { }` and statement keywords (any real expression
  accumulating 64 of those between resets is a chain the lowerer already
  rejects, so no new false rejections in practice); `void`/`typeof`/`delete`/
  `new`/`await`/`yield` count as prefix runs (suppressed after `.`/identifier
  so `x.typeof` is untouched); `identifier:` label runs counted (ternary
  colons and object keys never accumulate); `?.` skips only when not followed
  by a digit.
- **`generator_next` shares the native budget** — same increment/check/
  decrement wrapper as `call_function_internal`; `.next()` and `for…of` both
  pass through it.
- **stdout is live memory**: `audit_memory` adds `self.stdout.len()` to the
  measured total, and the VM charges the per-call append delta so audits get
  scheduled. Bomb now dies at ~68 MB with `:memory_limit`, promptly.
- **Sized-before-built for the rest**: `replaceAll`/`replace` (match count ×
  delta → `MAX_STRING_BYTES`), string `concat` and `join` (length sum → cap),
  `split`/`Array.from` (element estimate → `check_alloc_request` vs the
  configured limit; `&ResourceTracker`/`&ResourceLimits` threaded into
  `call_builtin`/`call_global_method`).
- **Audit walk honours the wall clock**: `retained_size` polls `check_time`
  every 65,536 nodes.

## The fixes (wrapper)

- Guest worker stack **32 MB → 128 MB** (virtual reservation, lazily
  committed) as defence-in-depth behind the guard: the demonstrated
  pre-guard worst ratio (`Array<`: ~7 source bytes/level, ~320 B stack/level)
  turns the 1 MiB source cap into ~47 MB of parser recursion; 128 MB covers it
  with ~2.6× margin. Documented in `GUEST_STACK_BYTES`.
- Moduledoc limits list updated to match reality.

## Verification (all through the NIF unless noted)

| vector | before | after |
|---|---|---|
| `Array<`×100 000 (700 KB) | **SIGBUS, node exit 138** | `:nesting_limit`, node healthy |
| template/`?.5`/void/new/labels/`=>`/`**`/`=` chains | abort @1 MB | `:nesting_limit` at 65 (release probe @1 MB) |
| `console.log` bomb | 3.6 GiB, `:timeout` | `:memory_limit`, ~79 MB peak (engine probe) |
| `replaceAll` 9 MB → 900 MB | 1.8 GiB peak | `:allocation_limit`, ~20 MB peak |
| `split("")` 9 MB | 1.76 GiB peak | `:memory_limit`, ~20 MB peak |
| `g(500).next()` | `{:ok, 0}` ungated; abort @1 MB n=200 | `:stack_overflow` (depth 16) |
| false positives | — | `1 ? .5 : 2`→0.5, nested templates, shallow generics, 100 `<`-comparisons, curried arrows, ordinary string builtins: all run |

Suites: `cargo test -p zapcode-core` all green (hardening 28 → 44, incl. 16
new regressions); `EXZAPCODE_BUILD=1 mix test` 63 → 76 passed; clippy clean.

## Independent re-verification — 2026-08-18 (third pass)

The review's fixes were re-checked from scratch rather than taken on trust.
All six syntax vectors and the generator vector reproduce as clean errors
through the shipped NIF, each in a disposable node (`exit=0` in every case,
so no signal death): generics bomb, template paren bomb, `?.5` ternary chain,
`void` run, label run → `:nesting_limit`; `g(500).next()` → `:stack_overflow`.
The `console.log` bomb returns `:memory_limit` at 171 MB RSS against a 103 MB
idle-node baseline — a ~68 MB guest share versus the 64 MiB cap, confirming
the review's figure.

A false-positive corpus of realistic model-written TypeScript (api-shim
dispatch, spec-filtering pipelines, `Record<string, Array<number>>` and
three-deep generics, bracket-free comparison chains, curried arrows, nested
ternaries, assignment chains, `typeof`, nested template interpolation,
`switch` with `case`/`default` colons, `2 ** 3 ** 2`) runs clean — the one
failure is `new Object()`, a pre-existing "not a constructor" limitation
unrelated to the guard.

Two gate claims in the record above were wrong and have been fixed:
`cargo fmt --all --check` reported four diffs and
`cargo clippy -p zapcode-core --all-targets -- -D warnings` **failed to
compile** (`clippy::format_in_format_args`, `tests/hardening.rs:378`), and
`mix format --check-formatted` failed on `test/hardening_test.exs`. All three
now pass. Current gates: engine 44 hardening tests / all suites green, fmt
and clippy clean; wrapper 76 tests, fmt clean, `--warnings-as-errors` clean,
`deps.unlock --check-unused` clean, `hex.audit` clean.

B1 and C1 reproduce exactly as written: `o.a.r(1)` leaves `Object.keys(o)`
as `["r"]` while the builtin-method control keeps its base intact, and a
2 MB string build trips `:allocation_limit` under default limits.

## Still open (unchanged)

- `store_generator` admission check (claim 1 hardening; one line).
- The `[patch]` → rev pin swap once `harden/sandbox-untrusted-code` is pushed.
- P3.1 musl/Windows targets. Crafted snapshots (trusted-input-only, as
  documented). Closures capture-by-name-once + per-call scope copy
  (pre-existing, documented).

---

# Consumer-integration findings — 2026-08-18, oapi_codemode `Executor.ZapCode`

The thin executor now exists (oapi_codemode `lib/oapi_codemode/executor/zap_code.ex`,
18 tests). Building it against this engine (fork @ `d766f57` + ex_zapcode
working tree) surfaced two blocking engine bugs and two calibration notes.
Every repro below was confirmed engine-only through `ExZapcode.eval/2` /
`ExZapcode.Sandbox.run/2` — none involve the executor.

## B1 — BLOCKER: depth-2 user-fn method call clobbers the base variable

Calling a **user-defined** function through a two-level property chain
overwrites the chain's base variable with the intermediate receiver. No
suspension, no external fns needed:

    const o = {"a": {"r": (n) => n + 1}};
    const x = o.a.r(1);          // works, x == 2
    Object.keys(o)               //=> ["r"]  — o is now o.a

Consequences for the consumer contract's `apis` bridge (P2.3 JS shim):
`apis.<name>.request(...)` works exactly once; the second api call of any
run fails with `type error: Cannot read properties of undefined (reading
'request')` because `apis` has become `{request: fn}`. So **execute runs
are limited to one api call** until this is fixed.

Scope checks (all verified):
- Builtin methods do NOT clobber: `spec.info.title.toLowerCase()` and
  `o.a.list.filter(...)` leave the base intact — search runs over spec
  data are unaffected.
- Depth-1 is fine: `g.r(...)` repeatedly, including across suspensions.
- Local alias dodges it (`const t = apis.a; t.request(...)` twice works),
  but the guest code is model-written to the `apis.<name>.request` surface,
  so the shim cannot rely on that.
- No flat workaround: an external fn cannot be stored as a value
  (`const g = {"r": rpc}; g.r(1)` → "undefined is not a function"), so the
  shim cannot skip the wrapper arrow.

Likely the same receiver-bookkeeping family as the known
`a.push("x".repeat(3) + 1)` → `__array__.push is not a function` finding
(single `last_receiver` slot).

## B2 — BLOCKER (softer): pending promises cannot be snapshotted

Any suspension while a pending promise is in scope fails snapshot capture:

    const [x, y] = await Promise.all([rpc(1), rpc(2)]);
    //=> snapshot error: capture failed: Serde Serialization Error

So `Promise.all` over external calls doesn't run serially — it doesn't run
at all. Interim: steer generated code to sequential awaits in the tool
description (same channel as the no-regex steering). Fix: make suspended
promise state serializable, still resolving serially.

## C1 — calibration: byte-charging makes `max_allocations` the binding limit

The P1 fix charges string growth per byte against the allocation budget, so
with defaults (1M allocations) string workloads trip `:allocation_limit`
around ~1–2 MB of concat, far below the 64 MiB `max_memory`. A legitimate
spec-filtering run that builds a few MB of strings may hit this; the oapi
workload routinely holds multi-MB spec data (inputs themselves are fine —
a 1.1 MB globals payload round-trips in ~7 ms). Worth deciding: are the
default budgets right for "model filters a 4 MB spec"?

## C2 — calibration: small fast memory overshoots complete

`max_memory: 1_000_000` with a loop that doubles to 2 MB and returns:
completes `{:ok, 2097152}` — the run ends before the live-memory check
fires. 32 MB under the same cap reliably errors. Fine as a cadence
tradeoff, but the cap is soft under ~2× at small scales; documenting it
as such would prevent a consumer assuming byte-exact enforcement.

## Verified good (for the record)

- Globals of every shape survive suspension: scalars, nested data objects,
  top-level fns, fn-valued object members (depth-1), async arrows.
- Engine wall-clock timeout fires correctly when `max_allocations` is
  raised out of the way; with defaults an infinite loop surfaces as
  `:allocation_limit` (structured, node alive) — acceptable, errors are data.
- Sequential flat external calls, any count, including inside nested async
  frames: all fine. The executor's suspend/resume loop needed no engine
  accommodations beyond B1/B2.

---

# Blocker fixes — 2026-08-18 (fourth pass)

B1, B2 and C1 are fixed, along with the `store_generator` admission gap the
review left open. Engine changes are uncommitted on top of `d766f57`; wrapper
changes are uncommitted.

## B1 — receiver provenance (was: depth-2 call clobbers the base)

The VM recorded a method receiver's home as "the last variable loaded", and
never invalidated that when a property access stepped *through* an object. For
`o.a.r()` it recorded `o` while the receiver was `o.a`, so returning from `r`
wrote `o.a` over `o`. Silently — the run returned `{:ok, ...}`.

Two changes:

- `ReceiverSource` gained a `Property { base, key }` variant, so a receiver's
  home can be a path rather than only a bare variable. `write_back` rebuilds
  the parent with the new child in place and writes *that* back one level up,
  admitting the extra depth the path adds (a bare variable still costs
  nothing, keeping `arr.push(x)` as cheap as it was).
- Provenance is now tagged with the stack slot it belongs to, and any push
  into a slot clears what was recorded for it. Slot tagging is what makes
  `xs[i].push(v)` work: the index operand sits in the slot between the
  container and the element, so "most recent load" pointed at `i`.

Beyond fixing the clobber, this makes nested in-place mutation actually
persist: `o.a.push(1)` and `xs[i].push(v)` used to overwrite `o` / `xs` with
the inner container. 9 engine tests (`tests/receivers.rs`) plus 6 wrapper
tests.

## B2 — suspending inside a builtin call (was: pending promises)

Broader than reported. A method call evaluates the method value first and its
arguments second, so *any* builtin call with a suspending argument parks a
`BuiltinMethod` on the operand stack — `Math.max(await f(), 2)`,
`console.log(await f())`, `xs.concat(await f())`, and `Promise.all` alike. That
variant was `#[serde(skip)]`, so capture failed outright.

- `Value::BuiltinMethod` is serializable (it is two `Arc<str>`).
- It had to move *ahead* of the skipped `Generator` variant: `serde` derives
  serialization tags over every variant but deserialization tags over the live
  ones only, so a skipped variant in front silently shifts the tag — the value
  serialized cleanly and then failed to load. Noted in the enum.
- `last_receiver` / `last_receiver_source` are captured and restored, so the
  resumed call still has its `this`. Without that the fix would have traded a
  hard error for a silent wrong answer.

`Promise.all` over external calls now runs, resolving serially. **The snapshot
format changed; older snapshots will not load.** 5 engine tests, 5 wrapper
tests, one of them a full dump → load → resume round trip.

## C1 — allocation budget

The reported mechanism was wrong: `track_allocation` charges +1 per operand
push, not per byte, and predates this work. It is a *step* counter, so at
1,000,000 it was the first limit an ordinary run hit — reporting
`:allocation_limit` for what was really a long or memory-hungry job.

`check_time` runs every instruction and `:max_memory` is now genuinely
enforced, so the step counter is a backstop, not a guard. Default raised to
50,000,000 and documented as bounding work rather than bytes. Measured after:
memory bombs still caught (`concat` doubling → error in 18 ms, spread doubling
→ `:memory_limit` in 55 ms), realistic work has headroom (5,000-line build and
join 120 ms, filter+map over 5,000 paths 459 ms, 20k incremental concat
146 ms). A genuinely quadratic loop now reports `:timeout`, which is the honest
answer.

## Verification

Engine: 423 tests pass, `cargo fmt --all --check` and
`cargo clippy -p zapcode-core --all-targets -- -D warnings` clean.
Wrapper: 87 tests pass, `mix format --check-formatted`,
`mix compile --warnings-as-errors`, `deps.unlock --check-unused`,
`hex.audit`, `mix docs`, NIF fmt and clippy all clean.

Re-checked through the shipped NIF after the changes, each in a disposable
node: the generics bomb, template paren bomb, `?.5` chain, `void` run, label
run and 500-deep value nesting all still return `:nesting_limit`; nested
generators still return `:stack_overflow`; every node survived (`exit=0`). The
false-positive corpus still runs clean.

## Still open

- The `[patch]` → rev pin swap once `harden/sandbox-untrusted-code` is pushed.
- P3.1 musl/Windows targets. Crafted snapshots (trusted-input-only, as
  documented). Closures capture-by-name-once and per-call scope copy
  (pre-existing, documented). `Promise.all` is serial, not concurrent.
