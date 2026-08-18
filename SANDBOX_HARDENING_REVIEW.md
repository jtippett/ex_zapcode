# Adversarial review — sandbox hardening (zapcode + ex_zapcode)

> Review of `harden/sandbox-untrusted-code` (zapcode `6b3cb64` + `d766f57`, base
> `5c65842`) and the ex_zapcode working tree, against the five claims in the
> review request. Method: full diff read, then falsification probes — each
> attack run as an **isolated process** so a guard hole shows up as process
> death (the actual failure mode under review), in release builds, at 1 MB
> (worst-case BEAM dirty-CPU scheduler), 4 MB, 8 MB, and 32 MB (the NIF worker)
> stacks, plus end-to-end runs through the real NIF. Probe scaffolding was
> temporary and has been removed; every repro below is inline.

**Baselines:** `cargo test -p zapcode-core` → all suites green (28/28 hardening).
`EXZAPCODE_BUILD=1 mix test` → 63 passed.

## Verdict summary

| claim | verdict | worst case, measured |
|---|---|---|
| 1. Value-depth invariant | **Holds** (one unadmitted site, accidentally backstopped) | depth-65 value in globals, benign today |
| 2. Memory accounting | **Falsified** | 3.6 GiB RSS vs 64 MiB cap (`stdout`), reported as `:timeout`; 1.8 GiB single-instruction peaks |
| 3. Syntax guard | **Falsified — production-fatal** | **SIGBUS node death through the NIF**, 700 KB source |
| 4. `MAX_NATIVE_CALL_DEPTH=16` | **Falsified** | `generator_next` ungated; aborts at n=200 on 1 MB |
| 5. NIF worker thread | **Holds** | contains panics, not signals — see claim 3 |

---

## Claim 3 — the syntax guard: FALSIFIED, six ways, one fatal in production

`parser/mod.rs::syntax_guard` counts `( [ {`, runs of `! ~ + -`, and ternary
`?`. Each construct below recurses in `oxc` (which has no recursion guard) and
is not counted. All reproduce as **process aborts** on a 1 MB release stack —
the plan's own calibration target ("aborts inside oxc at roughly 384 nested
parentheses"):

| vector | guard sees | 1 MB stack | 32 MB worker |
|---|---|---|---|
| `` `${` + `(`×2000 + `1` + `)`×2000 + `}` `` | depth **1** | **abort** | parse error |
| `1` + `?.5:1`×20000 | 0 ternaries | **abort** | `:nesting_limit` (lowerer backstop) |
| `void `×20000 + `1` | nothing | **abort** | `:nesting_limit` (lowerer) |
| `new `×20000 + `Object` | nothing | **abort** | `:nesting_limit` (lowerer) |
| `l0:l1:…l19999:1;` | nothing | **abort** | `:nesting_limit` (lowerer) |
| `let x: Array<`×N + `number` + `>`×N | nothing | **abort at N=2000** | **OK at N=2000; abort at N=100000** |

Control: the same 2000 parens *outside* a template are refused cleanly
(`nesting limit exceeded: 65 levels deep`) — the guard works for what it counts.

### Mechanisms

1. **Template interpolations are scanned as data.** In template mode the guard
   only reacts to `${`, `}`, `\`, and the closing backtick — the *expression
   inside* `${…}` contributes no bracket counts. The exact paren bomb the guard
   rejects bare passes inside `` `${…}` ``.
2. **`?.` misclassification.** `1?.5:1` is a ternary with a float literal (`?.`
   followed by a digit is *not* optional chaining per spec); the guard skips it
   as `?.` and never counts the `?`. A right-associative conditional chain
   reaches oxc unbounded.
3. **Prefix keywords** — `void`, `typeof`, `delete`, `new` are identifier
   characters to the scanner (default arm) and uncounted; all recurse in oxc.
4. **Labels** — `l0:l1:…:1;` — `:` uncounted; oxc descends per label.
5. **TS type nesting — the production kill.** `SourceType::tsx()` means oxc
   parses types, and types recurse per `<`. The guard doesn't count angle
   brackets, and — worse than the others — **there is no backstop**: the
   lowerer erases type annotations without descending them, so the
   lowering/compiler depth counters never fire. Proof: `Array<`×2000 returns
   `{:ok, 1, ""}` through the NIF, untouched by every layer.

### The deployment-fatal repro

```elixir
src = "let x: " <> String.duplicate("Array<", 100_000) <> "number" <> String.duplicate(">", 100_000) <> " = 1; x"
ExZapcode.Sandbox.run(src)   # source: 700,020 bytes (< the 1 MiB cap)
# → NODE EXIT=138 (SIGBUS). No result tuple. The node is gone.
```

`Array<` costs 7 bytes/level, so the 1 MiB source cap admits ~140k levels ≈
32 MB of oxc parse recursion — the worker stack is not "out of reach", it is
exactly matched by the source cap. Five of the six vectors are caught on the
32 MB worker by the lowering/compiler backstops — which proves the point: those
backstops only run if oxc survives the parse. Generics have no backstop
anywhere. **P0.2 is open.**

### Fix direction

Make the guard conservative-complete (false negatives ≫ false positives):

- Count `<`/`>` for type nesting: increment an angle counter on `<`, never
  decrement on `>`, reset at `; , ( ) [ ] { }` and statement keywords
  (`let`/`if`/`for`/…). No-decrement also catches JSX nesting (unsupported
  anyway). Expression `<`-chains are left-associative and already rejected at
  depth 64 by the lowerer, so this adds ~no false rejections.
- Scan `${…}` contents in *normal* mode; the existing `template_stack` already
  records the brace depth where each template started — resume template-data
  mode when `}` returns to it.
- Count runs of `void`/`typeof`/`delete`/`new` (and `await`/`yield`) as prefix
  operators, requiring the previous significant char not be an identifier char
  or `.`.
- Count `identifier:` label runs; resets on any non-label token (ternary
  colons and object keys never accumulate).
- `?.` skip only when the char after `.` is not a digit.
- Belt-and-braces: raise the NIF worker stack (32 MB → 128 MB, virtual
  reservation only) sized against `MAX_SOURCE_BYTES` × worst bytes-per-level
  recursion ratio, since a lexical guard is inherently incomplete.

---

## Claim 2 — memory accounting: FALSIFIED (two live vectors, measured through the NIF)

### (a) `stdout` is never charged and is not an audit root

`console.log` appends to `vm.stdout` with no size check (`builtins.rs:74`);
`audit_memory` roots cover stack, globals, frames, continuations,
`last_receiver` — not `stdout`. Each `"x".repeat(1000000)` is charged 1 MB,
audited away as dead, and the *append* keeps the bytes:

```js
let i=0; while(i<100000){ console.log("x".repeat(1000000)); i=i+1; } i
```

Through the NIF, default limits: **`{:error, :timeout}` — peak RSS 3.6 GiB
against the 64 MiB `:max_memory`.** The cap never engages, and the host gets
the wrong error class. Ordinary guest code.

*Fix:* include `self.stdout.len()` in `audit_memory`'s live total, and
`charge_bytes` the per-call append delta in the VM so audits get scheduled.
The bomb then dies at ~64–80 MB with `:memory_limit`.

### (b) Build-first, check-after builtins

The "sized-before-built" discipline (`check_alloc_request`) covers spread,
`fill`, `repeat`, `padStart/End`, `ConcatStrings` — and nothing else. These
construct the full value natively, then `push_new` walks it and errors:

| one instruction | verdict | peak RSS (32 MB worker) |
|---|---|---|
| `"x".repeat(9_000_000).replaceAll("x", "y"×100)` | `:memory_limit` (after) | **1.8 GiB** |
| `"x".repeat(9_000_000).split("")` | `:memory_limit` (after) | **1.76 GiB** |

Same class: `replace`, string `concat` (also missing the `MAX_STRING_BYTES`
per-string cap), `Array.from(string)`, `join`. On a memory-capped container —
the thing ele blocked on — "error after 1.8 GiB is resident" is an OOM-kill,
not an error tuple. The execution record advertises 48 MB / 144 MB peaks for
the patched loops; the unpatched builtins deliver 25–28× the cap in a single
instruction.

*Fix:* compute an upper bound from inputs and refuse *before* building:
`replaceAll`/`replace` (match count × delta → cap at `MAX_STRING_BYTES`),
`concat`/`join` (sum of lengths → cap), `split`/`Array.from` (part/char count ×
per-element size + source length → check against `limits.memory_limit_bytes`,
which requires threading `&ResourceLimits` into `call_builtin`).

### (c) Minor: no time check inside the audit walk

`retained_size` runs to completion once started; an audit over a large live
set blows past `max_duration` silently. *Fix:* invoke `check_time` every N
nodes (e.g. 65,536) inside the walk.

### Footnote: exponential closure-capture bloat

Surfaced while probing: defining ~21+ *distinct* top-level functions compounds
the capture-all-globals semantics exponentially (each new closure deep-copies
all previous function values — 2²¹ nodes ≈ 118 MB). It errors at the cap, so
it's contained, but an LLM emitting 30 helper functions trips `:memory_limit`
while allocating nothing itself. Pre-existing capture semantics; worth knowing.

---

## Claim 4 — `MAX_NATIVE_CALL_DEPTH=16`: FALSIFIED

`generator_next` → `run_generator_until_yield_or_return` is a nested native
dispatch loop that never touches `native_call_depth`.

```js
function* g(n){ if(n<=0){ yield 0; } else { yield g(n-1).next().value; } }
g(500).next().value
```

- **NIF (32 MB worker): `{:ok, 0, ""}`** — 500 nested generator calls complete.
  If `call_function_internal` were the only entry point, this dies at 16.
- **Raw engine, 1 MB stack: aborts at n=200** — the `max_stack_depth=512`
  frame guard never fires: exactly the P0.3 miscalibration, through a door the
  hardening didn't touch.

In the shipped deployment it's contained by 512 VM frames ≈ 2–3 MB of worker
stack — but `max_stack_depth` is a host-tunable documented knob, and anyone
raising it (or embedding `zapcode-core` directly) re-exposes the crash.
Everything else checks out: array callbacks, `sort` comparators, promise
`then`/`catch`/`finally` handlers all route through `call_function_internal`;
continuations run in the main loop; `Array.from` takes no mapFn; there is no
Promise-executor path.

*Fix:* wrap `generator_next`'s body in the same
`native_call_depth` increment/check/decrement as `call_function_internal`
(both call sites — `.next()` method dispatch and `for…of` — pass through it).

---

## Claim 1 — value-depth invariant: HOLDS, with one unadmitted site worth fixing

Probed routes, all gated: `SetIndex` (`push_new`), generator `.next()` results
and every builtin/promise/global-method result (`push_new`), iterator objects,
class construction/`Construct`, continuation completion, `SetProperty` on
objects and functions, snapshot resume (values from a healthy VM; crafted bytes
are documented trusted-only), NIF `decode_value` (capped at 64), external-call
args at suspend, `write_back` after `admit_inserted`.

**The one unadmitted construction site is `store_generator`.** A suspended
frame's locals/stack were admitted as standalone values ≤ 64; wrapping them in
`GeneratorObject` adds a level with no check, so a depth-65 value can sit in
`globals` — the invariant "everything reachable passed a gate" is technically
false. Chaining it for *unbounded* growth fails today for an accidental reason:
`CreateClosure` captures **all** user globals including the `__gen_N` registry,
so any closure created while a deep chain exists captures it and gets rejected
at 64 — the chain caps at ~65.

Two reasons to fix it anyway: (i) the backstop is emergent, not designed — the
README documents capturing *only free variables* as future work, which removes
the backstop and re-opens an unbounded chain (+1 level per hop via `__gen_N`
loads, which `LoadGlobal` deep-clones and charges nothing); (ii) the fix is one
line — `depth_checked_size` the generator in `store_generator` before insert.

---

## Claim 5 — NIF worker thread: HOLDS, with two design notes

Reviewed against `native/ex_zapcode/src/lib.rs`:

- **thread_local lifecycle** — per-scheduler worker; sender drop on scheduler
  exit closes the channel and the worker exits cleanly. A scheduler cannot
  exit mid-NIF (it is inside the call for the duration).
- **Panic capture** — `catch_unwind` around the job; the `Outcome` is always
  sent, so the caller's `recv` can't hang and the worker stays reusable.
  `AssertUnwindSafe` is sound here: the job owns its state and is discarded.
- **Dead-worker retry** — send-failure respawns and re-sends the un-acked job.
  Safe: a worker that didn't ack couldn't have run it (panics are caught, not
  fatal). Nearly unreachable in practice — the only clean worker death is
  scheduler exit, which tears down the `thread_local` anyway — harmless.
- **Deadlock** — none: the caller blocks on a channel the worker always
  answers; the worker never waits on the caller; no locks are held across.
- **Marshalling** — Terms are decoded on the scheduler; only owned data
  crosses. `load_snapshot` correctly moved onto the worker; `dump_snapshot` on
  the scheduler is fine because the 64-depth cap bounds postcard recursion.

Notes: **(a)** the design contains *panics*, not *signals* — a native stack
overflow on the worker is process-fatal regardless of thread, which is exactly
what the claim-3 generics bomb demonstrates; the 32 MB stack is a mitigation
whose adequacy depends entirely on the engine's recursion bounds being
complete, and they aren't. **(b)** Don't count the dead-worker retry as
coverage for crashes — a crashed worker takes the node with it.

---

## Appendix — reproduction notes

All engine probes ran as `zapcode-core` example binaries in `--release`,
spawning a worker thread of the stated size, executing
`ZapcodeRun::new(src, vec![], vec![], shipped_limits).run(vec![])` where
`shipped_limits` = 64 MiB / 5 s / 512 frames / 1 M allocations. NIF probes ran
as `EXZAPCODE_BUILD=1 mix run <script>` in disposable subprocesses; RSS sampled
via `ps -o rss=` at 100 ms intervals. Node death was confirmed as shell exit
138 (SIGBUS) with the last printed line being "submitting to sandbox".
