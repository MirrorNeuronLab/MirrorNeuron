defmodule MirrorNeuron.Runtime.JobCoordinator.OwnerContractTest do
  use MirrorNeuron.RedisStoreCase, async: false

  alias MirrorNeuron.Manifest
  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Runtime.{JobCoordinator, WorkflowLedger}

  alias MirrorNeuron.Runtime.JobCoordinator.{
    Policy,
    Processes,
    Recovery,
    Snapshots,
    Topology,
    Workers,
    Workflow
  }

  defp manifest(worker) do
    {:ok, manifest} =
      Manifest.load(%{
        "apiVersion" => "mn.workflow/v1",
        "kind" => "Workflow",
        "manifest_version" => "1.0",
        "graph_id" => "owner-contract",
        "entrypoints" => [worker],
        "policies" => %{"workflow_budgets" => %{"research" => %{"limit" => 1}}},
        "flow" => %{
          "nodes" => [%{"node_id" => worker, "agent_type" => "router"}],
          "edges" => [],
          "steps" => [%{"id" => "research", "agent_id" => worker}]
        }
      })

    manifest
  end

  setup %{namespace: id} do
    opts = [stable_job_id: "stable-#{id}", run_id: "run-#{id}", attempt: 3, data_generation: 2]

    assert {:ok, state, {:continue, :bootstrap}} =
             JobCoordinator.init({id, manifest("worker"), opts})

    {:ok, state: state}
  end

  test "review recovery persists the stable job, run and attempt separately from execution", %{
    state: state
  } do
    reason = "execution profile unavailable"
    state = %{state | status: "running", result_ref: "result-3", workflow_state_ref: "workflow-3"}
    assert :ok = Snapshots.persist_job_with_recovery(state, reason)
    assert {:ok, saved} = RedisStore.fetch_job(state.job_id)
    assert saved["status"] == "paused"
    assert saved["job_id"] == state.job_id
    assert saved["stable_job_id"] == state.opts[:stable_job_id]
    assert saved["run_id"] == state.opts[:run_id]
    assert saved["attempt_id"] == state.opts[:run_id] <> ":3"
    assert saved["workflow_run_id"] == WorkflowLedger.run_id(state.workflow_state)
    assert saved["data_generation"] == 2
    assert saved["artifact_references"] == ["result-3", "workflow-3"]

    assert %{
             "mode" => "clean_restart",
             "requires_review" => true,
             "status" => "paused_for_review",
             "can_resume" => true,
             "reason" => ^reason
           } = saved["recovery"]

    assert saved["recovery_requires_review"] == true
    assert saved["recovery_reason"] == reason
  end

  test "the owner persists a budget debit once and rejects a conflicting limit without writing",
       %{state: state} do
    state = %{state | status: "running"}

    request = %{
      "schema" => "mn.workflow_budget/v1",
      "operation" => "workflow_budget",
      "action" => "start",
      "job_id" => state.opts[:stable_job_id],
      "run_id" => WorkflowLedger.run_id(state.workflow_state),
      "request_id" => String.duplicate("a", 64),
      "name" => "research",
      "limit" => 1,
      "action_type" => "llm_call",
      "stage" => "research",
      "entity_id" => "company",
      "tool" => "model",
      "scope" => "worker",
      "revision" => "v1",
      "metadata" => %{}
    }

    assert {:reply, {:ok, receipt}, debited} =
             JobCoordinator.handle_call({:workflow_budget, request}, nil, state)

    assert receipt["status"] == "admitted"
    assert debited.workflow_budgets != %{}
    assert {:ok, stored} = RedisStore.fetch_job(state.job_id)
    assert stored["workflow_budgets"] == debited.workflow_budgets

    assert {:reply, {:ok, ^receipt}, ^debited} =
             JobCoordinator.handle_call({:workflow_budget, request}, nil, debited)

    assert {:reply, {:error, _}, ^debited} =
             JobCoordinator.handle_call(
               {:workflow_budget, %{request | "limit" => 50}},
               nil,
               debited
             )

    assert {:ok, after_replay} = RedisStore.fetch_job(state.job_id)
    assert after_replay["workflow_budgets"] == stored["workflow_budgets"]
  end

  test "inactive owners defer deliveries and forbid dispatch, budget changes and deployments", %{
    state: initial
  } do
    for status <- ~w(pending paused cancelled failed completed) do
      state = %{initial | status: status}

      for {request, reply} <- [
            {{:workflow_admit_message, "worker", %{}}, {:defer, :workflow_owner_not_running}},
            {{:workflow_source_dispatch, "worker", "research", 3, "origin"},
             {:error, {:retry_later, :workflow_owner_not_running}}},
            {{:workflow_budget, %{}}, {:error, "workflow budget owner is not running"}},
            {{:deploy_agents, ["worker"], state.manifest, %{}, %{}},
             {:error, "job is #{status}"}},
            {{:reschedule_agents, ["worker"], %{}, "lost"}, {:error, "job is #{status}"}}
          ] do
        assert {:reply, ^reply, ^state} = JobCoordinator.handle_call(request, nil, state)
      end

      assert {:noreply, ^state} =
               JobCoordinator.handle_cast(:coordinator_delivery_available, state)

      if status != "paused" do
        assert {:reply, :ok, ^state} =
                 JobCoordinator.handle_call(:checkpoint_owner_shutdown, nil, state)

        assert {:reply, {:error, "job is not running"}, ^state} =
                 JobCoordinator.handle_call(:pause, nil, state)

        assert {:reply, {:error, "job is not paused"}, ^state} =
                 JobCoordinator.handle_call(:resume, nil, state)
      end
    end
  end

  test "late poll and health messages cannot clear a replacement timer or revive a paused owner",
       %{state: previous} do
    token = make_ref()

    state = %{
      previous
      | status: "paused",
        health_check_token: token,
        health_check_timer_ref: make_ref(),
        coordinator_delivery_token: token
    }

    for notification <- [
          {:health_check, make_ref()},
          {:coordinator_delivery_poll, make_ref()},
          {:agent_failed, "worker", :late},
          {:agent_completed_run, "worker", :late}
        ] do
      assert {:noreply, ^state} = JobCoordinator.handle_info(notification, state)
    end

    assert {:noreply, cleared} = JobCoordinator.handle_info({:health_check, token}, state)
    assert cleared == %{state | health_check_timer_ref: nil, health_check_token: nil}
  end

  test "rejected placement updates leave the active plan and topology intact", %{state: state} do
    state = %{state | status: "running"}
    plan = Topology.scheduler_plan(state)

    for request <- [
          {:deploy_agents, ["other"], state.manifest, plan, %{}},
          {:reschedule_agents, ["other"], plan, "unavailable"}
        ] do
      assert {:reply, {:error, :no_matching_agents}, ^state} =
               JobCoordinator.handle_call(request, nil, state)
    end

    assert {:reply, {:error, "deployment target topology is not compatible with this job"},
            ^state} =
             JobCoordinator.handle_call(
               {:deploy_agents, ["worker"], manifest("replacement"), plan, %{}},
               nil,
               state
             )
  end

  test "a placement retry never starts a second copy of completed work", %{state: state} do
    state = %{state | status: "running", completed_agents: MapSet.new(["worker"])}
    plan = Map.put(Topology.scheduler_plan(state), "strategy", "local")

    assert {:reply, {:ok, %{affected_agents: ["worker"], scheduler: ^plan}}, next} =
             JobCoordinator.handle_call(
               {:reschedule_agents, ["other", "worker", "worker"], plan, "replan"},
               nil,
               state
             )

    assert Topology.scheduler_plan(next) == plan
    assert next.completed_agents == state.completed_agents
    assert :missing = Processes.lookup_registered_agent(state.job_id, "worker")
  end

  test "readiness counts only live agents in this execution and lists every missing worker", %{
    state: state
  } do
    {:ok, _} =
      Horde.Registry.register(
        MirrorNeuron.DistributedRegistry,
        {:agent, state.job_id, "worker"},
        nil
      )

    assert :ok = Processes.wait_for_agent_ready(state, "worker", 1000)
    assert :ok = Processes.wait_for_agents_ready(state, 1000)
    refute Processes.agent_ready?(%{state | job_id: state.job_id <> "-other"}, "worker")

    assert {:error, {:agent_lost, "b", detail}} =
             Processes.wait_for_agents_ready(%{state | agent_ids: ["worker", "b", "c"]}, 0)

    assert detail == "timed out waiting for agents to register: b, c"

    assert {:error, "timed out waiting for recovered agent b to register"} =
             Processes.wait_for_agent_ready(state, "b", 0)

    assert :ok = Processes.wait_for_agents_stopped(state, 0, ["b"])

    assert {:error, "timed out waiting for existing agents to stop before recovery"} =
             Processes.wait_for_agents_stopped(state, 0)

    Processes.broadcast_agent_control(%{state | agent_ids: ["worker", "b"]}, :pause)
    assert_receive {:"$gen_cast", :pause}
    refute_received {:"$gen_cast", _}
  end

  describe "worker recovery" do
    setup %{state: initial} do
      restart = %{"attempts" => 1, "delay_ms" => 30_000, "interval_ms" => 60_000}
      policies = Map.put(initial.manifest.policies, "restart", restart)
      state = %{initial | status: "running", manifest: %{initial.manifest | policies: policies}}
      on_exit(fn -> Processes.terminate_agent_workers(state) end)
      {:ok, state: state}
    end

    test "repeated worker deaths preserve the run and restore a paused checkpoint", %{
      state: state
    } do
      plan = %{"placements" => [%{"agent_id" => "worker", "node" => to_string(Node.self())}]}
      state = Topology.put_scheduler_plan(state, plan)
      assert {:ok, _} = Workers.start_agents(state)
      assert :ok = Processes.wait_for_agents_ready(state, 1_000)
      assert {:ok, original} = Processes.lookup_registered_agent(state.job_id, "worker")
      context = :sys.get_state(original).runtime_context
      assert context.workflow_run_id == WorkflowLedger.run_id(state.workflow_state)

      Enum.reduce(1..5, original, fn _, old ->
        ref = Process.monitor(old)
        Process.exit(old, :kill)
        assert_receive {:DOWN, ^ref, :process, ^old, :killed}, 1_000
        assert :ok = Processes.wait_for_agents_stopped(state, 1_000)
        assert {:ok, recovered} = Workers.recover_agents(state, ["worker"], %{"paused" => true})
        assert {:ok, pid} = Processes.lookup_registered_agent(state.job_id, "worker")
        refute old == pid
        assert %{paused?: true, runtime_context: restored} = :sys.get_state(pid)
        assert restored.workflow_run_id == context.workflow_run_id
        assert restored.attempt == context.attempt
        refute Policy.pending_policy_action?(recovered, "worker")
        pid
      end)
    end

    test "completed agents stay absent even if the recovery list is replayed", %{state: state} do
      done = %{state | completed_agents: MapSet.new(["worker"])}
      assert {:ok, ^done} = Workers.recover_agents(done, ["worker", "worker"])
      assert :missing = Processes.lookup_registered_agent(state.job_id, "worker")
    end

    test "a partial startup stops at the unavailable target and retires the partial placement", %{
      state: state
    } do
      # A generated invalid node name cannot resolve to a connected node.
      missing = "absent-#{state.job_id}@invalid"
      worker = state.nodes_by_id["worker"]
      other = %{worker | node_id: "unavailable"}
      last = %{worker | node_id: "last"}
      nodes = [worker, other, last]
      plan = %{"placements" => [%{"agent_id" => "unavailable", "node" => missing}]}

      state =
        Topology.put_scheduler_plan(
          %{
            state
            | runtime_nodes: nodes,
              agent_ids: Enum.map(nodes, & &1.node_id),
              nodes_by_id: Map.new(nodes, &{&1.node_id, &1})
          },
          plan
        )

      on_exit(fn -> Processes.terminate_agent_workers(state) end)
      assert {:error, reason, ^state} = Workers.start_agents(state, [missing])
      assert reason =~ "unavailable"
      assert reason =~ missing
      assert :missing = Processes.lookup_registered_agent(state.job_id, "last")
      assert {:ok, pid} = Processes.lookup_registered_agent(state.job_id, "worker")
      ref = Process.monitor(pid)
      Processes.terminate_agent_workers(state)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
      assert :ok = Processes.wait_for_agents_stopped(state, 1_000)
    end

    test "deployment cancels a pending restart and replacing a live worker retires the old PID",
         %{state: state} do
      assert {:ok, pending} =
               Recovery.schedule_agent_restarts(state, ["worker", "worker"], "lost")

      assert [%{"reason" => "lost"}] = Policy.policy_history(pending, "worker", "restart")
      timer = Map.fetch!(pending.pending_policy_timers, {:restart, "worker"})
      assert {:ok, deployed} = Workers.deploy_agents_now(pending, ["worker"])
      refute Policy.pending_policy_action?(deployed, "worker")
      assert deployed.pending_policy_timers == %{}
      assert Process.read_timer(timer.ref) == false
      assert {:ok, original} = Processes.lookup_registered_agent(state.job_id, "worker")
      monitor = Process.monitor(original)

      assert {:ok, recovered} =
               Recovery.restart_agents_now(deployed, ["worker", "unknown", "worker"], "relocate")

      assert_receive {:DOWN, ^monitor, :process, ^original, _}, 1000
      assert {:ok, replacement} = Processes.lookup_registered_agent(state.job_id, "worker")
      assert original != replacement
      assert Process.alive?(replacement)
      assert :ok = Processes.wait_for_agents_ready(recovered, 1000)
      assert {:ok, %{"status" => "running"}} = RedisStore.fetch_job_summary(state.job_id)
    end

    test "a failed redelivery stops the action list before it can terminate a healthy worker", %{
      state: state
    } do
      assert {:ok, ^state} = Workers.start_agents(state)
      assert :ok = Processes.wait_for_agents_ready(state, 1000)
      assert {:ok, pid} = Processes.lookup_registered_agent(state.job_id, "worker")
      stop = {:terminate_agent, "worker", :cancel}
      actions = [{:terminate_agent, nil, :cancel}, {:redeliver, "research", nil, %{}}, stop]

      assert {:fail_job, "research", "workflow retry has no target agent", ^state} =
               Workflow.apply_workflow_actions(state, actions)

      assert Process.alive?(pid)
      assert {:ok, ^state} = Workflow.apply_workflow_actions(state, [stop])
      assert :ok = Processes.wait_for_agents_stopped(state, 1000)
      refute Process.alive?(pid)
    end

    test "delay mode preserves spent history and replaces the timer until the window reopens", %{
      state: initial
    } do
      state = put_in(initial.manifest.policies["restart"]["mode"], "delay")
      assert {:ok, scheduled} = Recovery.schedule_agent_restarts(state, ["worker"], "lost")
      key = {:restart, "worker"}
      old = scheduled.pending_policy_timers[key]

      assert {:ok, deferred} =
               Recovery.schedule_agent_restarts(scheduled, ["worker"], "still lost")

      assert Policy.policy_history(deferred, "worker", "restart") ==
               Policy.policy_history(scheduled, "worker", "restart")

      assert deferred.policy_state["agents"]["worker"]["exhausted_reason"] ==
               "restart attempts exhausted"

      assert deferred.policy_state["agents"]["worker"]["restart_attempts"] == 1
      assert Process.read_timer(old.ref) == false
      new = deferred.pending_policy_timers[key]
      refute new.token == old.token
      assert is_integer(Process.read_timer(new.ref))
      assert {:noreply, ^deferred} = JobCoordinator.handle_info(old.message, deferred)
      Policy.mark_policy_idle(deferred, "worker")
    end

    test "exhausted local restart budget fails a batch without spending another attempt", %{
      state: state
    } do
      state = %{state | reliability: %{"effective_recovery_policy" => "local_restart"}}
      assert {:ok, scheduled} = Recovery.schedule_agent_restarts(state, ["worker"], "lost")
      idle = Policy.mark_policy_idle(scheduled, "worker")

      assert {:error, reason, ^idle} =
               Recovery.schedule_agent_restarts(idle, ["worker"], "lost again")

      assert reason =~ "worker restart attempts exhausted"
      assert :missing = Processes.lookup_registered_agent(state.job_id, "worker")
    end

    test "exhausting a restart budget spends only one cluster reschedule for a batch", %{
      state: state
    } do
      state = %{state | reliability: %{"effective_recovery_policy" => "cluster_recover"}}
      assert {:ok, scheduled} = Recovery.schedule_agent_restarts(state, ["worker"], "lost")
      idle = Policy.mark_policy_idle(scheduled, "worker")
      assert {:ok, moved} = Recovery.schedule_agent_restarts(idle, ["worker"], "lost again")
      assert [%{"action" => "reschedule"}] = Policy.policy_history(moved, "worker", "reschedule")

      assert Policy.policy_history(moved, "worker", "restart") ==
               Policy.policy_history(idle, "worker", "restart")

      assert Map.keys(moved.pending_policy_timers) == [{:reschedule, "worker"}]
      assert moved.policy_state["agents"]["worker"]["next_action"] == "reschedule"
      spent = Policy.mark_policy_idle(moved, "worker")

      assert {:error, reason, ^spent} =
               Recovery.schedule_agent_restarts(spent, ["worker"], "lost again")

      assert reason =~ "reschedule unavailable"
    end
  end

  test "only a declared sink can queue early completion, and it must still wait for the ledger",
       %{state: initial} do
    state = %{initial | status: "running"}
    output = %{"artifact" => "late-result"}

    assert {:noreply, ^state} =
             Workflow.handle_workflow_sink_completed_run(state, "unknown", output)

    sink = %{
      state.nodes_by_id["worker"]
      | node_id: "sink",
        config: %{"terminal_sink" => true, "complete_run" => true}
    }

    state = put_in(state.nodes_by_id["sink"], sink)

    assert {:noreply, waiting} =
             Workflow.handle_workflow_sink_completed_run(state, "sink", output)

    assert %{"agent_id" => "sink", "result" => ^output} = waiting.pending_workflow_completion
    assert {:noreply, ^waiting} = Workflow.continue_or_complete_workflow(waiting)
    assert {:ok, %{"status" => "running"}} = RedisStore.fetch_job_summary(state.job_id)
    malformed = %{waiting | pending_workflow_completion: %{"result" => output}}
    assert {:noreply, ^state} = Workflow.continue_or_complete_workflow(malformed)
  end
end
