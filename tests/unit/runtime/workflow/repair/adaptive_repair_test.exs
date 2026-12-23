defmodule MirrorNeuron.Runtime.WorkflowRepair.AdaptiveRepairTest do
  use MirrorNeuron.AutoFixCase, async: true

  alias MirrorNeuron.Manifest
  alias MirrorNeuron.Runtime.WorkflowLedger
  alias MirrorNeuron.Runtime.WorkflowPause
  alias MirrorNeuron.Runtime.WorkflowRepair
  alias MirrorNeuron.Runtime.WorkflowRetry

  @persistent %{"max_repairs" => 10, "max_repairs_per_step" => 10}

  defp advised(overrides, decision) do
    {state, _events, _actions} = repairing(Map.merge(@persistent, overrides))
    state |> start_advisor("auto_fix_1") |> decide("auto_fix_1", decision)
  end

  defp repair(state, index), do: Enum.at(state["auto_fix"]["repairs"], index)

  describe "learning from earlier repairs" do
    test "the next advisor sees that the last repair failed and why" do
      {state, _events, actions} = advised(%{}, %{"action" => "retry", "reason" => "transient"})
      state = deliver(state, actions, "fetch", ts(4))
      {state, _events, actions} = fail_fetch(state, ts(5))

      assert repair(state, 0)["outcome"] == "failed"
      {:redeliver, "auto_fix_2", _agent, trigger} = hd(actions)
      input = trigger["body"]["step_input"]

      assert [%{"action" => "retry", "outcome" => "failed", "outcome_reason" => reason}] =
               input["previous_repairs"]

      assert reason =~ "connection reset"
      refute "retry" in input["allowed_actions"]
      assert input["repairs_remaining"] == 8
    end

    test "a repair that worked is recorded and announced" do
      {state, _events, actions} = advised(%{}, %{"action" => "retry"})
      state = deliver(state, actions, "fetch", ts(4))
      {state, events, _actions} = complete_step(state, "fetch", "fetch", ts(5))

      assert repair(state, 0)["outcome"] == "succeeded"
      assert event(events, :workflow_auto_fix_succeeded)["repair_id"] == "repair-1"
    end

    test "a strategy that already failed is refused even with different numbers in the error" do
      overrides = %{"max_delay_seconds" => 60}
      {state, _events, actions} = advised(overrides, %{"action" => "retry"})
      state = deliver(state, actions, "fetch", ts(4))
      {state, _, _} = WorkflowLedger.on_agent_failed(state, "fetch", "port 4041 refused", ts(5))
      state = start_advisor(state, "auto_fix_2", ts(6))
      {state, _events, actions} = decide(state, "auto_fix_2", %{"action" => "retry"}, ts(7))
      state = deliver(state, actions, "fetch", ts(8))
      {state, _, _} = WorkflowLedger.on_agent_failed(state, "fetch", "port 5052 refused", ts(9))
      state = start_advisor(state, "auto_fix_3", ts(10))

      {state, events, _actions} = decide(state, "auto_fix_3", %{"action" => "retry"}, ts(11))
      assert event(events, :workflow_auto_fix_rejected)["reason"] =~ "already failed"
      assert repair(state, 2)["status"] == "failed"
    end

    test "a failed substitute is not offered again" do
      {state, _events, actions} =
        advised(%{}, %{"action" => "substitute", "template" => "fetch_cached"})

      state = deliver(state, actions, "fetch__fix_1", ts(4))
      {state, _, actions} = fail_step(state, "fetch__fix_1", "cached_worker", "no cache", ts(5))

      {:redeliver, "auto_fix_2", _agent, trigger} = hd(actions)
      input = trigger["body"]["step_input"]
      assert input["substitutes"] == []
      refute "substitute" in input["allowed_actions"]
      assert get_in(state, ["steps", "fetch__fix_1", "status"]) == "repairing"
    end
  end

  describe "persistence" do
    test "a delayed retry waits for its time and then runs with the original input" do
      {state, events, actions} =
        advised(%{"max_delay_seconds" => 30}, %{"action" => "retry", "delay_seconds" => 20})

      refute Enum.any?(actions, &match?({:redeliver, "fetch", _, _}, &1))
      assert event(events, :workflow_auto_fix_applied)["delay_seconds"] == 20
      assert get_in(state, ["steps", "fetch", "status"]) == "retry_wait"

      assert {state, _events, []} = WorkflowLedger.reconcile(state, ts(22))
      assert {_state, _events, actions} = WorkflowLedger.reconcile(state, ts(23))
      assert {:redeliver, "fetch", "fetch", message} = hd(actions)
      assert message["body"]["query"] == "q"
    end

    test "a delay above the declared limit is refused" do
      {_state, events, actions} = advised(%{}, %{"action" => "retry", "delay_seconds" => 1})
      assert event(events, :workflow_auto_fix_rejected)["reason"] =~ "delay_seconds"
      assert failed_job?(actions)
    end

    test "no repair starts after the time window, and paused time does not count" do
      overrides = %{"max_elapsed_seconds" => 10}
      {state, _events, actions} = advised(overrides, %{"action" => "retry"})
      state = deliver(state, actions, "fetch", ts(4))

      {_state, events, actions} = fail_fetch(state, ts(12))
      assert event(events, :workflow_auto_fix_exhausted)["reason"] =~ "time exhausted"
      assert failed_job?(actions)

      resumed = state |> WorkflowPause.pause(ts(4)) |> WorkflowPause.resume(ts(9))
      {_state, events, actions} = fail_fetch(resumed, ts(12))
      assert event(events, :workflow_auto_fix_requested)
      refute failed_job?(actions)
    end
  end

  describe "replanning" do
    @two_templates %{
      "actions" => ["replan", "substitute"],
      "substitutes" => %{"fetch" => ["fetch_index", "fetch_cached"]},
      "templates" => %{
        "mn_auto_fix_advisor" => %{"run" => "advisor_worker"},
        "fetch_index" => %{"run" => "index_worker"},
        "fetch_cached" => %{"run" => "cached_worker"}
      }
    }

    test "a plan replaces the step with a chain of admitted templates" do
      {state, events, actions} =
        advised(@two_templates, %{
          "action" => "replan",
          "steps" => ["fetch_index", "fetch_cached"],
          "hint" => "Start from the index."
        })

      applied = event(events, :workflow_auto_fix_applied)
      assert applied["plan"] == ["fetch_index", "fetch_cached"]
      assert applied["substitute_step_id"] == "fetch__fix_1_2"
      assert get_in(state, ["steps", "fetch", "replaced_by"]) == "fetch__fix_1_2"

      refute Enum.any?(actions, &match?({:redeliver, "fetch__fix_1_2", _, _}, &1))
      state = deliver(state, actions, "fetch__fix_1_1", ts(4))
      {state, _, actions} = complete_step(state, "fetch__fix_1_1", "index_worker", ts(5))

      {:redeliver, "fetch__fix_1_2", "cached_worker", trigger} =
        Enum.find(actions, &match?({:redeliver, "fetch__fix_1_2", _, _}, &1))

      input = trigger["body"]["step_input"]
      assert input["original_input"] == %{"query" => "q"}
      assert input["plan_step"] == %{"position" => 2, "count" => 2}
      assert [%{"step_id" => "fetch__fix_1_1"} = parent] = trigger["body"]["parents"]
      refute Map.has_key?(parent, "replaces")
      assert is_nil(repair(state, 0)["outcome"])

      state = deliver(state, actions, "fetch__fix_1_2", ts(6))
      {state, _, actions} = complete_step(state, "fetch__fix_1_2", "cached_worker", ts(7))
      assert repair(state, 0)["outcome"] == "succeeded"

      {:redeliver, "report", _agent, trigger} =
        Enum.find(actions, &match?({:redeliver, "report", _, _}, &1))

      # Only the end of the plan stands in for the step that `report` declared.
      assert [%{"step_id" => "fetch__fix_1_2", "replaces" => "fetch"}] =
               trigger["body"]["parents"]
    end

    test "a failing plan step is repaired again under the original step's budget" do
      {state, _events, actions} =
        advised(@two_templates, %{
          "action" => "replan",
          "steps" => ["fetch_index", "fetch_cached"]
        })

      state = deliver(state, actions, "fetch__fix_1_1", ts(4))

      {state, _events, _actions} =
        fail_step(state, "fetch__fix_1_1", "index_worker", "no index", ts(5))

      assert repair(state, 0)["outcome"] == "failed"
      assert repair(state, 1)["root"] == "fetch"
      state = start_advisor(state, "auto_fix_2", ts(6))

      same = %{"action" => "replan", "steps" => ["fetch_index", "fetch_cached"]}
      {_state, events, _actions} = decide(state, "auto_fix_2", same, ts(7))
      assert event(events, :workflow_auto_fix_rejected)["reason"] =~ "already failed"

      other = %{"action" => "substitute", "template" => "fetch_cached"}
      {state, _events, actions} = decide(state, "auto_fix_2", other, ts(7))

      {:redeliver, "fetch__fix_2", _agent, trigger} =
        Enum.find(actions, &match?({:redeliver, "fetch__fix_2", _, _}, &1))

      assert trigger["body"]["step_input"]["original_input"] == %{"query" => "q"}
      ids = state["edges"] |> Enum.map(&{&1["from"], &1["to"]})
      assert {"fetch__fix_2", "fetch__fix_1_2"} in ids
    end

    test "a template that is no step's substitute is a helper inside a plan only" do
      overrides = Map.put(@two_templates, "substitutes", %{"fetch" => ["fetch_cached"]})
      {state, _events, actions} = repairing(Map.merge(@persistent, overrides))
      {:redeliver, "auto_fix_1", _agent, trigger} = hd(actions)
      input = trigger["body"]["step_input"]

      assert ["fetch_cached"] = Enum.map(input["substitutes"], & &1["template"])

      assert [%{"template" => "fetch_index", "helper" => true}, cached] =
               input["plan_templates"]

      assert cached["template"] == "fetch_cached"
      refute Map.has_key?(cached, "helper")
      state = start_advisor(state, "auto_fix_1")

      for decision <- [
            %{"action" => "substitute", "template" => "fetch_index"},
            %{"action" => "replan", "steps" => ["fetch_index"]},
            %{"action" => "replan", "steps" => ["fetch_cached", "fetch_index"]}
          ] do
        {_state, events, _actions} = decide(state, "auto_fix_1", decision)
        assert event(events, :workflow_auto_fix_rejected)
      end

      plan = %{"action" => "replan", "steps" => ["fetch_index", "fetch_cached"]}
      {_state, events, _actions} = decide(state, "auto_fix_1", plan)
      assert event(events, :workflow_auto_fix_applied)["plan"] == plan["steps"]
    end

    test "helpers alone do not make a plan possible" do
      overrides = Map.put(@two_templates, "substitutes", %{})
      {_state, _events, actions} = repairing(Map.merge(@persistent, overrides))
      {:redeliver, "auto_fix_1", _agent, trigger} = hd(actions)
      assert trigger["body"]["step_input"]["allowed_actions"] == ["abort"]
    end

    test "unadmitted, empty and oversized plans are refused" do
      for steps <- [[], ["rm_rf"], List.duplicate("fetch_cached", 4), "fetch_cached", nil] do
        {_state, events, actions} =
          advised(@two_templates, %{"action" => "replan", "steps" => steps})

        assert event(events, :workflow_auto_fix_rejected)
        assert failed_job?(actions)
      end
    end
  end

  describe "a faulty advisor" do
    @retrying_advisor %{
      "templates" => %{
        "mn_auto_fix_advisor" => %{
          "run" => "advisor_worker",
          "control" => %{"retry" => %{"max_attempts" => 2, "backoff_seconds" => 1}}
        },
        "fetch_cached" => %{"run" => "cached_worker"}
      }
    }

    test "is asked again with the reason its decision was refused" do
      {state, events, actions} =
        advised(@retrying_advisor, %{"action" => "substitute", "template" => "rm_rf"})

      assert event(events, :workflow_auto_fix_rejected)
      refute failed_job?(actions)
      assert repair(state, 0)["status"] == "requested"

      # The rest of the refused attempt's output cannot end the repair.
      stale = %{"step_id" => "auto_fix_1", "attempt_id" => "auto_fix_1:attempt:1"}

      {state, _events, actions} =
        WorkflowLedger.on_agent_event(
          state,
          "advisor_worker",
          :workflow_step_completed,
          stale,
          ts(3)
        )

      refute failed_job?(actions)

      {state, _events, actions} = WorkflowLedger.reconcile(state, ts(5))
      {:redeliver, "auto_fix_1", _agent, message} = hd(actions)
      assert message["body"]["step_input"]["rejected_decision"] =~ "not admitted"

      state = deliver(state, actions, "auto_fix_1", ts(5))
      {state, events, _actions} = decide(state, "auto_fix_1", %{"action" => "retry"}, ts(6))
      assert event(events, :workflow_auto_fix_applied)
      assert length(state["auto_fix"]["repairs"]) == 1
    end

    test "falls back to the declared order, and the run can still complete" do
      {state, _events, _actions} =
        repairing(Map.merge(@persistent, %{"fallback" => ["retry", "substitute"]}))

      state = start_advisor(state, "auto_fix_1")

      {state, events, actions} =
        WorkflowLedger.on_agent_failed(state, "advisor_worker", "model unavailable", ts(4))

      applied = event(events, :workflow_auto_fix_applied)
      assert applied["decided_by"] == "fallback"
      assert applied["action"] == "retry"
      assert applied["reason"] =~ "model unavailable"

      state = deliver(state, actions, "fetch", ts(5))
      {state, _events, _actions} = fail_fetch(state, ts(6))
      state = start_advisor(state, "auto_fix_2", ts(7))

      {state, events, actions} =
        WorkflowLedger.on_agent_failed(state, "advisor_worker", "model unavailable", ts(8))

      assert event(events, :workflow_auto_fix_applied)["template"] == "fetch_cached"

      state = deliver(state, actions, "fetch__fix_2", ts(9))
      {state, _, actions} = complete_step(state, "fetch__fix_2", "cached_worker", ts(10))
      state = deliver(state, actions, "report", ts(11))
      {state, _, _} = complete_step(state, "report", "report", ts(12))
      assert WorkflowLedger.completed?(state)
    end

    test "fallback retries back off up to the declared delay and then stop" do
      overrides = %{
        "actions" => ["retry"],
        "fallback" => ["retry"],
        "max_delay_seconds" => 12,
        "substitutes" => %{}
      }

      {state, _events, _actions} = repairing(Map.merge(@persistent, overrides))

      {delays, last_actions, _state} =
        Enum.reduce_while(1..6, {[], nil, state}, fn number, {delays, _actions, state} ->
          at = "2026-12-15T11:0#{number}:00.000Z"
          state = start_advisor(state, "auto_fix_#{number}", at)

          {state, events, actions} =
            WorkflowLedger.on_agent_failed(state, "advisor_worker", "offline", at)

          case event(events, :workflow_auto_fix_applied) do
            nil ->
              {:halt, {delays, actions, state}}

            applied ->
              later = "2026-12-15T11:0#{number}:30.000Z"

              {state, actions} =
                if applied["delay_seconds"] do
                  {state, _events, actions} = WorkflowLedger.reconcile(state, later)
                  {state, actions}
                else
                  {state, actions}
                end

              state = deliver(state, actions, "fetch", later)
              {state, _events, actions} = fail_fetch(state, later)
              {:cont, {delays ++ [applied["delay_seconds"] || 0], actions, state}}
          end
        end)

      assert delays == [0, 5, 10, 12]
      assert failed_job?(last_actions)
    end
  end

  test "restoring a checkpoint retires the advisor and runs the held step again" do
    {state, _events, _actions} = repairing(@persistent)
    state = start_advisor(state, "auto_fix_1")

    assert WorkflowRetry.unfinished(state) == ["fetch", "report"]
    assert {:ok, restored} = WorkflowRetry.restore(state, ts(9))
    assert get_in(restored, ["steps", "auto_fix_1", "status"]) == "skipped"
    assert get_in(restored, ["steps", "fetch", "status"]) == "pending"
    assert repair(restored, 0)["status"] == "interrupted"
  end

  test "recovery takes limits from the manifest and history from the saved run" do
    {state, _events, _actions} = repairing(@persistent)
    saved = update_in(state, ["auto_fix"], &Map.delete(&1, "fallback"))

    restored =
      WorkflowLedger.new(%Manifest{flow: flow(@persistent)}, nodes(), %{
        "workflow_state" => saved
      })

    assert restored["auto_fix"]["fallback"] == []
    assert [%{"id" => "repair-1"}] = restored["auto_fix"]["repairs"]
  end

  test "hints stay out of the public summary" do
    {state, _events, _actions} =
      advised(%{}, %{"action" => "retry_with_hint", "hint" => "Use tenant acme-7."})

    refute inspect(WorkflowRepair.public_summary(state)) =~ "acme-7"
    refute inspect(WorkflowLedger.compact_snapshot(state)["auto_fix"]) =~ "acme-7"
  end

  test "validation bounds the new limits and keeps fallback inside the declared actions" do
    errors =
      WorkflowRepair.validation_errors(
        flow(%{
          "actions" => ["substitute"],
          "fallback" => ["retry", "replan"],
          "max_plan_steps" => 9,
          "max_delay_seconds" => -1,
          "max_elapsed_seconds" => 0
        }),
        []
      )

    for message <- [
          "unsupported actions replan",
          "actions retry must also",
          "max_plan_steps must be",
          "max_delay_seconds must be",
          "max_elapsed_seconds must be"
        ] do
      assert Enum.any?(errors, &(&1 =~ message)), "missing #{message} in #{inspect(errors)}"
    end
  end
end
