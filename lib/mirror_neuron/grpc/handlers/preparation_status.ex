defmodule MirrorNeuron.Grpc.Handlers.PreparationStatus do
  @moduledoc """
  Reads one model preparation's progress from the node that performs it.

  A caller names the preparation and its node in `GetResource` headers. This is
  a read, so a Core or host that does not know the headers never starts work.
  """

  alias MirrorNeuron.Cluster.{FederationClient, FederationRegistry, NodeAdapter}
  alias MirrorNeuron.Grpc.Auth
  alias MirrorNeuron.ModelServices.Requests
  alias MirrorNeuron.NativeSdkClient
  alias Mirrorneuron.Cluster.V1.ClusterService.Stub
  alias Mirrorneuron.Cluster.V1.GetResourceRequest

  @id_header "x-mn-preparation-id"
  @node_header "x-mn-preparation-node"
  @timeout 5_000

  @doc "Returns `:none` for an ordinary resource read."
  def fetch(stream) do
    case Auth.header(stream, @id_header) do
      nil -> :none
      id -> {:ok, read(id, Auth.header(stream, @node_header) || "", stream)}
    end
  end

  defp read(id, node, stream) do
    Auth.authorize_identity!(stream)

    unless id =~ ~r/\A[0-9a-f]{32}\z/ do
      raise GRPC.RPCError,
        status: GRPC.Status.invalid_argument(),
        message: "invalid preparation ID"
    end

    response =
      cond do
        node in ["", to_string(NodeAdapter.self())] -> from_host(id)
        Auth.federation_hop(stream) > 0 -> fail!("MN_FEDERATION_LOOP: owner changed")
        match?({:ok, _}, FederationRegistry.fetch(node)) -> from_peer(node, id)
        true -> fail!("runtime node #{node} is not connected")
      end

    # Only the requested preparation leaves its node.
    with {:ok, %{"preparations" => %{^id => %{} = preparation}}} <-
           Jason.decode(response.resource_json) do
      %{"preparations" => %{id => preparation}}
    else
      _ -> %{"preparations" => %{}}
    end
  end

  defp from_peer(node, id) do
    FederationClient.call_cluster(node, :get_resource, request(), %{
      @id_header => id,
      @node_header => node
    })
  end

  defp from_host(id) do
    rpc = fn channel, request, options ->
      metadata = options |> Keyword.get(:metadata, %{}) |> Map.put(@id_header, id)
      Stub.get_resource(channel, request, Keyword.put(options, :metadata, metadata))
    end

    with {:ok, target} <- Requests.native_sdk_grpc_target(),
         {:ok, response} <- NativeSdkClient.call_shared(target, request(), @timeout, rpc) do
      response
    else
      {:error, %GRPC.RPCError{} = error} -> raise error
      {:error, reason} when is_binary(reason) -> fail!(reason)
      {:error, reason} -> fail!("native SDK is unavailable: #{inspect(reason)}")
    end
  end

  defp request, do: %GetResourceRequest{version: 1}

  defp fail!(message),
    do: raise(GRPC.RPCError, status: GRPC.Status.failed_precondition(), message: message)
end
