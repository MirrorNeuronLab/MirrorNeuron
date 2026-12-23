defmodule MirrorNeuron.Grpc.NativeResourcesRPCTest do
  use MirrorNeuron.GrpcRuntimeCase

  alias Mirrorneuron.Cluster.V1, as: Cluster
  alias Mirrorneuron.Cluster.V1.ClusterService.Stub

  defmodule NativeResources do
    use GRPC.Server, service: Mirrorneuron.Cluster.V1.ClusterService.Service

    for {method, response} <- [
          prepare_docker_worker: Cluster.PrepareDockerWorkerResponse,
          cleanup_docker_worker: Cluster.CleanupDockerWorkerResponse,
          prepare_docker_compose: Cluster.PrepareDockerComposeResponse,
          get_docker_compose_status: Cluster.DockerComposeStatusResponse,
          cleanup_docker_compose: Cluster.CleanupDockerComposeResponse
        ] do
      def unquote(method)(request, stream) do
        MirrorNeuron.Grpc.Auth.authorize_runtime!(stream)

        if Map.get(request, :submission_id) == "unavailable" do
          raise GRPC.RPCError, status: :unavailable, message: "native fixture unavailable"
        end

        body = %{operation: unquote(method), request: Map.from_struct(request)}
        struct!(unquote(response), result_json: Jason.encode!(body), version: 1)
      end
    end

    def get_resource(_request, stream) do
      MirrorNeuron.Grpc.Auth.authorize_runtime!(stream)
      id = MirrorNeuron.Grpc.Auth.header(stream, "x-mn-preparation-id")
      other = String.duplicate("f", 32)

      preparations =
        for key <- [id, other], into: %{}, do: {key, %{"request_id" => key, "percent" => 50}}

      %Cluster.GetResourceResponse{
        resource_json: Jason.encode!(%{"models" => ["private"], "preparations" => preparations}),
        version: 1
      }
    end

    for method <- [:prepare_runtime_model, :sync_lite_llm_gateway, :remove_lite_llm_gateway_route] do
      def unquote(method)(request, stream) do
        MirrorNeuron.Grpc.Auth.authorize_runtime!(stream)
        attrs = Jason.decode!(request.resource_json)

        case attrs["model"] do
          "busy" ->
            raise GRPC.RPCError, status: :resource_exhausted, message: "fixture has no slot"

          "invalid-reply" ->
            %Cluster.SetResourceResponse{resource_json: "[]", version: 1}

          _ ->
            %Cluster.SetResourceResponse{
              resource_json: Jason.encode!(%{"operation" => unquote(method), "request" => attrs}),
              version: 1
            }
        end
      end
    end
  end

  setup do
    token = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    override_env("MN_RUNTIME_CONTROL_TOKEN", token)
    {:ok, _pid, port} = GRPC.Server.start(NativeResources, 0, ip: {127, 0, 0, 1})
    on_exit(fn -> GRPC.Server.stop(NativeResources) end)
    override_env("MN_NATIVE_SDK_GRPC_TARGET", "127.0.0.1:#{port}")
    :ok
  end

  test "DockerWorker and Compose commands forward typed requests to the node-local SDK", %{
    channel: channel,
    rpc: rpc
  } do
    owner = to_string(node())

    attrs = [
      manifest_json: ~s({"graph_id":"fixture"}),
      payloads: %{"fixture.txt" => "fixture"},
      submission_id: "submission",
      node_name: owner,
      version: 1
    ]

    worker = struct!(Cluster.PrepareDockerWorkerRequest, attrs)
    compose = struct!(Cluster.PrepareDockerComposeRequest, attrs)

    for {method, request} <- [
          prepare_docker_worker: worker,
          cleanup_docker_worker: %Cluster.CleanupDockerWorkerRequest{
            submission_id: "submission",
            job_id: "job",
            version: 1
          },
          prepare_docker_compose: compose,
          get_docker_compose_status: %Cluster.DockerComposeStatusRequest{
            project_json: ~s({"project_id":"p1"}),
            version: 1
          },
          cleanup_docker_compose: %Cluster.CleanupDockerComposeRequest{
            projects_json: [~s({"project_id":"p1"})],
            version: 1
          }
        ] do
      assert {:ok, %{result_json: body, version: 1}} =
               apply(Stub, method, [channel, request, rpc])

      assert Jason.decode!(body) == %{
               "operation" => Atom.to_string(method),
               "request" => request |> Map.from_struct() |> Jason.encode!() |> Jason.decode!()
             }
    end

    for {method, request} <- [prepare_docker_worker: worker, prepare_docker_compose: compose] do
      assert {:error, error} =
               apply(Stub, method, [channel, %{request | node_name: "other@fixture"}, rpc])

      assert error.status == GRPC.Status.failed_precondition()
      assert error.message =~ "other@fixture"

      assert {:error, error} =
               apply(Stub, method, [channel, %{request | submission_id: "unavailable"}, rpc])

      assert error.status == GRPC.Status.failed_precondition()
      assert error.message =~ "native fixture unavailable"
    end
  end

  test "model and gateway commands preserve ownership, normalization and native status", %{
    channel: channel,
    rpc: rpc
  } do
    owner = to_string(node())
    request = resource(%{"node" => owner, "purpose" => "context-engine"})
    assert {:ok, %{resource_json: body}} = Stub.prepare_runtime_model(channel, request, rpc)

    assert %{"request" => %{"model" => "default", "runtime_model" => "default", "node" => ^owner}} =
             Jason.decode!(body)

    assert {:error, error} =
             Stub.prepare_runtime_model(channel, resource(%{"model" => "busy"}), rpc)

    assert error.status == GRPC.Status.resource_exhausted()
    assert error.message == "fixture has no slot"

    assert {:error, error} =
             Stub.prepare_runtime_model(channel, resource(%{"model" => "invalid-reply"}), rpc)

    assert error.status == GRPC.Status.failed_precondition()
    assert error.message =~ "non-object response"

    attrs = %{"node" => owner, "route" => "fixture"}

    for method <- [:sync_lite_llm_gateway, :remove_lite_llm_gateway_route] do
      assert {:ok, %{resource_json: body}} = apply(Stub, method, [channel, resource(attrs), rpc])
      assert %{"request" => ^attrs, "operation" => operation} = Jason.decode!(body)
      assert operation == Atom.to_string(method)

      assert {:error, error} =
               apply(Stub, method, [channel, %{request | resource_json: "["}, rpc])

      assert error.status == GRPC.Status.invalid_argument()
    end
  end

  test "a preparation poll returns only the requested progress to an identified caller", %{
    channel: channel,
    rpc: rpc
  } do
    id = "5128b41e15d448e9aa8e6aa033e7e775"
    request = %Cluster.GetResourceRequest{version: 1}

    poll = fn headers, options ->
      metadata = Map.merge(Keyword.get(options, :metadata, %{}), headers)
      Stub.get_resource(channel, request, Keyword.put(options, :metadata, metadata))
    end

    headers = %{"x-mn-preparation-id" => id}

    for node <- ["", to_string(node())] do
      assert {:ok, %{resource_json: body}} =
               poll.(Map.put(headers, "x-mn-preparation-node", node), rpc)

      assert %{"preparations" => %{^id => %{"percent" => 50}} = preparations} =
               body = Jason.decode!(body)

      assert map_size(preparations) == 1
      refute Map.has_key?(body, "models")
    end

    assert {:error, error} = poll.(headers, timeout: 5_000)
    assert error.status == GRPC.Status.unauthenticated()

    assert {:error, error} = poll.(%{"x-mn-preparation-id" => "../inventory"}, rpc)
    assert error.status == GRPC.Status.invalid_argument()

    assert {:error, error} =
             poll.(Map.put(headers, "x-mn-preparation-node", "other@fixture"), rpc)

    assert error.status == GRPC.Status.failed_precondition()
    assert error.message =~ "other@fixture"
  end

  defp resource(attrs),
    do: %Cluster.SetResourceRequest{resource_json: Jason.encode!(attrs), version: 1}
end
