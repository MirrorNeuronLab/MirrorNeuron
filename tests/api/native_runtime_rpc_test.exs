defmodule MirrorNeuron.Grpc.NativeRuntimeRPCTest do
  use MirrorNeuron.GrpcRuntimeCase

  alias Mirrorneuron.Runtime.V1.{RuntimeFrame, RuntimeReply, RuntimeRequest}
  alias Mirrorneuron.Runtime.V1.RuntimeControlService.Stub

  defmodule NativeService do
    use GRPC.Server, service: Mirrorneuron.Runtime.V1.RuntimeControlService.Service

    for method <- [:get_capabilities, :catalog, :prepare, :read, :execute] do
      def unquote(method)(request, stream) do
        MirrorNeuron.Grpc.Auth.authorize_runtime!(stream)

        if request.action == "missing" do
          raise GRPC.RPCError, status: :not_found, message: "native record missing"
        end

        reply(%{
          method: unquote(method),
          request_id: request.request_id,
          arguments: Jason.decode!(request.arguments_json)
        })
      end
    end

    def events(request, stream) do
      MirrorNeuron.Grpc.Auth.authorize_runtime!(stream)
      event = %RuntimeFrame{kind: "data", data: request.arguments_json, version: 1}
      GRPC.Server.send_reply(stream, event)
    end

    def read_file(request, stream) do
      MirrorNeuron.Grpc.Auth.authorize_runtime!(stream)
      arguments = Jason.decode!(request.arguments_json)
      data = if arguments["oversize"], do: :binary.copy(<<0>>, 65_537), else: <<0, 1, 2>>
      GRPC.Server.send_reply(stream, %RuntimeFrame{kind: "data", data: data, version: 1})
    end

    def upload(frames, stream) do
      MirrorNeuron.Grpc.Auth.authorize_runtime!(stream)
      bytes = Enum.map_join(frames, & &1.data)
      reply(%{size: byte_size(bytes), bytes: Base.encode64(bytes)})
    end

    def job_ui(frames, stream) do
      MirrorNeuron.Grpc.Auth.authorize_runtime!(stream)

      Enum.each(frames, fn
        # A page that says something once and then stays quiet.
        %RuntimeFrame{kind: "request", request: %{action: "quiet"}} ->
          GRPC.Server.send_reply(stream, %RuntimeFrame{kind: "ready", version: 1})
          send(:quiet_page_test, {:quiet_page, self()})
          Process.sleep(:infinity)

        %RuntimeFrame{kind: "request", request: request} ->
          GRPC.Server.send_reply(stream, %RuntimeFrame{
            kind: "ready",
            data: request.request_id,
            version: 1
          })

        frame ->
          GRPC.Server.send_reply(stream, frame)
      end)

      stream
    end

    defp reply(value),
      do: %RuntimeReply{value_json: Jason.encode!(value), status: 200, version: 1}
  end

  setup do
    token = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    override_env("MN_RUNTIME_CONTROL_TOKEN", token)
    {:ok, _pid, port} = GRPC.Server.start(NativeService, 0, ip: {127, 0, 0, 1})
    on_exit(fn -> GRPC.Server.stop(NativeService) end)
    override_env("MN_NATIVE_SDK_GRPC_TARGET", "127.0.0.1:#{port}")
    %{runtime_rpc: rpc_options(token)}
  end

  test "unary calls authenticate, preserve the request, and relay native status", %{
    channel: channel,
    runtime_rpc: rpc,
    rpc: identity_rpc
  } do
    request = %RuntimeRequest{
      action: "fixture",
      arguments_json: ~s({"explicit":true}),
      request_id: "receipt",
      version: 1
    }

    assert {:error, error} = Stub.read(channel, request, identity_rpc)
    assert error.status == GRPC.Status.unauthenticated()
    assert {:error, error} = Stub.read(channel, %{request | version: 2}, rpc)
    assert error.status == GRPC.Status.failed_precondition()

    for method <- [:get_capabilities, :catalog, :prepare, :execute, :read] do
      assert {:ok, %RuntimeReply{version: 1, status: 200, value_json: value}} =
               apply(Stub, method, [channel, request, rpc])

      assert Jason.decode!(value) == %{
               "method" => Atom.to_string(method),
               "request_id" => "receipt",
               "arguments" => %{"explicit" => true}
             }
    end

    assert {:error, error} = Stub.execute(channel, %{request | action: "missing"}, rpc)
    assert error.status == GRPC.Status.not_found()
    assert error.message == "native record missing"

    override_env("MN_NATIVE_SDK_GRPC_TARGET", "")
    assert {:error, error} = Stub.read(channel, request, rpc)
    assert error.status == GRPC.Status.unavailable()
  end

  test "streams preserve order and binary data with version and size checks", %{
    channel: channel,
    runtime_rpc: rpc
  } do
    request = %RuntimeRequest{
      version: 1,
      request_id: "stream-receipt",
      arguments_json: Jason.encode!(%{"_owner_node" => to_string(node()), "offset" => 3})
    }

    assert {:ok, events} = Stub.events(channel, request, rpc)
    assert [{:ok, %RuntimeFrame{kind: "data", data: event}}] = Enum.to_list(events)
    assert Jason.decode!(event) == %{"offset" => 3}

    assert {:ok, contents} = Stub.read_file(channel, request, rpc)
    assert [{:ok, %RuntimeFrame{kind: "data", data: <<0, 1, 2>>}}] = Enum.to_list(contents)

    assert {:error, error} =
             Stub.read_file(channel, %{request | arguments_json: ~s({"oversize":true})}, rpc)

    assert error.status == GRPC.Status.resource_exhausted()

    first = %RuntimeFrame{kind: "data", data: <<0, 255>>, version: 1}
    second = %{first | data: <<42>>}
    upload = Stub.upload(channel, rpc)
    assert {:ok, %RuntimeReply{value_json: value}} = finish(upload, [first, second])
    assert Jason.decode!(value) == %{"size" => 3, "bytes" => Base.encode64(<<0, 255, 42>>)}

    upload = Stub.upload(channel, rpc)
    assert {:error, error} = finish(upload, [%{first | version: 0}])
    assert error.status == GRPC.Status.failed_precondition()

    ui = Stub.job_ui(channel, rpc)
    header = %RuntimeFrame{kind: "request", request: request, version: 1}
    assert {:ok, replies} = finish(ui, [header, first, second])

    assert [
             {:ok, %RuntimeFrame{kind: "ready", data: "stream-receipt"}},
             {:ok, ^first},
             {:ok, ^second}
           ] = Enum.to_list(replies)

    assert {:error, error} = finish(Stub.job_ui(channel, rpc), [first])
    assert error.status == GRPC.Status.invalid_argument()
  end

  test "leaving a quiet job page ends its stream to the owner", %{
    channel: channel,
    runtime_rpc: rpc
  } do
    # Nothing times out an open page, so only the disconnect can end this stream.
    Process.register(self(), :quiet_page_test)
    request = %RuntimeRequest{version: 1, action: "quiet", arguments_json: "{}"}
    frame = %RuntimeFrame{kind: "request", request: request, version: 1}
    ui = channel |> Stub.job_ui(rpc) |> GRPC.Stub.send_request(frame)
    assert {:ok, replies} = GRPC.Stub.recv(ui, timeout: 5_000)
    assert [{:ok, %RuntimeFrame{kind: "ready"}}] = Enum.take(replies, 1)
    assert_receive {:quiet_page, page}, 5_000
    owner = Process.monitor(page)
    refute_receive {:DOWN, ^owner, _, _, _}, 200

    GRPC.Stub.cancel(ui)
    assert_receive {:DOWN, ^owner, _, _, _}, 5_000
  end

  defp finish(stream, frames) do
    frames
    |> Enum.reduce(stream, fn frame, upload -> GRPC.Stub.send_request(upload, frame) end)
    |> GRPC.Stub.end_stream()
    |> GRPC.Stub.recv(timeout: 5_000)
  end
end
