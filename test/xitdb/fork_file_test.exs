defmodule Xitdb.ForkFileTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  test "creates tiny persistent forks across :file and :buffered_file without mutating parent", %{
    tmp_dir: tmp_dir
  } do
    base = Path.join(tmp_dir, "base.xit")
    fork_a = Path.join(tmp_dir, "fork_a.xit")
    fork_b = Path.join(tmp_dir, "fork_b.xit")
    compact = Path.join(tmp_dir, "compact.xit")

    {:ok, db} = Xitdb.open(backend: :buffered_file, path: base)
    {:ok, db} = Xitdb.transact(db, %{"users" => %{"alice" => %{"role" => "member"}}}, doc: "m0")
    {:ok, db} = Xitdb.transact(db, %{"users" => %{"alice" => %{"role" => "lead"}}}, doc: "m1")
    :ok = Xitdb.sync(db)
    :ok = Xitdb.close(db)

    base_bytes_before = File.read!(base)

    assert :ok = Xitdb.fork_file(base, fork_a)
    assert :ok = Xitdb.fork_file(base, fork_b, relative: true)

    assert {:error, %Xitdb.Error{reason: target_err}} = Xitdb.fork_file(base, fork_a)
    assert target_err =~ "Target_Not_Empty"

    # Verify relative: true actually stores a relative base path in the "xif" header.
    <<_::binary-size(28), path_len::32, _::binary-size(64), stored_rel::binary-size(path_len),
      _::binary>> = File.read!(fork_b)

    assert stored_rel == "base.xit"

    fork_size = File.stat!(fork_a).size
    assert fork_size > 0 and fork_size < 4096
    assert <<"xif", 1, _::binary>> = File.read!(fork_a)

    {:ok, fa} = Xitdb.open(backend: :buffered_file, path: fork_a)
    {:ok, fb} = Xitdb.open(backend: :file, path: fork_b)
    {:ok, fa} = Xitdb.transact(fa, %{"users" => %{"alice" => %{"role" => "fork_a"}}}, doc: "m2a")
    {:ok, fb} = Xitdb.transact(fb, %{"users" => %{"alice" => %{"role" => "fork_b"}}}, doc: "m2b")
    :ok = Xitdb.sync(fa)
    :ok = Xitdb.sync(fb)

    {:ok, ro_fa} = Xitdb.open(backend: :file, path: fork_a, read_only: true)
    assert ro_fa["users"]["alice"]["role"] == "fork_a"
    assert Xitdb.as_of(ro_fa, 0)["users"]["alice"]["role"] == "member"
    assert Xitdb.as_of(ro_fa, 1)["users"]["alice"]["role"] == "lead"
    :ok = Xitdb.close(ro_fa)

    # Compacting a fork yields a standalone "xit" file.
    {:ok, comp_db} = Xitdb.compact(fa, path: compact)
    :ok = Xitdb.close(comp_db)
    assert <<"xit", _::binary>> = File.read!(compact)

    :ok = Xitdb.close(fa)
    :ok = Xitdb.close(fb)

    # Parent file stays byte-for-byte identical.
    assert File.read!(base) == base_bytes_before

    # Reopen forks persistently.
    {:ok, fa2} = Xitdb.open(backend: :buffered_file, path: fork_a, read_only: true)
    {:ok, fb2} = Xitdb.open(backend: :buffered_file, path: fork_b, read_only: true)
    assert fa2["users"]["alice"]["role"] == "fork_a"
    assert fb2["users"]["alice"]["role"] == "fork_b"
    :ok = Xitdb.close(fa2)
    :ok = Xitdb.close(fb2)

    {:ok, comp2} = Xitdb.open(backend: :file, path: compact, read_only: true)
    assert comp2["users"]["alice"]["role"] == "fork_a"
    :ok = Xitdb.close(comp2)
  end

  test "supports chained forks and rejects missing or replaced parents", %{tmp_dir: tmp_dir} do
    base = Path.join(tmp_dir, "base.xit")
    fork1 = Path.join(tmp_dir, "fork1.xit")
    fork2 = Path.join(tmp_dir, "fork2.xit")

    {:ok, db} = Xitdb.open(backend: :buffered_file, path: base)
    {:ok, db} = Xitdb.transact(db, %{"k" => "v0"})
    :ok = Xitdb.sync(db)
    :ok = Xitdb.close(db)

    assert :ok = Xitdb.fork_file(base, fork1)
    assert :ok = Xitdb.fork_file(fork1, fork2)

    {:ok, f2} = Xitdb.open(backend: :buffered_file, path: fork2, read_only: true)
    assert f2["k"] == "v0"
    :ok = Xitdb.close(f2)

    # Overwrite base with a fresh DB (new file_id) -> mismatch error.
    File.rm!(base)
    {:ok, db2} = Xitdb.open(backend: :buffered_file, path: base)
    {:ok, db2} = Xitdb.transact(db2, %{"k" => "replaced"})
    :ok = Xitdb.sync(db2)
    :ok = Xitdb.close(db2)

    assert {:error, %Xitdb.Error{reason: reason}} =
             Xitdb.open(backend: :buffered_file, path: fork1, read_only: true)

    assert reason =~ "Fork_Base_Mismatch"

    # Missing parent -> open error.
    File.rm!(base)

    assert {:error, %Xitdb.Error{}} =
             Xitdb.open(backend: :buffered_file, path: fork1, read_only: true)
  end

  test "enforces overwrite, fork_file!, empty/self paths, and strict NIF booleans", %{
    tmp_dir: tmp_dir
  } do
    base = Path.join(tmp_dir, "base.xit")
    fork = Path.join(tmp_dir, "fork.xit")
    missing = Path.join(tmp_dir, "missing.xit")

    {:ok, db} = Xitdb.open(backend: :buffered_file, path: base)
    {:ok, db} = Xitdb.transact(db, %{"k" => "v0"})
    :ok = Xitdb.sync(db)
    :ok = Xitdb.close(db)
    base_bytes = File.read!(base)

    assert :ok = Xitdb.fork_file!(base, fork)
    assert :ok = Xitdb.fork_file(base, fork, overwrite: true)

    assert {:error, %Xitdb.Error{reason: :missing_path}} = Xitdb.fork_file("", fork)
    assert {:error, %Xitdb.Error{reason: :missing_path}} = Xitdb.fork_file(base, "")

    assert {:error, %Xitdb.Error{reason: :invalid_options}} =
             Xitdb.fork_file(base, base, overwrite: true)

    assert File.read!(base) == base_bytes

    assert {:error, %Xitdb.Error{reason: :invalid_options}} =
             Xitdb.fork_file(base, fork, unknown: true)

    assert {:error, :badarg} = Xitdb.NIF.nif_fork_file(base, fork, :yes, false)
    assert {:error, :badarg} = Xitdb.NIF.nif_fork_file(base, fork, false, nil)

    assert_raise Xitdb.Error, fn ->
      Xitdb.fork_file!(missing, Path.join(tmp_dir, "never.xit"))
    end
  end
end
