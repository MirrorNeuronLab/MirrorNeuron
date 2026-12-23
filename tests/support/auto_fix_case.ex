defmodule MirrorNeuron.AutoFixCase do
  @moduledoc "Ledger fixture for a failing `fetch` step with an advisor and substitutes."
  use ExUnit.CaseTemplate

  alias MirrorNeuron.Manifest
  alias MirrorNeuron.Message
  alias MirrorNeuron.Runtime.WorkflowLedger

  using do
    quote do
      import MirrorNeuron.AutoFixCase
    end
  end

  @t0 "2026-12-15T10:00:00.000Z"

  def ts(seconds), do: "2026-12-15T10:00:#{String.pad_leading(to_string(seconds), 2, "0")}.000Z"

  def flow(overrides \\ %{}) do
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

  def nodes do
    for id <- ~w(fetch report advisor_worker cached_worker), do: %{node_id: id, config: %{}}
  end

  def running(overrides) do
    {state, []} =
      %Manifest{flow: flow(overrides)}
      |> WorkflowLedger.new(nodes())
      |> WorkflowLedger.job_running()

    state
  end

  def start_fetch(state, at \\ @t0) do
    message = Message.new("job", "runtime", "fetch", "start", %{"query" => "q"})
    decorated = WorkflowLedger.decorate_message(state, "fetch", message)
    {state, [_started]} = WorkflowLedger.on_message_received(state, "fetch", decorated, at)
    state
  end

  def fail_fetch(state, at \\ ts(1)) do
    WorkflowLedger.on_agent_failed(state, "fetch", "connection reset by peer", at)
  end

  def start_advisor(state, advisor_id, at \\ ts(2)) do
    advisor = get_in(state, ["steps", advisor_id])
    message = advisor["last_message"]
    {state, _events} = WorkflowLedger.on_message_received(state, "advisor_worker", message, at)
    state
  end

  def decide(state, advisor_id, decision, at \\ ts(3)) do
    attempt_id = get_in(state, ["steps", advisor_id, "current_attempt", "attempt_id"])

    WorkflowLedger.on_agent_event(
      state,
      "advisor_worker",
      :workflow_auto_fix_decision,
      Map.merge(%{"step_id" => advisor_id, "attempt_id" => attempt_id}, decision),
      at
    )
  end

  def repairing(overrides \\ %{}) do
    state = running(overrides) |> start_fetch()
    {state, events, actions} = fail_fetch(state)
    {state, events, actions}
  end

  @doc "Fails the running attempt of any step through its worker."
  def fail_step(state, step_id, agent_id, reason, at) do
    attempt_id = get_in(state, ["steps", step_id, "current_attempt", "attempt_id"])

    WorkflowLedger.on_agent_event(
      state,
      agent_id,
      :workflow_step_failed,
      %{"step_id" => step_id, "attempt_id" => attempt_id, "error" => reason},
      at
    )
  end

  def complete_step(state, step_id, agent_id, at) do
    attempt_id = get_in(state, ["steps", step_id, "current_attempt", "attempt_id"])

    WorkflowLedger.on_agent_event(
      state,
      agent_id,
      :workflow_step_completed,
      %{"step_id" => step_id, "attempt_id" => attempt_id},
      at
    )
  end

  @doc "Delivers the redelivery action addressed to a step."
  def deliver(state, actions, step_id, at) do
    {:redeliver, ^step_id, agent_id, message} =
      Enum.find(actions, &match?({:redeliver, ^step_id, _, _}, &1))

    {state, _events} = WorkflowLedger.on_message_received(state, agent_id, message, at)
    state
  end

  def failed_job?(actions), do: Enum.any?(actions, &match?({:fail_job, _, _}, &1))
  def event(events, type), do: Enum.find(events, &(&1.type == type))
end
