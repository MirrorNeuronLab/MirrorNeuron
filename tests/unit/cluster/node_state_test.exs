defmodule MirrorNeuron.Cluster.NodeStateTest do
  use ExUnit.Case, async: false

  alias MirrorNeuron.Cluster.NodeState

  defmodule NamedNodeStub do
    def self, do: :"desktop@127.0.0.1"
  end

  defmodule UnnamedNodeStub do
    def self, do: :nonode@nohost
  end

  defmodule NodeStateStoreStub do
    def reset do
      nodes()
      |> Enum.each(fn node_name -> :persistent_term.erase({__MODULE__, :state, node_name}) end)

      :persistent_term.put({__MODULE__, :nodes}, MapSet.new())
    end

    def persist_node_state(node_name, attrs) do
      state =
        attrs
        |> Map.put("node", node_name)
        |> Map.put_new("updated_at", "2026-06-11T00:00:00Z")

      :persistent_term.put({__MODULE__, :nodes}, MapSet.put(nodes(), node_name))
      :persistent_term.put({__MODULE__, :state, node_name}, state)

      {:ok, state}
    end

    def fetch_node_state(node_name) do
      case :persistent_term.get({__MODULE__, :state, node_name}, nil) do
        nil -> {:error, "node #{node_name} state was not found"}
        state -> {:ok, state}
      end
    end

    def persist_node_runtime_status(node_name, domain, snapshot) do
      existing =
        case fetch_node_state(node_name) do
          {:ok, state} -> state
          _ -> %{}
        end

      runtime_status = Map.get(existing, "runtime_status", %{})

      persist_node_state(
        node_name,
        Map.put(existing, "runtime_status", Map.put(runtime_status, domain, snapshot))
      )
    end

    def read_node_runtime_status_events(_node_name, _count), do: {:ok, []}

    def ack_node_runtime_status_events(_node_name, event_ids),
      do: {:ok, length(Enum.uniq(event_ids))}

    def runtime_status_snapshots(_domains), do: {:ok, %{}}
    def read_node_cluster_runtime_status_events(_node_name, _count), do: {:ok, []}

    def ack_node_cluster_runtime_status_events(_node_name, event_ids),
      do: {:ok, length(Enum.uniq(event_ids))}

    def list_node_states do
      states =
        nodes()
        |> Enum.map(fn node_name ->
          :persistent_term.get({__MODULE__, :state, node_name}, nil)
        end)
        |> Enum.reject(&is_nil/1)

      {:ok, states}
    end

    defp nodes, do: :persistent_term.get({__MODULE__, :nodes}, MapSet.new())
  end

  defmodule CoordinationStoreStub do
    def coordination_store_status do
      {:ok,
       %{
         "identity" => "test-store",
         "role" => "master",
         "writable_primary" => true,
         "healthy" => true
       }}
    end
  end

  defmodule AdmissionStoreStub do
    def fetch_node_admission(_node),
      do: {:ok, Map.put(MirrorNeuron.Runtime.NodeAdmissionState.new(), "generation", 9)}
  end

  defmodule LoadingCoordinationStoreStub do
    def coordination_store_status do
      {:error, {:coordination_store_unavailable, :loading}}
    end
  end

  setup do
    old_adapter = Application.get_env(:mirror_neuron, :cluster_node_adapter)
    old_store = Application.get_env(:mirror_neuron, :node_state_store)
    old_coordination_store = Application.get_env(:mirror_neuron, :coordination_store)

    NodeStateStoreStub.reset()
    Application.put_env(:mirror_neuron, :node_state_store, NodeStateStoreStub)
    Application.put_env(:mirror_neuron, :coordination_store, CoordinationStoreStub)

    on_exit(fn ->
      restore_env(:cluster_node_adapter, old_adapter)
      NodeStateStoreStub.reset()
      restore_env(:node_state_store, old_store)
      restore_env(:coordination_store, old_coordination_store)
    end)

    :ok
  end

  test "mark_connected preserves maintenance cordon state while refreshing node data" do
    assert {:ok, _state} =
             NodeState.mark("node-a@lab", "maintenance", %{
               "scheduling_eligible" => false,
               "maintenance" => %{"enabled" => true, "reason" => "patch window"},
               "profiles" => ["old"]
             })

    assert {:ok, state} =
             NodeState.mark_connected("node-a@lab", %{
               "profiles" => ["mlx-metal"],
               "hardware" => %{"cpu" => %{"logical_processors" => 10}}
             })

    assert state["status"] == "maintenance"
    assert state["scheduling_eligible"] == false
    assert get_in(state, ["maintenance", "reason"]) == "patch window"
    assert state["profiles"] == ["mlx-metal"]
    assert NodeState.schedulable?("node-a@lab") == false
  end

  test "publish_runtime_status stores an idempotent per-node snapshot" do
    assert {:ok, accepted} =
             NodeState.publish_runtime_status("models", "inventory-v1", %{
               "models" => [%{"id" => "nemotron3", "installed" => true}]
             })

    assert accepted["status"] == "accepted"
    assert accepted["domain"] == "models"
    assert accepted["revision"] == "inventory-v1"

    assert {:ok, state} = NodeState.fetch(accepted["node"])

    assert get_in(state, ["runtime_status", "models", "status", "models"]) == [
             %{"id" => "nemotron3", "installed" => true}
           ]

    reported_at = get_in(state, ["runtime_status", "models", "reported_at"])

    assert {:ok, unchanged} =
             NodeState.publish_runtime_status("models", "inventory-v1", %{
               "models" => [%{"id" => "nemotron3", "installed" => true}]
             })

    assert unchanged["status"] == "unchanged"
    assert get_in(unchanged, ["snapshot", "reported_at"]) == reported_at
  end

  test "model publications accept empty inventories and reject non-list data" do
    assert {:ok, _} = NodeState.publish_runtime_status("models", "empty-v1", %{"models" => []})

    assert {:error, "model status requires a models list"} =
             NodeState.publish_runtime_status("models", "invalid-v1", %{"models" => %{}})
  end

  test "hardware telemetry replaces stale startup availability without rejoining" do
    alias MirrorNeuron.Cluster.Hardware
    Hardware.clear_snapshot()
    on_exit(fn -> Hardware.clear_snapshot() end)

    for available <- [31_014, 117_812] do
      hardware = %{
        "memory" => %{"available_mb" => available},
        "gpu" => [%{"memory_total_mb" => 131_072, "memory_free_mb" => available}],
        "devices" => [%{"memory_total_mb" => 131_072, "memory_free_mb" => available}]
      }

      assert {:ok, _} = NodeState.publish_runtime_status("hardware", "v#{available}", hardware)
      assert Hardware.info().memory.available_mb == available
      assert hd(Hardware.info().gpu).memory_free_mb == available
    end

    assert {:error, _} = NodeState.publish_runtime_status("hardware", "invalid", %{})
    assert Hardware.info().memory.available_mb == 117_812

    :persistent_term.put(
      {Hardware, :snapshot},
      {System.monotonic_time(:second) - 91, Hardware.info()}
    )

    assert Hardware.info().memory.available_mb == 0
    assert hd(Hardware.info().gpu).memory_free_mb == 0
    assert hd(Hardware.info().gpu).memory_total_mb == 131_072
  end

  test "publish_runtime_status rejects unsupported domains" do
    assert {:error, message} = NodeState.publish_runtime_status("commands", "v1", %{})
    assert message =~ "jobs, models"
  end

  test "local inventory reads the current admission ledger after an older advertisement" do
    previous = Application.get_env(:mirror_neuron, :node_admission_store)
    Application.put_env(:mirror_neuron, :node_admission_store, AdmissionStoreStub)
    on_exit(fn -> restore_env(:node_admission_store, previous) end)
    cached = %{"generation" => 4, "reservations" => %{"finished-run" => %{}}}
    name = to_string(MirrorNeuron.Cluster.NodeAdapter.self())

    assert {:ok, advertisement} = NodeState.advertise_self("healthy", %{"admission" => cached})
    assert advertisement["admission"]["generation"] == 9
    assert {:ok, _} = NodeState.mark(name, "healthy", %{"admission" => cached})
    local = Enum.find(MirrorNeuron.Cluster.Manager.nodes(), &(&1.name == name))
    assert %{"generation" => 9, "reservations" => reservations} = local.admission
    assert reservations == %{}
  end

  test "mark_connected preserves active drain state on heartbeat or reconnect" do
    assert {:ok, _state} =
             NodeState.mark("node-b@lab", "draining", %{
               "scheduling_eligible" => false,
               "drain" => %{
                 "status" => "blocked_no_placement",
                 "reason" => "gpu reboot",
                 "deadline_at" => "2026-05-24T10:30:00Z"
               }
             })

    assert {:ok, state} =
             NodeState.mark_connected("node-b@lab", %{
               "node_role" => "worker",
               "capabilities" => ["cuda"]
             })

    assert state["status"] == "draining"
    assert state["scheduling_eligible"] == false
    assert get_in(state, ["drain", "status"]) == "blocked_no_placement"
    assert state["capabilities"] == ["cuda"]
    assert NodeState.schedulable?("node-b@lab") == false
  end

  test "mark_connected refreshes changed address and capabilities while preserving cordon" do
    assert {:ok, _state} =
             NodeState.mark("node-gpu@10.0.0.20", "maintenance", %{
               "address" => "10.0.0.20",
               "grpc_host" => "10.0.0.20",
               "capabilities" => ["cpu"],
               "scheduling_eligible" => false,
               "maintenance" => %{"enabled" => true, "reason" => "driver upgrade"}
             })

    assert {:ok, state} =
             NodeState.mark_connected("node-gpu@10.0.0.20", %{
               "address" => "10.0.0.84",
               "grpc_host" => "10.0.0.84",
               "capabilities" => ["cuda", "nvidia", "nvidia-gb10"],
               "gpu_count" => 1
             })

    assert state["status"] == "maintenance"
    assert state["scheduling_eligible"] == false
    assert state["address"] == "10.0.0.84"
    assert state["grpc_host"] == "10.0.0.84"
    assert state["capabilities"] == ["cuda", "nvidia", "nvidia-gb10"]
    assert state["gpu_count"] == 1
    assert get_in(state, ["maintenance", "reason"]) == "driver upgrade"
    refute NodeState.schedulable?("node-gpu@10.0.0.20")
  end

  test "mark_connected preserves operator disconnect until add-node clears it" do
    assert {:ok, _state} =
             NodeState.mark("node-c@lab", "disconnected", %{
               "operator_disconnect" => true,
               "scheduling_eligible" => false
             })

    assert {:ok, disconnected} =
             NodeState.mark_connected("node-c@lab", %{
               "node_role" => "runtime",
               "profiles" => ["cuda"]
             })

    assert disconnected["status"] == "disconnected"
    assert disconnected["operator_disconnect"] == true
    assert disconnected["scheduling_eligible"] == false
    assert NodeState.operator_disconnected_state?(disconnected)
    refute NodeState.schedulable?("node-c@lab")

    assert {:ok, reconnected} =
             NodeState.mark_connected("node-c@lab", %{
               "operator_disconnect" => false
             })

    assert reconnected["status"] == "healthy"
    assert reconnected["operator_disconnect"] == false
    assert reconnected["scheduling_eligible"] == true
    refute NodeState.operator_disconnected_state?(reconnected)
    assert NodeState.schedulable?("node-c@lab")
  end

  test "mark_connected clears stale disconnected cordon when add-node makes it eligible" do
    assert {:ok, _state} =
             NodeState.mark("node-rejoin@lab", "disconnected", %{
               "scheduling_eligible" => false,
               "reason" => "operator requested disconnect"
             })

    assert {:ok, reconnected} =
             NodeState.mark_connected("node-rejoin@lab", %{
               "operator_disconnect" => false,
               "scheduling_eligible" => true,
               "node_role" => "runtime"
             })

    assert reconnected["status"] == "healthy"
    assert reconnected["operator_disconnect"] == false
    assert reconnected["scheduling_eligible"] == true
    assert reconnected["node_role"] == "runtime"
    assert NodeState.schedulable?("node-rejoin@lab")
  end

  test "advertise_self clears stale self disconnect state on fresh runtime start" do
    Application.put_env(:mirror_neuron, :cluster_node_adapter, NamedNodeStub)
    previous_identity = System.get_env("MN_NODE_NAME")
    System.put_env("MN_NODE_NAME", to_string(NamedNodeStub.self()))

    on_exit(fn ->
      if previous_identity,
        do: System.put_env("MN_NODE_NAME", previous_identity),
        else: System.delete_env("MN_NODE_NAME")
    end)

    self_node = NamedNodeStub.self() |> to_string()

    assert {:ok, _state} =
             NodeState.mark(self_node, "disconnected", %{
               "operator_disconnect" => true,
               "scheduling_eligible" => false
             })

    assert {:ok, advertised} = NodeState.advertise_self("healthy", %{"hardware" => %{}})

    assert advertised["status"] == "healthy"
    assert advertised["operator_disconnect"] == false
    assert advertised["scheduling_eligible"] == true
    assert NodeState.schedulable?(self_node)
  end

  test "unnamed Core is never healthy or eligible to own jobs" do
    Application.put_env(:mirror_neuron, :cluster_node_adapter, UnnamedNodeStub)
    assert {:ok, state} = NodeState.advertise_self("healthy", %{"hardware" => %{}})
    assert state["status"] == "identity_invalid"
    refute state["scheduling_eligible"]
    refute state["job_owner_eligible"]
  end

  test "advertise_self returns coordination startup failures so the monitor retries" do
    Application.put_env(
      :mirror_neuron,
      :coordination_store,
      LoadingCoordinationStoreStub
    )

    assert {:error, {:coordination_store_unavailable, :loading}} =
             NodeState.advertise_self("healthy", %{"hardware" => %{}})

    assert NodeState.list() == []
  end

  test "advertise_self normalizes stale object-shaped profiles" do
    self_node = Node.self() |> to_string()

    assert {:ok, _state} =
             NodeState.mark(self_node, "healthy", %{
               "profiles" => %{},
               "scheduling_eligible" => true
             })

    assert {:ok, advertised} = NodeState.advertise_self("healthy", %{"hardware" => %{}})
    assert advertised["profiles"] == []
  end

  test "a joining node becomes eligible only after its coordination store recovers" do
    node = "recovering@lab"

    assert {:ok, _} =
             NodeState.mark(node, "joining", %{
               "coordination_store_blocked" => true,
               "scheduling_eligible" => false
             })

    assert {:ok, blocked} =
             NodeState.mark_connected(node, %{"coordination_store" => %{"healthy" => false}})

    assert blocked["status"] == "joining"
    refute NodeState.schedulable?(node)

    assert {:ok, recovered} =
             NodeState.mark_connected(node, %{"coordination_store" => %{"healthy" => true}})

    assert recovered["status"] == "healthy"
    assert recovered["coordination_store_blocked"] == false
    assert NodeState.schedulable?(node)
  end

  test "profile health updates only add ready profiles to the available set" do
    node = "profile-node@lab"

    assert {:ok, %{"profiles" => ["gpu"], "profile_health" => %{"gpu" => gpu_health}}} =
             NodeState.mark_profile_health(node, "gpu", "healthy")

    assert gpu_health == %{"status" => "healthy"}

    assert {:ok, %{"profiles" => ["cpu", "gpu"]}} =
             NodeState.mark_profile_health(node, "cpu", "healthy")

    assert {:ok, %{"profiles" => ["cpu"], "profile_health" => health}} =
             NodeState.mark_profile_health(node, "gpu", "unhealthy", %{
               "reason" => "device unavailable"
             })

    assert health["gpu"] == %{"status" => "unhealthy", "reason" => "device unavailable"}
    assert health["cpu"] == %{"status" => "healthy"}
  end

  test "direct node monitor marks preserve operator disconnect until explicitly cleared" do
    assert {:ok, _state} =
             NodeState.mark("node-d@lab", "disconnected", %{
               "operator_disconnect" => true,
               "scheduling_eligible" => false
             })

    assert {:ok, reconnecting} =
             NodeState.mark("node-d@lab", "reconnecting", %{
               "reason" => "node monitor saw nodedown"
             })

    assert reconnecting["status"] == "disconnected"
    assert reconnecting["operator_disconnect"] == true
    assert reconnecting["scheduling_eligible"] == false

    assert {:ok, offline} = NodeState.mark("node-d@lab", "offline")
    assert offline["status"] == "disconnected"
    assert offline["operator_disconnect"] == true
    assert offline["scheduling_eligible"] == false

    assert {:ok, cleared} =
             NodeState.mark("node-d@lab", "healthy", %{
               "operator_disconnect" => false,
               "scheduling_eligible" => true
             })

    assert cleared["status"] == "healthy"
    assert cleared["operator_disconnect"] == false
    assert cleared["scheduling_eligible"] == true
  end

  test "schedulable_state rejects operator and failure states" do
    refute NodeState.schedulable_state?(%{
             "status" => "maintenance",
             "scheduling_eligible" => false
           })

    refute NodeState.schedulable_state?(%{"status" => "draining", "scheduling_eligible" => false})
    refute NodeState.schedulable_state?(%{"status" => "healthy", "scheduling_eligible" => false})
    refute NodeState.schedulable_state?(%{"status" => "offline"})
    refute NodeState.schedulable_state?(%{"status" => "quarantined"})
    assert NodeState.schedulable_state?(%{"status" => "healthy"})
    assert NodeState.schedulable_state?(%{"status" => "joining"})
  end

  defp restore_env(key, nil), do: Application.delete_env(:mirror_neuron, key)
  defp restore_env(key, value), do: Application.put_env(:mirror_neuron, key, value)
end
