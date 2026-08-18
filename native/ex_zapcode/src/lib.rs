//! ex_zapcode — Elixir NIF wrapper around `zapcode-core`, a minimal secure
//! TypeScript-subset interpreter in Rust.
//!
//! Mirrors the `ex_monty` start/resume interactive model: guest TS runs until it
//! calls a declared external function, at which point the VM suspends and hands
//! control back to Elixir with the call name + args + a snapshot. Elixir runs the
//! tool and calls `resume/2` with the return value. Repeats until `:complete`.

use std::sync::{Arc, Mutex, MutexGuard};

use indexmap::IndexMap;
use rustler::types::tuple::make_tuple;
use rustler::{Binary, Encoder, Env, NifResult, OwnedBinary, Resource, ResourceArc, Term};
use zapcode_core::sandbox::MAX_VALUE_DEPTH;
use zapcode_core::{ResourceLimits, Value, VmState, ZapcodeError, ZapcodeRun, ZapcodeSnapshot};

mod atoms {
    rustler::atoms! {
        error,
        complete,
        function_call,
        // error type tags
        parse_error,
        compile_error,
        runtime_error,
        type_error,
        reference_error,
        unknown_external_function,
        memory_limit,
        timeout,
        stack_overflow,
        allocation_limit,
        snapshot_error,
        sandbox_violation,
        nesting_limit,
        source_too_large,
        snapshot_consumed,
    }
}

// ── Snapshot resource (one-shot; `resume` consumes the snapshot) ──────────────

fn lock_recover<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|p| p.into_inner())
}

pub struct SnapshotResource {
    snapshot: Mutex<Option<ZapcodeSnapshot>>,
}

impl SnapshotResource {
    fn new(snapshot: ZapcodeSnapshot) -> Self {
        Self {
            snapshot: Mutex::new(Some(snapshot)),
        }
    }

    fn take(&self) -> Option<ZapcodeSnapshot> {
        lock_recover(&self.snapshot).take()
    }

    /// Borrow the snapshot without consuming it (for `dump_snapshot`, which is
    /// non-destructive because `ZapcodeSnapshot::dump` takes `&self`). Returns
    /// `None` if the snapshot was already consumed by `resume`.
    fn with<F, R>(&self, f: F) -> Option<R>
    where
        F: FnOnce(&ZapcodeSnapshot) -> R,
    {
        lock_recover(&self.snapshot).as_ref().map(f)
    }
}

#[rustler::resource_impl]
impl Resource for SnapshotResource {}

// ── Value <-> Term marshalling ───────────────────────────────────────────────

/// Nesting depth this NIF will marshal back *out* of the VM.
///
/// `encode_value` recurses on a BEAM scheduler thread, where a native stack
/// overflow aborts the whole node rather than raising. The engine caps value
/// nesting at `MAX_VALUE_DEPTH`, well below this, so a value deeper than this
/// means the engine's own cap has regressed — a backstop, not a policy.
const MAX_ENCODE_DEPTH: usize = 128;

/// Marshalling failures are reported as ordinary zapcode errors so that every
/// public surface returns the same `{:error, type, message}` shape.
type MarshalResult<T> = std::result::Result<T, ZapcodeError>;

fn encode_value<'a>(env: Env<'a>, v: &Value) -> MarshalResult<Term<'a>> {
    encode_value_at(env, v, 0)
}

fn encode_value_at<'a>(env: Env<'a>, v: &Value, depth: usize) -> MarshalResult<Term<'a>> {
    if depth > MAX_ENCODE_DEPTH {
        return Err(ZapcodeError::NestingLimitExceeded(MAX_ENCODE_DEPTH));
    }
    Ok(match v {
        Value::Undefined | Value::Null => rustler::types::atom::nil().encode(env),
        Value::Bool(b) => b.encode(env),
        Value::Int(n) => n.encode(env),
        Value::Float(f) => f.encode(env),
        Value::String(s) => s.as_ref().encode(env),
        Value::Array(arr) => {
            let items: Vec<Term> = arr
                .iter()
                .map(|x| encode_value_at(env, x, depth + 1))
                .collect::<MarshalResult<_>>()?;
            items.encode(env)
        }
        Value::Object(map) => {
            let mut m = rustler::types::map::map_new(env);
            for (k, val) in map {
                let key = k.as_ref().encode(env);
                let value = encode_value_at(env, val, depth + 1)?;
                m = m.map_put(key, value).unwrap();
            }
            m
        }
        // Functions/generators aren't JSON-safe; surface a marker rather than crash.
        Value::Function(_) | Value::Generator(_) | Value::BuiltinMethod { .. } => {
            "<function>".encode(env)
        }
        // Transient internal spread marker — never a completed value in practice.
        Value::Spread(inner) => encode_value_at(env, inner, depth + 1)?,
    })
}

fn term_to_key(term: Term) -> Arc<str> {
    if let Ok(s) = term.decode::<String>() {
        Arc::from(s.as_str())
    } else if term.is_atom() {
        Arc::from(term.atom_to_string().unwrap_or_default().as_str())
    } else {
        Arc::from(format!("{:?}", term).as_str())
    }
}

fn decode_value(term: Term) -> MarshalResult<Value> {
    decode_value_at(term, 0)
}

/// Inputs and external-function results are capped at the same depth the engine
/// will accept, so an over-nested term is refused here with a clear error
/// rather than decoded and then rejected on its first use.
fn decode_value_at(term: Term, depth: usize) -> MarshalResult<Value> {
    if depth > MAX_VALUE_DEPTH {
        return Err(ZapcodeError::NestingLimitExceeded(MAX_VALUE_DEPTH));
    }
    if term.is_atom() {
        let s = term.atom_to_string().unwrap_or_default();
        return Ok(match s.as_str() {
            "nil" => Value::Null,
            "undefined" => Value::Undefined,
            "true" => Value::Bool(true),
            "false" => Value::Bool(false),
            other => Value::String(Arc::from(other)),
        });
    }
    if let Ok(n) = term.decode::<i64>() {
        return Ok(Value::Int(n));
    }
    if let Ok(f) = term.decode::<f64>() {
        return Ok(Value::Float(f));
    }
    if let Ok(s) = term.decode::<String>() {
        return Ok(Value::String(Arc::from(s.as_str())));
    }
    if let Ok(list) = term.decode::<Vec<Term>>() {
        let arr = list
            .into_iter()
            .map(|t| decode_value_at(t, depth + 1))
            .collect::<MarshalResult<Vec<_>>>()?;
        return Ok(Value::Array(arr));
    }
    if let Ok(iter) = term.decode::<rustler::types::map::MapIterator>() {
        let mut m: IndexMap<Arc<str>, Value> = IndexMap::new();
        for (k, val) in iter {
            m.insert(term_to_key(k), decode_value_at(val, depth + 1)?);
        }
        return Ok(Value::Object(m));
    }
    Err(ZapcodeError::TypeError(format!(
        "{:?} values cannot cross into the sandbox",
        term.get_type()
    )))
}

// ── Limits & errors ──────────────────────────────────────────────────────────

/// Limits arrive as a 4-tuple of non-negative integers, built by the Elixir
/// wrapper: {time_limit_ms, memory_limit_bytes, max_stack_depth, max_allocations}.
fn decode_limits(term: Term) -> NifResult<ResourceLimits> {
    let (time_limit_ms, memory_limit_bytes, max_stack_depth, max_allocations): (
        u64,
        usize,
        usize,
        usize,
    ) = term.decode()?;
    Ok(ResourceLimits {
        memory_limit_bytes,
        time_limit_ms,
        max_stack_depth,
        max_allocations,
    })
}

fn error_tag(e: &ZapcodeError) -> rustler::types::atom::Atom {
    match e {
        ZapcodeError::ParseError(_) => atoms::parse_error(),
        ZapcodeError::UnsupportedSyntax { .. } => atoms::parse_error(),
        ZapcodeError::CompileError(_) => atoms::compile_error(),
        ZapcodeError::RuntimeError(_) => atoms::runtime_error(),
        ZapcodeError::TypeError(_) => atoms::type_error(),
        ZapcodeError::ReferenceError(_) => atoms::reference_error(),
        ZapcodeError::UnknownExternalFunction(_) => atoms::unknown_external_function(),
        ZapcodeError::MemoryLimitExceeded(_) => atoms::memory_limit(),
        ZapcodeError::TimeLimitExceeded => atoms::timeout(),
        ZapcodeError::StackOverflow(_) => atoms::stack_overflow(),
        ZapcodeError::AllocationLimitExceeded => atoms::allocation_limit(),
        ZapcodeError::SnapshotError(_) => atoms::snapshot_error(),
        ZapcodeError::SandboxViolation(_) => atoms::sandbox_violation(),
        ZapcodeError::NestingLimitExceeded(_) => atoms::nesting_limit(),
        ZapcodeError::SourceTooLarge(_) => atoms::source_too_large(),
    }
}

fn encode_error<'a>(env: Env<'a>, e: &ZapcodeError) -> Term<'a> {
    make_tuple(
        env,
        &[
            atoms::error().encode(env),
            error_tag(e).encode(env),
            e.to_string().encode(env),
        ],
    )
}

// ── Progress encoding ────────────────────────────────────────────────────────

fn encode_state<'a>(env: Env<'a>, state: VmState, stdout: &str) -> MarshalResult<Term<'a>> {
    let out = stdout.encode(env);
    match state {
        VmState::Complete(v) => {
            let vt = encode_value(env, &v)?;
            Ok(make_tuple(env, &[atoms::complete().encode(env), vt, out]))
        }
        VmState::Suspended {
            function_name,
            args,
            snapshot,
        } => {
            let name_t = function_name.encode(env);
            let args_t: Vec<Term> = args
                .iter()
                .map(|a| encode_value(env, a))
                .collect::<MarshalResult<_>>()?;
            let args_list = args_t.encode(env);
            let snap = ResourceArc::new(SnapshotResource::new(snapshot)).encode(env);
            Ok(make_tuple(
                env,
                &[
                    atoms::function_call().encode(env),
                    name_t,
                    args_list,
                    snap,
                    out,
                ],
            ))
        }
    }
}

// ── Guest execution thread ───────────────────────────────────────────────────

/// Native stack given to the thread that parses, compiles and runs guest code.
///
/// Sized as defence-in-depth behind the lexical syntax guard: the guard caps
/// source nesting at 64 levels for every construct known to recurse in the
/// parser, but it is lexical and therefore inherently incomplete — the 2026-08
/// review found six recursion constructs it missed, one of which (nested TS
/// type arguments, ~7 source bytes per level, ~320 bytes of parser stack per
/// level) turned the 1 MiB source cap into ~47 MB of parser recursion and
/// overflowed the previous 32 MB stack. 128 MB covers that demonstrated worst
/// ratio with ~2.6x margin. The reservation is virtual and committed lazily
/// by the OS, so the cost per dirty scheduler is address space, not memory.
const GUEST_STACK_BYTES: usize = 128 * 1024 * 1024;

type Job = Box<dyn FnOnce() + Send + 'static>;

// One long-lived worker per scheduler thread.
//
// Spawning a thread per call costs ~45 µs, which is most of the runtime of a
// small script, so the worker is created once per scheduler thread and parked
// on its channel between calls. There is at most one per dirty scheduler, and
// each is dropped when its scheduler thread exits.
thread_local! {
    static WORKER: std::cell::RefCell<Option<std::sync::mpsc::Sender<Job>>> =
        const { std::cell::RefCell::new(None) };
}

fn spawn_worker() -> std::result::Result<std::sync::mpsc::Sender<Job>, String> {
    let (tx, rx) = std::sync::mpsc::channel::<Job>();
    std::thread::Builder::new()
        .stack_size(GUEST_STACK_BYTES)
        .name("ex_zapcode_guest".to_string())
        .spawn(move || {
            // Ends when the owning scheduler thread drops the sender.
            while let Ok(job) = rx.recv() {
                job();
            }
        })
        .map_err(|e| format!("could not start the guest execution thread: {e}"))?;
    Ok(tx)
}

/// Run `job` on a thread with a large, known stack and wait for its result.
///
/// A BEAM dirty-CPU scheduler thread has a small stack — this one aborts at
/// roughly 380 nested parentheses of guest source — and a native stack overflow
/// is an uncatchable signal: it takes down the whole node, every process on it,
/// not just the caller. `zapcode-core` bounds its own recursion, but the
/// upstream parser's recursion is not ours to bound, so guest work runs where
/// an overflow is out of reach rather than merely unlikely.
///
/// It also contains panics: one is caught on the worker, reported as an
/// ordinary error, and leaves the worker fit to serve the next call.
fn on_guest_stack<T, F>(job: F) -> std::result::Result<T, String>
where
    F: FnOnce() -> T + Send + 'static,
    T: Send + 'static,
{
    type Outcome<T> = std::result::Result<T, Box<dyn std::any::Any + Send>>;

    let (result_tx, result_rx) = std::sync::mpsc::sync_channel::<Outcome<T>>(1);
    let boxed: Job = Box::new(move || {
        // The run is abandoned either way, so there is no state left for a
        // panic mid-job to have corrupted.
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(job));
        // A failed send just means the caller is gone; nothing to do.
        let _ = result_tx.send(outcome);
    });

    WORKER.with(|cell| -> std::result::Result<(), String> {
        let mut slot = cell.borrow_mut();
        let worker = match slot.as_ref() {
            Some(worker) => worker,
            None => slot.insert(spawn_worker()?),
        };
        // A send error hands the job back and means the worker is gone — the
        // scheduler thread outlived it. Start a fresh one and run it there.
        if let Err(std::sync::mpsc::SendError(job)) = worker.send(boxed) {
            let fresh = spawn_worker()?;
            fresh
                .send(job)
                .map_err(|_| "the guest execution thread would not accept work".to_string())?;
            *slot = Some(fresh);
        }
        Ok(())
    })?;

    match result_rx.recv() {
        Ok(Ok(value)) => Ok(value),
        Ok(Err(payload)) => Err(format!(
            "guest execution panicked: {}",
            panic_detail(&payload)
        )),
        // The worker vanished without answering — it cannot report why.
        Err(_) => Err("the guest execution thread stopped without returning".to_string()),
    }
}

fn panic_detail(payload: &(dyn std::any::Any + Send)) -> String {
    payload
        .downcast_ref::<&str>()
        .map(|s| s.to_string())
        .or_else(|| payload.downcast_ref::<String>().cloned())
        .unwrap_or_else(|| "unknown cause".to_string())
}

fn internal_error<'a>(env: Env<'a>, message: String) -> Term<'a> {
    make_tuple(
        env,
        &[
            atoms::error().encode(env),
            atoms::runtime_error().encode(env),
            message.encode(env),
        ],
    )
}

// ── NIFs ─────────────────────────────────────────────────────────────────────

#[rustler::nif(schedule = "DirtyCpu")]
fn start<'a>(
    env: Env<'a>,
    code: String,
    input_names: Vec<String>,
    external_fns: Vec<String>,
    inputs: Vec<(String, Term<'a>)>,
    limits: Term<'a>,
) -> NifResult<Term<'a>> {
    let rl = decode_limits(limits)?;

    // Terms are bound to this scheduler's environment, so decoding happens
    // here; only owned data crosses to the guest thread.
    let input_vals: MarshalResult<Vec<(String, Value)>> = inputs
        .into_iter()
        .map(|(k, t)| Ok((k, decode_value(t)?)))
        .collect();

    let input_vals = match input_vals {
        Ok(v) => v,
        Err(e) => return Ok(encode_error(env, &e)),
    };

    let outcome = on_guest_stack(move || {
        ZapcodeRun::new(code, input_names, external_fns, rl).and_then(|r| r.run(input_vals))
    });

    match outcome {
        Ok(Ok(result)) => Ok(encode_state(env, result.state, &result.stdout)
            .unwrap_or_else(|e| encode_error(env, &e))),
        Ok(Err(e)) => Ok(encode_error(env, &e)),
        Err(message) => Ok(internal_error(env, message)),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn resume<'a>(
    env: Env<'a>,
    snapshot: ResourceArc<SnapshotResource>,
    value: Term<'a>,
) -> NifResult<Term<'a>> {
    // Decode the (attacker-controlled) return value before consuming the
    // snapshot, so a malformed value leaves it intact for a retry.
    let return_value = match decode_value(value) {
        Ok(v) => v,
        Err(e) => return Ok(encode_error(env, &e)),
    };

    let snap = match snapshot.take() {
        Some(s) => s,
        None => {
            return Ok(make_tuple(
                env,
                &[
                    atoms::error().encode(env),
                    atoms::snapshot_consumed().encode(env),
                    "snapshot already consumed".encode(env),
                ],
            ))
        }
    };

    match on_guest_stack(move || snap.resume(return_value)) {
        // `resume` returns VmState only; stdout produced after resume is not
        // captured by zapcode-core v1.5.3 (a known fidelity gap vs Monty).
        Ok(Ok(state)) => Ok(encode_state(env, state, "").unwrap_or_else(|e| encode_error(env, &e))),
        Ok(Err(e)) => Ok(encode_error(env, &e)),
        Err(message) => Ok(internal_error(env, message)),
    }
}

// ── Snapshot serialization (durable suspend/resume across processes) ──────────

/// Serialize a suspended snapshot to a binary for storage or transport.
///
/// Non-destructive: unlike `ExMonty.dump_snapshot/1`, this does NOT consume the
/// snapshot — the same resource can still be resumed in-process afterward,
/// because `ZapcodeSnapshot::dump` borrows rather than moves.
#[rustler::nif(schedule = "DirtyCpu")]
fn dump_snapshot<'a>(env: Env<'a>, snapshot: ResourceArc<SnapshotResource>) -> NifResult<Term<'a>> {
    let dumped = snapshot.with(|s| s.dump());
    match dumped {
        Some(Ok(bytes)) => {
            let mut binary = OwnedBinary::new(bytes.len())
                .ok_or_else(|| rustler::Error::RaiseTerm(Box::new("failed to allocate binary")))?;
            binary.as_mut_slice().copy_from_slice(&bytes);
            Ok(binary.release(env).encode(env))
        }
        Some(Err(e)) => Ok(encode_error(env, &e)),
        None => Ok(make_tuple(
            env,
            &[
                atoms::error().encode(env),
                atoms::snapshot_consumed().encode(env),
                "snapshot already consumed".encode(env),
            ],
        )),
    }
}

/// Deserialize a snapshot from a binary previously produced by `dump_snapshot`.
///
/// > Trusted input only: the bytes are deserialized directly into native VM
/// > state. Only load binaries your application produced and stored in a trusted
/// > location — attacker-controlled bytes can crash the VM.
#[rustler::nif(schedule = "DirtyCpu")]
fn load_snapshot<'a>(env: Env<'a>, binary: Binary<'a>) -> NifResult<Term<'a>> {
    // Deserialization walks the value tree recursively, so it runs on the
    // guest thread too — corrupt bytes must fail, not abort the node.
    let bytes = binary.as_slice().to_vec();
    match on_guest_stack(move || ZapcodeSnapshot::load(&bytes)) {
        Ok(Ok(snap)) => Ok(ResourceArc::new(SnapshotResource::new(snap)).encode(env)),
        Ok(Err(e)) => Ok(encode_error(env, &e)),
        Err(message) => Ok(internal_error(env, message)),
    }
}

rustler::init!("Elixir.ExZapcode.Native");
