# ExZapcode

[![CI](https://github.com/jtippett/ex_zapcode/actions/workflows/ci.yml/badge.svg)](https://github.com/jtippett/ex_zapcode/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/ex_zapcode.svg)](https://hex.pm/packages/ex_zapcode)

Elixir NIF wrapper for [zapcode](https://github.com/TheUncharted/zapcode), a
minimal secure **TypeScript-subset** interpreter written in Rust.

ExZapcode is the TypeScript sibling of [ExMonty](https://hex.pm/packages/ex_monty)
(Python). Both embed a small, sandboxed interpreter as a NIF and expose the same
interactive **start / resume** model — designed for running AI-agent-generated
code that calls back into your application.

- **Microsecond startup** — a bytecode VM, no Node/V8 process
- **Interactive execution** — guest code pauses at external function calls, hands
  control to Elixir, and resumes with the result
- **Resource limits** — cap wall-clock time, live memory, stack depth, and
  allocations; hostile code returns an error, it does not take the node down
- **Language-level sandbox** — no filesystem, network, env, `eval`, `import`, or
  `require`; the *only* way guest code reaches the host is through the external
  functions you register

## Installation

```elixir
def deps do
  [{:ex_zapcode, "~> 0.1"}]
end
```

Precompiled NIFs are published for `aarch64`/`x86_64` macOS and Linux, so most
users need no Rust toolchain. To force a local build, set `EXZAPCODE_BUILD=1`
(requires a stable Rust toolchain).

## Quick start

```elixir
# Evaluate an expression — the last expression is the result
{:ok, 7, ""} = ExZapcode.eval("1 + 2 * 3")

# Bind inputs as globals
{:ok, "hi Sam", ""} = ExZapcode.eval("`hi ${name}`", inputs: %{"name" => "Sam"})
```

## The tool bridge

Register host functions the guest may `await`. Execution suspends at each call,
you run the tool in ordinary Elixir (DB access, HTTP, whatever), and it resumes
with the return value:

```elixir
{:ok, 3, ""} =
  ExZapcode.Sandbox.run(
    """
    const a = await execute_sql({ statement: "SELECT 1 as n" });
    const b = await execute_sql({ statement: "SELECT 2 as n" });
    a.rows[0].n + b.rows[0].n
    """,
    functions: %{
      "execute_sql" => fn [%{"statement" => sql}] ->
        {:ok, run_query(sql)}   # -> %{"rows" => [...]}
      end
    }
  )
```

A handler is `fn args -> {:ok, value} | {:error, type, message}` (or
`fn args, kwargs` for `ExMonty` parity — `kwargs` is always `%{}` since
TypeScript calls are positional). By convention a tool is called with a single
options object, so `args` is typically `[opts_map]`.

The suspend/resume design means the tool runs on a normal BEAM process, **not**
inside the NIF — so it can safely do database and network I/O with no reentrancy
concerns.

### Batteries-included fetch

The most common tool an agent wants is HTTP. `ExZapcode.Fetch` ships one,
SSRF-safe by default — add the optional dep `{:req, "~> 0.5"}` and:

```elixir
{:ok, stars, _out} =
  ExZapcode.Sandbox.run(
    """
    const r = await fetch("https://api.github.com/repos/TheUncharted/zapcode");
    r.ok ? r.body.stargazers_count : null
    """,
    functions: %{"fetch" => ExZapcode.Fetch.handler(allow: ["api.github.com"])}
  )
```

Guest code gets `r.status`, `r.ok`, `r.headers`, and `r.body` (JSON responses
arrive already decoded). Both `fetch(url)` and
`fetch({ url, method, headers, body, query })` call shapes work.

The `:allow` host allowlist is **required**; requests anywhere else — including
each hop of a redirect chain — come back as `{ ok: false, error: "host … is not
allowed" }`, which the agent can read and adapt to. HTTPS-only, response-size
caps, and a method allowlist are on by default; `allow: :any` exists for
development but still refuses loopback/private/link-local addresses. See
`ExZapcode.Fetch` for all options.

### Low-level interactive API

`Sandbox.run/2` drives the loop for you. If you need manual control:

```elixir
{:function_call, "getWeather", [city], snapshot, _out} =
  ExZapcode.start("await getWeather(city)",
    inputs: %{"city" => "London"}, functions: ["getWeather"])

{:complete, %{"temp" => 18}, _out} =
  ExZapcode.resume(snapshot, %{"temp" => 18})
```

## Durable suspend/resume (save/resume)

A suspended run can be **serialized to a binary**, persisted anywhere (a DB row, a
queue, another node), and resumed later — even in a different process or after a
restart. This is the durable-execution path: pause at a tool call, run the tool
whenever (a slow job, a human approval, an external webhook), then resume.

```elixir
# 1. Run until it awaits a tool
{:function_call, "getWeather", ["Paris"], snap, _} =
  ExZapcode.start("const w = await getWeather(city); w.temp * 2",
    functions: ["getWeather"], inputs: %{"city" => "Paris"})

# 2. Freeze the paused computation to bytes and store it
{:ok, bytes} = ExZapcode.dump_snapshot(snap)
# ...persist `bytes`, do the work out-of-band...

# 3. Later / elsewhere: thaw and resume with the result
{:ok, restored} = ExZapcode.load_snapshot(bytes)
{:complete, 44, _} = ExZapcode.resume(restored, %{"temp" => 22})
```

`dump_snapshot/1` is **non-destructive** — the original in-memory snapshot stays
resumable after a dump. The snapshot is self-contained (it carries the compiled
program), so `load_snapshot/1` needs nothing else.

> #### Trusted input only {: .warning}
> `load_snapshot/1` deserializes directly into native VM state, recursively.
> Corrupt or truncated bytes are detected and returned as an error, but a
> *crafted* snapshot nesting deeper than roughly 40,000 levels (about 80 KB of
> adversarial bytes) overflows the native stack and aborts the node. Only load
> bytes your application produced and stored somewhere trusted; if snapshots
> cross a trust boundary, sign them.

## Value mapping

| TypeScript          | Elixir            |
|---------------------|-------------------|
| `number` (integer)  | `integer`         |
| `number` (float)    | `float`           |
| `string`            | `String.t`        |
| `boolean`           | `true` / `false`  |
| `null` / `undefined`| `nil`             |
| array               | `list`            |
| object              | `map` (string keys) |

Objects and arrays passed *in* (inputs, tool return values) are converted the
same way in reverse. Elixir map keys become object keys as strings.

## Errors

Every public function reports failures as `{:error, %ExZapcode.Exception{type:, message:}}`,
where `type` is one of `:parse_error`, `:compile_error`, `:runtime_error`,
`:type_error`, `:reference_error`, `:unknown_external_function`, `:memory_limit`,
`:timeout`, `:stack_overflow`, `:allocation_limit`, `:nesting_limit`,
`:source_too_large`, `:snapshot_error`, or `:sandbox_violation`.

## Limits

ExZapcode is built to run code an AI agent wrote, so a run that misbehaves has
to return an error rather than take the node with it. Guest code cannot crash
or wedge the BEAM: it runs on a dedicated native thread with a large stack, and
the interpreter bounds its own recursion, so every limit below surfaces as an
`ExZapcode.Exception`.

Configurable per run through `:limits`:

| Limit | Default | Error |
|---|---|---|
| `:max_duration_secs` | `5.0` | `:timeout` |
| `:max_memory` | 64 MiB of **live** memory | `:memory_limit` |
| `:max_stack_depth` | `512` nested calls | `:stack_overflow` |
| `:max_allocations` | `50_000_000` steps | `:allocation_limit` |

`:max_memory` is measured rather than estimated — the VM periodically weighs
everything it can still reach — so a loop that builds and discards a large
value repeatedly runs fine while one that accumulates fails. Peak resident
memory can briefly reach a small multiple of the cap while an over-limit value
is being built and rejected, so budget accordingly. Enforcement is periodic
rather than byte-exact — a run can overshoot by about a quarter of the limit
before the next audit catches it — so treat it as a ceiling with a margin, and
expect caps below a few MB to be approximate.

`:max_allocations` bounds *work*, not bytes: it counts values pushed onto the
operand stack, roughly one per evaluated subexpression. It is a backstop
against a pathological run, deliberately set high enough that wall-clock time
is what stops a runaway loop — so a long-but-legitimate run reports `:timeout`
rather than a misleading `:allocation_limit`.

Fixed caps, not configurable, because they exist to keep native recursion
bounded rather than to ration resources:

| Cap | Value | Error |
|---|---|---|
| Data nesting | 64 levels | `:nesting_limit` |
| Source nesting | 64 levels of brackets, prefix operators, or chained conditionals (long `a + b + c` and `a.b.c` chains are bounded too) | `:nesting_limit` |
| Source length | 1 MiB | `:source_too_large` |
| Array callbacks nested inside one another | 16 levels | `:stack_overflow` |

## TypeScript subset coverage

zapcode implements a **subset** of TypeScript (types are stripped by
[oxc](https://github.com/oxc-project/oxc); a bytecode VM runs the result). It is
sized for agent glue code — data shaping and tool orchestration — not for running
npm libraries. It runs against **our fork** of `zapcode-core`
([jtippett/zapcode](https://github.com/jtippett/zapcode)), which carries
correctness fixes not yet upstream (see below).

**Works well:** `const`/`let`, arrow & named functions, recursion, template
literals, ternary, `for…of`, arrow `.map`/`.filter`/`.reduce`, array & object
destructuring (incl. **destructuring parameters** — `.map(([k, v]) => …)`),
**array & object spread** (`[...a, x]`, `{...o}`), **in-place array mutation**
(`push`/`pop`/`shift`/`unshift`/`splice`/`reverse`/`fill`), **`switch`**,
optional chaining (`?.`), nullish coalescing (`??`), `JSON.stringify`/`JSON.parse`,
common `String` methods (incl. `replace` with a string argument),
`Object.keys`/`values`/`entries`, `Math`, `class`, `typeof`, `try`/`catch`, and
async callbacks that suspend on external calls
(e.g. `cities.map(async c => await getWeather(c))`).

**Fixed in our fork** (were broken/silently-wrong in upstream v1.5.3):
array & object spread, in-place array mutation, `switch` (a bare `break` looped
forever), destructuring parameters, and regex (see below).

**Known gaps** — all now fail **loudly** (no silent wrong answers); verify against
your workload and re-check on upgrade:

| Construct | Behavior |
|-----------|----------|
| Regular expressions (`/re/`) | rejected at parse time with a clear error (use string methods) |
| `Number.prototype` methods (`toFixed`, …) | unsupported → `type_error` |
| `Date` | unsupported (deliberate — no clock in the sandbox) → `type_error` |
| `await` inside a `for…of` loop body | not yet snapshot-serializable → `snapshot_error` |
| `Promise.all([...])` over external calls | runs **serially**, not concurrently — correct results, no fan-out |
| A closure's captured variable, when several closures capture the same name | **silently wrong** — see below |

> #### Closures capture by name, once {: .warning}
> A captured variable is injected into globals on first call and not replaced,
> so two closures capturing the same name share the first one's value:
>
> ```js
> function add(k) { return (x) => x + k; }
> const f1 = add(1), f2 = add(1000);
> [f1(0), f2(0)]   // => [1, 1] — should be [1, 1000]
> ```
>
> This is the one known silent wrong answer, it predates the fork, and it is
> the next fix queued. Until then, avoid building several closures over the
> same variable name; passing values as arguments is unaffected.

> #### Callbacks copy the enclosing scope {: .warning}
> A closure captures the variables around it **by value, on every call**, so a
> callback that runs while a large value is bound to a variable copies that
> value once per element. Filtering 1,200 keys next to a 3 MB parsed object
> takes ~7.5 s; the same filter with the object never bound to a variable takes
> ~0.15 s, and a `for…of` loop takes ~0.29 s. When shaping large data, either
> chain off the expression (`Object.keys(JSON.parse(raw).paths).filter(…)`) or
> use `for…of` rather than callbacks.

The design goal is **no silent wrong answers**: unsupported constructs raise a
tagged `ExZapcode.Exception` rather than returning a plausible-but-wrong value.
The gap table is re-characterized on every upstream bump (see
[`UPDATE_PROCEDURE.md`](https://github.com/jtippett/ex_zapcode/blob/master/UPDATE_PROCEDURE.md)).

## Relationship to ExMonty

The public surface intentionally mirrors `ExMonty`: `Sandbox.run/2` returns the
same `{:ok, value, output} | {:error, %Exception{}}` shape, and `%ExZapcode.Exception{}`
mirrors `%ExMonty.Exception{}`. Code that dispatches to a Python runtime can add a
TypeScript one as a near-copy.

| | ExMonty (Python) | ExZapcode (TypeScript) |
|---|---|---|
| Interactive model | `start`/`resume` | `start`/`resume` (same) |
| Suspension reasons | function call, method call, **OS call**, name lookup, futures, complete | function call, complete (one reason — simpler) |
| Tool-call args | positional **+ kwargs** (Python) | positional only; call tools with an options object |
| Snapshot serialization | `dump_snapshot`/`load_snapshot` — **consumes** the snapshot | `dump_snapshot`/`load_snapshot` — **non-destructive** (still resumable) |
| Reusable compiled runner | `dump_runner`/`load_runner` | not exposed (recompiles from source per `start`; microsecond-cheap) |
| stdout after resume | captured | **not** captured on resume (fidelity gap) |
| Tool error into guest | can raise a **catchable** exception inside the guest | aborts the run (no guest-throwable error in zapcode) |
| Host filesystem | `os:` handler + `pathlib`/mount routing | **none** — no OS layer at all |

Two structural differences worth calling out:

- **No filesystem/OS layer.** zapcode's sandbox denies all host access except
  registered functions. There is no `os:` handler; expose file-like operations as
  explicit external functions if a guest needs them.
- **Non-destructive snapshots.** Because `ZapcodeSnapshot::dump` borrows rather
  than moves, `dump_snapshot/1` leaves the snapshot resumable — you can persist a
  checkpoint *and* keep going in-process. `ExMonty.dump_snapshot/1` consumes.

## Development

```bash
just test    # EXZAPCODE_BUILD=1 mix test  (builds the NIF locally)
just fmt     # mix format + cargo fmt
just release # interactive version bump, tag, and push (CI builds + publishes)
```

## Fork

This package depends on [jtippett/zapcode](https://github.com/jtippett/zapcode),
a fork of [TheUncharted/zapcode](https://github.com/TheUncharted/zapcode) carrying
correctness patches (spread, array mutation, `switch`, destructuring params,
regex rejection) that are not yet upstream. The dependency is pinned by commit in
`native/ex_zapcode/Cargo.lock`. Tracking upstream and rebasing our patches: see
[`UPDATE_PROCEDURE.md`](https://github.com/jtippett/ex_zapcode/blob/master/UPDATE_PROCEDURE.md).

## License

MIT © James Tippett. zapcode is MIT © its authors.
