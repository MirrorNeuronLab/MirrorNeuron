defmodule MirrorNeuron.Runner.WitAgentSkillsTest do
  use ExUnit.Case, async: false
  alias MirrorNeuron.Sandbox.{WitAgentSkills, WitBroker}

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

  test "forwards the step selection and decoded options to the executor", %{key: key} do
    record = %{"manifest" => %{"packages" => [%{"type" => "pip", "name" => "tool"}]}}
    scope = %{"job_id" => "job", "execution_id" => "execution", "runtime_run_id" => "run"}
    native = %{agent_skills: ["agent-browser"], executor: node(), timeout_seconds: 120}

    Application.put_env(:mirror_neuron, key, fn _, request, _ ->
      cmd = Jason.decode!(request.resource_json)
      assert cmd["kind"] == "wit_agent_skill"
      assert cmd["scope"] == scope
      assert cmd["selected"] == ["agent-browser"]
      assert cmd["pip_declared"] == true
      assert cmd["timeout_seconds"] == 120

      assert cmd["arguments"] == [
               "agent-browser",
               ["agent-browser", "open", "https://example.com"],
               %{"timeout_seconds" => 30}
             ]

      {:ok,
       %Mirrorneuron.Cluster.V1.SetResourceResponse{resource_json: ~s({"value":{"exit_code":0}})}}
    end)

    assert {:ok, ~s({"exit_code":0})} ==
             WitAgentSkills.call(
               record,
               scope,
               "run",
               [
                 "agent-browser",
                 ["agent-browser", "open", "https://example.com"],
                 ~s({"timeout_seconds":30})
               ],
               native
             )

    for {op, args} <- [
          {"run", ["agent-browser", [], "{}"]},
          {"run", ["agent-browser", ["x"], "not json"]},
          {"read", ["agent-browser"]},
          {"list", ["extra"]},
          {"delete", []}
        ] do
      assert {:error, :invalid_agent_skill_request} ==
               WitAgentSkills.call(record, scope, op, args, native)
    end

    # A step that selects no public skill cannot reach any.
    assert {:error, :invalid_agent_skill_request} ==
             WitAgentSkills.call(record, scope, "list", [], %{native | agent_skills: []})
  end

  test "agent-skills operations are grantable capabilities" do
    assert :ok ==
             WitBroker.validate(["agent-skills.list", "agent-skills.read", "agent-skills.run"])

    assert {:error, _} = WitBroker.validate(["agent-skills.delete"])
  end
end
