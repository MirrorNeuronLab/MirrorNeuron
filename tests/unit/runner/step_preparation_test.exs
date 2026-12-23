defmodule MirrorNeuron.Runner.StepPreparationTest do
  use ExUnit.Case, async: false
  alias MirrorNeuron.Runner.{CommandBudget, StepPreparation}

  setup do
    key = :native_sdk_grpc_job_response_client
    previous = Application.get_env(:mirror_neuron, key)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:mirror_neuron, key, previous),
        else: Application.delete_env(:mirror_neuron, key)
    end)

    parent = self()

    answer = fn reply ->
      Application.put_env(:mirror_neuron, key, fn _target, request, _timeout ->
        send(parent, {:sdk, Jason.decode!(request.resource_json)})
        reply
      end)
    end

    opts = [
      job_id: "execution",
      run_id: "workflow",
      agent_id: "worker",
      event_callback: fn type, payload -> send(parent, {:event, type, payload}) end
    ]

    {:ok, answer: answer, opts: opts}
  end

  defp ready,
    do: {:ok, %Mirrorneuron.Cluster.V1.SetResourceResponse{resource_json: ~s({"status":"ready"})}}

  test "a step that has everything asks for nothing", %{answer: answer, opts: opts} do
    answer.(ready())
    assert :ok = StepPreparation.ensure(%{}, opts)
    assert :ok = StepPreparation.ensure(%{"sandbox" => %{"name" => "mn-dw-a"}}, opts)
    refute_received {:sdk, _}
    refute_received {:event, _, _}
  end

  test "a deferred worker and its skills are requested for the run attempt", context do
    context.answer.(ready())

    config = %{
      "mn_agent_skills_id" => "activation",
      "sandbox" => %{"name" => "mn-dw-a", "deferred" => true},
      "timeout_seconds" => 60,
      "environment" => %{"MN_JOB_ID" => "job", "MN_ATTEMPT_ID" => "execution:3"}
    }

    assert :ok = StepPreparation.ensure(config, context.opts)
    assert_received {:sdk, command}

    assert %{
             "kind" => "prepare_step",
             "agent_skills" => true,
             "container_name" => "mn-dw-a",
             "attempt_id" => "execution:3",
             "timeout_seconds" => 60,
             "scope" => %{
               "job_id" => "job",
               "execution_id" => "execution",
               "runtime_run_id" => "workflow"
             }
           } = command

    assert_received {:event, "runtime_preparation_started", started}
    assert_received {:event, "runtime_preparation_finished", %{"status" => "completed"}}

    # The step's own limit stands still while this preparation is active.
    started = Map.put(started, "attempt_id", "command")
    budget = CommandBudget.new(1_000, %{}, 0)
    {plain, _} = CommandBudget.remaining(budget, 900)
    budget = CommandBudget.observe(budget, "runtime_preparation_started", started, 0)
    {paused, _} = CommandBudget.remaining(budget, 900)
    assert {plain, paused} == {100, 1_000}
  end

  test "a stopped or abandoned step does not wait for its build", %{opts: opts} do
    parent = self()
    key = :native_sdk_grpc_job_response_client

    Application.put_env(:mirror_neuron, key, fn _target, _request, _timeout ->
      send(parent, {:building, self()})
      Process.sleep(:infinity)
    end)

    config = %{"sandbox" => %{"name" => "mn-dw-a", "deferred" => true}}
    owner = spawn(fn -> Process.sleep(:infinity) end)

    for stop <- [
          fn step -> send(step, :terminate_docker_command) end,
          fn _step -> Process.exit(owner, :kill) end
        ] do
      step =
        spawn(fn ->
          opts = Keyword.put(opts, :docker_owner_monitor, Process.monitor(owner))
          send(parent, {:result, StepPreparation.ensure(config, opts)})
        end)

      assert_receive {:building, call}, 1_000
      call = Process.monitor(call)
      stop.(step)
      assert_receive {:result, {:error, reason}}, 1_000
      assert reason =~ "stopped"
      assert_receive {:DOWN, ^call, :process, _, _}, 1_000
      assert_receive {:event, "runtime_preparation_finished", %{"status" => "failed"}}
    end
  end

  test "a failed preparation fails the step and says why", %{answer: answer, opts: opts} do
    answer.({:error, "image build failed"})
    config = %{"sandbox" => %{"name" => "mn-dw-a", "deferred" => true}}
    assert {:error, reason} = StepPreparation.ensure(config, opts)
    assert reason =~ "image build failed"
    assert_received {:event, "runtime_preparation_finished", %{"status" => "failed"}}
  end
end
