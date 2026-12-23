defmodule MirrorNeuron.Cluster.FederationClient do
  @moduledoc false

  alias MirrorNeuron.Cluster.{FederationChannels, FederationRegistry}
  alias MirrorNeuron.Cluster.NodeAdapter
  alias Mirrorneuron.Cluster.V1.{GetFederatedPeerRequest, ListServicesRequest}
  alias Mirrorneuron.Cluster.V1.ClusterService.Stub, as: ClusterStub

  alias Mirrorneuron.Job.V1.{
    DeleteJobRequest,
    JobRequest,
    ListJobsRequest,
    RunRequest,
    ScheduleRequest
  }

  alias Mirrorneuron.Job.V1.JobService.Stub, as: JobStub
  alias Mirrorneuron.Observability.V1.ObservabilityService.Stub, as: ObservabilityStub

  @timeout 15_000
  @probe_timeout 2_000
  @job_response_timeout 60_000
  @job_definition_timeout 120_000
  @destructive_job_timeout 300_000

  def call(node_name, function, request) when is_atom(function) do
    response = rpc_call(node_name, JobStub, function, request)
    record_response(node_name, function, response)
    response
  end

  @doc false
  def stream_job_backup(node_name, request, on_chunk) do
    with {:ok, peer} <- FederationRegistry.fetch(node_name),
         {:ok, destination} <- target(peer),
         {:ok, channel} <- connect(destination, peer) do
      try do
        case JobStub.export_job_backup(channel, request, timeout: 600_000) do
          {:ok, responses} -> relay_event_responses(node_name, responses, on_chunk)
          {:error, reason} -> relay_failure!(node_name, reason)
        end
      after
        GRPC.Stub.disconnect(channel)
      end
    else
      {:error, reason} -> unavailable!(node_name, reason)
    end
  end

  @doc false
  def stream_events(node_name, request, on_event)
      when is_binary(node_name) and is_function(on_event, 1) do
    with {:ok, peer} <- FederationRegistry.fetch(node_name),
         {:ok, target} <- target(peer),
         {:ok, channel} <- connect(target, peer) do
      try do
        case ObservabilityStub.stream_events(channel, request) do
          {:ok, responses} -> relay_event_responses(node_name, responses, on_event)
          {:error, reason} -> relay_failure!(node_name, reason)
        end
      after
        _ = GRPC.Stub.disconnect(channel)
      end
    else
      {:error, reason} -> unavailable!(node_name, reason)
    end
  end

  @doc false
  def relay_event_responses(node_name, responses, on_event)
      when is_binary(node_name) and is_function(on_event, 1) do
    responses
    |> Enum.reduce_while(:ok, fn
      {:ok, response}, :ok ->
        on_event.(response)
        {:cont, :ok}

      {:trailers, _trailers}, :ok ->
        {:cont, :ok}

      {:error, reason}, :ok ->
        {:halt, {:error, reason}}
    end)
    |> case do
      :ok -> :ok
      {:error, reason} -> relay_failure!(node_name, reason)
    end
  end

  @doc false
  def interaction_command(node_name, request),
    do: rpc_call(node_name, MirrorNeuron.Grpc.InteractionStub, :command, request)

  @doc false
  def interaction_events(node_name, request, on_event) do
    with {:ok, peer} <- FederationRegistry.fetch(node_name),
         {:ok, destination} <- target(peer),
         {:ok, channel} <- connect(destination, peer) do
      try do
        case MirrorNeuron.Grpc.InteractionStub.watch(channel, request) do
          {:ok, responses} -> relay_event_responses(node_name, responses, on_event)
          {:error, reason} -> relay_failure!(node_name, reason)
        end
      after
        GRPC.Stub.disconnect(channel)
      end
    else
      {:error, reason} -> unavailable!(node_name, reason)
    end
  end

  @doc false
  def call_cluster(node_name, function, request, metadata \\ %{}) when is_atom(function) do
    rpc_call(node_name, ClusterStub, function, request, metadata)
  end

  @doc false
  def discover_job_owner(job_id, options \\ [])

  def discover_job_owner(job_id, options) when is_binary(job_id) do
    discover_owner(job_id, :get_job, :job_id, options)
  end

  def discover_job_owner(_job_id, _options), do: nil

  @doc false
  def discover_run_owner(run_id, options \\ [])

  def discover_run_owner(run_id, options) when is_binary(run_id) do
    discover_owner(run_id, :get_run, :run_id, options)
  end

  def discover_run_owner(_run_id, _options), do: nil

  def discover_schedule_owner(schedule_id, options \\ []) do
    discover_owner(schedule_id, :get_schedule, :schedule_id, options)
  end

  def list_services(node_name, opts \\ []) when is_list(opts) do
    request = %ListServicesRequest{
      query_json: opts |> Map.new() |> Jason.encode!(),
      version: 1
    }

    node_name
    |> rpc_call(ClusterStub, :list_services, request)
    |> Map.get(:result_json)
    |> decode_services()
  end

  @doc false
  def decode_services(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"services" => services}} when is_list(services) -> services
      _ -> []
    end
  end

  def decode_services(_json), do: []

  defp rpc_call(node_name, stub, function, request, metadata \\ %{}) do
    # Snapshot reads have one budget spanning channel setup and the RPC itself.
    deadline =
      if function in [:get_node_runtime_status, :get_resource],
        do: System.monotonic_time(:millisecond) + request_timeout(function, request)

    with {:ok, peer} <- FederationRegistry.fetch(node_name),
         {:ok, target} <- target(peer) do
      result =
        try do
          invoke_unary(
            channel_key(node_name, target, peer),
            fn -> connect(target, peer, remaining_timeout(deadline, @timeout)) end,
            fn channel ->
              apply(stub, function, [
                channel,
                request,
                [
                  timeout: remaining_timeout(deadline, request_timeout(function, request)),
                  metadata: metadata
                ]
              ])
            end,
            FederationChannels,
            remaining_timeout(deadline, 20_000)
          )
        rescue
          error ->
            if availability_failure?(error) do
              MirrorNeuron.Cluster.FederationMonitor.request_failed(node_name, function, error)
            end

            reraise error, __STACKTRACE__
        catch
          :exit, {:timeout, _} ->
            raise GRPC.RPCError,
              status: :deadline_exceeded,
              message: "federated peer channel setup timed out"
        end

      case result do
        {:ok, response} ->
          response

        {:error, reason} ->
          if availability_failure?(reason) do
            unavailable!(node_name, reason, function)
          else
            raise reason
          end
      end
    else
      {:error, reason} -> unavailable!(node_name, reason, function)
    end
  end

  @doc false
  def channel_key(node_name, target, peer) do
    {node_name, to_string(NodeAdapter.self()), target,
     :crypto.hash(:sha256, Map.get(peer, "peer_auth_token", ""))}
  end

  @doc false
  def invoke_unary(
        key,
        connect,
        invoke,
        channels \\ FederationChannels,
        checkout_timeout \\ 20_000
      ) do
    with {:ok, lease, channel} <-
           FederationChannels.checkout(key, connect, channels, checkout_timeout) do
      try do
        result = invoke.(channel)

        case result do
          {:error, reason} ->
            FederationChannels.release(lease, availability_failure?(reason), channels)

          _ ->
            :ok
        end

        result
      rescue
        error ->
          FederationChannels.release(lease, availability_failure?(error), channels)
          reraise error, __STACKTRACE__
      catch
        kind, reason ->
          FederationChannels.release(lease, true, channels)
          :erlang.raise(kind, reason, __STACKTRACE__)
      after
        FederationChannels.release(lease, false, channels)
      end
    end
  end

  @doc false
  def request_timeout(function, request \\ nil)

  def request_timeout(function, _request)
      when function in [:get_node_runtime_status, :get_resource],
      do: 5_000

  def request_timeout(command, _request)
      when command in [:prepare_docker_worker, :prepare_docker_compose],
      do: 1_800_000

  def request_timeout(:prepare_runtime_model, _request), do: 1_200_000

  def request_timeout(function, _request)
      when function in [:sync_lite_llm_gateway, :remove_lite_llm_gateway_route],
      do: 120_000

  def request_timeout(function, _request) when function in [:create_job, :start_run, :retry_run],
    do: @job_definition_timeout

  def request_timeout(:relocate_job, _request), do: 600_000
  def request_timeout(:drain_node, _request), do: 35_000

  def request_timeout(:update_job, %{manifest_json: manifest})
      when is_binary(manifest) and manifest != "",
      do: @job_definition_timeout

  def request_timeout(:query_job_response, _request), do: @job_response_timeout

  def request_timeout(function, _request)
      when function in [:archive_job, :delete_job, :delete_run],
      do: @destructive_job_timeout

  def request_timeout(_function, _request), do: @timeout

  defp remaining_timeout(nil, default), do: default

  defp remaining_timeout(deadline, _default) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      raise GRPC.RPCError, status: :deadline_exceeded, message: "federated peer read timed out"
    end

    remaining
  end

  defp discover_owner(resource_id, function, field, options) do
    peers = Keyword.get(options, :peers, FederationRegistry.list())
    invoke = Keyword.get(options, :call, &call/3)

    Enum.reduce_while(peers, nil, fn peer, _owner ->
      node_name = Map.get(peer, "node_name")

      if is_binary(node_name) and String.trim(node_name) != "" do
        try do
          _response = invoke.(node_name, function, discovery_request(field, resource_id))
          {:halt, node_name}
        rescue
          error in GRPC.RPCError ->
            if error.status == GRPC.Status.not_found() or availability_failure?(error) do
              {:cont, nil}
            else
              reraise error, __STACKTRACE__
            end
        end
      else
        {:cont, nil}
      end
    end)
  end

  defp discovery_request(:job_id, job_id), do: %JobRequest{job_id: job_id, version: 1}
  defp discovery_request(:run_id, run_id), do: %RunRequest{run_id: run_id, version: 1}
  defp discovery_request(:schedule_id, id), do: %ScheduleRequest{schedule_id: id, version: 1}

  def sync_peer(node_name) do
    # This request uses the existing peer-scoped channel credential. The registry
    # additionally verifies our original credential and coordination-store identity.
    # The running node and its registered peer credential establish identity.
    # Host installation files need not exist inside Core's container. Skipping
    # this publication would leave healthy peers with their join-time hardware.
    call_cluster(
      node_name,
      :register_federated_peer,
      %Mirrorneuron.Cluster.V1.RegisterFederatedPeerRequest{
        node_name: to_string(NodeAdapter.self()),
        peer_info_json:
          Jason.encode!(MirrorNeuron.Grpc.Handlers.ClusterHandshake.node_advertisement_info()),
        peer_auth_token: MirrorNeuron.Grpc.Tokens.peer_token(node_name),
        refresh_only: true,
        version: 1
      }
    )

    response =
      call(
        node_name,
        :list_jobs,
        %ListJobsRequest{include_archived: true, page_size: 1_000, local_only: true, version: 1}
      )

    jobs = response.result_json |> decode_items()
    {:ok, _, _} = FederationRegistry.replace_projections(node_name, jobs)

    runs =
      Enum.flat_map(jobs, fn job ->
        case Map.get(job, "job_id") do
          job_id when is_binary(job_id) and job_id != "" ->
            call(node_name, :list_runs, %JobRequest{
              job_id: job_id,
              page_size: 1_000,
              version: 1
            })
            |> Map.get(:result_json)
            |> decode_items()

          _ ->
            []
        end
      end)

    {:ok, _, _} = FederationRegistry.replace_run_projections(node_name, runs)
    _ = replay_archive_tombstones(node_name)
    _ = replay_delete_tombstones(node_name)
    {:ok, %{jobs: length(jobs), runs: length(runs)}}
  rescue
    error ->
      _ = FederationRegistry.mark_projections_stale(node_name)
      {:error, error}
  end

  @doc false
  def availability_failure?(%GRPC.RPCError{status: status} = error) do
    status in [
      GRPC.Status.deadline_exceeded(),
      GRPC.Status.unauthenticated(),
      GRPC.Status.unavailable()
    ] or
      (status == GRPC.Status.internal() and closed_peer_stream?(Exception.message(error)))
  end

  def availability_failure?(_reason), do: true

  defp closed_peer_stream?(message) when is_binary(message),
    do: String.contains?(message, ":stream_error: :closed")

  @doc false
  def replay_archive_tombstones(node_name, options \\ [])

  def replay_archive_tombstones(node_name, options) when is_binary(node_name) do
    registry = Keyword.get(options, :federation_registry, FederationRegistry)
    invoke = Keyword.get(options, :call, &call/3)

    with {:ok, tombstones} <- registry.archive_tombstones(node_name) do
      outcomes =
        Enum.map(tombstones, fn tombstone ->
          replay_archive_tombstone(node_name, tombstone, registry, invoke)
        end)

      {:ok, outcomes}
    end
  end

  def replay_archive_tombstones(_node_name, _options), do: {:error, :invalid_owner_node}

  @doc false
  def replay_delete_tombstones(node_name, options \\ [])

  def replay_delete_tombstones(node_name, options) when is_binary(node_name) do
    registry = Keyword.get(options, :federation_registry, FederationRegistry)
    invoke = Keyword.get(options, :call, &call/3)

    with {:ok, tombstones} <- registry.delete_tombstones(node_name) do
      outcomes =
        Enum.map(tombstones, fn tombstone ->
          replay_delete_tombstone(node_name, tombstone, registry, invoke)
        end)

      {:ok, outcomes}
    end
  end

  def replay_delete_tombstones(_node_name, _options), do: {:error, :invalid_owner_node}

  defp replay_archive_tombstone(node_name, tombstone, registry, invoke) do
    job_id = Map.get(tombstone, "job_id")
    expected_revision = Map.get(tombstone, "expected_revision", 0)

    if is_binary(job_id) and is_integer(expected_revision) and expected_revision >= 0 do
      request = %JobRequest{
        job_id: job_id,
        expected_revision: expected_revision,
        version: 1
      }

      try do
        _response = invoke.(node_name, :archive_job, request)

        case registry.mark_job_archived(node_name, job_id) do
          {:ok, _projection} ->
            :ok = registry.clear_archive_tombstone(node_name, job_id)
            %{job_id: job_id, status: :applied}

          {:error, _reason} ->
            %{job_id: job_id, status: :pending}
        end
      rescue
        error in GRPC.RPCError ->
          if availability_failure?(error) do
            %{job_id: job_id, status: :pending}
          else
            :ok = registry.clear_archive_tombstone(node_name, job_id)
            %{job_id: job_id, status: :rejected}
          end
      end
    else
      %{job_id: job_id, status: :invalid}
    end
  end

  defp replay_delete_tombstone(node_name, tombstone, registry, invoke) do
    job_id = Map.get(tombstone, "job_id")
    expected_revision = Map.get(tombstone, "expected_revision", 0)

    if is_binary(job_id) and is_integer(expected_revision) and expected_revision >= 0 do
      request = %DeleteJobRequest{
        job_id: job_id,
        expected_revision: expected_revision,
        confirmed: true,
        version: 1
      }

      try do
        _response = invoke.(node_name, :delete_job, request)

        case registry.mark_job_deleted(node_name, job_id) do
          {:ok, _projection} ->
            :ok = registry.clear_delete_tombstone(node_name, job_id)
            %{job_id: job_id, status: :applied}

          {:error, _reason} ->
            %{job_id: job_id, status: :pending}
        end
      rescue
        error in GRPC.RPCError ->
          if availability_failure?(error) do
            %{job_id: job_id, status: :pending}
          else
            :ok = registry.clear_delete_tombstone(node_name, job_id)
            %{job_id: job_id, status: :rejected}
          end
      end
    else
      %{job_id: job_id, status: :invalid}
    end
  end

  defp connect(target, peer, timeout \\ @timeout) do
    token = Map.get(peer, "peer_auth_token", "")

    opts =
      MirrorNeuron.Grpc.SharedResponse.client_options(
        timeout: timeout,
        headers: [
          {"authorization", "Bearer #{token}"},
          {"x-mn-federation-peer", to_string(NodeAdapter.self())},
          {"x-mn-federation-hop", "1"}
        ]
      )

    GRPC.Stub.connect(target, opts)
  end

  def probe_peer(node_name) when is_binary(node_name) do
    with {:ok, peer} <- FederationRegistry.fetch(node_name),
         {:ok, target} <- target(peer),
         {:ok, channel} <- connect(target, peer, @probe_timeout) do
      try do
        case ClusterStub.get_federated_peer(
               channel,
               %GetFederatedPeerRequest{node_name: to_string(NodeAdapter.self()), version: 1},
               timeout: @probe_timeout
             ) do
          {:ok, _response} -> :ok
          {:error, reason} -> {:error, reason}
        end
      after
        _ = GRPC.Stub.disconnect(channel)
      end
    end
  rescue
    error -> {:error, error}
  end

  defp target(peer) do
    host = to_string(Map.get(peer, "grpc_host") || "") |> String.trim()
    port = Map.get(peer, "grpc_port")

    if host == "" or port in [nil, "", 0],
      do: {:error, :peer_endpoint_unavailable},
      else: {:ok, "#{host}:#{port}"}
  end

  defp record_response(node_name, function, %{result_json: json}) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"status" => "deleted", "job_id" => job_id}} when function == :delete_job ->
        FederationRegistry.mark_job_deleted(node_name, job_id)

      {:ok, %{"status" => "deleted", "run_id" => run_id}} when function == :delete_run ->
        FederationRegistry.remove_projection(node_name, run_id)

      {:ok, %{"items" => items}} when is_list(items) ->
        if Enum.all?(items, &(is_map(&1) and Map.has_key?(&1, "run_id"))) do
          FederationRegistry.put_run_projections(node_name, items)
        else
          FederationRegistry.put_projection(node_name, items)
        end

      {:ok, %{"run_id" => _} = run} ->
        FederationRegistry.put_run_projections(node_name, [run])

      {:ok, %{"job_id" => _} = job} ->
        FederationRegistry.put_projection(node_name, [job])

      _ ->
        :ok
    end
  end

  defp record_response(_node_name, _function, _response), do: :ok

  defp decode_items(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"items" => items}} when is_list(items) -> items
      _ -> []
    end
  end

  defp unavailable!(node_name, reason, operation \\ :peer_request) do
    MirrorNeuron.Cluster.FederationMonitor.request_failed(node_name, operation, reason)

    {status, message} =
      case reason do
        %GRPC.RPCError{status: 16} ->
          {:unauthenticated, "federation credentials were rejected by peer #{node_name}"}

        %GRPC.RPCError{status: 4} ->
          {:deadline_exceeded, "federated request to peer #{node_name} timed out"}

        _ ->
          {:unavailable,
           "MN_NODE_UNAVAILABLE: owner #{node_name} is unreachable (#{safe_reason(reason)})"}
      end

    raise GRPC.RPCError, status: status, message: message
  end

  defp relay_failure!(node_name, reason) do
    if availability_failure?(reason), do: unavailable!(node_name, reason), else: raise(reason)
  end

  defp safe_reason(%GRPC.RPCError{status: status}), do: "grpc_status_#{status}"
  defp safe_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp safe_reason(_reason), do: "peer_call_failed"
end
