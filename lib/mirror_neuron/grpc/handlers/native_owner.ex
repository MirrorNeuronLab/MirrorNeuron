defmodule MirrorNeuron.Grpc.Handlers.NativeOwner do
  @moduledoc false
  alias MirrorNeuron.Cluster.{FederationClient, FederationRegistry, NodeAdapter}
  alias MirrorNeuron.Grpc.Auth

  # Only Core resolves the peer address and supplies its federation credential.
  def dispatch(node, command, request, stream, local) do
    if is_binary(node) and node != "" and node != to_string(NodeAdapter.self()) and
         match?({:ok, _}, FederationRegistry.fetch(node)) do
      if Auth.federation_hop(stream) > 0 do
        raise GRPC.RPCError,
          status: GRPC.Status.failed_precondition(),
          message: "MN_FEDERATION_LOOP: forwarded request cannot be forwarded again"
      end

      {:ok, FederationClient.call_cluster(node, command, request)}
    else
      local.()
    end
  end
end
