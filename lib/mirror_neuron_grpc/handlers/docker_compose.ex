defmodule MirrorNeuron.Grpc.Handlers.DockerCompose do
  @moduledoc false

  alias MirrorNeuron.Grpc.Handlers.NativeOwner
  alias MirrorNeuron.ModelServices

  def prepare_docker_compose(request, stream) do
    result =
      NativeOwner.dispatch(request.node_name, :prepare_docker_compose, request, stream, fn ->
        ModelServices.prepare_docker_compose_on_node(request.node_name, request)
      end)

    unwrap(result)
  end

  def get_docker_compose_status(request, _stream) do
    dispatch(&ModelServices.docker_compose_status_on_node/2, nil, request)
  end

  def cleanup_docker_compose(request, _stream) do
    dispatch(&ModelServices.cleanup_docker_compose_on_node/2, nil, request)
  end

  defp dispatch(fun, node_name, request) do
    unwrap(fun.(node_name, request))
  end

  defp unwrap(result) do
    case result do
      {:ok, response} ->
        response

      {:error, reason} ->
        raise GRPC.RPCError, status: :failed_precondition, message: to_string(reason)
    end
  end
end
