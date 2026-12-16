defmodule MirrorNeuron.Runner.WitPackagesTest do
  use ExUnit.Case, async: false
  alias MirrorNeuron.Sandbox.{WitBroker, WitPackages}

  setup do
    key = :native_sdk_grpc_job_response_client
    previous = Application.get_env(:mirror_neuron, key)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:mirror_neuron, key, previous),
        else: Application.delete_env(:mirror_neuron, key)
    end)

    {:ok, key: key}
  end

  @record %{
    "manifest" => %{
      "skill_dependencies" => [
        %{
          "type" => "pip",
          "name" => "humanize",
          "version" => "4.9.0",
          "exports" => %{"intcomma" => "humanize:intcomma"}
        },
        %{
          "type" => "npm",
          "source" => "npmjs",
          "name" => "lodash",
          "version" => "4.17.21",
          "exports" => %{"kebab" => "lodash:kebabCase"}
        }
      ],
      "packages" => [%{"type" => "pip", "name" => "plain", "version" => "1.0"}]
    }
  }
  @scope %{"job_id" => "job", "execution_id" => "execution", "runtime_run_id" => "run"}

  test "resolves only declared, selected exports and forwards the target", %{key: key} do
    native = %{
      package_exports: %{"humanize" => ["intcomma"], "lodash" => ["kebab"]},
      executor: node()
    }

    Application.put_env(:mirror_neuron, key, fn _, request, _ ->
      cmd = Jason.decode!(request.resource_json)
      assert cmd["kind"] == "wit_package_call"
      assert cmd["pip_requirements"] == ["humanize==4.9.0"]
      value = %{"python" => "1,234", "node" => "a-b"}[cmd["runtime"]]
      assert cmd["target"] in ["humanize:intcomma", "lodash:kebabCase"]

      {:ok,
       %Mirrorneuron.Cluster.V1.SetResourceResponse{
         resource_json: Jason.encode!(%{"value" => value})
       }}
    end)

    assert {:ok, ~s("1,234")} ==
             WitPackages.call(
               @record,
               @scope,
               ["humanize", "intcomma", ~s({"args":[1234]})],
               native
             )

    assert {:ok, ~s("a-b")} ==
             WitPackages.call(@record, @scope, ["lodash", "kebab", ~s({"args":["A B"]})], native)

    for args <- [
          ["humanize", "naturalsize", "{}"],
          ["lodash", "kebab", "not json"],
          ["plain", "x", "{}"],
          ["humanize", "intcomma"]
        ] do
      assert {:error, :invalid_package_call} == WitPackages.call(@record, @scope, args, native)
    end

    assert {:error, :invalid_package_call} ==
             WitPackages.call(@record, @scope, ["humanize", "intcomma", "{}"], %{
               native
               | package_exports: %{}
             })
  end

  test "packages.call is a grantable capability" do
    assert :ok == WitBroker.validate(["packages.call"])
  end
end
