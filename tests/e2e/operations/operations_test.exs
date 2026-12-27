defmodule MirrorNeuron.OperationsTest do
  use MirrorNeuron.RedisStoreCase, async: false

  alias MirrorNeuron.Operations
  alias MirrorNeuron.Persistence.{OperationStore, RedisStore}

  setup do
    suspend_process(MirrorNeuron.Operations.Recovery)
    suspend_background_schedule_sweeps()
    :ok
  end

  test "clearing jobs takes the ended ones and leaves the active one" do
    for {id, status} <- [{"ended-a", "completed"}, {"ended-b", "failed"}, {"active", "running"}],
        do: persist(id, status)

    assert {:ok, %{"target_count" => 2} = operation} = Operations.start(:clear_jobs)
    assert {:ok, done} = Operations.await(operation["operation_id"], 10_000)
    assert done["status"] == "completed"
    assert done["counters"]["finished"] == 2
    assert Map.keys(done["items"]) |> Enum.sort() == ["ended-a", "ended-b"]
    assert {:ok, %{"status" => "running"}} = RedisStore.fetch_job("active")
    assert {:error, _} = RedisStore.fetch_job("ended-a")
  end

  test "an operation without targets completes" do
    assert {:ok, operation} = Operations.start("cancel_all_jobs")
    assert {:ok, done} = Operations.await_settled(operation["operation_id"], 10_000)
    assert Operations.cancel_all_result(done)["results"] == []
    assert {:ok, %{"status" => "completed"}} = Operations.await(operation["operation_id"], 5_000)
  end

  test "bad requests are refused before anything is stored" do
    assert {:error, "unsupported operation kind \"format_disk\""} =
             Operations.start("format_disk")

    for kind <- ["reconcile_node", "drain_node"],
        do: assert({:error, "node_name is required"} = Operations.start(kind, node_name: " "))

    assert {:ok, []} = OperationStore.list_unfinished()
    assert {:failed, %{}, "unknown operation target"} = Operations.execute("drain_node", %{}, [])
    assert {:error, _} = Operations.await("missing", 10)
    assert {:error, _} = Operations.await_settled("missing", 10)
  end

  test "waiting for an open operation ends at the timeout" do
    {:ok, operation} = OperationStore.create("clear_jobs", [%{"id" => "a", "job_id" => "a"}])
    id = operation["operation_id"]
    assert {:ok, %{"status" => "pending"}} = Operations.await(id, 60)
    assert {:ok, %{"status" => "pending"}} = Operations.await_settled(id, 60)
  end

  test "node operations take only the jobs of that node" do
    persist("here", "running", %{"lease_owner" => "node-a"})
    persist("leased", "pending", %{"lease" => %{"owner_id" => "node-a"}})
    persist("there", "running", %{"lease_owner" => "node-b"})

    # The runner isn't started: the snapshot is what matters here.
    suspend_process(MirrorNeuron.Operations.RunnerSupervisor)
    parent = self()

    pid =
      spawn(fn ->
        send(parent, Operations.start("reconcile_node", node_name: "node-a", dry_run: true))
      end)

    operation = await_operation()
    Process.exit(pid, :kill)
    assert operation["kind"] == "reconcile_node"
    assert operation["dry_run"] == true
    assert Enum.map(operation["targets"], & &1["job_id"]) |> Enum.sort() == ["here", "leased"]
    assert Enum.all?(operation["targets"], &(&1["node_name"] == "node-a"))
  end

  test "results keep each item's outcome" do
    cancelled =
      Operations.cancel_all_result(%{
        "operation_id" => "op",
        "items" => %{
          "a" => item("a", "cancelled", %{}, "1"),
          "b" => item("b", "cancellation_pending", %{"message" => "queued"}, "2"),
          "c" => Map.put(item("c", "failed", %{}, "3"), "error", "no owner")
        }
      })

    assert %{"cancelled_count" => 2, "pending_count" => 1, "failed_count" => 1} = cancelled

    assert [%{"job_id" => "a"}, %{"message" => "queued"}, %{"error" => "no owner"}] =
             cancelled["results"]

    actions = ["recovered", "paused_for_review", "blocked", "failed", "none"]

    items =
      for {action, n} <- Enum.with_index(actions),
          into: %{},
          do: {n, %{"result" => %{"action" => action}}}

    assert %{checked: 5, recovered: 1, paused: 1, blocked: 1, failed: 1, skipped: 1} =
             Operations.reconcile_operation_result(%{"items" => items})
  end

  test "a drain reports its least finished item" do
    for {operation, statuses, expected} <- [
          {"waiting", ["migrated"], "draining"},
          {"completed", ["migrated", "failed"], "blocked_no_placement"},
          {"completed", ["blocked"], "blocked_no_placement"},
          {"completed", ["paused_for_review", "migrated"], "paused_for_review"},
          {"completed", ["migrated"], "complete"},
          {"completed", [], "complete"}
        ] do
      items =
        for {s, n} <- Enum.with_index(statuses),
            into: %{},
            do: {n, %{"result" => %{"status" => s}}}

      result =
        Operations.drain_operation_result(%{
          "status" => operation,
          "node" => "n",
          "items" => items
        })

      assert {result["status"], result["counters"]["checked"]} == {expected, length(statuses)}
    end
  end

  defp item(id, status, result, started),
    do: %{"item_id" => id, "status" => status, "result" => result, "started_at" => started}

  defp persist(id, status, attrs \\ %{}) do
    job = Map.merge(%{"job_id" => id, "status" => status, "manifest" => %{}}, attrs)

    {:ok, _} =
      if status in ["completed", "failed"],
        do: RedisStore.persist_terminal_job(id, job),
        else: RedisStore.persist_job(id, job)
  end

  defp await_operation(tries \\ 100) do
    case OperationStore.list_unfinished() do
      {:ok, [operation]} -> operation
      _ when tries > 0 -> Process.sleep(10) && await_operation(tries - 1)
    end
  end
end
