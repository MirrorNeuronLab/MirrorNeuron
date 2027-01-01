defmodule MirrorNeuron.Cluster.Reconciler.OwnershipContractTest do
  use MirrorNeuron.ReconciliationCase, async: false
  alias MirrorNeuron.Cluster.Reconciler.{Evaluations, Processes}
  alias MirrorNeuron.ReconciliationCase.RedisStoreStub

  defmodule LeaseStore do
    def release_fenced_lease(id, owner, epoch), do: send(self(), {:fenced, id, owner, epoch})
    def release_lease(id, owner), do: send(self(), {:legacy, id, owner})
  end

  test "recovery releases the lease only for the recorded owner and the newest fence" do
    job = %{"lease" => %{"owner_id" => "node-a", "epoch" => 6}, "lease_epoch" => 8}
    assert :ok = Processes.release_job_lease("execution", job, redis_store: LeaseStore)
    assert_received {:fenced, "job:execution", "node-a", 8}

    assert :ok =
             Processes.release_job_lease("nested", Map.delete(job, "lease_epoch"),
               redis_store: LeaseStore
             )

    assert_received {:fenced, "job:nested", "node-a", 6}

    assert :ok =
             Processes.release_job_lease("unowned", %{"lease_epoch" => 3},
               redis_store: LeaseStore
             )

    refute_received {:legacy, _, _}
    refute_received {:fenced, _, _, _}
  end

  test "a pending recovery coalesces duplicate failures without reusing another node's evaluation" do
    job = running_job("owner")
    opts = [redis_store: RedisStoreStub, defer: true]

    for {node, worker} <- [{"lost-a", "one"}, {"lost-b", "two"}, {"lost-a", "three"}] do
      assert %{action: :skipped} =
               Evaluations.enqueue_and_process_eval(job, :node_down, node, [worker], "gone", opts)
    end

    assert {:ok, evals} = RedisStoreStub.list_recovery_evals()
    assert length(evals) == 2

    assert Map.new(evals, &{&1["failed_node"], &1["affected_agents"]}) ==
             %{"lost-a" => ["three"], "lost-b" => ["two"]}

    assert Enum.all?(evals, &(&1["status"] == "pending" and &1["attempt"] == 0))
  end

  test "recovery waits for backoff and a forced retry does not duplicate an active evaluation" do
    job = running_job("owner")
    future = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()

    eval = %{
      "eval_id" => "retry",
      "job_id" => "owner",
      "trigger" => "node_down",
      "failed_node" => "lost",
      "status" => "blocked",
      "wait_until" => future,
      "attempt" => 2,
      "block_reason" => "no spare"
    }

    RedisStoreStub.put_evals([eval])

    retry = fn forced ->
      Evaluations.enqueue_and_process_eval(job, :node_down, "lost", ["worker"], "gone",
        redis_store: RedisStoreStub,
        defer: true,
        force: forced
      )
    end

    assert %{action: :blocked, eval_id: "retry", wait_until: ^future, reason: "no spare"} =
             retry.(false)

    refute_received {:eval_persisted, _, _}
    assert %{action: :skipped} = retry.(true)
    assert_received {:eval_persisted, "retry", %{"status" => "pending", "attempt" => 2}}
    RedisStoreStub.put_evals([%{eval | "status" => "running"}])
    assert %{action: :skipped, reason: reason} = retry.(true)
    assert reason =~ "already running"
    refute_received {:eval_persisted, _, _}
  end

  test "a replacement runner must not be launched while the old coordinator remains registered" do
    id = unique_job_id("still-running")
    assert {:ok, _} = Horde.Registry.register(MirrorNeuron.DistributedRegistry, {:job, id}, nil)
    owner = self()
    # Horde's ETS projection can lag the registration acknowledgement.
    assert [{^owner, _}] =
             Enum.reduce_while(1..100, [], fn _, _ ->
               case Horde.Registry.lookup(MirrorNeuron.DistributedRegistry, {:job, id}) do
                 [] ->
                   Process.sleep(10)
                   {:cont, []}

                 entries ->
                   {:halt, entries}
               end
             end)

    result =
      Processes.start_job_runner(id, %{}, %{"job_id" => id}, %{},
        existing_runner_stop_timeout_ms: 0,
        start_job_runner: fn _, _, _ ->
          send(owner, :duplicate_launch)
          :ok
        end
      )

    refute_received :duplicate_launch
    refute result == :ok
  end
end
