defmodule MirrorNeuron.Runtime.WorkflowRepair.AutoFixTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Manifest
  alias MirrorNeuron.Message
  alias MirrorNeuron.Runtime.WorkflowLedger
  alias MirrorNeuron.Runtime.WorkflowRepair

  @t0 "2026-12-15T10:00:00.000Z"

  defp ts(seconds), do: "2026-12-15T10:00:#{String.pad_leading(to_string(seconds), 2, "0")}.000Z"

  defp flow(overrides \\ %{}) do
    %{
      "mode" => "static_dag",
      "steps" => [
        %{"id" => "fetch", "run" => "fetch", "control" => %{"retry" => %{"max_attempts" => 1}}},
        %{"id" => "report", "run" => "report"}
      ],
      "graph" => %{
        "edges" => [
          %{"id" => "fetch_to_report", "from" => "fetch", "to" => "report", "accepts" => ["done"]}
        ]
      },
      "auto_fix" =>
        Map.merge(
          %{
            "enabled" => true,
            "advisor" => "mn_auto_fix_advisor",
            "actions" => ["retry", "retry_with_hint", "substitute", "skip", "abort"],
            "substitutes" => %{"fetch" => ["fetch_cached"]},
            "descriptions" => %{"fetch" => %{"label" => "Fetch", "goal" => "Download sources."}},
            "templates" => %{
              "mn_auto_fix_advisor" => %{"run" => "advisor_worker", "label" => "Auto-fix advisor"},
              "fetch_cached" => %{"run" => "cached_worker", "label" => "Cached fetch"}
            }
          },
          overrides
        )
    }
  end

  defp nodes do
    for id <- ~w(fetch report advisor_worker cached_worker), do: %{node_id: id, config: %{}}
  end

  defp running(overrides) do
    {state, []} =
      %Manifest{flow: flow(overrides)}
      |> WorkflowLedger.new(nodes())
      |> WorkflowLedger.job_running()

    state
  end

  defp start_fetch(state, at \\ @t0) do
    message = Message.new("job", "runtime", "fetch", "start", %{"query" => "q"})
    decorated = WorkflowLedger.decorate_message(state, "fetch", message)
    {state, [_started]} = WorkflowLedger.on_message_received(state, "fetch", decorated, at)
    state
  end

  defp fail_fetch(state, at \\ ts(1)) do
    WorkflowLedger.on_agent_failed(state, "fetch", "connection reset by peer", at)
  end

  defp start_advisor(state, advisor_id, at \\ ts(2)) do
    advisor = get_in(state, ["steps", advisor_id])
    message = advisor["last_message"]
    {state, _events} = WorkflowLedger.on_message_received(state, "advisor_worker", message, at)
    state
  end

  defp decide(state, advisor_id, decision, at \\ ts(3)) do
    attempt_id = get_in(state, ["steps", advisor_id, "current_attempt", "attempt_id"])

    WorkflowLedger.on_agent_event(
      state,
      "advisor_worker",
      :workflow_auto_fix_decision,
      Map.merge(%{"step_id" => advisor_id, "attempt_id" => attempt_id}, decision),
      at
    )
  end

  defp repairing(overrides \\ %{}) do
    state = running(overrides) |> start_fetch()
    {state, events, actions} = fail_fetch(state)
    {state, events, actions}
  end

  test "a terminal failure holds the step and starts the admitted advisor instead of failing" do
    {state, events, actions} = repairing()

    assert get_in(state, ["steps", "fetch", "status"]) == "repairing"
    refute Enum.any?(actions, &match?({:fail_job, _, _}, &1))
    requested = Enum.find(events, &(&1.type == :workflow_auto_fix_requested))
    assert requested["repair_id"] == "repair-1"
    assert requested["advisor_step_id"] == "auto_fix_1"

    assert [%{"id" => "auto_fix_1", "auto_fix_role" => "advisor"}] =
             requested["topology_delta"]["steps_added"]

    assert [{:redeliver, "auto_fix_1", "advisor_worker", trigger}] = actions
    input = trigger["body"]["step_input"]
    assert input["step"]["goal"] == "Download sources."
    assert input["failure"]["reason"] =~ "connection reset"
    assert input["allowed_actions"] == ["retry", "retry_with_hint", "substitute", "skip", "abort"]
    assert [%{"template" => "fetch_cached", "label" => "Cached fetch"}] = input["substitutes"]
    refute WorkflowLedger.completed?(state)
  end

  test "retry_with_hint redelivers the original input with a bounded hint" do
    {state, _events, _actions} = repairing()
    state = start_advisor(state, "auto_fix_1")

    {state, events, actions} =
      decide(state, "auto_fix_1", %{
        "action" => "retry_with_hint",
        "reason" => "transient network error",
        "hint" => "Use the mirror endpoint."
      })

    applied = Enum.find(events, &(&1.type == :workflow_auto_fix_applied))
    assert applied["action"] == "retry_with_hint"
    assert applied["hint_provided"] == true

    assert {:redeliver, "fetch", "fetch", retry} =
             Enum.find(actions, &match?({:redeliver, "fetch", _, _}, &1))

    assert retry["body"]["query"] == "q"
    assert retry["body"]["_mn_auto_fix"]["hint"] == "Use the mirror endpoint."
    assert retry["headers"]["mn.workflow.attempt"] == 2
    assert get_in(state, ["steps", "fetch", "status"]) == "queued"

    assert [%{"status" => "applied", "action" => "retry_with_hint"}] =
             state["auto_fix"]["repairs"]
  end

  test "a retried step that fails again fails the run once the per-step budget is spent" do
    {state, _events, _actions} = repairing()
    state = start_advisor(state, "auto_fix_1")
    {state, _events, actions} = decide(state, "auto_fix_1", %{"action" => "retry"})

    {:redeliver, "fetch", "fetch", retry} =
      Enum.find(actions, &match?({:redeliver, "fetch", _, _}, &1))

    {state, _} = WorkflowLedger.on_message_received(state, "fetch", retry, ts(4))

    {state, events, actions} = fail_fetch(state, ts(5))

    assert Enum.any?(events, &(&1.type == :workflow_auto_fix_exhausted))
    assert [{:fail_job, "fetch", _}] = Enum.filter(actions, &match?({:fail_job, _, _}, &1))
    assert get_in(state, ["steps", "fetch", "status"]) == "failed"
  end

  test "substitute replaces the failed step with an admitted template and rewires its edges" do
    {state, _events, _actions} = repairing()
    state = start_advisor(state, "auto_fix_1")

    {state, events, actions} =
      decide(state, "auto_fix_1", %{
        "action" => "substitute",
        "template" => "fetch_cached",
        "reason" => "the live source is down"
      })

    applied = Enum.find(events, &(&1.type == :workflow_auto_fix_applied))
    assert applied["substitute_step_id"] == "fetch__fix_1"
    assert applied["topology_delta"]["edges_removed"] == ["fetch_to_report"]

    assert get_in(state, ["steps", "fetch", "status"]) == "skipped"
    assert get_in(state, ["steps", "fetch", "replaced_by"]) == "fetch__fix_1"
    substitute = get_in(state, ["steps", "fetch__fix_1"])
    assert substitute["template_id"] == "fetch_cached"
    assert substitute["replaces"] == "fetch"

    assert Enum.any?(state["edges"], &(&1["from"] == "fetch__fix_1" and &1["to"] == "report"))
    refute Enum.any?(state["edges"], &(&1["id"] == "fetch_to_report"))

    # The substitute starts from a ledger trigger that carries the original input.
    assert {:redeliver, "fetch__fix_1", "cached_worker", trigger} =
             Enum.find(actions, &match?({:redeliver, "fetch__fix_1", _, _}, &1))

    assert trigger["body"]["step_input"]["original_input"] == %{"query" => "q"}
    assert trigger["body"]["step_input"]["replaces"] == "fetch"

    # Completing the advisor does not disturb the applied repair.
    {state, _events, actions} =
      WorkflowLedger.on_agent_event(
        state,
        "advisor_worker",
        :workflow_step_completed,
        %{"step_id" => "auto_fix_1"},
        ts(4)
      )

    refute Enum.any?(actions, &match?({:fail_job, _, _}, &1))

    assert [%{"status" => "applied", "substitute" => "fetch__fix_1"}] =
             state["auto_fix"]["repairs"]
  end

  test "a decision outside the declared actions is rejected and fails the run" do
    {state, _events, _actions} = repairing(%{"actions" => ["retry"]})
    state = start_advisor(state, "auto_fix_1")

    {state, events, actions} = decide(state, "auto_fix_1", %{"action" => "skip"})

    assert Enum.any?(events, &(&1.type == :workflow_auto_fix_rejected))
    assert Enum.any?(actions, &match?({:fail_job, "fetch", _}, &1))
    assert get_in(state, ["steps", "fetch", "status"]) == "failed"
    assert [%{"status" => "failed"}] = state["auto_fix"]["repairs"]
  end

  test "an unadmitted substitute template is rejected" do
    {state, _events, _actions} = repairing()
    state = start_advisor(state, "auto_fix_1")

    {_state, events, actions} =
      decide(state, "auto_fix_1", %{"action" => "substitute", "template" => "rm_rf"})

    rejected = Enum.find(events, &(&1.type == :workflow_auto_fix_rejected))
    assert rejected["reason"] =~ "not admitted"
    assert Enum.any?(actions, &match?({:fail_job, "fetch", _}, &1))
  end

  test "an advisor that completes without a decision fails the run with the original error" do
    {state, _events, _actions} = repairing()
    state = start_advisor(state, "auto_fix_1")

    {state, events, actions} =
      WorkflowLedger.on_agent_event(
        state,
        "advisor_worker",
        :workflow_step_completed,
        %{"step_id" => "auto_fix_1"},
        ts(4)
      )

    assert Enum.any?(events, &(&1.type == :workflow_auto_fix_failed))
    assert [{:fail_job, "fetch", failure}] = Enum.filter(actions, &match?({:fail_job, _, _}, &1))
    assert failure =~ "connection reset"
    assert get_in(state, ["steps", "fetch", "status"]) == "failed"
  end

  test "an advisor failure never recurses into another repair" do
    {state, _events, _actions} = repairing(%{"max_repairs" => 5})
    state = start_advisor(state, "auto_fix_1")

    {state, events, actions} =
      WorkflowLedger.on_agent_failed(state, "advisor_worker", "model unavailable", ts(4))

    assert Enum.any?(events, &(&1.type == :workflow_auto_fix_failed))
    assert Enum.any?(actions, &match?({:fail_job, "fetch", _}, &1))
    assert length(state["auto_fix"]["repairs"]) == 1
    assert get_in(state, ["steps", "auto_fix_1", "status"]) == "failed"
  end

  test "abort fails the run and skip resolves the step" do
    {state, _events, _actions} = repairing()
    state = start_advisor(state, "auto_fix_1")

    {_state, _events, actions} =
      decide(state, "auto_fix_1", %{"action" => "abort", "reason" => "bad input"})

    assert [{:fail_job, "fetch", failure}] = Enum.filter(actions, &match?({:fail_job, _, _}, &1))
    assert failure =~ "bad input"

    {state, _events, _actions} = repairing()
    state = start_advisor(state, "auto_fix_1")

    {state, events, actions} =
      decide(state, "auto_fix_1", %{"action" => "skip", "reason" => "optional data"})

    refute Enum.any?(actions, &match?({:fail_job, _, _}, &1))
    assert Enum.any?(events, &(&1.type == :workflow_auto_fix_applied))
    assert get_in(state, ["steps", "fetch", "status"]) == "skipped"
  end

  test "steps outside the declared allowlist and disabled workflows fail normally" do
    state = running(%{"steps" => ["report"]}) |> start_fetch()
    {state, _events, actions} = fail_fetch(state)
    assert [{:fail_job, "fetch", _}] = actions
    assert get_in(state, ["steps", "fetch", "status"]) == "failed"

    {state, []} =
      %Manifest{flow: Map.delete(flow(), "auto_fix")}
      |> WorkflowLedger.new(nodes())
      |> WorkflowLedger.job_running()

    {_state, _events, actions} = state |> start_fetch() |> fail_fetch()
    assert [{:fail_job, "fetch", _}] = actions
  end

  test "repair history survives coordinator recovery and is public without templates" do
    {state, _events, _actions} = repairing()
    restored = WorkflowLedger.new(%Manifest{flow: flow()}, nodes(), %{"workflow_state" => state})

    assert get_in(restored, ["steps", "fetch", "status"]) == "repairing"
    assert get_in(restored, ["steps", "auto_fix_1", "auto_fix_role"]) == "advisor"
    assert [%{"id" => "repair-1", "status" => "requested"}] = restored["auto_fix"]["repairs"]

    public = WorkflowLedger.compact_snapshot(restored)["auto_fix"]
    assert public["repairs_used"] == 1
    refute Map.has_key?(public, "templates")
  end

  test "manifest validation rejects unadmitted substitutes and unknown actions" do
    errors =
      WorkflowRepair.validation_errors(
        flow(%{
          "actions" => ["retry", "rewrite_code"],
          "substitutes" => %{"fetch" => ["missing"], "ghost" => ["fetch_cached"]},
          "max_repairs" => 99
        }),
        ~w(fetch report advisor_worker cached_worker)
      )

    assert Enum.any?(errors, &(&1 =~ "unsupported actions rewrite_code"))
    assert Enum.any?(errors, &(&1 =~ "unadmitted template missing"))
    assert Enum.any?(errors, &(&1 =~ "unknown step ghost"))
    assert Enum.any?(errors, &(&1 =~ "max_repairs must be an integer"))

    assert WorkflowRepair.validation_errors(flow(), ~w(fetch report advisor_worker cached_worker)) ==
             []

    assert WorkflowRepair.validation_errors(flow(%{"advisor" => ""}), [])
           |> Enum.any?(&(&1 =~ "advisor is required"))
  end
end
