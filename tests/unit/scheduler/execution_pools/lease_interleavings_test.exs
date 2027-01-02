defmodule MirrorNeuron.Execution.LeaseManager.InterleavingsTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Execution.LeaseManager

  setup do
    server =
      start_supervised!({LeaseManager, name: nil, capacities: %{"gpu" => 2}, max_queue_length: 2})

    %{server: server}
  end

  # Calls and the following state read come from the same process, so there is no
  # polling race. Keep owners alive even after they receive a lease.
  defp enqueue(server, slots) do
    req = :gen_server.send_request(server, {:acquire, "gpu", slots, %{}, []})
    state = :sys.get_state(server)
    {:value, id} = :queue.peek_r(state.pools["gpu"].waiting)
    {req, id}
  end

  defp grant(req, id) do
    assert {:reply, {:ok, %{"lease_id" => ^id}}} = :gen_server.receive_response(req, 1000)
  end

  test "owner death promotes a waiter and delayed releases cannot free its slots", %{server: s} do
    for round <- 1..100 do
      parent = self()

      owner =
        Task.async(fn ->
          {:ok, held} = LeaseManager.acquire(s, "gpu", 2)
          send(parent, {:owned, round, held["lease_id"]})

          receive do
            :finish -> :ok
          after
            2_000 -> flunk("owner never released")
          end
        end)

      assert_receive {:owned, ^round, old}, 1_000
      {req, id} = enqueue(s, 2)
      send(owner.pid, :finish)
      assert :ok = Task.await(owner)
      grant(req, id)
      LeaseManager.release(s, old)
      assert %{"gpu" => %{in_use: 2, active: 1, queued: 0}} = LeaseManager.stats(s)
      LeaseManager.release(s, id)
      state = :sys.get_state(s)
      assert state.monitors == %{} and state.lease_monitors == %{}
      assert state.leases == %{} and state.waiting == %{}
    end
  end

  test "partial releases cannot bypass a large head or charge slots twice", %{server: s} do
    {:ok, a} = LeaseManager.acquire(s, "gpu", 1)
    {:ok, b} = LeaseManager.acquire(s, "gpu", 1)
    {first, large} = enqueue(s, 2)
    {second, small} = enqueue(s, 1)
    LeaseManager.release(s, a["lease_id"])
    LeaseManager.release(s, a["lease_id"])
    assert %{"gpu" => %{in_use: 1, queued: 2, active: 1}} = LeaseManager.stats(s)
    assert :timeout = :gen_server.wait_response(second, 0)
    LeaseManager.release(s, b["lease_id"])
    grant(first, large)
    assert %{"gpu" => %{in_use: 2, queued: 1, available: 0}} = LeaseManager.stats(s)
    LeaseManager.release(s, large)
    grant(second, small)
    assert %{"gpu" => %{in_use: 1, queued: 0, available: 1}} = LeaseManager.stats(s)
  end

  test "a cancelled deadline delivered after promotion cannot revoke a granted lease", %{
    server: s
  } do
    {:ok, held} = LeaseManager.acquire(s, "gpu", 2)
    {req, id} = enqueue(s, 2)
    pending = :sys.get_state(s).waiting[id]
    LeaseManager.release(s, held["lease_id"])
    grant(req, id)
    assert Process.read_timer(pending.timeout_ref) == false
    send(s, {:queue_timeout, id})
    assert %{"gpu" => %{active: 1, in_use: 2, queued: 0}} = LeaseManager.stats(s)
    LeaseManager.release(s, id)
    state = :sys.get_state(s)
    assert state.monitors == %{} and state.lease_monitors == %{}
    assert state.leases == %{} and state.waiting == %{}
  end

  test "head timeout immediately dispatches a smaller waiter and invalidates the old monitor", %{
    server: s
  } do
    {:ok, a} = LeaseManager.acquire(s, "gpu", 1)
    {:ok, _b} = LeaseManager.acquire(s, "gpu", 1)
    {first, large} = enqueue(s, 2)
    {second, small} = enqueue(s, 1)
    old = :sys.get_state(s).lease_monitors[large]
    LeaseManager.release(s, a["lease_id"])
    send(s, {:queue_timeout, large})

    assert {:reply,
            {:error, {:retry_later, %{"reason" => "executor_pool_queue_timeout", "slots" => 2}}}} =
             :gen_server.receive_response(first, 1000)

    grant(second, small)
    send(s, {:DOWN, old, :process, self(), :normal})
    assert %{"gpu" => %{in_use: 2, queued: 0, active: 2}} = LeaseManager.stats(s)
  end

  test "node cleanup purges old waiters before redistributing capacity and ignores late messages",
       %{server: s} do
    {:ok, held} = LeaseManager.acquire(s, "gpu", 2)
    {req, id} = enqueue(s, 1)
    before = :sys.get_state(s)
    assert :ok = LeaseManager.release_node_capacity(s, :other@node)
    # An Erlang queue has two equivalent internal list representations.
    logical = fn state -> update_in(state.pools["gpu"].waiting, &:queue.to_list/1) end
    assert logical.(:sys.get_state(s)) == logical.(before)
    assert :ok = LeaseManager.release_node_capacity(s, node())
    assert :timeout = :gen_server.receive_response(req, 0)
    assert Process.read_timer(before.waiting[id].timeout_ref) == false
    assert %{"gpu" => %{active: 0, queued: 0, available: 2}} = LeaseManager.stats(s)
    {:ok, new} = LeaseManager.acquire(s, "gpu", 2)

    for ref <- Map.keys(before.monitors),
        do: send(s, {:DOWN, ref, :process, self(), :noconnection})

    send(s, {:queue_timeout, id})
    LeaseManager.release(s, held["lease_id"])
    assert Map.keys(:sys.get_state(s).leases) == [new["lease_id"]]
    assert %{"gpu" => %{active: 1, queued: 0, available: 0}} = LeaseManager.stats(s)
  end
end
