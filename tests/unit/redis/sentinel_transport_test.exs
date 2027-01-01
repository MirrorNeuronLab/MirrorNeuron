defmodule MirrorNeuron.Redis.SentinelTransportTest do
  use ExUnit.Case, async: false
  alias MirrorNeuron.Redis.Sentinel

  test "sentinel discovery sends the named primary query and closes its connection after the reply" do
    for key <- ~w(MN_REDIS_SENTINEL_USERNAME MN_REDIS_SENTINEL_PASSWORD) do
      old = System.get_env(key)
      on_exit(fn -> if old, do: System.put_env(key, old), else: System.delete_env(key) end)
      System.put_env(key, "")
    end

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    command = ["SENTINEL", "get-master-addr-by-name", "test-master"]

    frame =
      "*3\r\n" <> Enum.map_join(command, fn part -> "$#{byte_size(part)}\r\n#{part}\r\n" end)

    server =
      Task.async(fn ->
        {:ok, conn} = :gen_tcp.accept(listener, 3000)
        assert {:ok, ^frame} = :gen_tcp.recv(conn, byte_size(frame), 3000)
        :ok = :gen_tcp.send(conn, "*2\r\n$9\r\n127.0.0.1\r\n$4\r\n6379\r\n")
        assert {:error, :closed} = :gen_tcp.recv(conn, 0, 3000)
      end)

    assert {:ok, ["127.0.0.1", "6379"]} =
             Sentinel.query_sentinel(%{host: "127.0.0.1", port: port}, command)

    Task.await(server)
  end

  test "invalid replies fall through in order without mutating the supplied configuration" do
    key = "MN_REDIS_SENTINELS"
    before = System.get_env(key)
    on_exit(fn -> if before, do: System.put_env(key, before), else: System.delete_env(key) end)
    System.put_env(key, "first:1234,second:5678")

    assert {:error, {:invalid_sentinel_reply, %{host: "second"}, :no_reply}} =
             Sentinel.resolve_primary_url(fn endpoint, _ ->
               send(self(), {:endpoint, endpoint.host})
               if endpoint.host == "first", do: {:ok, ["only-one-field"]}, else: :no_reply
             end)

    assert_received {:endpoint, "first"}
    assert_received {:endpoint, "second"}
    assert System.get_env(key) == "first:1234,second:5678"
  end
end
