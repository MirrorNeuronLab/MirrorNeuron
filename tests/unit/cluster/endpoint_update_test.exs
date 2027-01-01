defmodule MirrorNeuron.Cluster.EndpointUpdateTest do
  use MirrorNeuron.RedisStoreCase, async: false
  alias MirrorNeuron.Cluster.{EndpointRefresh, NodeAdapter}
  import MirrorNeuron.RuntimeFixtures.Helpers, only: [override_env: 2]

  @tag :tmp_dir
  test "only the local identity may update inherited endpoints, preserving explicit overrides", %{
    tmp_dir: root
  } do
    override_env("MN_HOME", root)
    override_env("MN_RUNTIME_SHARED_STORAGE_ROOT", Path.join(root, "shared"))
    override_env("MN_NETWORK_ADVERTISE_HOST", "old.local")
    override_env("MN_GRPC_ADVERTISE_PORT", "15001")
    override_env("MN_NATIVE_SDK_GRPC_ADVERTISE_HOST", "old.local")
    override_env("MN_LITELLM_ADVERTISE_HOST", "pinned.local")
    override_env("MN_ARTIFACT_ADVERTISE_URL", "http://old.local:8090/files?tenant=test")
    file = Path.join(root, "runtime-network.json")
    name = to_string(NodeAdapter.self())
    record = %{"host" => "next.local", "version" => 1, "grpc_port" => 15002, "node_name" => name}

    for invalid <- ["{", Jason.encode!(%{record | "node_name" => "other@node"})] do
      File.write!(file, invalid)
      assert :ignored = EndpointRefresh.refresh()
      assert System.get_env("MN_NETWORK_ADVERTISE_HOST") == "old.local"
      assert System.get_env("MN_GRPC_ADVERTISE_PORT") == "15001"
    end

    File.write!(file, Jason.encode!(record))
    assert :ok = EndpointRefresh.refresh()
    assert System.get_env("MN_GRPC_ADVERTISE_PORT") == "15002"
    assert System.get_env("MN_NETWORK_ADVERTISE_HOST") == "next.local"
    assert System.get_env("MN_NATIVE_SDK_GRPC_ADVERTISE_HOST") == "next.local"
    assert System.get_env("MN_LITELLM_ADVERTISE_HOST") == "pinned.local"

    assert System.get_env("MN_ARTIFACT_ADVERTISE_URL") ==
             "http://next.local:8090/files?tenant=test"

    assert :ok = EndpointRefresh.refresh()
    assert to_string(NodeAdapter.self()) == name
  end
end
