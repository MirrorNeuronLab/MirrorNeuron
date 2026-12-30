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
    record = %{
      "attempt_id" => "execution:2",
      "manifest" => %{"packages" => [%{"type" => "pip", "name" => "tool"}]}
    }

    scope = %{"job_id" => "job", "execution_id" => "execution", "runtime_run_id" => "run"}
    native = %{agent_skills: ["agent-browser"], executor: node(), timeout_seconds: 120}

    Application.put_env(:mirror_neuron, key, fn _, request, _ ->
      cmd = Jason.decode!(request.resource_json)
      assert cmd["kind"] == "wit_agent_skill"
      assert cmd["scope"] == scope
      assert cmd["attempt_id"] == "execution:2"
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

  test "a skill file reaches the step as JSON, like every other result", %{key: key} do
    scope = %{"job_id" => "job", "execution_id" => "execution", "runtime_run_id" => "run"}
    native = %{agent_skills: ["agent-browser"], executor: node()}

    # The last file is valid JSON itself, so an unencoded reply would change its meaning.
    for text <- ["---\nname: agent-browser\n---\nOpen \"pages\".\n", "", ~s({"exit_code":0})] do
      Application.put_env(:mirror_neuron, key, fn _, request, _ ->
        assert Jason.decode!(request.resource_json)["operation"] == "read"
        json = Jason.encode!(%{"value" => text})
        {:ok, %Mirrorneuron.Cluster.V1.SetResourceResponse{resource_json: json}}
      end)

      assert {:ok, reply} =
               WitAgentSkills.call(
                 %{"attempt_id" => "execution:1"},
                 scope,
                 "read",
                 ["agent-browser", "SKILL.md"],
                 native
               )

      assert Jason.decode(reply) == {:ok, text}
    end
  end

  test "only a step with the load capability reaches the catalog, and the run records it", %{
    key: key
  } do
    scope = %{"job_id" => "job", "execution_id" => "execution", "runtime_run_id" => "run"}
    native = %{agent_skills: [], load_skills: true, executor: node()}
    test = self()

    Application.put_env(:mirror_neuron, key, fn _, request, _ ->
      cmd = Jason.decode!(request.resource_json)
      send(test, {:command, cmd["operation"], cmd["load_granted"], cmd["arguments"]})
      value = %{"name" => "pdf-tools", "commit" => "c1", "changed" => true}
      json = Jason.encode!(%{"value" => value})
      {:ok, %Mirrorneuron.Cluster.V1.SetResourceResponse{resource_json: json}}
    end)

    call = &WitAgentSkills.call(%{"attempt_id" => "execution:1"}, scope, &1, &2, &3)
    assert {:ok, _} = call.("available", [], native)
    assert_received {:command, "available", true, []}
    assert {:ok, _} = reply = call.("load", ["pdf-tools"], native)
    assert_received {:command, "load", true, ["pdf-tools"]}

    # A step without the capability asks as one, and the SDK refuses it.
    assert {:ok, _} = call.("load", ["x"], %{native | load_skills: false, agent_skills: ["*"]})
    assert_received {:command, "load", false, ["x"]}

    for {operation, args} <- [{"available", ["x"]}, {"load", []}, {"load", ["a", "b"]}] do
      assert {:error, :invalid_agent_skill_request} == call.(operation, args, native)
    end

    ref = make_ref()
    assert reply == WitAgentSkills.announce(self(), ref, "agent-skill-control.load", reply)
    assert_received {:wit_model_status, ^ref, {:skill, "load", "pdf-tools", "c1"}}

    again = {:ok, ~s({"name":"pdf-tools","commit":"c1","changed":false})}
    WitAgentSkills.announce(self(), ref, "agent-skill-control.load", again)
    WitAgentSkills.announce(self(), ref, "agent-skills.run", reply)
    refute_received {:wit_model_status, _, _}
  end

  test "one capability covers the whole catalog interface" do
    ask = fn grants, operation ->
      WitBroker.with_socket(grants, fn key, _ -> {:ok, key} end, fn socket ->
        {:ok, peer} =
          :gen_tcp.connect({:local, to_charlist(socket)}, 0, [:binary, active: false, packet: 4])

        request = %{"service" => "agent-skill-control", "operation" => operation, "args" => []}
        :ok = :gen_tcp.send(peer, Jason.encode!(request))
        {:ok, reply} = :gen_tcp.recv(peer, 0, 5_000)
        :gen_tcp.close(peer)
        Jason.decode!(reply)
      end)
    end

    assert :ok == WitBroker.validate(["agent-skills.load"])
    assert {:error, _} = WitBroker.validate(["agent-skill-control.load"])

    for operation <- ~w(available load unload) do
      denied = %{"error" => "Capability denied"}
      assert denied == ask.(["agent-skills.list", "agent-skills.run"], operation)

      assert %{"ok" => "agent-skill-control." <> ^operation} =
               ask.(["agent-skills.load"], operation)
    end
  end

  test "agent-skills operations are grantable capabilities" do
    assert :ok ==
             WitBroker.validate(["agent-skills.list", "agent-skills.read", "agent-skills.run"])

    assert {:error, _} = WitBroker.validate(["agent-skills.delete"])
  end
end
