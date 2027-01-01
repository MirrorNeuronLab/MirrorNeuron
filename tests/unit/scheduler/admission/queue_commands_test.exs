defmodule MirrorNeuron.Runtime.QueueCommandsTest do
  use MirrorNeuron.RuntimeCase, async: false
  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Runtime.{NodeAdmission, QueueReconciliation}

  setup do
    # Explicit transitions own this temporary queue, including the period
    # between admission and writing the durable job record.
    admission = Process.whereis(NodeAdmission)
    if admission, do: :sys.suspend(admission)
    on_exit(fn -> if admission && Process.alive?(admission), do: :sys.resume(admission) end)
    :ok
  end

  defp job(id) do
    %{
      "job_id" => id,
      "stable_job_id" => "stable-" <> id,
      "job_name" => id,
      "manifest" => %{},
      "submitted_at" => MirrorNeuron.Runtime.timestamp(),
      "admission" => %{"owner_node" => NodeAdmission.node_name()}
    }
  end

  defp queued do
    assert {:ok, %{"state" => "preparing"}} = NodeAdmission.submit(job("holder"))
    assert {:ok, %{"state" => "queued"}} = NodeAdmission.submit(job("waiting"))

    assert {:ok, _} =
             RedisStore.persist_job("waiting", Map.put(job("waiting"), "status", "queued"))

    assert {:ok, schedule} = QueueReconciliation.sync_schedule("waiting")
    schedule
  end

  test "deferral replaces only the matching queue revision and stale cancellation cannot remove it" do
    schedule = queued()
    revision = Map.fetch!(schedule, "revision")
    future = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()
    assert {:error, :revision_mismatch} = NodeAdmission.defer("waiting", future, revision + 1)
    assert {:ok, deferred} = NodeAdmission.defer("waiting", future, revision)
    assert deferred["revision"] > revision
    assert deferred["not_before"] == future
    assert deferred["target_run_id"] == "waiting"
    assert {:error, :revision_mismatch} = NodeAdmission.cancel("waiting", revision)
    assert {:ok, %{"status" => "queued"}} = RedisStore.fetch_job("waiting")
    assert :ok = NodeAdmission.cancel("waiting", deferred["revision"], "cancel-1")

    assert {:ok,
            %{
              "status" => "cancelled",
              "run_control" => %{"request_id" => "cancel-1", "cleanup" => "complete"}
            }} =
             RedisStore.fetch_job("waiting")

    assert {:ok, %{"state" => "unreserved"}} = NodeAdmission.receipt("waiting")
    assert NodeAdmission.claimed?("holder")
  end

  test "commands cannot turn a running job back into a queued one" do
    assert {:ok, _} = RedisStore.persist_job("live", Map.put(job("live"), "status", "running"))
    future = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()
    assert {:error, :run_already_admitted} = NodeAdmission.defer("live", future)
    assert {:error, :run_already_admitted} = NodeAdmission.cancel("live")
    assert {:ok, %{"status" => "running"}} = RedisStore.fetch_job("live")
    assert {:error, :invalid_admission_policy} = NodeAdmission.reserve(job("live"), "bypass")

    for time <- [nil, "invalid", "2001-01-01T00:00:00Z"] do
      assert {:error, "Choose a future date and time."} = NodeAdmission.defer("live", time)
    end
  end

  test "native drain confirmation is mandatory before retiring outstanding reader tokens" do
    assert {:ok, %{"generation" => generation}} = NodeAdmission.submit(job("holder"))
    token = String.duplicate("a", 32)

    assert {:ok, _} =
             NodeAdmission.command(%{
               "operation" => "node_admission",
               "action" => "request_acquire",
               "run_id" => "holder",
               "generation" => generation,
               "token" => token
             })

    key = :native_sdk_grpc_native_resource_client
    previous = Application.fetch_env!(:mirror_neuron, key)
    on_exit(fn -> Application.put_env(:mirror_neuron, key, previous) end)

    for {status, expected} <- [
          {"busy", {:error, :node_requests_active}},
          {"unknown", {:error, :invalid_native_drain_result}},
          {"drained", :ok}
        ] do
      Application.put_env(:mirror_neuron, key, fn _, rpc, _ ->
        assert %{
                 "operation" => "drain_terminal_requests",
                 "tokens" => [^token],
                 "run_id" => "holder"
               } =
                 Jason.decode!(rpc.resource_json)

        {:ok,
         %Mirrorneuron.Cluster.V1.SetResourceResponse{
           resource_json: Jason.encode!(%{"status" => status}),
           version: 1
         }}
      end)

      assert QueueReconciliation.drain_requests("holder") == expected
      assert {:ok, snapshot} = NodeAdmission.snapshot()
      assert Map.has_key?(snapshot["requests"], token) == (status != "drained")
    end
  end

  test "automatic port labels are scoped by worker and explicit ports stay fixed" do
    ports = [%{"label" => "http", "port" => "auto"}, %{"label" => "admin", "port" => 9000}]
    nodes = for id <- ["a", "b"], do: %{node_id: id, config: %{}, resources: %{"ports" => ports}}

    allocation = %{
      "ports" => [
        %{"node_id" => "b", "label" => "http", "port" => 8002},
        %{"node_id" => "a", "label" => "http", "port" => 8001}
      ]
    }

    pinned = NodeAdmission.pin(%{nodes: nodes, policies: %{}, metadata: %{}}, 4, allocation)

    assert Enum.map(pinned.nodes, fn node -> Enum.map(node.resources["ports"], & &1["port"]) end) ==
             [[8001, 9000], [8002, 9000]]

    assert Enum.all?(
             pinned.nodes,
             &(&1.config["environment"]["MN_NODE_RESERVATION_GENERATION"] == "4")
           )
  end
end
