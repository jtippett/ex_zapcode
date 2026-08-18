defmodule ExZapcode.HardeningTest do
  @moduledoc """
  Regression tests for guest code that used to abort the whole BEAM node.

  Each snippet below returned SIGBUS before the fix — a native stack overflow
  on a dirty-CPU scheduler thread is an uncatchable signal, so it killed every
  process on the node, not just the caller. The assertions that matter are
  therefore as much "this test ran at all" as the error tag itself: if a guard
  regresses, the suite dies rather than fails.
  """

  use ExUnit.Case, async: true

  alias ExZapcode.Exception
  alias ExZapcode.Sandbox

  # Every case must finish well inside this; an unbounded one would not finish.
  @moduletag timeout: 60_000

  defp deep_source(open, close, n),
    do: String.duplicate(open, n) <> "1" <> String.duplicate(close, n)

  describe "value nesting (P0.1)" do
    test "building a deeply nested array is refused, not fatal" do
      assert {:error, %Exception{type: :nesting_limit}} =
               Sandbox.run("let a = []; let i = 0; while (i < 50000) { a = [a]; i = i + 1; } a")
    end

    test "building a deeply nested object is refused, not fatal" do
      assert {:error, %Exception{type: :nesting_limit}} =
               Sandbox.run(
                 "let o = {}; let i = 0; while (i < 50000) { o = {n: o}; i = i + 1; } o"
               )
    end

    test "JSON.stringify can never reach a deep value" do
      assert {:error, %Exception{type: :nesting_limit}} =
               Sandbox.run(
                 "let a = []; let i = 0; while (i < 50000) { a = [a]; i = i + 1; } JSON.stringify(a)"
               )
    end

    test "nesting a host input deeply is refused rather than crashing the encoder" do
      deep = Enum.reduce(1..2000, 1, fn _, acc -> [acc] end)
      assert {:error, %Exception{}} = Sandbox.run("x", inputs: %{"x" => deep})
    end

    test "ordinary nesting still round-trips" do
      assert {:ok, %{"a" => %{"b" => [1, %{"c" => 2}]}}, ""} =
               Sandbox.run(~s|({a: {b: [1, {c: 2}]}})|)
    end
  end

  describe "source nesting (P0.2)" do
    test "deeply nested parentheses are refused before parsing" do
      assert {:error, %Exception{type: :nesting_limit}} =
               Sandbox.run(deep_source("(", ")", 100_000))
    end

    test "deeply nested brackets are refused before parsing" do
      assert {:error, %Exception{type: :nesting_limit}} =
               Sandbox.run(deep_source("[", "]", 50_000))
    end

    test "deeply nested blocks are refused before parsing" do
      assert {:error, %Exception{type: :nesting_limit}} =
               Sandbox.run(deep_source("if(1){", "}", 50_000))
    end

    test "long prefix-operator runs are refused before parsing" do
      assert {:error, %Exception{type: :nesting_limit}} =
               Sandbox.run(String.duplicate("!", 100_000) <> "1")
    end

    test "long binary chains are refused during lowering" do
      # oxc parses these iteratively; zapcode's lowerer is what recurses.
      assert {:error, %Exception{type: :nesting_limit}} =
               Sandbox.run("1" <> String.duplicate("+1", 50_000))
    end

    test "long member chains are refused during lowering" do
      assert {:error, %Exception{type: :nesting_limit}} =
               Sandbox.run("let o = {a: 1}; o" <> String.duplicate(".a", 50_000))
    end

    test "oversized source is refused" do
      assert {:error, %Exception{type: :source_too_large}} =
               Sandbox.run(String.duplicate("let x = 1; ", 200_000))
    end

    test "brackets inside strings and comments are not counted" do
      deep = String.duplicate("(", 500)
      code = "// #{deep}\n/* #{deep} */\nconst s = \"#{deep}\"; s.length"
      assert {:ok, 500, ""} = Sandbox.run(code)
    end
  end

  describe "source nesting — guard false negatives (2026-08 review)" do
    test "brackets inside template interpolations count" do
      # The first guard scanned `${…}` contents as inert template data; the
      # same paren bomb it rejects bare passed inside an interpolation.
      src = "`${" <> String.duplicate("(", 2000) <> "1" <> String.duplicate(")", 2000) <> "}`"
      assert {:error, %Exception{type: :nesting_limit}} = Sandbox.run(src)
    end

    test "a ternary before a float literal is not optional chaining" do
      # `1?.5:1` is `1 ? .5 : 1` per spec; the guard skipped `?.` wholesale.
      assert {:error, %Exception{type: :nesting_limit}} =
               Sandbox.run("1" <> String.duplicate("?.5:1", 20_000))
    end

    test "prefix keyword runs are refused" do
      for kw <- ["void ", "typeof ", "delete "] do
        assert {:error, %Exception{type: :nesting_limit}} =
                 Sandbox.run(String.duplicate(kw, 20_000) <> "1")
      end

      assert {:error, %Exception{type: :nesting_limit}} =
               Sandbox.run(String.duplicate("new ", 20_000) <> "Object")
    end

    test "label runs are refused" do
      src = Enum.map_join(0..20_000, "", fn i -> "l#{i}:" end) <> "1;"
      assert {:error, %Exception{type: :nesting_limit}} = Sandbox.run(src)
    end

    test "deeply nested type arguments are refused — this one killed the node" do
      # ~700 KB of `Array<` overflowed the 32 MB worker stack mid-parse
      # (SIGBUS, whole node). Types recurse in the parser and are erased by
      # the lowerer, so the lexical guard is the only line of defence.
      src =
        "let x: " <>
          String.duplicate("Array<", 100_000) <>
          "number" <> String.duplicate(">", 100_000) <> " = 1; x"

      assert {:error, %Exception{type: :nesting_limit}} = Sandbox.run(src)
      assert {:ok, 3, ""} = Sandbox.run("1 + 2")
    end

    test "right-leaning expression chains are refused" do
      assert {:error, %Exception{type: :nesting_limit}} =
               Sandbox.run("let f = " <> String.duplicate("x=>", 2_000) <> "1; f(0)")

      assert {:error, %Exception{type: :nesting_limit}} =
               Sandbox.run("2" <> String.duplicate("**2", 20_000))
    end

    test "guard false positives stay runnable" do
      assert {:ok, 0.5, ""} = Sandbox.run("1 ? .5 : 2")
      assert {:ok, 1, ""} = Sandbox.run("let x: Array<Array<number>> = [1]; x.length")
      assert {:ok, 6, ""} = Sandbox.run("let f = x => y => z => x + y + z; f(1)(2)(3)")
      assert {:ok, 4, ""} = Sandbox.run("let s = `${'(((('}`; s.length")
    end
  end

  describe "nested generator next() (2026-08 review)" do
    test "generator next() recursion shares the native-call budget" do
      # generator_next drove a nested dispatch loop with no native budget;
      # this aborted a 1 MB stack at n=200 while max_stack_depth never engaged.
      assert {:error, %Exception{type: :stack_overflow}} =
               Sandbox.run(
                 "function* g(n){ if(n<=0){ yield 0; } else { yield g(n-1).next().value; } } g(500).next().value"
               )
    end

    test "generator nesting within budget still works" do
      assert {:ok, 10, ""} =
               Sandbox.run(
                 "function* g(n){ if(n<=0){ yield 0; } else { yield g(n-1).next().value + 1; } } g(10).next().value"
               )
    end
  end

  describe "nested array callbacks (P0.3)" do
    test "recursion through a reduce callback is bounded" do
      assert {:error, %Exception{type: :stack_overflow}} =
               Sandbox.run(
                 "function f(n){ if(n<=0) return 0; return [n-1].reduce((a,x)=>f(x),0);} f(100000)"
               )
    end

    test "recursion through a map callback is bounded" do
      assert {:error, %Exception{type: :stack_overflow}} =
               Sandbox.run(
                 "function f(n){ if(n<=0) return 0; return [n-1].map(x=>f(x))[0];} f(100000)"
               )
    end

    test "callbacks nested to a realistic depth still run" do
      code =
        "[[1,2],[3,4]].map(r => r.map(x => [x].reduce((a,b)=>a+b,0))).map(r => r[0]+r[1]).reduce((a,b)=>a+b,0)"

      assert {:ok, 10, ""} = Sandbox.run(code)
    end
  end

  describe "memory limit (P1)" do
    test "template-literal doubling hits the cap instead of exhausting the host" do
      # Reached 10.5 GB resident before the fix, against a 64 MB limit.
      assert {:error, %Exception{type: type}} =
               Sandbox.run("let s='x'; let i=0; while(i<40){ s = `${s}${s}`; i=i+1; } s.length")

      assert type in [:memory_limit, :allocation_limit]
    end

    test "array spread doubling hits the cap" do
      assert {:error, %Exception{type: type}} =
               Sandbox.run("let a=[0]; let i=0; while(i<40){ a=[...a,...a]; i=i+1; } a.length")

      assert type in [:memory_limit, :allocation_limit]
    end

    test "a caller-supplied memory limit is enforced" do
      assert {:error, %Exception{type: type}} =
               Sandbox.run(
                 "let a=[]; let i=0; while(i<200000){ a.push(i); i=i+1; } a.length",
                 limits: %{max_memory: 2 * 1024 * 1024}
               )

      assert type in [:memory_limit, :allocation_limit]
    end

    test "allocating and discarding repeatedly does not trip the cap" do
      # The cap is on live memory: a high-water counter would fail this at
      # 100 MB charged even though only 50 KB is ever reachable at once.
      assert {:ok, 100_000_000, ""} =
               Sandbox.run(
                 "let n=0; let i=0; while(i<2000){ const s = 'y'.repeat(50000); n = n + s.length; i=i+1; } n"
               )
    end

    test "console output counts towards live memory (2026-08 review)" do
      # stdout was never charged and was not an audit root: this grew to
      # 3.6 GiB against the 64 MB cap and died by *timeout*. It must now die
      # by the memory cap.
      assert {:error, %Exception{type: :memory_limit}} =
               Sandbox.run(
                 "let i=0; while(i<100000){ console.log(\"x\".repeat(1000000)); i=i+1; } i"
               )
    end

    test "replaceAll is sized before it is built (2026-08 review)" do
      # 9 MB of "x" with a 100-byte replacement was ~900 MB built natively
      # before the first check used to run.
      assert {:error, %Exception{type: type}} =
               Sandbox.run(
                 "let s = \"x\".repeat(9000000); s = s.replaceAll(\"x\", \"" <>
                   String.duplicate("y", 100) <> "\"); s.length"
               )

      assert type in [:memory_limit, :allocation_limit]
    end

    test "split of a huge string is sized before it is built (2026-08 review)" do
      # Empty separator: ~9 M one-char strings (~2 GB of Values) built natively.
      assert {:error, %Exception{type: :memory_limit}} =
               Sandbox.run("let s = \"x\".repeat(9000000); s = s.split(\"\"); s.length")
    end

    test "string builtins within budget still work" do
      assert {:ok, "bbbbbbbbb", ""} = Sandbox.run(~s|"aaa".replaceAll("a", "bbb")|)
      assert {:ok, 3, ""} = Sandbox.run(~s|"a,b,c".split(",").length|)
      assert {:ok, "abcdef", ""} = Sandbox.run(~s|"ab".concat("cd", "ef")|)
      assert {:ok, "1-2-3", ""} = Sandbox.run(~s|[1,2,3].join("-")|)
    end
  end

  describe "containment" do
    test "the node survives, and sessions keep working, after every hostile case" do
      hostile = [
        "let a=[]; let i=0; while(i<50000){ a=[a]; i=i+1; } a",
        String.duplicate("(", 50_000) <> "1" <> String.duplicate(")", 50_000),
        "function f(n){ if(n<=0) return 0; return [n-1].reduce((a,x)=>f(x),0);} f(100000)",
        "let s='x'; let i=0; while(i<40){ s = `${s}${s}`; i=i+1; } s.length"
      ]

      for code <- hostile do
        assert {:error, %Exception{}} = Sandbox.run(code)
        # The worker that ran it must still serve the next caller.
        assert {:ok, 3, ""} = Sandbox.run("1 + 2")
      end
    end

    test "hostile runs on many schedulers at once leave the node healthy" do
      hostile = "let a=[]; let i=0; while(i<50000){ a=[a]; i=i+1; } a"

      results =
        1..40
        |> Task.async_stream(fn _ -> Sandbox.run(hostile) end,
          max_concurrency: 20,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, r} -> r end)

      assert Enum.all?(results, &match?({:error, %Exception{}}, &1))
      assert {:ok, 3, ""} = Sandbox.run("1 + 2")
    end

    test "a suspended run still resumes after a hostile run on the same node" do
      assert {:function_call, "tool", [1], snap, _} =
               ExZapcode.start("await tool(1)", functions: ["tool"])

      assert {:error, %Exception{}} =
               Sandbox.run("let a=[]; let i=0; while(i<50000){ a=[a]; i=i+1; } a")

      assert {:complete, 42, _} = ExZapcode.resume(snap, 42)
    end
  end

  describe "snapshot loading" do
    test "corrupt snapshot bytes are an error, not a crash" do
      for bytes <- [<<>>, <<0>>, :crypto.strong_rand_bytes(64), String.duplicate("\xff", 1024)] do
        assert {:error, %Exception{}} = ExZapcode.load_snapshot(bytes)
      end

      assert {:ok, 3, ""} = Sandbox.run("1 + 2")
    end

    test "a truncated real snapshot is an error, not a crash" do
      assert {:function_call, "tool", _, snap, _} =
               ExZapcode.start("await tool(1)", functions: ["tool"])

      assert {:ok, bytes} = ExZapcode.dump_snapshot(snap)
      truncated = binary_part(bytes, 0, div(byte_size(bytes), 2))

      assert {:error, %Exception{}} = ExZapcode.load_snapshot(truncated)
      assert {:ok, 3, ""} = Sandbox.run("1 + 2")
    end
  end
end
