defmodule MirrorNeuron.Runner.DockerWorkerTest.EnvironmentTest do
  use MirrorNeuron.DockerWorkerCase, async: false

  alias MirrorNeuron.Runner.DockerWorker

  setup do
    names = ~w(MN_GRPC_AUTH_TOKEN MN_CONTEXT_ADDR MN_CONTEXT_AUTH_TOKEN MN_NODE_RUNTIME_MODELS)
    previous = Map.new(names, &{&1, System.get_env(&1)})
    on_exit(fn -> System.put_env(previous) end)

    System.put_env(%{
      "MN_GRPC_AUTH_TOKEN" => "execution-fixture",
      "MN_CONTEXT_ADDR" => "membrane-context-engine:50052",
      "MN_CONTEXT_AUTH_TOKEN" => "context-fixture"
    })
  end

  defp environment(config, opts \\ []) do
    assert {:ok, result} =
             DockerWorker.run(%{}, config, [job_id: "job", agent_id: "worker"] ++ opts)

    refute result["stdout"] =~ "fixture"
  end

  test "Core's address and credential always come from the execution node", %{state: state} do
    environment(
      prepared(state, "Ready", %{
        "command" => ["true"],
        "environment" => %{
          "MN_GRPC_AUTH_TOKEN" => "surface-fixture",
          "MN_GRPC_TARGET" => "127.0.0.1:1",
          "MN_REDIS_URL" => "redis://:fixture@redis:6379/0",
          "MN_JOB_SHARED_STORAGE_ROOT" => "/runtime/shared/submissions/submission-1"
        }
      })
    )

    sent = request(state)["environment"]
    assert sent["MN_GRPC_TARGET"] == "host.openshell.internal:55051"
    assert sent["MN_GRPC_AUTH_TOKEN"] == "execution-fixture"
    assert sent["MN_JOB_SHARED_STORAGE_ROOT"] == "/runtime/shared/submissions/submission-1"
    assert sent["MN_DOCKER_WORKER_CONTAINER_NAME"] == "owned-worker"
    refute Map.has_key?(sent, "MN_LITELLM_GATEWAY_INTERNAL_API_BASE")
    refute Map.has_key?(sent, "MN_REDIS_URL")
  end

  test "a service has its sandbox address only if the policy grants it", %{state: state} do
    config =
      prepared(state, "Ready", %{
        "command" => ["true"],
        "environment" => %{"MN_CONTEXT_ADDR" => "from-another-node:1"}
      })

    environment(config)
    refute Map.has_key?(request(state)["environment"], "MN_CONTEXT_ADDR")
    refute Map.has_key?(request(state)["environment"], "MN_CONTEXT_AUTH_TOKEN")

    config
    |> update_in(
      ["sandbox", "services"],
      &Map.merge(&1, %{
        "context" => ["host.openshell.internal:50052"],
        "models" => ["host.openshell.internal:4000", "10.0.0.2:4000"]
      })
    )
    |> environment()

    sent = request(state)["environment"]
    assert sent["MN_CONTEXT_ADDR"] == "host.openshell.internal:50052"
    assert sent["MN_CONTEXT_AUTH_TOKEN"] == "context-fixture"

    assert sent["MN_LITELLM_GATEWAY_INTERNAL_API_BASE"] ==
             "http://host.openshell.internal:4000/v1"
  end

  test "a grant brings the address of Membrane without a submitted setting", %{state: state} do
    prepared(state, "Ready", %{"command" => ["true"]})
    |> update_in(
      ["sandbox", "services"],
      &Map.put(&1, "context", ["host.openshell.internal:50052"])
    )
    |> environment()

    sent = request(state)["environment"]
    assert sent["MN_CONTEXT_ADDR"] == "host.openshell.internal:50052"
    assert sent["MN_CONTEXT_AUTH_TOKEN"] == "context-fixture"
  end

  test "a managed model is prepared by the worker on its first use", %{state: state} do
    parent = self()

    prepared(state, "Ready", %{
      "command" => ["true"],
      "environment" => %{
        "MN_LLM_PROVIDER" => "docker_model_runner",
        "MN_LLM_RUNTIME_MODEL" => "ai/nemotron3:latest",
        "MN_RUNTIME_MODEL_MANAGED" => "true"
      }
    })
    |> environment(event_callback: &send(parent, {:docker_event, &1, &2}))

    assert_receive {:docker_event, "docker_worker_model_prepare_deferred",
                    %{"model" => "ai/nemotron3:latest"}}
  end

  test "an unmanaged model must be prepared or have an endpoint", %{state: state} do
    model = %{
      "MN_LLM_PROVIDER" => "docker_model_runner",
      "MN_LLM_RUNTIME_MODEL" => "ai/nemotron3:latest"
    }

    config = prepared(state, "Ready", %{"command" => ["true"], "environment" => model})
    assert {:error, reason} = DockerWorker.run(%{}, config, job_id: "job", agent_id: "worker")
    assert reason =~ "is not prepared"

    endpoints = Jason.encode!(%{"nemotron3" => %{"model" => "nemotron3"}})
    environment(put_in(config, ["environment", "MN_MODEL_ENDPOINTS_JSON"], endpoints))
    System.put_env("MN_NODE_RUNTIME_MODELS", "nemotron3")
    environment(config)
  end
end
