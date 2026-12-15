defmodule MirrorNeuron.Regression.PersistenceAndCancellationTest do
  @moduledoc """
  Assertions for what the retired `tests/regression/*.exs.script` files only
  printed: job round trips through Redis, listings of unknown jobs, and
  cancelling jobs that have no running agents (on control and runtime roles).
  """
  use MirrorNeuron.RedisStoreCase, async: false

  alias MirrorNeuron.Persistence.RedisStore

  @moduletag :regression

  defp pending_job(job_id) do
    %{
      "job_id" => job_id,
      "graph_id" => "graph-1",
      "job_name" => "Regression job",
      "type" => "batch",
      "status" => "pending",
      "submitted_at" => "2026-04-16T12:00:00.000Z",
      "updated_at" => "2026-04-16T12:00:00.000Z",
      "root_agent_ids" => [],
      "placement_policy" => "local",
      "recovery_policy" => "local_restart",
      "result" => nil,
      "manifest_ref" => %{
        "graph_id" => "graph-1",
        "manifest_version" => "1.0",
        "manifest_path" => nil,
        "job_path" => nil
      }
    }
  end

  defp with_node_role(role, fun) do
    previous = System.get_env("MN_NODE_ROLE")
    System.put_env("MN_NODE_ROLE", role)

    try do
      fun.()
    after
      if previous,
        do: System.put_env("MN_NODE_ROLE", previous),
        else: System.delete_env("MN_NODE_ROLE")
    end
  end

  test "a persisted job reads back with its fields" do
    job_id = "regression-round-trip"
    assert {:ok, _} = RedisStore.persist_job(job_id, pending_job(job_id))
    assert {:ok, job} = RedisStore.fetch_job(job_id)
    assert job["job_id"] == job_id
    assert job["status"] == "pending"
    assert job["placement_policy"] == "local"
    assert job["manifest_ref"]["graph_id"] == "graph-1"
  end

  test "a minimal job record reads back without inventing fields" do
    assert {:ok, _} = RedisStore.persist_job("regression-minimal", %{"status" => "pending"})
    assert {:ok, job} = RedisStore.fetch_job("regression-minimal")
    assert job["status"] == "pending"
  end

  test "listings include persisted jobs and are empty for unknown jobs" do
    job_id = "regression-listed"
    assert {:ok, _} = RedisStore.persist_job(job_id, pending_job(job_id))
    assert {:ok, ids} = RedisStore.list_job_ids()
    assert job_id in ids
    assert {:ok, jobs} = RedisStore.list_jobs()
    assert Enum.any?(jobs, &(&1["job_id"] == job_id))
    assert {:ok, []} = RedisStore.list_agents("regression-no-such-job")
  end

  test "an unknown job cannot be cancelled" do
    assert {:error, _reason} = MirrorNeuron.cancel("regression-no-such-job")
  end

  for role <- ["control", "runtime"] do
    test "a pending job without agents is cancelled at once on a #{role} node" do
      job_id = "regression-cancel-#{unquote(role)}"
      assert {:ok, _} = RedisStore.persist_job(job_id, pending_job(job_id))

      with_node_role(unquote(role), fn ->
        assert {:ok, "cancelled"} = MirrorNeuron.cancel(job_id)
      end)

      assert {:ok, job} = RedisStore.fetch_job(job_id)
      assert job["status"] == "cancelled"
      # Cancelling again is a no-op that reports the same outcome.
      assert {:ok, "cancelled"} = MirrorNeuron.cancel(job_id)
    end
  end

  test "cancelling a finished job does not rewrite its outcome" do
    for status <- ["completed", "failed"] do
      job_id = "regression-finished-#{status}"

      assert {:ok, _} =
               RedisStore.persist_job(job_id, %{pending_job(job_id) | "status" => status})

      assert {:ok, "cancelled"} = MirrorNeuron.cancel(job_id)
      assert {:ok, job} = RedisStore.fetch_job(job_id)
      assert job["status"] == status
    end
  end
end

defmodule MirrorNeuron.Regression.StartedJobTest do
  @moduledoc "From `test_fetch_job.exs.script`: a started job is durable and active."
  # RuntimeCase provides one schedulable owner with fresh hardware telemetry.
  use MirrorNeuron.RuntimeCase, async: false

  import MirrorNeuron.RuntimeFixtures.Helpers, only: [wait_until: 2]

  alias MirrorNeuron.Persistence.RedisStore

  @moduletag :regression

  test "a started job is persisted with an active status and its graph" do
    job_id = "regression-started-#{System.unique_integer([:positive])}"

    {:ok, manifest} =
      MirrorNeuron.Manifest.load(%{
        "apiVersion" => "mn.workflow/v1",
        "kind" => "Workflow",
        "graph_id" => "graph-1",
        "job_name" => "Regression job",
        "type" => "batch",
        "entrypoints" => ["root"],
        "initial_inputs" => %{"root" => [%{"message" => "hello"}]},
        "flow" => %{
          "nodes" => [%{"node_id" => "root", "agent_type" => "router", "type" => "map"}],
          "edges" => []
        },
        "policies" => %{},
        "manifest_version" => "1.0"
      })

    assert {:ok, ^job_id, pid} = MirrorNeuron.Runtime.start_job(manifest, job_id: job_id)
    assert is_pid(pid)
    on_exit(fn -> MirrorNeuron.cancel(job_id) end)

    wait_until(fn -> match?({:ok, %{"status" => _}}, RedisStore.fetch_job(job_id)) end, 5_000)
    assert {:ok, job} = RedisStore.fetch_job(job_id)
    assert job["job_id"] == job_id
    assert job["graph_id"] == "graph-1"
    assert job["status"] in ["pending", "running", "paused", "completed"]
  end
end
