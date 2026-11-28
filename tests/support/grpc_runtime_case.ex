defmodule MirrorNeuron.GrpcRuntimeCase do
  @moduledoc "Runs authenticated loopback RPCs against the actual Core server."

  import ExUnit.Callbacks, only: [on_exit: 1]
  import MirrorNeuron.RuntimeFixtures.Helpers, only: [override_env: 2]

  defmacro __using__(_) do
    quote do
      use MirrorNeuron.RuntimeCase, async: false
      import MirrorNeuron.GrpcRuntimeCase
      import MirrorNeuron.RuntimeFixtures.Helpers, only: [override_env: 2]

      setup do
        connect_core()
      end
    end
  end

  def connect_core do
    token = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    override_env("MN_GRPC_AUTH_TOKEN", token)
    port = MirrorNeuron.Config.integer("MN_GRPC_PORT", :grpc_port)
    {:ok, channel} = GRPC.Stub.connect("127.0.0.1:#{port}")
    on_exit(fn -> GRPC.Stub.disconnect(channel) end)
    %{channel: channel, rpc: rpc_options(token)}
  end

  def rpc_options(token),
    do: [metadata: %{"authorization" => "Bearer #{token}"}, timeout: 5_000]
end
