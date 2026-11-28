defmodule MirrorNeuron.Grpc.FederatedJobRPCTest do
  use MirrorNeuron.GrpcRuntimeCase

  alias MirrorNeuron.Cluster.{FederationClient, FederationRegistry}
  alias MirrorNeuron.Persistence.RedisStore
  alias Mirrorneuron.Cluster.V1, as: Cluster
  alias Mirrorneuron.Cluster.V1.ClusterService.Stub, as: ClusterStub
  alias Mirrorneuron.Job.V1, as: Job
  alias Mirrorneuron.Job.V1.JobService.Stub, as: Jobs
  alias Mirrorneuron.Observability.V1.{EventResponse, StreamEventsRequest}
  alias Mirrorneuron.Observability.V1.ObservabilityService.Stub, as: Events

  @owner "runtime@loopback-peer"
  @token "fixture-peer-only-credential"

  defmodule PeerState do
    def get!(stream) do
      state = Agent.get(__MODULE__, & &1)

      if not MirrorNeuron.Grpc.Auth.authorized?(stream, state.token) or
           MirrorNeuron.Grpc.Auth.federation_hop(stream) != 1 do
        raise GRPC.RPCError, status: :unauthenticated, message: "missing scoped peer request"
      end

      if not state.online,
        do: raise(GRPC.RPCError, status: :unavailable, message: "fixture owner is offline")

      state
    end
  end

  defmodule PeerJobs do
    use GRPC.Server, service: Mirrorneuron.Job.V1.JobService.Service

    def list_jobs(%{local_only: true}, stream),
      do: reply(%{"items" => PeerState.get!(stream).jobs})

    def list_runs(request, stream) do
      runs = Enum.filter(PeerState.get!(stream).runs, &(&1["job_id"] == request.job_id))
      reply(%{"job_id" => request.job_id, "items" => runs})
    end

    def get_job(request, stream) do
      job = fetch!(PeerState.get!(stream).jobs, "job_id", request.job_id)
      reply(Map.put(job, "description", "fresh owner detail"))
    end

    def get_run(request, stream),
      do: reply(fetch!(PeerState.get!(stream).runs, "run_id", request.run_id))

    def archive_job(request, stream), do: mutate(request, stream, "archived")
    def delete_job(%{confirmed: true} = request, stream), do: mutate(request, stream, "deleted")

    defp mutate(request, stream, status) do
      state = PeerState.get!(stream)
      job = fetch!(state.jobs, "job_id", request.job_id)

      if request.expected_revision != job["revision"],
        do: raise(GRPC.RPCError, status: :failed_precondition, message: "revision changed")

      updated = job |> Map.put("status", status) |> Map.update!("revision", &(&1 + 1))

      Agent.update(PeerState, fn value ->
        jobs =
          if status == "deleted",
            do: List.delete(value.jobs, job),
            else: List.replace_at(value.jobs, Enum.find_index(value.jobs, &(&1 == job)), updated)

        %{value | jobs: jobs}
      end)

      reply(updated)
    end

    defp fetch!(items, key, id) do
      Enum.find(items, &(&1[key] == id)) ||
        raise GRPC.RPCError, status: :not_found, message: "missing owner record"
    end

    defp reply(data), do: %Job.JsonResponse{result_json: Jason.encode!(data), version: 1}
  end

  defmodule PeerCluster do
    use GRPC.Server, service: Mirrorneuron.Cluster.V1.ClusterService.Service

    def register_federated_peer(%{refresh_only: true} = request, stream) do
      _ = PeerState.get!(stream)

      %Cluster.RegisterFederatedPeerResponse{
        node_name: request.node_name,
        status: "refreshed",
        version: 1
      }
    end

    for {method, response} <- [
          set_node_maintenance: Cluster.SetNodeMaintenanceResponse,
          get_node_drain_status: Cluster.GetNodeDrainStatusResponse,
          cancel_node_drain: Cluster.CancelNodeDrainResponse
        ] do
      def unquote(method)(request, stream) do
        state = PeerState.get!(stream)
        send(state.observer, {:peer_call, unquote(method), request})

        struct!(unquote(response),
          result_json: Jason.encode!(%{"node" => request.node_name, "source" => "owner"}),
          version: 1
        )
      end
    end
  end

  defmodule PeerEvents do
    use GRPC.Server, service: Mirrorneuron.Observability.V1.ObservabilityService.Service

    def stream_events(request, stream) do
      _ = PeerState.get!(stream)

      event = %{
        "job_id" => request.job_id,
        "channel" => request.channel,
        "sequence" => 4,
        "type" => "owner_event"
      }

      event = if request.after_sequence == 5, do: Map.delete(event, "sequence"), else: event
      GRPC.Server.send_reply(stream, %EventResponse{event_json: Jason.encode!(event), version: 1})
    end
  end

  setup %{root: root, id: id} do
    override_env("MN_HOME", Path.join(root, "home"))
    MirrorNeuron.RedisStoreCase.suspend_process(MirrorNeuron.Cluster.FederationMonitor)

    owner_jobs =
      for job <- [id, "delete-#{id}"],
          do: %{"job_id" => job, "status" => "active", "revision" => 3, "owner_node" => @owner}

    run = "remote-run-#{id}"

    owner_runs = [
      %{"job_id" => id, "run_id" => run, "status" => "running", "owner_node" => @owner}
    ]

    initial = %{online: true, jobs: owner_jobs, runs: owner_runs, token: @token, observer: self()}

    start_supervised!(%{
      id: PeerState,
      start: {Agent, :start_link, [fn -> initial end, [name: PeerState]]}
    })

    servers = [PeerJobs, PeerCluster, PeerEvents]
    {:ok, _, port} = GRPC.Server.start(servers, 0, ip: {127, 0, 0, 1})
    on_exit(fn -> GRPC.Server.stop(servers) end)

    assert {:ok, _, _} =
             FederationRegistry.register(
               @owner,
               %{
                 "coordination_store" => %{"identity" => "fixture-peer-store"},
                 "grpc_host" => "127.0.0.1",
                 "grpc_port" => port
               },
               @token
             )

    %{remote_run: run}
  end

  test "owner projections survive an outage and replay destructive requests only at the owner", %{
    channel: channel,
    rpc: rpc,
    id: id,
    remote_run: run
  } do
    assert {:ok, %{jobs: 2, runs: 1}} = FederationClient.sync_peer(@owner)
    lookup = %Job.JobRequest{job_id: id, version: 1, expected_revision: 3}

    assert %{"description" => "fresh owner detail", "owner_node" => @owner} =
             Jobs.get_job(channel, lookup, rpc) |> result()

    assert %{"items" => [%{"run_id" => ^run}]} = Jobs.list_runs(channel, lookup, rpc) |> result()

    assert %{"run_id" => ^run} =
             Jobs.get_run(channel, %Job.RunRequest{run_id: run, version: 1}, rpc) |> result()

    Agent.update(PeerState, &%{&1 | online: false})

    assert %{"job_id" => ^id, "owner_node" => @owner} =
             cached = Jobs.get_job(channel, lookup, rpc) |> result()

    assert cached["projection_level"] == "summary"
    assert %{"items" => [%{"run_id" => ^run}]} = Jobs.list_runs(channel, lookup, rpc) |> result()
    assert %{"status" => "archive_pending"} = Jobs.archive_job(channel, lookup, rpc) |> result()

    delete_id = "delete-#{id}"
    delete = %Job.DeleteJobRequest{job_id: delete_id, expected_revision: 3, version: 1}
    assert {:error, error} = Jobs.delete_job(channel, delete, rpc)
    assert error.status == GRPC.Status.failed_precondition()

    assert %{"status" => "delete_pending"} =
             Jobs.delete_job(channel, %{delete | confirmed: true}, rpc) |> result()

    assert {:ok, false} = RedisStore.job_definition_exists?(id)
    assert {:ok, false} = RedisStore.job_definition_exists?(delete_id)

    Agent.update(PeerState, &%{&1 | online: true})

    assert {:ok, [%{job_id: ^id, status: :applied}]} =
             FederationClient.replay_archive_tombstones(@owner)

    assert {:ok, [%{job_id: ^delete_id, status: :applied}]} =
             FederationClient.replay_delete_tombstones(@owner)

    assert {:ok, []} = FederationRegistry.archive_tombstones(@owner)
    assert {:ok, []} = FederationRegistry.delete_tombstones(@owner)

    assert %{"status" => "archived", "revision" => 4} =
             Jobs.get_job(channel, lookup, rpc) |> result()
  end

  test "remote node control and protected event reads retain owner scope", %{
    channel: channel,
    rpc: rpc,
    remote_run: run
  } do
    assert {:ok, %{jobs: 2, runs: 1}} = FederationClient.sync_peer(@owner)
    request = %StreamEventsRequest{job_id: run, channel: "errors", version: 1}
    assert {:ok, stream} = Events.stream_events(channel, request, rpc)
    assert [{:ok, %EventResponse{event_json: body}}] = Enum.to_list(stream)
    assert %{"job_id" => ^run, "channel" => "errors", "sequence" => 4} = Jason.decode!(body)
    assert {:error, error} = Events.stream_events(channel, %{request | after_sequence: 5}, rpc)
    assert error.status == GRPC.Status.failed_precondition()

    for {operation, request} <- [
          set_node_maintenance: %Cluster.SetNodeMaintenanceRequest{
            node_name: @owner,
            enabled: true,
            version: 1
          },
          get_node_drain_status: %Cluster.GetNodeDrainStatusRequest{node_name: @owner, version: 1},
          cancel_node_drain: %Cluster.CancelNodeDrainRequest{
            node_name: @owner,
            mark_eligible: true,
            version: 1
          }
        ] do
      assert %{"source" => "owner", "node" => @owner} =
               apply(ClusterStub, operation, [channel, request, rpc]) |> result()

      assert_receive {:peer_call, ^operation, ^request}
    end
  end

  defp result(response) do
    assert {:ok, %{result_json: body, version: 1}} = response
    Jason.decode!(body)
  end
end
