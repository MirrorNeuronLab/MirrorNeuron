defmodule MirrorNeuron.Runtime.WorkflowRepair do
  @moduledoc """
  Opt-in auto-fix for terminal step failures.

  When a required step exhausts its retries and the workflow declares
  `auto_fix`, Core holds the step in `repairing` instead of failing the run and
  instantiates the admitted advisor template with a bounded failure summary.
  The advisor (an ordinary worker, usually LLM-backed) emits one
  `workflow_auto_fix_decision`. Core validates that decision against the
  declared actions, substitutes and budgets and then retries the step, retries
  it with a bounded hint, replaces it with an admitted substitute template,
  skips it, or fails the run. Core never decides; the advisor never mutates.
  """

  import MirrorNeuron.Runtime.WorkflowRepair.Records

  alias MirrorNeuron.Runtime.WorkflowLedger.Events
  alias MirrorNeuron.Runtime.WorkflowLedger.State
  alias MirrorNeuron.Runtime.WorkflowRepair.Config
  alias MirrorNeuron.Runtime.WorkflowRepair.Decision

  @region_id "auto_fix"
  @terminal_statuses ["completed", "partial", "skipped", "failed"]

  defdelegate validation_errors(flow, node_ids), to: Config

  def template_specs(flow), do: Config.template_specs(flow)

  def initialize(state, flow, templates) when is_map(state) do
    case Config.normalize(flow, templates) do
      nil -> state
      config -> Map.put(state, "auto_fix", config)
    end
  end

  def enabled?(%{"auto_fix" => %{"enabled" => true}}), do: true
  def enabled?(_state), do: false

  def advisor?(step) when is_map(step), do: Map.get(step, "auto_fix_role") == "advisor"
  def advisor?(_step), do: false

  @doc "Public summary of the repair history, without admitted template bodies."
  def public_summary(%{"auto_fix" => %{"enabled" => true} = config}) do
    used = length(config["repairs"] || [])

    %{
      "enabled" => true,
      "max_repairs" => config["max_repairs"],
      "max_repairs_per_step" => config["max_repairs_per_step"],
      "repairs_used" => used,
      "repairs_remaining" => max(config["max_repairs"] - used, 0),
      "actions" => config["actions"],
      "repairs" => config["repairs"] || []
    }
  end

  def public_summary(_state), do: nil

  @doc """
  Called when a required step has failed terminally. Returns `:not_eligible`
  when the normal failure path applies, `{:exhausted, events}` when auto-fix
  is declared but its budget is spent, `{:repairing, state, events}` when the
  advisor was started, or `{:advisor_failed, state, events, actions}` when the
  failed step is itself an advisor.
  """
  def request(state, step, reason, error, now) do
    cond do
      not enabled?(state) ->
        :not_eligible

      advisor?(step) ->
        advisor_failed(state, step, reason, now)

      not eligible?(state, step) ->
        :not_eligible

      budget_exhausted?(state, step) ->
        {:exhausted,
         [
           Events.workflow_event(:workflow_auto_fix_exhausted, step, %{
             "reason" => "auto-fix budget exhausted",
             "repairs_used" => length(repairs(state))
           })
         ]}

      true ->
        start_repair(state, step, reason, error, now)
    end
  end

  @doc "Applies one advisor decision to the repairing step."
  defdelegate apply_decision(state, advisor, payload, now), to: Decision

  @doc """
  Fails repairs whose advisor reached a terminal state without a decision,
  for example a skipped optional advisor or one that completed silently.
  """
  def settle(state, now) do
    if enabled?(state) do
      state
      |> repairs()
      |> Enum.filter(&(&1["status"] == "requested"))
      |> Enum.reduce({state, [], []}, fn record, {acc, events, actions} ->
        advisor = State.get_step(acc, record["advisor"])

        if is_map(advisor) and advisor["status"] in @terminal_statuses do
          {next, next_events, next_actions} =
            give_up(acc, record, "auto-fix advisor finished without a decision", now)

          {next, events ++ next_events, actions ++ next_actions}
        else
          {acc, events, actions}
        end
      end)
    else
      {state, [], []}
    end
  end

  # -- request -----------------------------------------------------------

  defp eligible?(state, step) do
    config = state["auto_fix"]
    root = root_id(step)
    allowed = config["steps"]

    Map.get(state, "status") == "running" and is_nil(step["parent_step_id"]) and
      Map.get(step, "auto_fix_role") != "advisor" and
      (is_nil(allowed) or root in allowed)
  end

  defp budget_exhausted?(state, step) do
    config = state["auto_fix"]
    root = root_id(step)
    used = repairs(state)

    length(used) >= config["max_repairs"] or
      Enum.count(used, &(&1["root"] == root)) >= config["max_repairs_per_step"]
  end

  defp start_repair(state, step, reason, error, now) do
    config = state["auto_fix"]
    number = length(repairs(state)) + 1
    repair_id = "repair-#{number}"
    root = root_id(step)
    advisor_id = unique_step_id(state, "auto_fix_#{number}")
    template = Map.fetch!(config["templates"], config["advisor"])
    substitutes = substitutes_for(config, root)
    actions = allowed_actions(config, substitutes)
    reason = bounded_text(reason)

    record = %{
      "id" => repair_id,
      "target" => step["id"],
      "root" => root,
      "advisor" => advisor_id,
      "status" => "requested",
      "failure" => reason,
      "allowed_actions" => actions,
      "substitutes" => substitutes,
      "requested_at" => now
    }

    advisor =
      template
      |> Map.merge(%{
        "id" => advisor_id,
        "label" => "Auto-fix #{step["label"] || step["id"]}",
        "status" => "pending",
        "dynamic_instance" => true,
        "template_id" => config["advisor"],
        "region_id" => @region_id,
        "auto_fix_role" => "advisor",
        "auto_fix_target" => step["id"],
        "repair_id" => repair_id,
        "instance_input" => advisor_input(state, step, record, error)
      })

    repairing =
      Map.merge(step, %{
        "status" => "repairing",
        "current_attempt" => nil,
        "deadline_at" => nil,
        "heartbeat_deadline_at" => nil,
        "retry_at" => nil,
        "last_event_at" => now,
        "terminal_reason" => reason,
        "last_error" => error,
        "repair_id" => repair_id
      })

    state =
      state
      |> State.put_step(repairing)
      |> State.put_step(advisor)
      |> Map.update("step_order", [advisor_id], &(&1 ++ [advisor_id]))
      |> put_record(record)
      |> State.put_updated_at(now)

    event =
      Events.workflow_event(:workflow_auto_fix_requested, repairing, %{
        "repair_id" => repair_id,
        "advisor_step_id" => advisor_id,
        "reason" => reason,
        "error" => error,
        "allowed_actions" => actions,
        "topology_delta" => %{
          "steps_added" => [public_step(advisor)],
          "steps_removed" => [],
          "edges_added" => [],
          "edges_removed" => []
        }
      })

    {:repairing, state, [event]}
  end

  defp advisor_input(state, step, record, error) do
    config = state["auto_fix"]
    root = record["root"]
    description = Map.get(config["descriptions"], root, %{})

    %{
      "repair_id" => record["id"],
      "step" => %{
        "id" => step["id"],
        "original_step_id" => root,
        "label" => description["label"] || step["label"] || step["id"],
        "goal" => description["goal"],
        "template_id" => step["template_id"],
        "attempts" => step["attempt_count"] || length(step["attempts"] || []),
        "max_attempts" => step["max_attempts"]
      },
      "failure" => %{
        "reason" => record["failure"],
        "code" => error_field(error, "code"),
        "category" => error_field(error, "category"),
        "retryable" => error_field(error, "retryable")
      },
      "allowed_actions" => record["allowed_actions"],
      "substitutes" =>
        Enum.map(record["substitutes"], fn template_id ->
          template = Map.get(config["templates"], template_id, %{})

          %{
            "template" => template_id,
            "label" => template["label"] || template_id,
            "goal" => get_in(config, ["descriptions", template_id, "goal"])
          }
        end),
      "previous_repairs" =>
        state
        |> repairs()
        |> Enum.filter(&(&1["root"] == root))
        |> Enum.map(&Map.take(&1, ["id", "action", "reason", "status"])),
      "max_hint_bytes" => config["max_hint_bytes"]
    }
    |> drop_nil()
  end

  # Substitution needs an admitted template for this step; abort is always possible.
  defp allowed_actions(config, substitutes) do
    config["actions"]
    |> Enum.reject(&(&1 == "substitute" and substitutes == []))
    |> then(&Enum.uniq(&1 ++ ["abort"]))
  end

  defp advisor_failed(state, advisor, reason, now) do
    failed_advisor =
      Map.merge(advisor, %{
        "status" => "failed",
        "current_attempt" => nil,
        "deadline_at" => nil,
        "heartbeat_deadline_at" => nil,
        "retry_at" => nil,
        "ended_at" => now,
        "last_event_at" => now,
        "terminal_reason" => bounded_text(reason)
      })

    state = State.put_step(state, failed_advisor)

    case record_for_advisor(state, advisor["id"]) do
      %{"status" => "requested"} = record ->
        {state, events, actions} =
          give_up(state, record, "auto-fix advisor failed: #{bounded_text(reason)}", now)

        advisor_event =
          Events.workflow_event(:workflow_step_failed, failed_advisor, %{
            "reason" => bounded_text(reason),
            "status" => "failed",
            "handled" => true
          })

        {:advisor_failed, state, [advisor_event | events], actions}

      _ ->
        :not_eligible
    end
  end
end
