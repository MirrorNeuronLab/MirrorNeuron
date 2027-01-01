defmodule MirrorNeuron.Cluster.Reconciler.RunnerHandoffTest do
  use MirrorNeuron.ReconciliationCase, async: false

  alias MirrorNeuron.Cluster.Reconciler.Processes
  alias MirrorNeuron.DistributedRegistry

  test "a runner registration still fences replacement after the coordinator has disappeared" do
    id = unique_job_id("retiring-runner")
    key = {:job_runner, id}
    assert {:ok, _} = Horde.Registry.register(DistributedRegistry, key, nil)
    assert [] = Horde.Registry.lookup(DistributedRegistry, {:job, id})
    owner = self()

    MirrorNeuron.RuntimeFixtures.Helpers.wait_until(fn ->
      match?([{^owner, _}], Horde.Registry.lookup(DistributedRegistry, key))
    end)

    result =
      Processes.start_job_runner(id, %{}, %{"job_id" => id}, %{},
        existing_runner_stop_timeout_ms: 0,
        start_job_runner: job_starter(owner)
      )

    refute_received {:job_started, ^id, _}
    refute result == :ok
  end

  test "a cleared handoff launches once with the original run, generation and replacement placement" do
    id = unique_job_id("replacement")

    job = %{
      "job_id" => id,
      "stable_job_id" => "stable",
      "run_id" => "run-5",
      "data_generation" => 7,
      "job_data_access" => "exclusive",
      "manifest_ref" => %{"id" => "bundle-5"}
    }

    plan = %{"placements" => [%{"agent_id" => "worker", "node" => "runtime@next"}]}

    opts = [
      existing_runner_stop_timeout_ms: 0,
      start_job_runner: job_starter(self()),
      preferred_start_node: "runtime@next",
      restart_reason: "node down"
    ]

    assert :ok = Processes.start_job_runner(id, %{}, job, plan, opts)
    assert_received {:job_started, ^id, args}
    assert args[:run_id] == "run-5"
    assert args[:stable_job_id] == "stable"
    assert args[:data_generation] == 7
    assert args[:job_data_access] == "exclusive"
    assert args[:bundle_ref] == job["manifest_ref"]
    assert args[:preferred_start_node] == "runtime@next"
    assert args[:scheduler_plan] == plan
    assert args[:restart_reason] == "node down"
    refute_received {:job_started, _, _}
  end
end
