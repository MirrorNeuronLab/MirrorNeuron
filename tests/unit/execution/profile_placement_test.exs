defmodule MirrorNeuron.Execution.ProfilePlacementTest do
  use MirrorNeuron.RedisStoreCase, async: false
  alias MirrorNeuron.Execution.Profile
  alias MirrorNeuron.Persistence.RedisStore

  setup do
    previous = Application.get_env(:mirror_neuron, :execution_profiles)
    on_exit(fn -> restore_env(:execution_profiles, previous) end)

    Application.put_env(:mirror_neuron, :execution_profiles, %{
      video: %{gpu: true, required_capabilities: [:decode, :encode], pool: "trusted"}
    })
  end

  test "placement reads current node status for both supervisor and direct membership records" do
    name = "video@local"

    node = %{
      "profiles" => ["video"],
      "capabilities" => "decode,encode",
      "gpu" => true,
      "status" => "joining"
    }

    refute Profile.member_eligible?("video", %{name: name})

    for {update, expected} <- [
          {%{}, true},
          {%{"status" => "draining"}, false},
          {%{"gpu" => false}, false},
          {%{"capabilities" => ["encode"]}, false},
          {%{"profiles" => []}, false},
          {%{"status" => "healthy"}, true}
        ] do
      assert {:ok, _} = RedisStore.persist_node_state(name, Map.merge(node, update))

      for member <- [name, {MirrorNeuron.Runtime.LocalAgentSupervisor, name}] do
        assert Profile.member_eligible?("video", %{name: member}) == expected
      end
    end
  end

  test "profile-owned fields cannot leak through from a manifest when a profile omits slot limits" do
    applied =
      Profile.apply_to_config(%{
        profile: :video,
        pool: "other",
        pool_slots: 50,
        slots: 50,
        gpu: false,
        command: "worker"
      })

    assert applied["pool"] == "trusted"
    assert applied["gpu"] == true
    assert applied["command"] == "worker"
    refute Map.has_key?(applied, "slots")
    refute Map.has_key?(applied, "pool_slots")
    refute Profile.eligible_node?("video", nil)

    refute Profile.eligible_node?("video", %{
             "status" => "healthy",
             "profiles" => ["video"],
             "gpu" => true,
             "capabilities" => %{}
           })
  end
end
