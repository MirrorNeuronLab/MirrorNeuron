defmodule MirrorNeuron.ModelServices.RegistrationTest do
  use MirrorNeuron.RedisStoreCase, async: false
  alias MirrorNeuron.ModelServices.Registration
  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.ServiceRegistry

  defp model(id, node, model_id) do
    %{
      "id" => id,
      "node" => node,
      "name" => "docker-model-runner",
      "meta" => %{"model_id" => model_id}
    }
  end

  test "refresh prunes only stale equivalent replicas, including legacy tag-only advertisements" do
    for status <- ["healthy", "joining", "disconnected"] do
      assert {:ok, _} =
               RedisStore.persist_node_state(status, %{"node" => status, "status" => status})
    end

    legacy =
      model("legacy", "unknown", "v1")
      |> Map.delete("meta")
      |> Map.put("tags", ["unrelated", "model-id:v1"])

    services = [
      legacy,
      model("lost", "disconnected", "v1"),
      model("live", "healthy", "v1"),
      model("new", "joining", "v1"),
      model("other", "disconnected", "v2"),
      model("local", "here", "v1"),
      %{model("different-kind", "unknown", "v1") | "name" => "gateway"}
    ]

    assert {:ok, _} = ServiceRegistry.register_many(services)

    assert {:ok, [%{"id" => "refresh"}]} =
             Registration.register_model_services([model("refresh", "here", "v1")], "here")

    assert {:ok, remaining} = ServiceRegistry.list()

    assert Enum.sort(Enum.map(remaining, & &1["id"])) ==
             ~w(different-kind live local new other refresh)
  end

  test "a refresh without model identity never evicts unrelated advertisements" do
    assert {:ok, _} = ServiceRegistry.register(model("previous", "gone", "v1"))
    assert :ok = Registration.register_model_services([], "here")
    anonymous = model("unknown", "here", nil)
    assert {:ok, [_]} = Registration.register_model_services([anonymous], "here")
    assert {:ok, remaining} = ServiceRegistry.list()
    assert Enum.sort(Enum.map(remaining, & &1["id"])) == ~w(previous unknown)
  end
end
