defmodule ExZapcode.ReceiversTest do
  @moduledoc """
  A method call has to remember where its receiver lives, so that mutations to
  `this` (and in-place array methods) can be written back — arrays and objects
  are value-typed inside the VM. That bookkeeping used to record only the last
  variable loaded, which made it wrong for any receiver reached through more
  than one step, and it was dropped entirely across a suspension.

  Both failures were silent: the wrong answer came back as `{:ok, ...}`.
  """
  use ExUnit.Case, async: true

  describe "receivers reached through more than one step" do
    test "calling through two levels leaves the base variable intact" do
      code = """
      const o = {"a": {"r": (n) => n + 1}};
      const x = o.a.r(1);
      JSON.stringify([x, Object.keys(o)])
      """

      assert {:ok, ~S([2,["a"]]), ""} = ExZapcode.eval(code)
    end

    test "a namespaced call surface survives repeated use" do
      # The shape the API bridge generates. This used to work exactly once per
      # run: the first call replaced `apis` with the namespace it called into,
      # so the second failed with "cannot read properties of undefined".
      code = """
      const apis = {"pet": {"request": (p) => "pet " + p},
                    "store": {"request": (p) => "store " + p}};
      const a = apis.pet.request("/pets");
      const b = apis.pet.request("/pets/1");
      const c = apis.store.request("/orders");
      JSON.stringify([a, b, c, Object.keys(apis)])
      """

      assert {:ok, out, ""} = ExZapcode.eval(code)
      assert out == ~S(["pet /pets","pet /pets/1","store /orders",["pet","store"]])
    end

    test "in-place mutation through a property lands in the property" do
      code = ~S"""
      const o = {"a": []}; o.a.push(1); o.a.push(2); JSON.stringify(o)
      """

      assert {:ok, ~S({"a":[1,2]}), ""} = ExZapcode.eval(code)
    end

    test "in-place mutation through a computed index lands in the element" do
      code = ~S"""
      const xs = [[], []]; let i = 1; xs[i].push("here"); JSON.stringify(xs)
      """

      assert {:ok, ~S([[],["here"]]), ""} = ExZapcode.eval(code)
    end

    test "mutating `this` two levels down lands in the nested object" do
      code = """
      const o = {"c": {"n": 0, "bump": function() { this.n = this.n + 1; return this.n; }}};
      const a = o.c.bump();
      const b = o.c.bump();
      JSON.stringify([a, b, o.c.n])
      """

      assert {:ok, "[1,2,2]", ""} = ExZapcode.eval(code)
    end

    test "a builtin method does not disturb its base" do
      code = """
      const spec = {"info": {"title": "PetStore"}};
      JSON.stringify([spec.info.title.toLowerCase(), Object.keys(spec)])
      """

      assert {:ok, ~S(["petstore",["info"]]), ""} = ExZapcode.eval(code)
    end
  end

  describe "receivers across a suspension" do
    test "awaiting inside a builtin call suspends and resumes" do
      # The method value sits on the operand stack while the argument suspends.
      # Capturing it used to fail outright: "capture failed".
      code = "const v = Math.max(await rpc(1), 2); v"

      assert {:function_call, "rpc", [1], snap, _} =
               ExZapcode.start(code, functions: ["rpc"])

      assert {:complete, 7.0, _} = ExZapcode.resume(snap, 7)
    end

    test "a pending receiver survives a suspension" do
      code = "const xs = [1,2]; const v = xs.concat(await rpc(1)); JSON.stringify(v)"

      assert {:function_call, "rpc", [1], snap, _} =
               ExZapcode.start(code, functions: ["rpc"])

      assert {:complete, "[1,2,9]", _} = ExZapcode.resume(snap, 9)
    end

    test "a mutating method resumes against the right receiver" do
      code = ~S"""
      const xs = [1]; xs.push(await rpc(1)); JSON.stringify(xs)
      """

      assert {:function_call, "rpc", [1], snap, _} =
               ExZapcode.start(code, functions: ["rpc"])

      assert {:complete, "[1,5]", _} = ExZapcode.resume(snap, 5)
    end

    test "Promise.all over external calls resolves them serially" do
      # Not concurrent — one suspension per element — but it runs at all, and
      # the results land in order. It used to be unsnapshottable.
      code = "const [x, y] = await Promise.all([rpc(1), rpc(2)]); JSON.stringify([x, y])"

      assert {:function_call, "rpc", [1], s1, _} = ExZapcode.start(code, functions: ["rpc"])
      assert {:function_call, "rpc", [2], s2, _} = ExZapcode.resume(s1, 11)
      assert {:complete, "[11,22]", _} = ExZapcode.resume(s2, 22)
    end

    test "a suspended builtin call round-trips through a binary" do
      code = "const xs = [1,2]; const v = xs.concat(await rpc(1)); JSON.stringify(v)"

      {:function_call, "rpc", [1], snap, _} = ExZapcode.start(code, functions: ["rpc"])
      assert {:ok, bytes} = ExZapcode.dump_snapshot(snap)
      assert {:ok, restored} = ExZapcode.load_snapshot(bytes)
      assert {:complete, "[1,2,9]", _} = ExZapcode.resume(restored, 9)
    end
  end
end
