defmodule MirrorNeuron.Runner.RunnerPreparationAndPythonEnvTest do
  use ExUnit.Case, async: false

  alias MirrorNeuron.Runner.DockerWorker.Preparation
  alias MirrorNeuron.Runner.Native.PythonEnvironment

  describe "DockerWorker.Preparation" do
    test "resolve_image accepts prebuilt image keys and rejects inline build directives" do
      assert {:ok, "ghcr.io/mn/worker:1.0"} =
               Preparation.resolve_image(%{"image" => "ghcr.io/mn/worker:1.0"}, "/tmp", [])

      assert {:ok, "ghcr.io/mn/legacy:1.0"} =
               Preparation.resolve_image(
                 %{"docker_image" => "ghcr.io/mn/legacy:1.0"},
                 "/tmp",
                 []
               )

      assert {:ok, "ghcr.io/mn/nested:1.0"} =
               Preparation.resolve_image(
                 %{"docker" => %{"image" => "ghcr.io/mn/nested:1.0"}},
                 "/tmp",
                 []
               )

      for build_cfg <- [
            %{"docker_worker_image" => "./Dockerfile"},
            %{"build" => "./context"},
            %{"docker" => %{"build" => "./context", "image" => "ignored:latest"}}
          ] do
        assert {:error, msg} = Preparation.resolve_image(build_cfg, "/tmp", [])
        assert msg =~ "image build is owned by mn-python-sdk/API/CLI"
      end

      assert {:error, missing_msg} = Preparation.resolve_image(%{}, "/tmp", [])
      assert missing_msg =~ "docker_worker requires config.image"
    end

    test "reject_published_ports blocks host port publishing across all config shapes" do
      assert :ok = Preparation.reject_published_ports(%{})
      assert :ok = Preparation.reject_published_ports(%{"docker" => %{"ports" => []}})

      for bad <- [
            %{"publish_ports" => ["8080:80"]},
            %{"docker" => %{"publish_ports" => ["8080:80"]}},
            %{"docker" => %{"ports" => ["127.0.0.1:9000:9000"]}}
          ] do
        assert {:error, msg} = Preparation.reject_published_ports(bad)
        assert msg =~ "does not publish host ports"
      end
    end

    test "ensure_docker_model_runner_model matches ai/ and :latest model variants and rejects unprepared models" do
      parent = self()

      opts = [
        event_callback: fn type, payload -> send(parent, {:runner_event, type, payload}) end
      ]

      assert :ok =
               Preparation.ensure_docker_model_runner_model(
                 %{"environment" => %{"MN_LLM_PROVIDER" => "openai", "MN_LLM_MODEL" => "gpt-4o"}},
                 opts
               )

      assert :ok =
               Preparation.ensure_docker_model_runner_model(
                 %{
                   "environment" => %{
                     "MN_LLM_PROVIDER" => "dmr",
                     "MN_LLM_MODEL" => "qwen2.5",
                     "MN_RUNTIME_MODEL_MANAGED" => "true"
                   }
                 },
                 opts
               )

      assert_receive {:runner_event, "docker_worker_model_prepare_deferred",
                      %{"status" => "deferred", "model" => "qwen2.5"}}

      endpoints_json =
        Jason.encode!(%{
          "default" => %{"runtime_model" => "ai/llama3.2:latest"}
        })

      assert :ok =
               Preparation.ensure_docker_model_runner_model(
                 %{
                   "environment" => %{
                     "MN_LLM_PROVIDER" => "docker_model_runner",
                     "MN_LLM_RUNTIME_MODEL" => "llama3.2",
                     "MN_MODEL_ENDPOINTS_JSON" => endpoints_json
                   }
                 },
                 opts
               )

      assert :ok =
               Preparation.ensure_docker_model_runner_model(
                 %{
                   "environment" => %{
                     "MN_LLM_PROVIDER" => "docker-model-runner",
                     "MN_LLM_MODEL" => "ai/mistral:latest",
                     "MN_PREPARED_RUNTIME_MODELS_JSON" => Jason.encode!(["mistral"])
                   }
                 },
                 opts
               )

      assert {:error, reason} =
               Preparation.ensure_docker_model_runner_model(
                 %{
                   "environment" => %{
                     "MN_LLM_PROVIDER" => "dmr",
                     "MN_LLM_MODEL" => "unprepared-model-7b"
                   }
                 },
                 opts
               )

      assert reason =~ "unprepared-model-7b is not prepared"

      assert_receive {:runner_event, "docker_worker_model_not_prepared",
                      %{"status" => "failed", "model" => "unprepared-model-7b"}}
    end
  end

  describe "Native.PythonEnvironment" do
    setup do
      tmp_dir =
        Path.join(
          System.tmp_dir!(),
          "mn_py_env_unit_#{System.unique_integer([:positive])}"
        )

      payloads_dir = Path.join(tmp_dir, "payloads")
      venv_dir = Path.join(tmp_dir, "prepared-venv")
      File.mkdir_p!(payloads_dir)
      File.mkdir_p!(Path.join(venv_dir, "bin"))
      File.write!(Path.join(payloads_dir, "requirements.txt"), "httpx==0.27.0\n")

      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      %{tmp_dir: tmp_dir, payloads_dir: payloads_dir, venv_dir: venv_dir}
    end

    test "validates python_environment structure, requirements path containment, and package list",
         %{payloads_dir: payloads_dir} do
      assert {:ok, nil} = PythonEnvironment.ensure_python_environment(%{}, [])

      assert {:error, "python_environment must be an object"} =
               PythonEnvironment.ensure_python_environment(
                 %{"python_environment" => "venv"},
                 []
               )

      assert {:error, msg} =
               PythonEnvironment.ensure_python_environment(
                 %{"python_environment" => %{"requirements" => "../outside.txt"}},
                 payloads_path: payloads_dir
               )

      assert msg =~ "relative path inside payloads/"

      assert {:error, "python_environment packages must be a list of non-empty strings"} =
               PythonEnvironment.ensure_python_environment(
                 %{"python_environment" => %{"packages" => ["pytest", "  "]}},
                 []
               )

      assert {:error, "python_environment packages must be a list of strings"} =
               PythonEnvironment.ensure_python_environment(
                 %{"python_environment" => %{"packages" => "pytest"}},
                 []
               )

      assert {:error, "python_environment requirements require a blueprint payloads path"} =
               PythonEnvironment.ensure_python_environment(
                 %{"python_environment" => %{"requirements" => "requirements.txt"}},
                 []
               )
    end

    test "requires SDK-prepared venv when packages or requirements are declared and applies env vars",
         %{payloads_dir: payloads_dir, venv_dir: venv_dir} do
      unprepared_cfg = %{
        "python_environment" => %{
          "requirements" => "requirements.txt",
          "packages" => ["pydantic"]
        },
        "environment" => %{
          "MN_BLUEPRINT_CONFIG_JSON" =>
            Jason.encode!(%{"identity" => %{"blueprint_id" => "bp-science"}})
        }
      }

      assert {:error, unprepared_msg} =
               PythonEnvironment.ensure_python_environment(
                 unprepared_cfg,
                 payloads_path: payloads_dir
               )

      assert unprepared_msg =~ "python_environment preparation is owned by mn-python-sdk/API/CLI"

      prepared_cfg =
        put_in(unprepared_cfg, ["python_environment", "prepared_path"], venv_dir)

      assert {:ok, resolved} =
               PythonEnvironment.ensure_python_environment(
                 prepared_cfg,
                 payloads_path: payloads_dir
               )

      assert resolved.dir == Path.expand(venv_dir)
      assert resolved.bin == Path.join(Path.expand(venv_dir), "bin")

      applied = PythonEnvironment.apply_python_environment_env(%{"PATH" => "/usr/bin"}, resolved)
      assert applied["VIRTUAL_ENV"] == resolved.dir
      assert applied["MN_PYTHON_ENV"] == resolved.dir
      assert String.starts_with?(applied["PATH"], resolved.bin <> ":/usr/bin")
      assert PythonEnvironment.apply_python_environment_env(%{"A" => "1"}, nil) == %{"A" => "1"}
    end
  end
end
