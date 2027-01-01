defmodule MirrorNeuron.ModelServices.TransportContractTest do
  use ExUnit.Case, async: false
  alias MirrorNeuron.ModelServices.Transport
  alias Mirrorneuron.Cluster.V1

  defmodule Server do
    use GRPC.Server, service: Mirrorneuron.Cluster.V1.ClusterService.Service

    for {method, response} <- [
          prepare_docker_worker: V1.PrepareDockerWorkerResponse,
          cleanup_docker_worker: V1.CleanupDockerWorkerResponse,
          prepare_docker_compose: V1.PrepareDockerComposeResponse,
          get_docker_compose_status: V1.DockerComposeStatusResponse,
          cleanup_docker_compose: V1.CleanupDockerComposeResponse,
          prepare_runtime_model: V1.SetResourceResponse,
          sync_lite_llm_gateway: V1.SetResourceResponse,
          remove_lite_llm_gateway_route: V1.SetResourceResponse,
          set_resource: V1.SetResourceResponse
        ] do
      def unquote(method)(%{version: 1}, _stream) do
        struct!(unquote(response), version: 1)
      end

      def unquote(method)(_, _stream) do
        raise GRPC.RPCError.exception(:failed_precondition, unquote(Atom.to_string(method)))
      end
    end
  end

  defmodule Endpoint do
    use GRPC.Endpoint
    run(Server)
  end

  setup_all do
    {:ok, socket} = :gen_tcp.listen(0, active: false, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)

    start_supervised!(
      {GRPC.Server.Supervisor,
       endpoint: Endpoint, port: port, start_server: true, ip: {127, 0, 0, 1}}
    )

    %{target: "127.0.0.1:#{port}"}
  end

  test "native model rejections preserve the original gRPC status rather than becoming unavailable",
       %{target: target} do
    assert {:error, %GRPC.RPCError{status: status, message: "prepare_runtime_model"}} =
             Transport.grpc_prepare_runtime_model(
               target,
               %V1.SetResourceRequest{version: 2},
               2000
             )

    assert status == GRPC.Status.failed_precondition()

    assert {:ok, %V1.SetResourceResponse{version: 1}} =
             Transport.grpc_prepare_runtime_model(
               target,
               %V1.SetResourceRequest{version: 1},
               2000
             )
  end

  for {operation, method, request, response} <- [
        {:grpc_prepare_docker_worker, "prepare_docker_worker", V1.PrepareDockerWorkerRequest,
         V1.PrepareDockerWorkerResponse},
        {:grpc_cleanup_docker_worker, "cleanup_docker_worker", V1.CleanupDockerWorkerRequest,
         V1.CleanupDockerWorkerResponse},
        {:grpc_prepare_docker_compose, "prepare_docker_compose", V1.PrepareDockerComposeRequest,
         V1.PrepareDockerComposeResponse},
        {:grpc_docker_compose_status, "get_docker_compose_status", V1.DockerComposeStatusRequest,
         V1.DockerComposeStatusResponse},
        {:grpc_cleanup_docker_compose, "cleanup_docker_compose", V1.CleanupDockerComposeRequest,
         V1.CleanupDockerComposeResponse},
        {:grpc_sync_litellm_gateway, "sync_lite_llm_gateway", V1.SetResourceRequest,
         V1.SetResourceResponse},
        {:grpc_remove_litellm_gateway_route, "remove_lite_llm_gateway_route",
         V1.SetResourceRequest, V1.SetResourceResponse},
        {:grpc_set_resource, "set_resource", V1.SetResourceRequest, V1.SetResourceResponse}
      ] do
    test "#{operation} reaches its own RPC and preserves target and server diagnostics", %{
      target: target
    } do
      call = fn version ->
        apply(Transport, unquote(operation), [
          target,
          struct!(unquote(request), version: version),
          2000
        ])
      end

      assert {:error, message} = call.(2)
      assert message =~ target
      assert message =~ unquote(method)
      assert {:ok, %unquote(response){version: 1}} = call.(1)
    end
  end
end
