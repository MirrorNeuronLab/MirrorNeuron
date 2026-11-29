defmodule MirrorNeuron.Grpc.Handlers.Job.Remote do
  @moduledoc "Owner forwarding, single-hop fencing and deferred federation operations."

  alias MirrorNeuron.Grpc.Handlers.Job.Encoding
  alias MirrorNeuron.Cluster.FederatedJobRouting
  alias MirrorNeuron.Cluster.FederationClient
  alias MirrorNeuron.Cluster.FederationRegistry

  alias MirrorNeuron.Runtime.StableJob.Queries

  @read_fallback_statuses [GRPC.Status.unavailable(), GRPC.Status.deadline_exceeded()]

  def forward_archive_or_queue(owner, request, stream) do
    try do
      forward_call(owner, :archive_job, request, stream)
    rescue
      error in GRPC.RPCError ->
        if FederationClient.availability_failure?(error) do
          case FederationRegistry.queue_archive_tombstone(
                 owner,
                 request.job_id,
                 request.expected_revision
               ) do
            {:ok, tombstone} ->
              Encoding.response(%{
                "job_id" => request.job_id,
                "owner_node" => owner,
                "status" => "archive_pending",
                "archive_tombstone" => tombstone
              })

            error ->
              Encoding.respond(error)
          end
        else
          reraise error, __STACKTRACE__
        end
    end
  end

  def forward_delete_or_queue(_owner, %{confirmed: false}, _stream),
    do: Encoding.respond({:error, :confirmation_required})

  def forward_delete_or_queue(owner, request, stream) do
    try do
      response = forward_call(owner, :delete_job, request, stream)
      _ = FederationRegistry.clear_delete_tombstone(owner, request.job_id)
      response
    rescue
      error in GRPC.RPCError ->
        if FederationClient.availability_failure?(error) do
          case FederationRegistry.queue_delete_tombstone(
                 owner,
                 request.job_id,
                 request.expected_revision
               ) do
            {:ok, tombstone} ->
              Encoding.response(%{
                "job_id" => request.job_id,
                "owner_node" => owner,
                "status" => "delete_pending",
                "delete_tombstone" => tombstone
              })

            error ->
              Encoding.respond(error)
          end
        else
          reraise error, __STACKTRACE__
        end
    end
  end

  def remote_job_owner(job_id), do: FederatedJobRouting.job_owner(job_id)

  def remote_run_owner(run_id), do: FederatedJobRouting.run_owner(run_id)

  def remote_read(resource_id, owner_lookup, function, request, stream) do
    case owner_lookup.(resource_id) do
      nil ->
        Encoding.respond({:error, :not_found})

      owner ->
        owner_read(owner, function, request, stream, fn ->
          case FederationRegistry.projection(resource_id) do
            %{"owner_node" => ^owner} = projection -> Encoding.response(projection)
            _ -> nil
          end
        end)
    end
  end

  def remote_runs_read(owner, request, stream) do
    owner_read(owner, :list_runs, request, stream, fn ->
      runs =
        FederationRegistry.run_projections()
        |> Enum.filter(&(&1["owner_node"] == owner and &1["job_id"] == request.job_id))

      opts = [page_size: Encoding.page_size(request.page_size), page_token: request.page_token]

      case Queries.paginate_runs(runs, request.job_id, opts) do
        {:ok, items, token} ->
          Encoding.response(%{
            "job_id" => request.job_id,
            "items" => items,
            "next_page_token" => token
          })

        error ->
          Encoding.respond(error)
      end
    end)
  end

  defp owner_read(owner, function, request, stream, cached) do
    ensure_first_hop!(stream)

    case FederationRegistry.fetch(owner) do
      {:ok, %{"peer_available" => false}} ->
        cached.() ||
          raise GRPC.RPCError, status: :unavailable, message: "MN_NODE_UNAVAILABLE: #{owner}"

      _ ->
        try do
          FederationClient.call(owner, function, request)
        rescue
          error in GRPC.RPCError ->
            if error.status in @read_fallback_statuses do
              cached.() || reraise error, __STACKTRACE__
            else
              reraise error, __STACKTRACE__
            end
        end
    end
  end

  def forward_call(owner, function, request, stream) do
    ensure_first_hop!(stream)

    if function in [:create_job, :update_job] and
         match?({:ok, _}, FederationRegistry.fetch(owner)) do
      MirrorNeuron.Artifacts.FederatedDefinition.transfer!(request.manifest_json, :publish)
    end

    FederationClient.call(owner, function, request)
  end

  defp ensure_first_hop!(stream) do
    if MirrorNeuron.Grpc.Auth.federation_hop(stream) > 0 do
      raise GRPC.RPCError,
        status: GRPC.Status.failed_precondition(),
        message: "MN_FEDERATION_LOOP: forwarded request cannot be forwarded again"
    end
  end
end
