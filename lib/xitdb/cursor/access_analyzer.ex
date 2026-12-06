defmodule Xitdb.Cursor.AccessAnalyzer do
  @moduledoc false

  @on_load :register_beam_tracer

  defmodule BeamTracer do
    @moduledoc false
    def trace({:on_module, bytecode, _}, %Macro.Env{module: mod}) when is_binary(bytecode) do
      if :binary.match(bytecode, "Elixir.Access") != :nomatch do
        :persistent_term.put({Xitdb.Cursor.AccessAnalyzer, :bytecode, mod}, bytecode)
      end

      :ok
    end

    def trace(_event, _env), do: :ok

    def register do
      if :ets.whereis(:elixir_config) != :undefined do
        :global.trans({__MODULE__, :register_tracer}, fn ->
          tracers = Code.get_compiler_option(:tracers)

          if __MODULE__ not in tracers do
            Code.put_compiler_option(:tracers, [__MODULE__ | tracers])
          end

          :ok
        end)
      else
        :ok
      end
    end
  end

  BeamTracer.register()

  @type classification :: :blind_write | :traverse | :needs_current

  @spec register_beam_tracer() :: :ok
  def register_beam_tracer, do: BeamTracer.register()

  @spec classify(fun()) :: classification()
  def classify(fun) when is_function(fun, 1) do
    {:module, mod} = :erlang.fun_info(fun, :module)

    if mod == :erl_eval do
      classify_erl_eval_access_fun(fun)
    else
      {:name, name} = :erlang.fun_info(fun, :name)

      case :persistent_term.get({__MODULE__, :fun_class, mod, name}, nil) do
        nil -> classify_and_cache_access_fun(mod, name, fun)
        :kernel_next_key -> classify_kernel_next_key_fun(fun)
        class -> class
      end
    end
  end

  @spec disassemble_fun_map(binary()) :: %{atom() => classification()}
  def disassemble_fun_map(bin) when is_binary(bin) do
    {:beam_file, _, _, _, _, funcs} = :beam_disasm.file(bin)

    for {:function, fname, _arity, _entry, instrs} <- funcs,
        String.starts_with?(Atom.to_string(fname), "-"),
        into: %{} do
      {fname, classify_fun_instrs(instrs)}
    end
  end

  @spec classify_fun_instrs(list()) :: classification()
  def classify_fun_instrs(instrs) when is_list(instrs) do
    after_entry =
      instrs
      |> Enum.drop_while(&(not match?({:func_info, _, _, _}, &1)))
      |> Enum.drop(1)

    cond do
      intermediate_get_and_update?(after_entry) -> :traverse
      intermediate_pop?(after_entry) -> :traverse
      not x0_read_before_kill?(after_entry) -> :blind_write
      true -> :needs_current
    end
  end

  @spec classify_erl_eval_clauses(list()) :: classification()
  def classify_erl_eval_clauses([{:clause, _, [{:var, _, :_}], [], _body}]), do: :blind_write

  def classify_erl_eval_clauses([
        {:clause, _, [{:var, _, arg_var}], [],
         [
           {:call, _, {:remote, _, {:atom, _, Access}, {:atom, _, :get_and_update}},
            [{:var, _, arg_var}, key_ast, inner_fun]}
         ]}
      ])
      when is_atom(arg_var) do
    if erl_eval_uses_var?(key_ast, arg_var) or erl_eval_uses_var?(inner_fun, arg_var) do
      :needs_current
    else
      :traverse
    end
  end

  def classify_erl_eval_clauses([
        {:clause, _, [{:var, _, arg_var}], [],
         [
           {:case, _, {:var, _, arg_var},
            [
              {:clause, _, [{:atom, _, nil}], [], [{:atom, _, :pop}]},
              {:clause, _, [{:var, _, h_var}], [],
               [
                 {:call, _, {:remote, _, {:atom, _, Access}, {:atom, _, :pop}},
                  [{:var, _, h_var}, key_ast]}
               ]}
            ]}
         ]}
      ])
      when is_atom(arg_var) and is_atom(h_var) do
    if erl_eval_uses_var?(key_ast, arg_var) or erl_eval_uses_var?(key_ast, h_var) do
      :needs_current
    else
      :traverse
    end
  end

  def classify_erl_eval_clauses([{:clause, _, [{:var, _, arg_var}], [], body}])
      when is_atom(arg_var) do
    if erl_eval_uses_var?(body, arg_var), do: :needs_current, else: :blind_write
  end

  def classify_erl_eval_clauses(_clauses), do: :needs_current

  defp classify_and_cache_access_fun(Kernel, name, fun) do
    name_str = Atom.to_string(name)

    class =
      cond do
        String.starts_with?(name_str, "-put_in/3-") -> :blind_write
        String.starts_with?(name_str, "-get_and_update_in/3-") -> :kernel_next_key
        String.starts_with?(name_str, "-pop_in_data/") -> :kernel_next_key
        true -> :needs_current
      end

    :persistent_term.put({__MODULE__, :fun_class, Kernel, name}, class)

    if class == :kernel_next_key do
      classify_kernel_next_key_fun(fun)
    else
      class
    end
  end

  defp classify_and_cache_access_fun(mod, name, fun) do
    if :erlang.fun_info(fun, :type) == {:type, :local} and
         String.starts_with?(Atom.to_string(name), "-") do
      fun_map = build_fun_map(mod)

      Enum.each(fun_map, fn {fname, fclass} ->
        :persistent_term.put({__MODULE__, :fun_class, mod, fname}, fclass)
      end)

      case Map.fetch(fun_map, name) do
        {:ok, class} ->
          class

        :error ->
          :persistent_term.put({__MODULE__, :fun_class, mod, name}, :needs_current)
          :needs_current
      end
    else
      :persistent_term.put({__MODULE__, :fun_class, mod, name}, :needs_current)
      :needs_current
    end
  end

  defp classify_kernel_next_key_fun(fun) do
    case :erlang.fun_info(fun, :env) do
      {:env, [_inner, [next_k | _]]}
      when is_binary(next_k) or is_atom(next_k) or is_integer(next_k) ->
        :traverse

      {:env, [[next_k | _]]}
      when is_binary(next_k) or is_atom(next_k) or is_integer(next_k) ->
        :traverse

      _ ->
        :needs_current
    end
  end

  defp classify_erl_eval_access_fun(fun) do
    with {:env, [env_tuple]} when is_tuple(env_tuple) and tuple_size(env_tuple) >= 1 <-
           :erlang.fun_info(fun, :env),
         clauses when is_list(clauses) <- elem(env_tuple, tuple_size(env_tuple) - 1) do
      classify_erl_eval_clauses(clauses)
    else
      _ -> :needs_current
    end
  end

  defp erl_eval_uses_var?({:var, _line, name}, target), do: name == target

  defp erl_eval_uses_var?({:clause, _line, head_patterns, guards, body}, target) do
    if erl_eval_uses_var?(head_patterns, target) do
      false
    else
      erl_eval_uses_var?(guards, target) or erl_eval_uses_var?(body, target)
    end
  end

  defp erl_eval_uses_var?(tuple, target) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.any?(&erl_eval_uses_var?(&1, target))
  end

  defp erl_eval_uses_var?(list, target) when is_list(list) do
    Enum.any?(list, &erl_eval_uses_var?(&1, target))
  end

  defp erl_eval_uses_var?(_other, _target), do: false

  defp build_fun_map(mod) do
    case :persistent_term.get({__MODULE__, :fun_map, mod}, nil) do
      %{} = cached ->
        cached

      nil ->
        bin =
          case :persistent_term.get({__MODULE__, :bytecode, mod}, nil) do
            b when is_binary(b) ->
              :persistent_term.erase({__MODULE__, :bytecode, mod})
              b

            nil ->
              case :code.get_object_code(mod) do
                {^mod, b, _} when is_binary(b) -> b
                _ -> nil
              end
          end

        if is_binary(bin) do
          fun_map = disassemble_fun_map(bin)
          :persistent_term.put({__MODULE__, :fun_map, mod}, fun_map)
          fun_map
        else
          %{}
        end
    end
  end

  defp intermediate_get_and_update?(instrs) do
    Enum.any?(instrs, &match?({:call_ext_only, 3, {:extfunc, Access, :get_and_update, 3}}, &1)) and
      Enum.all?(instrs, fn
        {:label, _} -> true
        {:line, _} -> true
        {:test_heap, _, _} -> true
        {:make_fun3, _, _, _, {:x, 2}, {:list, env}} -> not uses_x0?(env)
        {:move, src, dst} when dst in [{:x, 1}, {:x, 2}] -> not uses_x0?(src)
        {:bs_create_bin, {:f, 0}, _, _, _, {:x, 1}, {:list, segs}} -> not uses_x0?(segs)
        {:call_ext_only, 3, {:extfunc, Access, :get_and_update, 3}} -> true
        _ -> false
      end)
  end

  defp intermediate_pop?(instrs) do
    no_lines =
      instrs
      |> Enum.reject(&match?({:line, _}, &1))
      |> Enum.drop_while(&match?({:label, _}, &1))

    case no_lines do
      [
        {:test, :is_eq_exact, {:f, fail_lbl}, [x: 0, atom: nil]},
        {:move, {:atom, :pop}, {:x, 0}},
        :return,
        {:label, fail_lbl} | tail
      ] ->
        valid_pop_tail?(tail)

      _ ->
        false
    end
  end

  defp valid_pop_tail?([{:call_ext_only, 2, {:extfunc, Access, :pop, 2}}]), do: true

  defp valid_pop_tail?([{:label, _} | rest]), do: valid_pop_tail?(rest)
  defp valid_pop_tail?([{:test_heap, _, _} | rest]), do: valid_pop_tail?(rest)

  defp valid_pop_tail?([{:move, src, {:x, 1}} | rest]) do
    not uses_x0?(src) and valid_pop_tail?(rest)
  end

  defp valid_pop_tail?([{:bs_create_bin, {:f, 0}, _, _, _, {:x, 1}, {:list, segs}} | rest]) do
    not uses_x0?(segs) and valid_pop_tail?(rest)
  end

  defp valid_pop_tail?(_other), do: false

  defp x0_read_before_kill?(instrs) do
    labels = build_label_map(instrs, [])
    check_stream(instrs, labels, MapSet.new())
  end

  defp build_label_map([], acc), do: Map.new(acc)

  defp build_label_map([{:label, lbl} | rest], acc) do
    build_label_map(rest, [{lbl, rest} | acc])
  end

  defp build_label_map([_ | rest], acc), do: build_label_map(rest, acc)

  defp check_stream([], _labels, _visited), do: false

  defp check_stream([instr | rest], labels, visited) do
    case instr do
      {:label, lbl} ->
        not MapSet.member?(visited, lbl) and
          check_stream(rest, labels, MapSet.put(visited, lbl))

      {:allocate, _, 0} ->
        false

      {:allocate_heap, _, _, 0} ->
        false

      {:test_heap, _, 0} ->
        false

      op when elem(op, 0) in [:line, :allocate, :allocate_heap, :test_heap, :init_yregs] ->
        check_stream(rest, labels, visited)

      {:move, src, dst} ->
        check_simple_op(src, dst, rest, labels, visited)

      {:put_tuple2, dst, {:list, elems}} ->
        check_simple_op(elems, dst, rest, labels, visited)

      {:put_list, hd_src, tl_src, dst} ->
        check_simple_op([hd_src, tl_src], dst, rest, labels, visited)

      {map_op, {:f, fail}, map_src, dst, _live, {:list, pairs}}
      when map_op in [:put_map_assoc, :put_map_exact] ->
        check_failable_op(fail, [map_src | pairs], dst, rest, labels, visited)

      {:get_map_elements, {:f, fail}, map_src, {:list, pairs}} ->
        if uses_x0?(map_src) or map_get_reads_x0?(pairs) do
          true
        else
          check_label(fail, labels, visited) or
            (not map_get_writes_x0?(pairs) and check_stream(rest, labels, visited))
        end

      {:get_tuple_element, src, _idx, dst} ->
        check_simple_op(src, dst, rest, labels, visited)

      {list_op, src, dst} when list_op in [:get_hd, :get_tl] ->
        check_simple_op(src, dst, rest, labels, visited)

      {:bs_create_bin, {:f, fail}, _alloc, _live, _unit, dst, {:list, segs}} ->
        check_failable_op(fail, segs, dst, rest, labels, visited)

      {:bif, _op, :nofail, args, dst} ->
        check_simple_op(args, dst, rest, labels, visited)

      {:bif, _op, {:f, fail}, args, dst} ->
        check_failable_op(fail, args, dst, rest, labels, visited)

      {:gc_bif, _op, {:f, fail}, _live, args, dst} ->
        check_failable_op(fail, args, dst, rest, labels, visited)

      {:make_fun3, _, _, _, dst, {:list, env}} ->
        check_simple_op(env, dst, rest, labels, visited)

      {:test, _op, {:f, fail}, args} ->
        uses_x0?(args) or check_label(fail, labels, visited) or
          check_stream(rest, labels, visited)

      {:test, _op, {:f, fail}, _live, args, dst} ->
        check_failable_op(fail, args, dst, rest, labels, visited)

      {sel_op, src, {:f, fail}, {:list, pairs}}
      when sel_op in [:select_val, :select_tuple_arity] ->
        uses_x0?(src) or check_label(fail, labels, visited) or
          check_select_pairs(pairs, labels, visited)

      {:jump, {:f, lbl}} ->
        check_label(lbl, labels, visited)

      {call_op, arity, _} when call_op in [:call, :call_only, :call_ext, :call_ext_only] ->
        arity > 0

      {call_op, arity, _, _} when call_op in [:call_last, :call_ext_last] ->
        arity > 0

      _ ->
        true
    end
  end

  defp check_simple_op(src, dst, rest, labels, visited) do
    cond do
      uses_x0?(src) -> true
      dst == {:x, 0} -> false
      true -> check_stream(rest, labels, visited)
    end
  end

  defp check_failable_op(fail, src, dst, rest, labels, visited) do
    uses_x0?(src) or check_label(fail, labels, visited) or
      (dst != {:x, 0} and check_stream(rest, labels, visited))
  end

  defp check_select_pairs([], _labels, _visited), do: false

  defp check_select_pairs([_val, {:f, lbl} | rest], labels, visited) do
    check_label(lbl, labels, visited) or check_select_pairs(rest, labels, visited)
  end

  defp check_select_pairs(_other, _labels, _visited), do: true

  defp map_get_reads_x0?([]), do: false
  defp map_get_reads_x0?([k, _dst | rest]), do: uses_x0?(k) or map_get_reads_x0?(rest)
  defp map_get_reads_x0?(_), do: true

  defp map_get_writes_x0?([]), do: false
  defp map_get_writes_x0?([_k, {:x, 0} | _rest]), do: true
  defp map_get_writes_x0?([_k, _dst | rest]), do: map_get_writes_x0?(rest)
  defp map_get_writes_x0?(_), do: false

  defp check_label(0, _labels, _visited), do: false

  defp check_label(lbl, labels, visited) do
    if MapSet.member?(visited, lbl) do
      false
    else
      case Map.fetch(labels, lbl) do
        {:ok, stream} -> check_stream(stream, labels, MapSet.put(visited, lbl))
        :error -> true
      end
    end
  end

  defp uses_x0?({:x, 0}), do: true
  defp uses_x0?({:tr, {:x, 0}, _}), do: true
  defp uses_x0?(list) when is_list(list), do: Enum.any?(list, &uses_x0?/1)

  defp uses_x0?(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.any?(&uses_x0?/1)
  end

  defp uses_x0?(_), do: false
end
