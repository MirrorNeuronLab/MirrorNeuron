defmodule MirrorNeuron.Grpc.ClusterRPCTest do
  use MirrorNeuron.GrpcRuntimeCase

  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.ServiceRegistry
  alias Mirrorneuron.Cluster.V1, as: Cluster
  alias Mirrorneuron.Cluster.V1.ClusterService.Stub

  test "peer registry accepts only a distinct store and rejects stale refresh after removal", %{
    root: root,
    channel: channel,
    rpc: rpc
  } do
    override_env("MN_HOME", Path.join(root, "mn-home"))
    MirrorNeuron.RedisStoreCase.suspend_process(MirrorNeuron.Cluster.FederationMonitor)
    node_name = "runtime@peer-fixture"
    {:ok, local_store} = RedisStore.coordination_store_status()
    peer = %{"grpc_host" => "127.0.0.1", "grpc_port" => 1, "coordination_store" => local_store}

    register = %Cluster.RegisterFederatedPeerRequest{
      node_name: node_name,
      peer_info_json: Jason.encode!(peer),
      peer_auth_token: "peer-only-fixture-credential",
      version: 1
    }

    assert {:error, error} = Stub.register_federated_peer(channel, register, rpc)
    assert error.status == GRPC.Status.failed_precondition()

    peer = put_in(peer, ["coordination_store", "identity"], "separate-peer-store")
    register = %{register | peer_info_json: Jason.encode!(peer)}

    assert {:ok, %{status: "registered", local_peer_auth_token: token}} =
             Stub.register_federated_peer(channel, register, rpc)

    assert token != register.peer_auth_token

    assert {:ok, %{status: "already_registered"}} =
             Stub.register_federated_peer(channel, %{register | refresh_only: true}, rpc)

    assert {:error, error} =
             Stub.register_federated_peer(
               channel,
               %{register | peer_auth_token: "conflicts"},
               rpc
             )

    assert error.status == GRPC.Status.already_exists()

    lookup = %Cluster.GetFederatedPeerRequest{node_name: node_name, version: 1}
    assert {:ok, %{peer_json: body}} = Stub.get_federated_peer(channel, lookup, rpc)
    assert %{"node_name" => ^node_name, "peer_available" => true} = public = Jason.decode!(body)
    refute Map.has_key?(public, "peer_auth_token")

    assert {:ok, %{status: "removed"}} =
             Stub.remove_federated_peer(
               channel,
               %Cluster.RemoveFederatedPeerRequest{node_name: node_name, version: 1},
               rpc
             )

    assert {:error, error} = Stub.get_federated_peer(channel, lookup, rpc)
    assert error.status == GRPC.Status.not_found()

    assert {:error, error} =
             Stub.register_federated_peer(channel, %{register | refresh_only: true}, rpc)

    assert error.status == GRPC.Status.not_found()
  end

  test "maintenance and drain update the same node admission state", %{channel: channel, rpc: rpc} do
    name = to_string(node())
    status = %Cluster.GetNodeDrainStatusRequest{node_name: name, version: 1}

    assert %{"status" => "healthy", "scheduling_eligible" => true} =
             Stub.get_node_drain_status(channel, status, rpc) |> result()

    maintenance = %Cluster.SetNodeMaintenanceRequest{
      node_name: name,
      enabled: true,
      reason: "fixture maintenance",
      version: 1
    }

    assert %{"status" => "maintenance", "scheduling_eligible" => false} =
             Stub.set_node_maintenance(channel, maintenance, rpc) |> result()

    assert %{"maintenance" => %{"enabled" => true, "reason" => "fixture maintenance"}} =
             Stub.get_node_drain_status(channel, status, rpc) |> result()

    assert %{"status" => "healthy", "scheduling_eligible" => true} =
             Stub.set_node_maintenance(channel, %{maintenance | enabled: false}, rpc) |> result()

    request = %Cluster.DrainNodeRequest{
      node_name: name,
      reason: "fixture drain",
      deadline_ms: 5_000,
      version: 1
    }

    assert %{"node" => ^name, "status" => "complete", "actions" => actions, "operation_id" => op} =
             Stub.drain_node(channel, request, rpc) |> result()

    assert match?([%{"status" => "complete", "scheduling_eligible" => false}], actions),
           inspect(MirrorNeuron.operation(op))

    assert %{"scheduling_eligible" => false} =
             Stub.get_node_drain_status(channel, status, rpc) |> result()

    cancel = %Cluster.CancelNodeDrainRequest{node_name: name, mark_eligible: true, version: 1}

    assert %{"status" => "cancelled", "scheduling_eligible" => true} =
             Stub.cancel_node_drain(channel, cancel, rpc) |> result()

    reconcile = %Cluster.ReconcileNodeRequest{node_name: name, dry_run: true, version: 1}

    assert %{"checked" => 0, "jobs" => []} =
             Stub.reconcile_node(channel, reconcile, rpc) |> result()

    assert %{"status" => "healthy", "scheduling_eligible" => true} =
             Stub.get_node_drain_status(channel, status, rpc) |> result()
  end

  test "service discovery filters unhealthy providers and preflight distinguishes missing requirements",
       %{id: id, channel: channel, rpc: rpc} do
    service = %{
      "id" => "passing",
      "name" => "sample-api",
      "job_id" => id,
      "agent_id" => "provider",
      "node" => to_string(node()),
      "tags" => ["sample"]
    }

    assert {:ok, _} = ServiceRegistry.register(service)

    assert {:ok, _} =
             ServiceRegistry.register(
               Map.merge(service, %{"id" => "unhealthy", "status" => "critical"})
             )

    query = Jason.encode!(Map.take(service, ~w(name job_id agent_id node tags)))

    assert %{"services" => services} =
             Stub.list_services(
               channel,
               %Cluster.ListServicesRequest{query_json: query, version: 1},
               rpc
             )
             |> result()

    assert Enum.sort(Enum.map(services, & &1["id"])) == ["passing", "unhealthy"]

    assert %{"services" => [%{"id" => "passing"}]} =
             Stub.resolve_service(
               channel,
               %Cluster.ResolveServiceRequest{name: "sample-api", query_json: query, version: 1},
               rpc
             )
             |> result()

    check = %Cluster.CheckServicesRequest{version: 1}

    assert %{"ok" => true} =
             Stub.check_services(
               channel,
               %{
                 check
                 | services_json: ~s([{"name":"sample-api"},{"name":"optional","required":false}])
               },
               rpc
             )
             |> result()

    assert %{"ok" => false} =
             Stub.check_services(
               channel,
               %{check | services_json: ~s([{"name":"required-missing"}])},
               rpc
             )
             |> result()

    assert {:error, error} = Stub.check_services(channel, %{check | services_json: "["}, rpc)
    assert error.status == GRPC.Status.invalid_argument()
  end

  test "resource limits persist and control-only operations require identity", %{
    channel: channel,
    rpc: rpc
  } do
    change = %Cluster.SetResourceRequest{resource_json: ~s({"cpu":50,"disk":75}), version: 1}
    assert {:ok, %{resource_json: body, version: 1}} = Stub.set_resource(channel, change, rpc)
    assert %{"limits" => %{"cpu" => 50, "disk" => 75, "gpu" => 100}} = Jason.decode!(body)

    assert {:ok, %{resource_json: body}} =
             Stub.get_resource(channel, %Cluster.GetResourceRequest{version: 1}, rpc)

    assert %{"limits" => %{"cpu" => 50}, "retry_checkpoint_storage" => _} = Jason.decode!(body)

    for operation <- ["node_admission", "workflow_budget"] do
      request = %{change | resource_json: Jason.encode!(%{"operation" => operation})}
      assert {:error, error} = Stub.set_resource(channel, request, timeout: 5_000)
      assert error.status == GRPC.Status.unauthenticated()
      assert {:error, error} = Stub.set_resource(channel, request, rpc)
      assert error.status == GRPC.Status.invalid_argument()
    end

    assert {:error, error} = Stub.set_resource(channel, %{change | resource_json: "{"}, rpc)
    assert error.status == GRPC.Status.invalid_argument()

    assert {:ok, %{summary_json: body}} =
             Stub.get_system_summary(channel, %Cluster.GetSystemSummaryRequest{version: 1}, rpc)

    assert %{"identity" => %{}, "jobs" => [], "metrics" => %{"jobs" => %{"total" => 0}}} =
             Jason.decode!(body)
  end

  defp result(reply) do
    assert {:ok, %{version: 1, result_json: body}} = reply
    Jason.decode!(body)
  end
end
