defmodule Xitdb.Cursor.AccessAnalyzerTest do
  use ExUnit.Case, async: true

  alias Xitdb.Cursor.AccessAnalyzer
  alias Xitdb.Cursor.AccessAnalyzer.BeamTracer

  defmodule CompiledClosures do
    def blind_write_fun, do: fn _ -> {nil, 42} end
    def read_current_fun, do: fn cur -> {cur, (cur || 0) + 1} end

    def traverse_get_and_update_fun(key) do
      fn cur -> Access.get_and_update(cur, key, fn _ -> {nil, 1} end) end
    end

    def traverse_pop_fun(key) do
      fn cur ->
        case cur do
          nil -> :pop
          h -> Access.pop(h, key)
        end
      end
    end

    def dynamic_bin_key_fun(suffix) do
      fn cur -> Access.get_and_update(cur, "k_" <> suffix, fn _ -> {nil, 1} end) end
    end

    def dynamic_bin_pop_fun(suffix) do
      fn cur ->
        case cur do
          nil -> :pop
          h -> Access.pop(h, "k_" <> suffix)
        end
      end
    end
  end

  defmodule CaptureContainer do
    @behaviour Access
    defstruct []
    @impl Access
    def fetch(_, _), do: :error
    @impl Access
    def get_and_update(_, _key, fun), do: throw({:captured_fun, fun})
    @impl Access
    def pop(_, _), do: {nil, %__MODULE__{}}
  end

  defp capture_access_fun(op) do
    container = %CaptureContainer{}

    try do
      op.(container)
      flunk("expected CaptureContainer to throw captured fun")
    catch
      {:captured_fun, fun} -> fun
    end
  end

  describe "BeamTracer" do
    test "stores bytecode only when Elixir.Access is referenced and ignores other events" do
      mod = :"Elixir.Xitdb.TestFakeTracerMod#{System.unique_integer([:positive])}"
      env = %Macro.Env{module: mod}

      assert :ok == BeamTracer.trace({:on_module, "no access ref here", :ok}, env)
      assert :persistent_term.get({AccessAnalyzer, :bytecode, mod}, nil) == nil

      bytecode = <<"header", "Elixir.Access", "tail">>
      assert :ok == BeamTracer.trace({:on_module, bytecode, :ok}, env)
      assert :persistent_term.get({AccessAnalyzer, :bytecode, mod}, nil) == bytecode
      :persistent_term.erase({AccessAnalyzer, :bytecode, mod})

      assert :ok == BeamTracer.trace(:other_event, env)
      assert :ok == AccessAnalyzer.register_beam_tracer()
    end

    test "on_load succeeds when :elixir_config ETS table is not yet started (embedded release boot)" do
      xitdb_ebin = Application.app_dir(:xitdb, "ebin")
      elixir_ebin = Application.app_dir(:elixir, "ebin")

      {output, status} =
        System.cmd(
          "erl",
          [
            "-noshell",
            "-pa",
            xitdb_ebin,
            "-pa",
            elixir_ebin,
            "-eval",
            "case code:ensure_loaded('Elixir.Xitdb.Cursor.AccessAnalyzer') of " <>
              "{module, 'Elixir.Xitdb.Cursor.AccessAnalyzer'} -> io:format(\"ok~n\"), halt(0); " <>
              "Other -> io:format(\"~p~n\", [Other]), halt(1) end."
          ],
          stderr_to_stdout: true
        )

      assert status == 0, "expected @on_load to succeed without :elixir started, got: #{output}"
      assert String.trim(output) == "ok"
    end
  end

  describe "classify/1 for Kernel dynamic Access closures" do
    test "classifies put_in, update_in, get_and_update_in, and pop_in closures" do
      put_fun = capture_access_fun(&put_in(&1, ["a"], 1))
      assert AccessAnalyzer.classify(put_fun) == :blind_write
      # Second call hits :persistent_term cache
      assert AccessAnalyzer.classify(put_fun) == :blind_write

      upd_fun = capture_access_fun(&update_in(&1, ["a"], fn v -> v end))
      assert AccessAnalyzer.classify(upd_fun) == :needs_current
      assert AccessAnalyzer.classify(upd_fun) == :needs_current

      trav_bin = capture_access_fun(&put_in(&1, ["a", "b"], 1))
      assert AccessAnalyzer.classify(trav_bin) == :traverse
      assert AccessAnalyzer.classify(trav_bin) == :traverse

      trav_atom = capture_access_fun(&put_in(&1, ["a", :b], 1))
      assert AccessAnalyzer.classify(trav_atom) == :traverse

      trav_int = capture_access_fun(&put_in(&1, ["a", 0], 1))
      assert AccessAnalyzer.classify(trav_int) == :traverse

      trav_fn = capture_access_fun(&put_in(&1, ["a", Access.all()], 1))
      assert AccessAnalyzer.classify(trav_fn) == :needs_current

      pop_trav_bin = capture_access_fun(&pop_in(&1, ["a", "b"]))
      assert AccessAnalyzer.classify(pop_trav_bin) == :traverse

      pop_trav_atom = capture_access_fun(&pop_in(&1, ["a", :b]))
      assert AccessAnalyzer.classify(pop_trav_atom) == :traverse

      pop_trav_int = capture_access_fun(&pop_in(&1, ["a", 0]))
      assert AccessAnalyzer.classify(pop_trav_int) == :traverse

      pop_trav_fn = capture_access_fun(&pop_in(&1, ["a", Access.all()]))
      assert AccessAnalyzer.classify(pop_trav_fn) == :needs_current
    end
  end

  describe "classify/1 for compiled BEAM closures" do
    test "classifies compiled blind write, read current, traverse, and external captures" do
      assert AccessAnalyzer.classify(CompiledClosures.blind_write_fun()) == :blind_write
      assert AccessAnalyzer.classify(CompiledClosures.blind_write_fun()) == :blind_write

      assert AccessAnalyzer.classify(CompiledClosures.read_current_fun()) == :needs_current

      assert AccessAnalyzer.classify(CompiledClosures.traverse_get_and_update_fun("k")) ==
               :traverse

      assert AccessAnalyzer.classify(CompiledClosures.traverse_pop_fun("k")) == :traverse
      assert AccessAnalyzer.classify(CompiledClosures.dynamic_bin_key_fun("1")) == :traverse
      assert AccessAnalyzer.classify(CompiledClosures.dynamic_bin_pop_fun("1")) == :traverse

      assert AccessAnalyzer.classify(&Function.identity/1) == :needs_current
      assert AccessAnalyzer.classify(&Function.identity/1) == :needs_current
    end
  end

  describe "classify/1 for erl_eval closures" do
    defp eval_fun(code) do
      {fun, _} = Code.eval_string(code)
      fun
    end

    test "classifies wildcard, unused var, used var, traverse, pop, and shadowed vars" do
      assert AccessAnalyzer.classify(eval_fun("fn _ -> {nil, 1} end")) == :blind_write
      assert AccessAnalyzer.classify(eval_fun("fn x -> {nil, 1} end")) == :blind_write
      assert AccessAnalyzer.classify(eval_fun("fn x -> {x, 1} end")) == :needs_current

      assert AccessAnalyzer.classify(
               eval_fun("fn x -> Access.get_and_update(x, \"k\", fn _ -> {nil, 1} end) end")
             ) == :traverse

      assert AccessAnalyzer.classify(
               eval_fun("fn x -> Access.get_and_update(x, x, fn _ -> {nil, 1} end) end")
             ) == :needs_current

      assert AccessAnalyzer.classify(
               eval_fun("fn x -> Access.get_and_update(x, \"k\", fn _ -> {x, 1} end) end")
             ) == :needs_current

      assert AccessAnalyzer.classify(
               eval_fun("fn x -> case x do nil -> :pop; h -> Access.pop(h, \"k\") end end")
             ) == :traverse

      assert AccessAnalyzer.classify(
               eval_fun("fn x -> case x do nil -> :pop; h -> Access.pop(h, h) end end")
             ) == :needs_current

      assert AccessAnalyzer.classify(
               eval_fun("fn x -> case x do nil -> :pop; h -> Access.pop(h, x) end end")
             ) == :needs_current

      # Multi-clause closure is conservative
      assert AccessAnalyzer.classify(eval_fun("fn nil -> {nil, 1}; x -> {x, 2} end")) ==
               :needs_current

      # Shadowed variable in inner clause does not count as using outer arg
      assert AccessAnalyzer.classify(eval_fun("fn x -> f = fn x -> x + 1 end; {nil, f.(1)} end")) ==
               :blind_write

      # Guard referencing outer arg inside inner case clause
      assert AccessAnalyzer.classify(
               eval_fun("fn x -> case 1 do y when y == x -> {nil, 1}; _ -> {nil, 2} end end")
             ) == :needs_current
    end

    test "classify_erl_eval_clauses/1 handles malformed/empty clause lists" do
      assert AccessAnalyzer.classify_erl_eval_clauses([]) == :needs_current
      assert AccessAnalyzer.classify_erl_eval_clauses([:not_a_clause]) == :needs_current
    end
  end

  describe "classify_fun_instrs/1 direct BEAM stream analysis" do
    defp wrap_entry(body) do
      [{:label, 1}, {:func_info, {:atom, :m}, {:atom, :f}, 1}, {:label, 2} | body]
    end

    test "recognizes intermediate Access.get_and_update/3 and rejects x0 usage" do
      valid =
        wrap_entry([
          {:line, 1},
          {:test_heap, 4, 2},
          {:move, {:atom, :k}, {:x, 1}},
          {:make_fun3, {:f, 9}, 0, 0, {:x, 2}, {:list, [{:x, 3}]}},
          {:bs_create_bin, {:f, 0}, 0, 2, 1, {:x, 1}, {:list, [{:atom, :utf8}, {:x, 3}]}},
          {:call_ext_only, 3, {:extfunc, Access, :get_and_update, 3}}
        ])

      assert AccessAnalyzer.classify_fun_instrs(valid) == :traverse

      reads_x0 =
        wrap_entry([
          {:move, {:x, 0}, {:x, 1}},
          {:call_ext_only, 3, {:extfunc, Access, :get_and_update, 3}}
        ])

      assert AccessAnalyzer.classify_fun_instrs(reads_x0) == :needs_current
    end

    test "recognizes intermediate Access.pop/2 and validates pop tail" do
      valid_pop =
        wrap_entry([
          {:line, 1},
          {:test, :is_eq_exact, {:f, 5}, [x: 0, atom: nil]},
          {:move, {:atom, :pop}, {:x, 0}},
          :return,
          {:label, 5},
          {:test_heap, 2, 1},
          {:move, {:atom, :k}, {:x, 1}},
          {:bs_create_bin, {:f, 0}, 0, 2, 1, {:x, 1}, {:list, [{:atom, :utf8}]}},
          {:call_ext_only, 2, {:extfunc, Access, :pop, 2}}
        ])

      assert AccessAnalyzer.classify_fun_instrs(valid_pop) == :traverse

      bad_pop_x0 =
        wrap_entry([
          {:test, :is_eq_exact, {:f, 5}, [x: 0, atom: nil]},
          {:move, {:atom, :pop}, {:x, 0}},
          :return,
          {:label, 5},
          {:move, {:x, 0}, {:x, 1}},
          {:call_ext_only, 2, {:extfunc, Access, :pop, 2}}
        ])

      assert AccessAnalyzer.classify_fun_instrs(bad_pop_x0) == :needs_current

      bad_pop_tail =
        wrap_entry([
          {:test, :is_eq_exact, {:f, 5}, [x: 0, atom: nil]},
          {:move, {:atom, :pop}, {:x, 0}},
          :return,
          {:label, 5},
          {:bs_create_bin, {:f, 0}, 0, 2, 1, {:x, 1}, {:list, [{:atom, :utf8}]}},
          :return
        ])

      assert AccessAnalyzer.classify_fun_instrs(bad_pop_tail) == :needs_current

      bad_pop_bs_x0 =
        wrap_entry([
          {:test, :is_eq_exact, {:f, 5}, [x: 0, atom: nil]},
          {:move, {:atom, :pop}, {:x, 0}},
          :return,
          {:label, 5},
          {:bs_create_bin, {:f, 0}, 0, 2, 1, {:x, 1}, {:list, [{:x, 0}]}},
          {:call_ext_only, 2, {:extfunc, Access, :pop, 2}}
        ])

      assert AccessAnalyzer.classify_fun_instrs(bad_pop_bs_x0) == :needs_current
    end

    test "tracks x0 kill and read across BEAM opcodes and control flow" do
      # Zero-live allocs kill x0 immediately
      for kill_op <- [{:allocate, 1, 0}, {:allocate_heap, 1, 2, 0}, {:test_heap, 2, 0}] do
        assert AccessAnalyzer.classify_fun_instrs(wrap_entry([kill_op, :return])) == :blind_write
      end

      # Non-zero live allocs continue checking
      assert AccessAnalyzer.classify_fun_instrs(
               wrap_entry([
                 {:allocate, 1, 1},
                 {:allocate_heap, 1, 2, 1},
                 {:test_heap, 2, 1},
                 {:init_yregs, {:list, [{:y, 0}]}},
                 {:line, 2},
                 {:move, {:atom, :ok}, {:x, 0}},
                 :return
               ])
             ) == :blind_write

      # Tuple/list/map/bif/fun3/bs_create_bin kill x0 when dst == {:x, 0}
      for op <- [
            {:put_tuple2, {:x, 0}, {:list, [{:atom, :a}]}},
            {:put_list, {:atom, :a}, {:atom, :b}, {:x, 0}},
            {:get_tuple_element, {:x, 1}, 0, {:x, 0}},
            {:get_hd, {:x, 1}, {:x, 0}},
            {:get_tl, {:x, 1}, {:x, 0}},
            {:bif, :self, :nofail, [], {:x, 0}},
            {:bif, :hd, {:f, 0}, [{:x, 1}], {:x, 0}},
            {:gc_bif, :+, {:f, 0}, 1, [{:x, 1}, {:integer, 1}], {:x, 0}},
            {:make_fun3, {:f, 9}, 0, 0, {:x, 0}, {:list, [{:x, 1}]}},
            {:bs_create_bin, {:f, 0}, 0, 1, 1, {:x, 0}, {:list, [{:x, 1}]}},
            {:put_map_assoc, {:f, 0}, {:x, 1}, {:x, 0}, 1, {:list, [{:atom, :k}, {:x, 2}]}},
            {:put_map_exact, {:f, 0}, {:x, 1}, {:x, 0}, 1, {:list, [{:atom, :k}, {:x, 2}]}},
            {:test, :is_eq, {:f, 0}, 1, [{:x, 1}, {:atom, :a}], {:x, 0}},
            {:get_map_elements, {:f, 0}, {:x, 1}, {:list, [{:atom, :k}, {:x, 0}]}}
          ] do
        assert AccessAnalyzer.classify_fun_instrs(wrap_entry([op, :return])) == :blind_write
      end

      # Reading {:x, 0} or {:tr, {:x, 0}, :any} before kill -> :needs_current
      for op <- [
            {:move, {:x, 0}, {:x, 1}},
            {:move, {:tr, {:x, 0}, :any}, {:x, 1}},
            {:put_tuple2, {:x, 0}, {:list, [{:x, 0}]}},
            {:put_list, {:x, 0}, {:atom, :b}, {:x, 0}},
            {:put_list, {:atom, :a}, {:x, 0}, {:x, 0}},
            {:bif, :hd, {:f, 0}, [{:x, 0}], {:x, 0}},
            {:get_map_elements, {:f, 0}, {:x, 0}, {:list, [{:atom, :k}, {:x, 1}]}},
            {:get_map_elements, {:f, 0}, {:x, 1}, {:list, [{:x, 0}, {:x, 2}]}},
            {:get_map_elements, {:f, 0}, {:x, 1}, {:list, [:malformed]}},
            {:test, :is_atom, {:f, 0}, [{:x, 0}]},
            {:select_val, {:x, 0}, {:f, 0}, {:list, []}},
            {:select_tuple_arity, {:x, 0}, {:f, 0}, {:list, []}},
            {:unknown_opcode, 123}
          ] do
        assert AccessAnalyzer.classify_fun_instrs(wrap_entry([op, {:move, {:atom, :a}, {:x, 0}}])) ==
                 :needs_current
      end

      # Failable op whose fail label reads x0 -> :needs_current
      assert AccessAnalyzer.classify_fun_instrs(
               wrap_entry([
                 {:bif, :hd, {:f, 30}, [{:x, 1}], {:x, 0}},
                 :return,
                 {:label, 30},
                 {:move, {:x, 0}, {:x, 1}},
                 :return
               ])
             ) == :needs_current

      # Zero-arity calls kill x0; arity > 0 calls read x0
      for op <- [
            {:call, 0, {:f, 10}},
            {:call_only, 0, {:f, 10}},
            {:call_last, 0, {:f, 10}, 0},
            {:call_ext, 0, {:extfunc, :m, :f, 0}},
            {:call_ext_only, 0, {:extfunc, :m, :f, 0}},
            {:call_ext_last, 0, {:extfunc, :m, :f, 0}, 0}
          ] do
        assert AccessAnalyzer.classify_fun_instrs(wrap_entry([op])) == :blind_write
      end

      for op <- [
            {:call, 1, {:f, 10}},
            {:call_only, 1, {:f, 10}},
            {:call_last, 1, {:f, 10}, 0},
            {:call_ext, 1, {:extfunc, :m, :f, 1}},
            {:call_ext_only, 1, {:extfunc, :m, :f, 1}},
            {:call_ext_last, 1, {:extfunc, :m, :f, 1}, 0}
          ] do
        assert AccessAnalyzer.classify_fun_instrs(wrap_entry([op])) == :needs_current
      end

      # Jumps, labels, select_val/select_tuple_arity, cycles, and missing labels
      assert AccessAnalyzer.classify_fun_instrs(
               wrap_entry([
                 {:test, :is_atom, {:f, 10}, [{:x, 1}]},
                 {:move, {:atom, :a}, {:x, 0}},
                 :return,
                 {:label, 10},
                 {:move, {:atom, :b}, {:x, 0}},
                 :return
               ])
             ) == :blind_write

      assert AccessAnalyzer.classify_fun_instrs(
               wrap_entry([
                 {:select_val, {:x, 1}, {:f, 10}, {:list, [{:atom, :a}, {:f, 11}]}},
                 {:label, 10},
                 {:move, {:atom, :x}, {:x, 0}},
                 :return,
                 {:label, 11},
                 {:jump, {:f, 10}}
               ])
             ) == :blind_write

      # Cycle between labels terminates without hanging
      assert AccessAnalyzer.classify_fun_instrs(
               wrap_entry([
                 {:label, 20},
                 {:jump, {:f, 20}}
               ])
             ) == :blind_write

      # Missing label is conservative (:needs_current)
      assert AccessAnalyzer.classify_fun_instrs(wrap_entry([{:jump, {:f, 999}}])) ==
               :needs_current

      # Malformed select pairs are conservative (:needs_current)
      assert AccessAnalyzer.classify_fun_instrs(
               wrap_entry([{:select_val, {:x, 1}, {:f, 0}, {:list, [:bad]}}])
             ) == :needs_current

      # Empty stream after func_info -> :blind_write
      assert AccessAnalyzer.classify_fun_instrs(wrap_entry([])) == :blind_write
    end
  end
end
