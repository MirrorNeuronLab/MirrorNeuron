defmodule MirrorNeuron.Execution.ProfileTest do
  use ExUnit.Case, async: false

  alias MirrorNeuron.Builtins.Executor
  alias MirrorNeuron.Execution.Profile
  alias MirrorNeuron.Execution.LeaseManager

  defmodule ConfigEchoRunner do
    def run(_payload, config, _opts) do
      payload =
        Map.take(config, [
          "execution_profile",
          "pool",
          "pool_slots"
        ])

      {:ok,
       %{
         "sandbox_name" => "profile-config-echo",
         "exit_code" => 0,
         "stdout" =>
           Jason.encode!(%{
             "events" => [%{"type" => "profile_config_seen", "payload" => payload}]
           }),
         "stderr" => "",
         "logs" => ""
       }}
    end
  end

  setup do
    original_profiles = Application.get_env(:mirror_neuron, :execution_profiles)
    original_node_profiles = System.get_env("MN_NODE_EXECUTION_PROFILES")
    original_capabilities = System.get_env("MN_NODE_CAPABILITIES")
    original_gpu = System.get_env("MN_NODE_GPU")
    original_profile_health = System.get_env("MN_EXECUTION_PROFILE_HEALTH_JSON")

    on_exit(fn ->
      restore_app_env(:execution_profiles, original_profiles)
      restore_env("MN_NODE_EXECUTION_PROFILES", original_node_profiles)
      restore_env("MN_NODE_CAPABILITIES", original_capabilities)
      restore_env("MN_NODE_GPU", original_gpu)
      restore_env("MN_EXECUTION_PROFILE_HEALTH_JSON", original_profile_health)
    end)

    :ok
  end

  test "a profile, not the manifest, owns pool and GPU settings" do
    Application.put_env(:mirror_neuron, :execution_profiles, %{
      "privileged-video" => %{"pool" => "opencv_gpu", "slots" => 2, "gpu" => true}
    })

    config =
      Profile.apply_to_config(%{
        "execution_profile" => "privileged-video",
        "pool" => "default",
        "pool_slots" => 99,
        "image" => "worker:prepared",
        "runner_module" => ConfigEchoRunner,
        "output_message_type" => nil
      })

    assert config["execution_profile"] == "privileged-video"
    assert config["pool"] == "opencv_gpu"
    assert config["pool_slots"] == 2
    assert config["gpu"] == true
    assert config["image"] == "worker:prepared"
    assert config["runner_module"] == ConfigEchoRunner
    assert Map.has_key?(config, "output_message_type")
  end

  test "capability matching accepts only healthy nodes that advertise the required profile" do
    Application.put_env(:mirror_neuron, :execution_profiles, %{
      "opencv-video-guardian" => %{
        "gpu" => true,
        "required_capabilities" => ["video-codec:h264"]
      }
    })

    eligible = %{
      "node" => "video-a@test",
      "status" => "healthy",
      "profiles" => ["opencv-video-guardian"],
      "gpu" => true,
      "capabilities" => ["video-codec:h264", "ffmpeg"]
    }

    missing_profile = %{eligible | "node" => "general@test", "profiles" => []}
    missing_gpu = %{eligible | "node" => "cpu-only@test", "gpu" => false}
    missing_codec = %{eligible | "node" => "codec-missing@test", "capabilities" => ["ffmpeg"]}

    assert Profile.eligible_node?("opencv-video-guardian", eligible)
    refute Profile.eligible_node?("opencv-video-guardian", missing_profile)
    refute Profile.eligible_node?("opencv-video-guardian", missing_gpu)
    refute Profile.eligible_node?("opencv-video-guardian", missing_codec)
  end

  test "warmup failure removes a profile from this node advertisement" do
    Application.put_env(:mirror_neuron, :execution_profiles, %{
      "ready-profile" => %{"warmup_command" => "exit 0"},
      "broken-profile" => %{"warmup_command" => "echo broken && exit 7"}
    })

    System.put_env("MN_NODE_EXECUTION_PROFILES", "ready-profile,broken-profile")
    System.put_env("MN_NODE_GPU", "false")
    System.delete_env("MN_EXECUTION_PROFILE_HEALTH_JSON")

    advertisement = Profile.node_advertisement()

    assert is_list(advertisement["profiles"])
    refute "broken-profile" in advertisement["profiles"]
    assert get_in(advertisement, ["profile_health", "ready-profile", "status"]) == "not_ready"
    assert get_in(advertisement, ["profile_health", "broken-profile", "status"]) == "not_ready"
  end

  test "SDK health gates advertised profiles and merges capabilities of ready profiles" do
    Application.put_env(:mirror_neuron, :execution_profiles, %{
      "cpu-profile" => %{capabilities: ["cpu", "onnx"]},
      "gpu-profile" => %{capabilities: "gpu, cuda", warmup_command: "prepare"},
      "unhealthy-profile" => %{capabilities: "unavailable", warmup_command: "prepare"},
      "unused-profile" => %{capabilities: "unconfigured"}
    })

    System.put_env(
      "MN_NODE_EXECUTION_PROFILES",
      "unknown-profile,gpu-profile,cpu-profile,unhealthy-profile"
    )

    System.put_env("MN_NODE_CAPABILITIES", "cpu")
    System.put_env("MN_NODE_GPU", "yes")

    unhealthy = %{"status" => "unhealthy", "reason" => "warmup failed"}

    System.put_env(
      "MN_EXECUTION_PROFILE_HEALTH_JSON",
      Jason.encode!(%{
        "gpu-profile" => %{"status" => "healthy"},
        "unhealthy-profile" => unhealthy
      })
    )

    assert %{
             "profiles" => ["cpu-profile", "gpu-profile"],
             "profile_health" => health,
             "capabilities" => ["cpu", "onnx", "gpu", "cuda"],
             "gpu" => true
           } = Profile.node_advertisement()

    assert health["unhealthy-profile"] == unhealthy
    refute Map.has_key?(health, "unknown-profile")
    refute Map.has_key?(health, "unused-profile")

    System.put_env("MN_EXECUTION_PROFILE_HEALTH_JSON", "{")

    assert %{"profiles" => ["cpu-profile"], "capabilities" => ["cpu", "onnx"]} =
             Profile.node_advertisement()
  end

  test "an unconfigured profile preserves manifest config and is ineligible for placement" do
    Application.put_env(:mirror_neuron, :execution_profiles, %{})

    assert Profile.apply_to_config(%{profile: :gpu_profile, pool: "local"}) == %{
             "execution_profile" => "gpu_profile",
             "profile" => :gpu_profile,
             "pool" => "local"
           }

    assert {:error, "execution profile \"gpu_profile\" is not configured"} =
             Profile.fetch("gpu_profile")

    refute Profile.eligible_node?("gpu_profile", %{
             "status" => "healthy",
             "profiles" => ["gpu_profile"]
           })
  end

  test "executor uses the pool of a profile at runtime" do
    Application.put_env(:mirror_neuron, :execution_profiles, %{
      "opencv-video-guardian" => %{
        "pool" => "opencv_cpu",
        "pool_slots" => 2
      }
    })

    manager =
      start_supervised!({LeaseManager, name: unique_name(), capacities: %{"opencv_cpu" => 2}})

    node = %{
      node_id: "video_guardian",
      config: %{
        "execution_profile" => "opencv-video-guardian",
        :runner_module => ConfigEchoRunner,
        :lease_manager => manager,
        "output_message_type" => nil
      }
    }

    {:ok, state} = Executor.init(node)

    context = %{
      job_id: "profile-runtime-test",
      node: node,
      coordinator: self(),
      bundle_root: "/tmp",
      manifest_path: "/tmp/manifest.json",
      payloads_path: "/tmp/payloads"
    }

    assert {:ok, next_state, actions} =
             Executor.handle_message(
               MirrorNeuron.Message.new(
                 "profile-runtime-test",
                 "source",
                 "video_guardian",
                 "inspect",
                 %{}
               ),
               state,
               context
             )

    assert next_state.last_result["lease"]["pool"] == "opencv_cpu"
    assert next_state.last_result["lease"]["slots"] == 2

    assert {:event, :profile_config_seen, payload} =
             Enum.find(actions, &match?({:event, :profile_config_seen, _}, &1))

    assert payload["execution_profile"] == "opencv-video-guardian"
    assert payload["pool"] == "opencv_cpu"

    assert_receive {:agent_event, "video_guardian", :executor_lease_requested,
                    %{"pool" => "opencv_cpu", "slots" => 2}}
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:mirror_neuron, key)
  defp restore_app_env(key, value), do: Application.put_env(:mirror_neuron, key, value)

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)

  defp unique_name do
    :"execution-profile-test-#{System.unique_integer([:positive])}"
  end
end
