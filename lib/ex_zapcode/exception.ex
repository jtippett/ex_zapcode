defmodule ExZapcode.Exception do
  @moduledoc """
  Represents an error raised while compiling or executing TypeScript.

  ## Fields

    * `:type` — the error class as an atom, one of:
      `:parse_error`, `:compile_error`, `:runtime_error`, `:type_error`,
      `:reference_error`, `:unknown_external_function`, `:memory_limit`,
      `:timeout`, `:stack_overflow`, `:allocation_limit`, `:nesting_limit`,
      `:source_too_large`, `:snapshot_error`, `:sandbox_violation`

      The resource classes are worth telling apart when deciding whether to
      retry or to hand the error back to whatever wrote the code:

        * `:timeout` — wall-clock limit reached
        * `:memory_limit` — live memory exceeded `:max_memory`
        * `:allocation_limit` — too many allocations, or a single value too big
        * `:stack_overflow` — calls nested too deeply
        * `:nesting_limit` — *data or source* nested too deeply (see
          `ExZapcode` for the caps); distinct from `:stack_overflow`, which is
          about call depth
        * `:source_too_large` — the submitted source exceeded 1 MiB
    * `:message` — the human-readable message string, or `nil`
    * `:traceback` — reserved for source-location frames; currently always `[]`
      (zapcode-core exposes an execution trace but line-level mapping is not
      yet surfaced through the NIF)
  """

  @type t :: %__MODULE__{
          type: atom(),
          message: String.t() | nil,
          traceback: list()
        }

  defstruct [:type, :message, traceback: []]
end
