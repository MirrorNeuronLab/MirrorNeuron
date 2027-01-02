defmodule MirrorNeuron.Persistence.RecoveryBoundariesTest do
  use MirrorNeuron.RedisStoreCase, async: false
  alias MirrorNeuron.Persistence.{RedisStore, CancellationStore}
  alias MirrorNeuron.Persistence.RedisStore.Connection
  alias MirrorNeuron.Cluster.Leader

  @ttl 30_000
  test "concurrent lease claimants see the same winner and an old incarnation cannot revoke a new one",
       %{namespace: name} do
    for round <- 1..20 do
      replies =
        Task.async_stream(
          1..8,
          fn i ->
            RedisStore.acquire_fenced_lease(name, "worker-#{i}", @ttl)
          end,
          max_concurrency: 8
        )
        |> Enum.map(fn {:ok, reply} -> reply end)

      assert [lease] = for({:ok, grant} <- replies, do: grant)
      %{"owner_id" => owner, "epoch" => epoch} = lease
      assert epoch == 2 * round - 1

      assert Enum.count(
               replies,
               &match?({:error, {:locked, %{"owner_id" => ^owner, "epoch" => ^epoch}}}, &1)
             ) == 7

      assert :ok = RedisStore.release_fenced_lease(name, owner, epoch)
      assert {:ok, %{"epoch" => next}} = RedisStore.acquire_fenced_lease(name, owner, @ttl)
      assert next == epoch + 1
      assert {:error, :not_owner} = RedisStore.renew_fenced_lease(name, owner, epoch, @ttl)
      assert {:error, :not_owner} = RedisStore.release_fenced_lease(name, owner, epoch)
      assert :ok = RedisStore.renew_fenced_lease(name, owner, next, @ttl)
      assert :ok = RedisStore.release_fenced_lease(name, owner, next)
    end
  end

  test "duplicate concurrent acknowledgements cannot bypass the final cancellation participant",
       %{namespace: id} do
    assert {:ok, _} =
             RedisStore.persist_job(id, %{
               "job_id" => id,
               "status" => "running",
               "lease_epoch" => 7
             })

    assert {:ok, :created, _} = CancellationStore.request(id, ~w(a b c), "cancel-1")

    for result <-
          Task.async_stream(
            List.duplicate("a", 12) ++ List.duplicate("b", 12),
            &CancellationStore.acknowledge(id, &1)
          ) do
      assert {:ok, {:ok, :pending, %{"request_id" => "cancel-1"}}} = result
    end

    assert {:ok, partial} = CancellationStore.fetch(id)
    assert CancellationStore.pending_nodes(partial) == ["c"]
    assert Enum.sort(partial["acknowledged_nodes"]) == ~w(a b)
    assert {:ok, :completed, final} = CancellationStore.acknowledge(id, "c")
    assert Enum.sort(final["acknowledged_nodes"]) == ~w(a b c)

    assert {:ok, %{"status" => "cancelled", "cancellation_fence_epoch" => epoch}} =
             RedisStore.fetch_job(id)

    assert epoch > 7
    assert {:ok, :existing, ^final} = CancellationStore.request(id, ["new"], "retry")
    assert {:ok, ^final} = CancellationStore.fetch(id)
  end

  test "a server error inside EXEC is reported even when neighbouring writes committed", %{
    namespace: ns
  } do
    key = ns <> ":marker"

    assert {:error, reason} =
             Connection.transaction([
               ["SET", key, "before"],
               ["LPUSH", key, "bad"],
               ["SET", key, "after"]
             ])

    assert reason =~ "WRONGTYPE"
    assert {:ok, "after"} = Connection.command(["GET", key])
    assert {:ok, [1]} = Connection.transaction([["DEL", key]])
  end

  test "an invalid command during queueing aborts the transaction before any write", %{
    namespace: ns
  } do
    key = ns <> ":marker"
    assert {:error, reason} = Connection.transaction([["SET", key, "pending"], ["INCR"]])
    assert reason =~ "EXECABORT"
    assert {:ok, nil} = Connection.command(["GET", key])
  end

  test "a read-only primary response cannot be mistaken for a complete pipeline" do
    fail = ["EVAL", "return redis.error_reply('READONLY simulated replica')", "0"]
    assert {:error, {:redis_primary_unavailable, %Redix.Error{}}} = Connection.command(fail, 0, 0)

    for commands <- [[fail, ["PING"]], [["PING"], fail], [["PING"], fail, ["PING"]]] do
      assert {:error, {:redis_primary_unavailable, %Redix.Error{}}} =
               Connection.pipeline(commands, 0, 0)
    end

    assert {:ok, ["PONG"]} = Connection.pipeline([["PING"]])
  end

  test "a local write cannot count as replication confirmation", %{namespace: ns} do
    Application.put_env(:mirror_neuron, :redis_wait_replicas, 1)
    Application.put_env(:mirror_neuron, :redis_wait_timeout_ms, 10)
    assert {:ok, "OK"} = Connection.command(["SET", ns <> ":unreplicated", "local"])
    assert :ok = Connection.maybe_wait_for_deleted_keys(0)

    assert {:error, {:redis_replication_wait_timeout, 0, 1}} =
             Connection.maybe_wait_for_deleted_keys(1)
  end

  test "losing leadership retires all delayed sweeps and cannot release a successor's lease" do
    assert :ok = RedisStore.acquire_lease("cluster:leader", "successor", @ttl)
    {:ok, initial} = Leader.init(:ok)
    {:noreply, first} = Leader.handle_cast({:node_down, "a"}, %{initial | is_leader: true})
    {:noreply, both} = Leader.handle_cast({:node_down, "b"}, first)
    {:noreply, lost} = Leader.handle_info(:campaign, both)
    refute lost.is_leader
    assert lost.node_sweep_timers == %{}

    for {node, {ref, token}} <- both.node_sweep_timers do
      assert Process.read_timer(ref) == false
      assert {:noreply, ^lost} = Leader.handle_info({:sweep_orphaned_jobs, node, token}, lost)
    end

    assert {:reply, {:ok, %{checked: 0, recovered: 0}}, ^lost} =
             Leader.handle_call(:sweep_now, nil, lost)

    assert :ok = Leader.terminate(:normal, lost)
    assert {:ok, "successor"} = RedisStore.get_lease("cluster:leader")
  end
end
