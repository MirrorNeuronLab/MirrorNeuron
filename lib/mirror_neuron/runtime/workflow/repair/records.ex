defmodule MirrorNeuron.Runtime.WorkflowRepair.Records do
  @moduledoc false
  # Repair records, public topology shapes and bounded text shared by the
  # request and decision halves of auto-fix.

  alias MirrorNeuron.Runtime.WorkflowLedger.Events
  alias MirrorNeuron.Runtime.WorkflowLedger.State

  @reason_limit 1_000

  def give_up(state, record, reason, now, decision \\ %{}) do
    reason = bounded_text(reason)
    target = State.get_step(state, record["target"]) || %{"id" => record["target"]}

    failed =
      Map.merge(target, %{
        "status" => "failed",
        "ended_at" => now,
        "last_event_at" => now,
        "terminal_reason" => record["failure"],
        "terminal_error" => target["last_error"] || Events.step_error(record["failure"], target)
      })

    updated =
      record
      |> Map.merge(%{
        "status" => if(decision["action"] == "abort", do: "applied", else: "failed"),
        "action" => decision["action"] || "abort",
        "reason" => decision["reason"] || reason,
        "decided_at" => now
      })
      |> drop_nil()

    state =
      state
      |> State.put_step(failed)
      |> put_record(updated)
      |> State.put_updated_at(now)

    events = [
      Events.workflow_event(:workflow_auto_fix_failed, failed, %{
        "repair_id" => record["id"],
        "advisor_step_id" => record["advisor"],
        "reason" => reason
      }),
      Events.workflow_event(:workflow_step_failed, failed, %{
        "reason" => record["failure"],
        "error" => failed["terminal_error"],
        "status" => "failed"
      })
    ]

    failure = "#{record["failure"]} (#{reason})"
    {state, events, [{:fail_job, failed["id"], failure}]}
  end

  # -- helpers -----------------------------------------------------------

  def public_step(step) do
    Map.take(step, [
      "id",
      "label",
      "run",
      "agent_ids",
      "template_id",
      "region_id",
      "auto_fix_role",
      "replaces",
      "repair_id"
    ])
  end

  def public_edge(edge), do: Map.take(edge, ["id", "from", "to", "accepts", "dynamic_region_id"])

  def substitutes_for(config, root), do: Map.get(config["substitutes"], root, [])

  @doc """
  Templates that a new plan for this step may use: the helpers, then the step's
  substitutes. A plan ends with a substitute, so a step without one has no plan.
  """
  def plan_templates_for(config, root) do
    case substitutes_for(config, root) do
      [] -> []
      substitutes -> helpers(config) ++ substitutes
    end
  end

  @doc """
  Admitted templates that no step lists as a substitute. A helper prepares input
  for a later plan step and can never stand in for a step by itself.
  """
  def helpers(config) do
    listed = config["substitutes"] |> Map.values() |> List.flatten()
    Enum.sort(Map.keys(config["templates"]) -- [config["advisor"] | listed])
  end

  def root_id(step), do: step["auto_fix_root"] || step["id"]

  @doc """
  The original step whose output this step provides after a repair, or nil. In a
  plan only the last step stands in for the original one.
  """
  def stands_in_for(state, %{"auto_fix_root" => root, "id" => id}) when root != id do
    if last_replacement(state, root) == id, do: root
  end

  def stands_in_for(_state, _step), do: nil

  defp last_replacement(state, id) do
    case State.get_step(state, id) do
      %{"replaced_by" => next} when is_binary(next) -> last_replacement(state, next)
      _step -> id
    end
  end

  def repairs(state), do: get_in(state, ["auto_fix", "repairs"]) || []

  def record_for_advisor(state, advisor_id),
    do: Enum.find(repairs(state), &(&1["advisor"] == advisor_id))

  def put_record(state, record) do
    update_in(state, ["auto_fix", "repairs"], fn records ->
      records = records || []

      if Enum.any?(records, &(&1["id"] == record["id"])),
        do: Enum.map(records, &if(&1["id"] == record["id"], do: record, else: &1)),
        else: records ++ [record]
    end)
  end

  def unique_step_id(state, base) do
    if is_nil(State.get_step(state, base)),
      do: base,
      else: unique_step_id(state, base <> "_")
  end

  def error_field(error, key) when is_map(error), do: Map.get(error, key)
  def error_field(_error, _key), do: nil

  def text_or_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  def text_or_nil(_value), do: nil

  def bounded_text(nil), do: nil

  def bounded_text(value) when is_binary(value) do
    if String.length(value) > @reason_limit,
      do: String.slice(value, 0, @reason_limit) <> "…",
      else: value
  end

  def bounded_text(value), do: value |> inspect() |> bounded_text()

  def drop_nil(map), do: map |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()
end
