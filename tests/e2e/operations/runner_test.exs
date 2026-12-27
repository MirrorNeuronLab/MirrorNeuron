defmodule MirrorNeuron.Operations.RunnerTest do
  use MirrorNeuron.RedisStoreCase, async: false

  alias MirrorNeuron.Operations
  alias MirrorNeuron.Operations.{Runner, RunnerSupervisor}
  alias MirrorNeuron.Persistence.OperationStore

  @kind "clear_jobs"

  # The tests decide who recovers an operation.
  setup do
    suspend_process(MirrorNeuron.Operations.Recovery)
    suspend_background_schedule_sweeps()
    :ok
  end

  test "a finished runner stays finished and leaves the other runners alone" do
    supervisor = Process.whereis(RunnerSupervisor)
    monitor = Process.monitor(supervisor)
    {:ok, operation} = OperationStore.create(@kind, [target("job-a")])

    assert :ok = Operations.Supervisor.start_operation(operation["operation_id"])
    assert {:ok, %{"status" => status}} = Operations.await(operation["operation_id"], 5_000)
    assert status in ["completed", "completed_with_failures"]

    refute_receive {:DOWN, ^monitor, :process, ^supervisor, _}, 300
    assert DynamicSupervisor.which_children(RunnerSupervisor) == []
  end

  test "an operation that another runner owns counts as started" do
    {:ok, operation} = OperationStore.create(@kind, [target("job-a")])
    :ok = OperationStore.claim_runner(operation["operation_id"], "another-node", 5_000)

    assert :ok = Operations.Supervisor.start_operation(operation["operation_id"])
    assert {:ok, %{"status" => "pending"}} = OperationStore.fetch(operation["operation_id"])
  end

  test "a runner that lost its lease changes nothing" do
    job = target("job-a")
    {:ok, operation} = OperationStore.create(@kind, [job])
    id = operation["operation_id"]

    :ok = OperationStore.claim_runner(id, "stale", 5_000)
    {:ok, _, _} = OperationStore.start_item(id, "stale", job)
    # The lease runs out while the first runner is paused.
    :ok = OperationStore.release_runner(id, "stale")
    :ok = OperationStore.claim_runner(id, "current", 5_000)
    {:ok, _, _} = OperationStore.finish_item(id, "current", job, "cleared")
    {:ok, before} = OperationStore.fetch(id)

    assert {:error, :not_owner} = OperationStore.start_item(id, "stale", job)
    assert {:error, :not_owner} = OperationStore.finish_item(id, "stale", job, "failed")

    assert {:error, :not_owner} =
             OperationStore.update(id, "stale", &Map.put(&1, "status", "completed"))

    assert {:ok, ^before} = OperationStore.fetch(id)
  end

  test "a runner whose lease is gone stops its work at the next renewal" do
    {:ok, operation} = OperationStore.create(@kind, [target("job-a")])
    id = operation["operation_id"]
    :ok = OperationStore.claim_runner(id, "current", 5_000)

    work =
      Task.Supervisor.async_nolink(MirrorNeuron.Runtime.RecoveryTaskSupervisor, fn ->
        Process.sleep(:infinity)
      end)

    monitor = Process.monitor(work.pid)

    # Task.shutdown/2 needs the owner, so the callback runs in this process.
    assert {:stop, :normal, _} =
             Runner.handle_info(:renew, %{operation_id: id, owner: "stale", task: work})

    assert_receive {:DOWN, ^monitor, :process, _, :killed}
  end

  test "an operation with an unsettled item waits, and the next runner finishes it" do
    [settled, open] = targets = [target("job-a"), target("job-b")]
    {:ok, operation} = OperationStore.create(@kind, targets)
    id = operation["operation_id"]

    :ok = OperationStore.claim_runner(id, "first", 5_000)
    {:ok, _, _} = OperationStore.finish_item(id, "first", settled, "cleared")
    {:ok, _, _} = OperationStore.start_item(id, "first", open)
    {:ok, operation} = OperationStore.fetch(id)
    assert OperationStore.pending_targets(operation) == [open]
    :ok = OperationStore.release_runner(id, "first")

    assert :ok = Operations.Supervisor.start_operation(id)
    assert {:ok, done} = Operations.await(id, 5_000)
    assert OperationStore.terminal?(done)
    assert OperationStore.pending_targets(done) == []

    {:ok, events} = Operations.events(id)
    started = for %{"type" => "item_started", "item_id" => item} <- events, do: item
    assert started == ["job-b", "job-b"]
  end

  test "a runner that dies after its last item leaves an operation that can still finish" do
    job = target("job-a")
    {:ok, operation} = OperationStore.create(@kind, [job])
    id = operation["operation_id"]
    :ok = OperationStore.claim_runner(id, "first", 5_000)
    {:ok, _, _} = OperationStore.finish_item(id, "first", job, "cleared")
    :ok = OperationStore.release_runner(id, "first")

    assert {:ok, unfinished} = OperationStore.list_unfinished()
    assert id in Enum.map(unfinished, & &1["operation_id"])
    assert :ok = Operations.Supervisor.start_operation(id)
    assert {:ok, %{"status" => "completed", "completed_at" => _}} = Operations.await(id, 5_000)
  end

  defp target(id), do: %{"id" => id, "job_id" => id}
end
