defmodule MirrorNeuron.Grpc.Handlers.DockerWorker do
  @moduledoc false

  alias MirrorNeuron.Grpc.Handlers.NativeOwner
  alias MirrorNeuron.ModelServices

  def prepare_docker_worker(request, stream) do
    result =
      NativeOwner.dispatch(request.node_name, :prepare_docker_worker, request, stream, fn ->
        ModelServices.prepare_docker_worker_on_node(request.node_name, request)
      end)

    unwrap(result)
  end

  def cleanup_docker_worker(request, _stream) do
    dispatch(&ModelServices.cleanup_docker_worker_on_node/2, nil, request)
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
