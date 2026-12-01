defmodule Xitdb.Ash.Store.LeaseQueueBoundaryTest do
  use ExUnit.Case, async: true

  alias Xitdb.Ash.Store.LeaseQueue

  defp fake_from(pid \\ self()), do: {pid, make_ref()}

  describe "acquire/7 and grant_next_waiter/3" do
    test "grants immediately when idle and queues subsequent waiters" do
      q = LeaseQueue.new()
      req1 = make_ref()
      from1 = fake_from()

      assert {:granted, lease_ref1, q} =
               LeaseQueue.acquire(q, :owner, req1, from1, 5_000, 5_000, :snap1)

      assert :ok = LeaseQueue.verify_holder(q, lease_ref1, self())
      assert {:error, :lease_expired} = LeaseQueue.verify_holder(q, make_ref(), self())

      req2 = make_ref()
      from2 = fake_from()

      assert {:queued, q} =
               LeaseQueue.acquire(q, :owner, req2, from2, :infinity, :infinity, :snap1)

      q = LeaseQueue.release_and_grant_next(q, :owner, :snap2)
      {_pid, tag2} = from2
      assert_receive {^tag2, {:ok, lease_ref2, :snap2}}
      assert :ok = LeaseQueue.verify_holder(q, lease_ref2, self())
    end

    test "replies with error and cancels remaining waiters when snapshot loader returns {:error, _}" do
      q = LeaseQueue.new()

      {:granted, _ref1, q} =
        LeaseQueue.acquire(q, :owner, make_ref(), fake_from(), 5_000, 5_000, :s1)

      from2 = fake_from()
      from3 = fake_from()
      {:queued, q} = LeaseQueue.acquire(q, :owner, make_ref(), from2, 5_000, 5_000, :s1)
      {:queued, q} = LeaseQueue.acquire(q, :owner, make_ref(), from3, 5_000, 5_000, :s1)

      q = LeaseQueue.release_and_grant_next(q, :owner, fn -> {:error, :boom} end)
      assert q.active == nil
      assert :queue.is_empty(q.waiters)

      {_p2, tag2} = from2
      {_p3, tag3} = from3
      assert_receive {^tag2, {:error, :boom}}
      assert_receive {^tag3, {:error, :boom}}
    end

    test "skips dead waiter even with :infinity call_timeout and grants next live waiter" do
      q = LeaseQueue.new()

      {:granted, _ref1, q} =
        LeaseQueue.acquire(q, :owner, make_ref(), fake_from(), 5_000, 5_000, :s1)

      dead_pid = spawn(fn -> :ok end)
      ref = Process.monitor(dead_pid)
      assert_receive {:DOWN, ^ref, :process, ^dead_pid, _}

      from_dead = fake_from(dead_pid)
      from_live = fake_from(self())

      {:queued, q} = LeaseQueue.acquire(q, :owner, make_ref(), from_dead, 5_000, :infinity, :s1)
      {:queued, q} = LeaseQueue.acquire(q, :owner, make_ref(), from_live, 5_000, :infinity, :s1)

      q = LeaseQueue.release_and_grant_next(q, :owner, {:ok, :snap_live})
      assert q.active.holder == self()

      {_p, live_tag} = from_live
      assert_receive {^live_tag, {:ok, _lease_ref, :snap_live}}
    end

    test "skips live waiter whose call_timeout has expired (including 0ms boundary)" do
      q = LeaseQueue.new()

      {:granted, _ref1, q} =
        LeaseQueue.acquire(q, :owner, make_ref(), fake_from(), 5_000, 5_000, :s1)

      from_zero = fake_from(self())
      from_short = fake_from(self())
      from_valid = fake_from(self())

      {:queued, q} = LeaseQueue.acquire(q, :owner, make_ref(), from_zero, 5_000, 0, :s1)
      {:queued, q} = LeaseQueue.acquire(q, :owner, make_ref(), from_short, 5_000, 1, :s1)
      {:queued, q} = LeaseQueue.acquire(q, :owner, make_ref(), from_valid, 5_000, 5_000, :s1)

      Process.sleep(5)

      q = LeaseQueue.release_and_grant_next(q, :owner, :snap_valid)
      assert q.active != nil

      {_p0, tag0} = from_zero
      {_p1, tag1} = from_short
      {_p2, tag2} = from_valid

      refute_received {^tag0, _}
      refute_received {^tag1, _}
      assert_receive {^tag2, {:ok, _lease_ref, :snap_valid}}
    end

    test "rejects negative integer lease_timeout" do
      q = LeaseQueue.new()

      assert_raise CaseClauseError, fn ->
        LeaseQueue.acquire(q, :owner, make_ref(), fake_from(), -1, 5_000, :s1)
      end
    end
  end

  describe "cancel_waiter/4, handle_down/4, handle_expired/4, cancel_all/2" do
    test "cancel_waiter releases active lease or removes queued waiter" do
      q = LeaseQueue.new()
      req1 = make_ref()
      req2 = make_ref()
      req3 = make_ref()
      from2 = fake_from()
      from3 = fake_from()

      {:granted, _ref1, q} = LeaseQueue.acquire(q, :owner, req1, fake_from(), 5_000, 5_000, :s1)
      {:queued, q} = LeaseQueue.acquire(q, :owner, req2, from2, 5_000, 5_000, :s1)
      {:queued, q} = LeaseQueue.acquire(q, :owner, req3, from3, 5_000, 5_000, :s1)

      # Cancel queued waiter req2
      q = LeaseQueue.cancel_waiter(q, req2, :owner, :s2)
      # Cancel active req1 -> should grant req3
      q = LeaseQueue.cancel_waiter(q, req1, :owner, :s2)

      {_p2, tag2} = from2
      {_p3, tag3} = from3
      refute_received {^tag2, _}
      assert_receive {^tag3, {:ok, lease_ref3, :s2}}
      assert :ok = LeaseQueue.verify_holder(q, lease_ref3, self())
    end

    test "handle_down and handle_expired match active lease and return :unmatched otherwise" do
      q = LeaseQueue.new()
      assert :unmatched = LeaseQueue.handle_down(q, make_ref(), :owner, :s1)
      assert :unmatched = LeaseQueue.handle_expired(q, make_ref(), :owner, :s1)

      {:granted, lease_ref, q} =
        LeaseQueue.acquire(q, :owner, make_ref(), fake_from(), 5_000, 5_000, :s1)

      mref = q.active.monitor_ref

      assert {:matched, q2} = LeaseQueue.handle_down(q, mref, :owner, :s2)
      assert q2.active == nil

      {:granted, lease_ref2, q3} =
        LeaseQueue.acquire(q2, :owner, make_ref(), fake_from(), 5_000, 5_000, :s1)

      assert {:matched, q4} = LeaseQueue.handle_expired(q3, lease_ref2, :owner, :s3)
      assert q4.active == nil
      assert :unmatched = LeaseQueue.handle_expired(q4, lease_ref, :owner, :s3)
    end

    test "cancel_all replies to all waiters and clears active" do
      q = LeaseQueue.new()

      {:granted, _ref, q} =
        LeaseQueue.acquire(q, :owner, make_ref(), fake_from(), 5_000, 5_000, :s1)

      from2 = fake_from()
      {:queued, q} = LeaseQueue.acquire(q, :owner, make_ref(), from2, 5_000, 5_000, :s1)

      q = LeaseQueue.cancel_all(q, {:error, :closed})
      assert q.active == nil
      assert :queue.is_empty(q.waiters)

      {_p, tag2} = from2
      assert_receive {^tag2, {:error, :closed}}
    end
  end
end
