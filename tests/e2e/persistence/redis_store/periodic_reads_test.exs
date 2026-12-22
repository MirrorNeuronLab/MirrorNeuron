defmodule MirrorNeuron.Persistence.RedisStore.PeriodicReadsTest do
  use MirrorNeuron.RedisStoreCase, async: false

  alias MirrorNeuron.Cluster.Reconciler
  alias MirrorNeuron.Grpc.Handlers.Job.{Definitions, Runs}
  alias MirrorNeuron.Persistence.{CancellationStore, RedisStore}
  alias MirrorNeuron.Persistence.RedisStore.RetentionRecord
  alias MirrorNeuron.Runtime.{JobRelocation, JobResponseReconciler, LocalRecovery}
  alias MirrorNeuron.Runtime.{NodeAdmission, ReliabilityObserver}
  alias MirrorNeuron.Scheduler.Placement.Usage
  alias Mirrorneuron.Job.V1.{JobRequest, ListJobsRequest}

  @interruption %{
    "agent_id" => "job_runner",
    "error" => "job coordinator exited before terminal state"
  }

  def record_reads(_event, _measurements, %{commands: commands}, test_pid) do
    if self() == test_pid do
      for [command | keys] <- commands,
          command in ["GET", "MGET"],
          do: send(self(), {:read, keys})
    end
  end

  defp reads(function) do
    handler = "periodic-reads-#{System.unique_integer([:positive])}"
    event = [:redix, :pipeline, :stop]
    :ok = :telemetry.attach(handler, event, &__MODULE__.record_reads/4, self())

    try do
      function.()
    after
      :telemetry.detach(handler)
    end

    collect_reads([])
  end

  defp collect_reads(keys) do
    receive do
      {:read, read} -> collect_reads(read ++ keys)
    after
      0 -> keys
    end
  end

  defp run(status, attrs \\ %{}) do
    id = "run-#{status}-#{System.unique_integer([:positive])}"

    record =
      Map.merge(
        %{
          "job_id" => id,
          "stable_job_id" => "saved-job",
          "status" => status,
          "submitted_at" => "2026-01-01T00:00:00Z",
          "updated_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "manifest" => %{"nodes" => []}
        },
        attrs
      )

    {:ok, _} = RedisStore.persist_job(id, record)
    id
  end

  defp list_jobs do
    request = %ListJobsRequest{include_archived: true, page_size: 100, local_only: true}
    Definitions.list_jobs(request, nil) |> items()
  end

  defp list_runs,
    do: %JobRequest{job_id: "saved-job", page_size: 100} |> Runs.list_runs(nil) |> items()

  defp items(response), do: Jason.decode!(response.result_json)["items"]

  test "periodic work reads active runs and no finished run or unchanged definition", %{
    namespace: namespace
  } do
    finished =
      [run("completed"), run("cancelled"), run("failed", %{"result" => %{"error" => "boom"}})]

    # A run that waits for an operator is active, and no sweep acts on it.
    active =
      run("paused", %{
        "recovery_requires_review" => true,
        "admission" => %{"owner_node" => NodeAdmission.node_name()},
        "scheduler" => %{
          "placements" => [%{"node" => "here", "resources" => %{"cpu_cores" => 2}}]
        }
      })

    {:ok, _} =
      RedisStore.create_job_definition("saved-job", %{
        "job_id" => "saved-job",
        "status" => "active",
        "revision" => 1,
        "run_ids" => finished ++ [active]
      })

    {:ok, observer} = ReliabilityObserver.init(schedule_initial_tick: false)

    tasks = [
      admission: fn ->
        # Admission still sees that the active run holds no reservation.
        assert {:error, :missing_node_reservation} = NodeAdmission.reconcile()
      end,
      placement: fn ->
        assert %{"here" => usage} = Usage.active_jobs() |> Usage.usage_from_jobs([])
        assert usage["resources"]["cpu_cores"] == 2
      end,
      local_recovery: fn ->
        assert {:ok, %{checked: 1}} =
                 LocalRecovery.recover_unfinished_jobs(repair_indexes?: false)
      end,
      orphan_sweep: fn ->
        assert {:ok, %{checked: 1}} = Reconciler.sweep_orphaned_jobs(nil, dry_run: true)
      end,
      reliability: fn -> {:noreply, _} = ReliabilityObserver.handle_info(:tick, observer) end,
      retention: fn -> assert {:ok, %{deleted_count: 0}} = RedisStore.sweep_retention() end,
      bundle_retention: fn -> assert {:ok, _} = RedisStore.referenced_bundle_fingerprints() end,
      relocation: fn -> JobRelocation.reconcile_cleanup() end,
      responses: fn -> JobResponseReconciler.handle_cast(:reconcile, %{}) end,
      peer_jobs: fn -> assert [%{"run_count" => 4}] = list_jobs() end,
      peer_runs: fn -> assert length(list_runs()) == 4 end
    ]

    # The first pass after a start reads every record once.
    Enum.each(tasks, fn {_name, task} -> task.() end)

    finished_keys =
      for id <- finished,
          suffix <- [[], ["summary"]],
          do: redis_key(namespace, ["job", id | suffix])

    definition_key = redis_key(namespace, ["job-definition", "saved-job"])

    for {name, task} <- tasks do
      read = reads(task)

      assert {name, []} == {name, Enum.filter(read, &(&1 in [definition_key | finished_keys]))}

      if name in [:admission, :placement],
        do: assert(redis_key(namespace, ["job", active]) in read)
    end
  end

  test "listings show a run and definition again after each kind of write" do
    id = run("running")

    definition = %{
      "job_id" => "saved-job",
      "status" => "active",
      "revision" => 1,
      "run_ids" => [id]
    }

    {:ok, _} = RedisStore.create_job_definition("saved-job", definition)
    status = fn -> list_runs() |> Enum.map(& &1["status"]) end
    assert status.() == ["running"]

    {:ok, record} = RedisStore.fetch_job(id)
    {:ok, _} = RedisStore.persist_job_projection(id, Map.put(record, "status", "paused"))
    assert status.() == ["paused"]

    {:ok, _} = RedisStore.persist_job(id, record)
    assert status.() == ["running"]

    {:ok, :created, _} = CancellationStore.request(id, ["here"])
    assert status.() == ["cancelling"]
    {:ok, :completed, _} = CancellationStore.acknowledge(id, "here")
    assert status.() == ["cancelled"]

    assert [%{"revision" => 1, "run_count" => 1}] = list_jobs()
    second = run("completed")
    next = %{definition | "revision" => 2, "run_ids" => [id, second]}
    {:ok, _} = RedisStore.compare_job_definition("saved-job", 1, next)
    assert [%{"revision" => 2, "run_count" => 2}] = list_jobs()
    assert length(status.()) == 2

    {:ok, _} = RedisStore.persist_job_definition("saved-job", %{next | "status" => "archived"})
    assert [%{"status" => "archived"}] = list_jobs()

    :ok = RedisStore.delete_job(id)
    assert status.() == ["completed"]

    :ok = RedisStore.delete_job_definition("saved-job")
    assert list_jobs() == []
    {:ok, _} = RedisStore.create_job_definition("saved-job", definition)
    assert [%{"revision" => 1, "status" => "active"}] = list_jobs()
  end

  test "a failed read of a checkpoint or summary is tried again without a new write", %{
    namespace: namespace
  } do
    redis = fn command -> Redix.command!(MirrorNeuron.Redis.Connection, command) end
    id = run("completed")
    {:ok, _} = RedisStore.create_job_definition("saved-job", %{"run_ids" => [id]})

    checkpoint = redis_key(namespace, ["job", id, "retry_checkpoint"])
    summary = redis_key(namespace, ["job", id, "summary"])
    saved_summary = redis.(["GET", summary])

    # A list makes GET fail, as a lost connection would.
    for key <- [checkpoint, summary] do
      redis.(["DEL", key])
      redis.(["RPUSH", key, "unreadable"])
    end

    blob_refs = fn ->
      assert {:ok, [{^id, {:ok, record}}]} = RetentionRecord.list([id])
      Enum.map(record.blob_refs, & &1["sha256"])
    end

    assert blob_refs.() == []
    assert [%{"status" => "completed"}] = list_runs()

    sha256 = String.duplicate("a", 64)
    blob = %{"type" => "blob_ref", "sha256" => sha256, "size_bytes" => 1}
    redis.(["SET", checkpoint, Jason.encode!(%{"output" => blob})])
    paused = saved_summary |> Jason.decode!() |> Map.put("status", "paused")
    redis.(["SET", summary, Jason.encode!(paused)])

    assert blob_refs.() == [sha256]
    assert [%{"status" => "paused"}] = list_runs()
  end

  test "the unfinished run index follows every status change" do
    active = fn -> elem(RedisStore.list_active_job_ids(), 1) end
    recoverable = fn -> RedisStore.list_recoverable_job_summaries() |> elem(1) |> length() end

    id = run("queued")
    assert active.() == [id]
    {:ok, record} = RedisStore.fetch_job(id)

    {:ok, _} = RedisStore.persist_job(id, %{record | "status" => "running"})
    assert active.() == [id]

    # The root record is still running, so admission must keep counting it.
    {:ok, _} = RedisStore.persist_job_projection(id, %{record | "status" => "completed"})
    assert active.() == [id]

    {:ok, _} = RedisStore.persist_job(id, %{record | "status" => "completed"})
    assert active.() == []
    assert recoverable.() == 0

    {:ok, _} =
      RedisStore.persist_job(
        id,
        Map.merge(record, %{"status" => "failed", "result" => @interruption})
      )

    assert active.() == []
    assert recoverable.() == 1

    {:ok, _} = RedisStore.persist_job(id, %{record | "status" => "pending"})
    assert active.() == [id]

    {:ok, :created, _} = CancellationStore.request(id, ["here"])
    assert active.() == [id]
    {:ok, :completed, _} = CancellationStore.acknowledge(id, "here")
    assert active.() == []

    deleted = run("running")
    assert active.() == [deleted]
    :ok = RedisStore.delete_job(deleted)
    assert active.() == []
  end

  test "the unfinished run index is built from saved runs and repaired", %{namespace: namespace} do
    index = redis_key(namespace, ["jobs", "unfinished"])
    redis = fn command -> Redix.command!(MirrorNeuron.Redis.Connection, command) end

    running = run("running")
    finished = run("completed")
    interrupted = run("failed", %{"result" => @interruption})

    # Runs that an earlier Core saved have no index.
    redis.(["DEL", index, redis_key(namespace, ["jobs", "unfinished", "ready"])])
    assert {:ok, [^running]} = RedisStore.list_active_job_ids()
    assert {:ok, summaries} = RedisStore.list_recoverable_job_summaries()

    assert summaries |> Enum.map(& &1["job_id"]) |> Enum.sort() ==
             Enum.sort([running, interrupted])

    redis.(["HDEL", index, running])
    redis.(["HSET", index, finished, "active", "missing-run", "active"])
    assert {:ok, %{repaired_unfinished_jobs: 3}} = RedisStore.repair_recovery_indexes()
    assert {:ok, [^running]} = RedisStore.list_active_job_ids()
    assert {:ok, %{repaired_unfinished_jobs: 0}} = RedisStore.repair_recovery_indexes()
  end
end
