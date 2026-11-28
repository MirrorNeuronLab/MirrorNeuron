defmodule MirrorNeuron.Runner.WitMicroserviceTest do
  use ExUnit.Case, async: false
  alias MirrorNeuron.Sandbox.WitNativeSkills

  test "only the selected dependency binds the executor to its job's Docker recipe" do
    key = :native_sdk_grpc_job_response_client
    previous = Application.get_env(:mirror_neuron, key)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:mirror_neuron, key, previous),
        else: Application.delete_env(:mirror_neuron, key)
    end)

    model = %{
      "model" => "job-ocr",
      "model_spec" => %{
        "docker" => %{"image" => "registry/ocr@sha256:" <> String.duplicate("b", 64)}
      }
    }

    dep = %{
      "type" => "microservice",
      "source" => "docker",
      "name" => "nvidia_ocr_skill",
      "service" => "documents",
      "version" => "1.0.0",
      "sha256" => String.duplicate("a", 64)
    }

    record = %{
      "manifest" => %{
        "skill_dependencies" => [dep],
        "runtime" => %{"models" => %{"documents" => model}}
      }
    }

    scope = %{"job_id" => "job", "execution_id" => "execution", "runtime_run_id" => "workflow"}
    native = %{skills: [dep["name"]], executor: node(), access: "read_only"}
    args = Jason.encode!(%{"service_model" => "untrusted"})

    Application.put_env(:mirror_neuron, key, fn _, request, _ ->
      cmd = Jason.decode!(request.resource_json)
      assert cmd["kind"] == "wit_skill_microservice"
      assert cmd["service_model"] == model
      assert cmd["scope"] == scope
      assert cmd["arguments"]["service_model"] == "untrusted"
      {:ok, %Mirrorneuron.Cluster.V1.SetResourceResponse{resource_json: ~s({"value":"served"})}}
    end)

    assert {:ok, ~s("served")} ==
             WitNativeSkills.call(record, scope, "nvidia-ocr.extract", args, native)

    assert {:error, :invalid_native_skill_request} ==
             WitNativeSkills.call(record, scope, "nvidia-ocr.extract", args, %{
               native
               | skills: []
             })

    missing = put_in(record, ["manifest", "runtime", "models"], %{})

    assert {:error, :invalid_native_skill_request} ==
             WitNativeSkills.call(missing, scope, "nvidia-ocr.extract", args, native)
  end
end
