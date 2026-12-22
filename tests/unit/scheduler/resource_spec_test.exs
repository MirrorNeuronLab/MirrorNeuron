defmodule MirrorNeuron.ResourceSpecTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.ResourceSpec

  test "distinguishes advertised host paths from structured volume inventory" do
    hardware = %{"host_paths" => ["/srv/shared", %{"source" => "/inventory"}, " "]}
    node = %{"volumes" => %{}, "volume_paths" => "/srv/data, /srv/shared"}

    assert ResourceSpec.normalize_node_host_paths(node, hardware) == ["/srv/data", "/srv/shared"]
    assert ResourceSpec.normalize_node_host_paths(%{"volumes" => %{"disk" => %{}}}) == []
    assert ResourceSpec.normalize_node_host_paths(%{"volumes" => ["/legacy"]}) == ["/legacy"]
  end

  test "normalizes the current rich resource request" do
    spec =
      ResourceSpec.normalize_request(%{
        "cpu_cores" => 1.5,
        "memory_mb" => 8192,
        "disk_mb" => 20_480,
        "devices" => [
          %{
            "kind" => "gpu",
            "count" => 2,
            "driver" => "cuda",
            "min_memory_mb" => 16_000,
            "capabilities" => ["tensor-cores"]
          }
        ],
        "ports" => [%{"label" => "api", "port" => 8080}],
        "volumes" => [
          %{"name" => "models", "source" => "/srv/models", "target" => "/models", "mode" => "ro"}
        ],
        "runtime_driver" => "docker_worker"
      })

    assert spec["resources"] == %{
             "cpu_cores" => 1.5,
             "memory_mb" => 8192,
             "disk_mb" => 20_480,
             "gpu_count" => 2
           }

    assert [%{"count" => 2, "driver" => "cuda", "min_memory_mb" => 16_000}] =
             spec["devices"]

    assert [%{"label" => "api", "port" => 8080, "protocol" => "tcp"}] = spec["ports"]
    assert [%{"name" => "models", "source" => "/srv/models"}] = spec["volumes"]
    assert spec["runtime_driver"] == "docker_worker"
  end

  test "normalizes node devices from CUDA and Metal inventories" do
    devices =
      ResourceSpec.normalize_node_devices(%{
        "hardware" => %{
          "gpu" => [
            %{
              "id" => "GPU-abc",
              "name" => "NVIDIA RTX",
              "vendor" => "nvidia",
              "driver" => "cuda",
              "memory_total_mb" => 24_576,
              "memory_free_mb" => 20_000
            },
            %{
              "id" => "metal-0",
              "name" => "Apple M",
              "vendor" => "apple",
              "driver" => "metal"
            }
          ]
        }
      })

    assert Enum.any?(
             devices,
             &(&1["id"] == "GPU-abc" and &1["driver"] == "cuda" and
                 &1["model"] == "NVIDIA RTX")
           )

    assert Enum.any?(devices, &("metal" in &1["capabilities"]))
  end

  test "builds allocation environment hints" do
    env =
      ResourceSpec.allocation_env(%{
        "devices" => [
          %{"id" => "GPU-abc", "index" => 1, "driver" => "cuda"},
          %{"id" => "metal-0", "driver" => "metal"}
        ],
        "ports" => [%{"label" => "agent-api", "port" => 8080}],
        "volumes" => [%{"name" => "models", "source" => "/srv/models", "target" => "/models"}]
      })

    assert env["MN_ALLOCATED_DEVICE_IDS"] == "GPU-abc,metal-0"
    assert env["CUDA_VISIBLE_DEVICES"] == "1"
    assert env["MN_GPU_DRIVER"] == "cuda,metal"
    assert env["MN_PORT_AGENT_API"] == "8080"
    assert env["MN_VOLUME_MODELS"] == "/srv/models"
    assert env["MN_VOLUME_MODELS_TARGET"] == "/models"
    assert {:ok, _decoded} = Jason.decode(env["MN_ALLOCATION_JSON"])
  end

  test "normalizes automatic port requests without changing fixed ports" do
    spec =
      ResourceSpec.normalize_request(%{
        "ports" => [
          %{"label" => "mcp-collaboration", "port" => "auto", "protocol" => "http"},
          %{"label" => "api", "port" => 8080}
        ]
      })

    assert [
             %{"label" => "mcp-collaboration", "port" => "auto", "protocol" => "http"},
             %{"label" => "api", "port" => 8080, "protocol" => "tcp"}
           ] = spec["ports"]

    assert [] =
             ResourceSpec.validate_node(%{
               node_id: "worker",
               resources: %{
                 "ports" => [
                   %{"label" => "mcp-collaboration", "port" => "auto", "protocol" => "http"}
                 ]
               }
             })
  end

  test "infers the isolated Docker Compose runtime driver" do
    assert ResourceSpec.infer_runtime_driver(%{
             "runner_module" => "MirrorNeuron.Runner.DockerCompose"
           }) == "docker_compose"
  end

  test "validates malformed rich resource specs" do
    errors =
      ResourceSpec.validate_node(%{
        node_id: "worker",
        resources: %{
          "devices" => [%{"count" => 0, "min_memory_mb" => -1}],
          "ports" => [
            %{"label" => "api", "port" => 8080},
            %{"label" => "api", "port" => 70_000}
          ],
          "volumes" => [
            %{"name" => "cache", "source" => "relative", "target" => "cache", "mode" => "bad"}
          ],
          "runtime_driver" => ""
        }
      })

    assert Enum.any?(errors, &String.contains?(&1, "count must be greater than zero"))
    assert Enum.any?(errors, &String.contains?(&1, "duplicate port label"))
    assert Enum.any?(errors, &String.contains?(&1, "port must be between"))
    assert Enum.any?(errors, &String.contains?(&1, "absolute host path"))
    assert Enum.any?(errors, &String.contains?(&1, "runtime_driver"))
  end
end
