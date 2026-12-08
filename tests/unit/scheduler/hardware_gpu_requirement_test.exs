defmodule MirrorNeuron.HardwareGpuRequirementTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.HardwareRequirements

  @gpu %{
    "kind" => "gpu",
    "vendor" => "NVIDIA",
    "driver" => "cuda",
    "api_version" => "12.4",
    "memory_total_mb" => 24_576,
    "capabilities" => ["cuda_compute"]
  }

  test "reads GPU requirements from a count or an object" do
    assert HardwareRequirements.gpu_requirement(%{"gpu" => 2}) == %{"min_count" => 2}
    assert HardwareRequirements.gpu_requirement(%{"gpu" => "none"}) == nil
    assert HardwareRequirements.gpu_requirement(nil) == nil

    requirement =
      HardwareRequirements.gpu_requirement(%{
        "gpu" => %{"count" => "1", "api_version_operator" => "=", "memory_operator" => "<"}
      })

    assert requirement["min_count"] == 1.0
    assert requirement["api_version_operator"] == "=="
    assert requirement["memory_operator"] == ">="

    refute HardwareRequirements.gpu_requirement_active?(%{})
    assert HardwareRequirements.gpu_requirement_active?(%{"gpu" => 1})
    assert HardwareRequirements.hard_gpu_requirement?(%{"gpu" => %{"enforcement" => "HARD"}})
    refute HardwareRequirements.hard_gpu_requirement?(%{"gpu" => 1})
  end

  test "matches only healthy nodes that can take work" do
    requirements = %{"gpu" => %{"vendor" => "nvidia", "required_capabilities" => "cuda-compute"}}
    node = %{"name" => "a", "status" => "healthy", "devices" => [@gpu]}

    snapshot = %{
      "nodes" => [
        node,
        %{node | "name" => "b", "status" => "down"},
        Map.put(node, "drain", true),
        Map.put(node, "maintenance", "yes"),
        Map.put(node, "scheduling_eligible", false),
        "bad"
      ]
    }

    assert [%{"name" => "a"}] = HardwareRequirements.matching_nodes(requirements, snapshot)
    assert HardwareRequirements.gpu_requirement_issue(requirements, snapshot) == nil
    assert HardwareRequirements.matching_nodes(%{}, snapshot) == []
    assert HardwareRequirements.matching_nodes(requirements, nil) == []
    refute HardwareRequirements.node_satisfies_gpu?(nil, %{})
    refute HardwareRequirements.device_satisfies_gpu?(nil, %{})
  end

  test "explains what was needed and what the cluster has" do
    requirements = %{
      "gpu" => %{"min_count" => 2, "min_memory_mb" => 49_152, "min_api_version" => "12.8"}
    }

    snapshot = %{"nodes" => [%{"node" => "a", "devices" => [@gpu]}]}

    issue = HardwareRequirements.gpu_requirement_issue(requirements, snapshot)

    assert issue.code == "requirements.gpu_node_unavailable"
    assert issue.message =~ "2 NVIDIA CUDA runtime node"
    assert issue.message =~ "GPU memory >= 48.0GB"
    assert issue.message =~ "CUDA >= 12.8"
    assert issue.expected["min_count"] == 2
    assert [%{"name" => "a", "gpu_count" => 1}] = issue.actual["nodes"]
  end

  test "compares versions part by part" do
    assert HardwareRequirements.version_matches?("12.4", "12", ">=")
    assert HardwareRequirements.version_matches?("12", "12.0", "==")
    assert HardwareRequirements.version_matches?("12.4.1", "12.4", ">")
    refute HardwareRequirements.version_matches?("11.8", "12.0", ">=")
    refute HardwareRequirements.version_matches?(nil, "12", ">=")
    refute HardwareRequirements.version_matches?("unknown", "12", ">=")
    assert HardwareRequirements.version_matches?("12", "any", ">=")
  end

  test "compares memory with the requested operator" do
    assert HardwareRequirements.memory_matches?("16 GB", 16, "==")
    assert HardwareRequirements.memory_matches?(32, 16, ">")
    refute HardwareRequirements.memory_matches?(8, 16, ">=")
    refute HardwareRequirements.memory_matches?(nil, 16, ">=")
    refute HardwareRequirements.memory_matches?("lots", 16, ">=")
  end
end
