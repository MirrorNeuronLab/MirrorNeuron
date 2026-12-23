defmodule MirrorNeuron.Runtime.WorkflowRepair.Outcomes do
  @moduledoc """
  Records whether each applied repair worked.

  Applying a repair says nothing about its result. The outcome is what later
  advisors learn from and what stops a failed strategy from being repeated.
  """

  import MirrorNeuron.Runtime.WorkflowRepair.Records

  alias MirrorNeuron.Runtime.WorkflowLedger.Events
  alias MirrorNeuron.Runtime.WorkflowLedger.State

  @doc "Marks the repair that produced this failing step as failed."
  def close_failed(state, step, reason, now) do
    state
    |> open()
    |> Enum.filter(&(step["id"] in &1["result_steps"]))
    |> Enum.reduce(state, &put_outcome(&2, &1, "failed", reason, now))
  end

  @doc "Closes repairs whose last step finished since the previous event."
  def settle(state, now) do
    state
    |> open()
    |> Enum.reduce({state, []}, fn record, {acc, events} ->
      step = State.get_step(acc, List.last(record["result_steps"])) || %{}

      cond do
        step["terminal_outcome"] == "failed" or step["status"] == "failed" ->
          {put_outcome(acc, record, "failed", step["terminal_reason"], now), events}

        step["status"] in ["completed", "partial"] ->
          event =
            Events.workflow_event(:workflow_auto_fix_succeeded, step, %{
              "repair_id" => record["id"],
              "action" => record["action"]
            })

          {put_outcome(acc, record, "succeeded", nil, now), events ++ [event]}

        true ->
          {acc, events}
      end
    end)
  end

  defp open(state) do
    Enum.filter(
      repairs(state),
      &(&1["status"] == "applied" and is_list(&1["result_steps"]) and is_nil(&1["outcome"]))
    )
  end

  defp put_outcome(state, record, outcome, reason, now) do
    updated =
      record
      |> Map.merge(%{
        "outcome" => outcome,
        "outcome_reason" => bounded_text(reason),
        "finished_at" => now
      })
      |> drop_nil()

    put_record(state, updated)
  end
end
