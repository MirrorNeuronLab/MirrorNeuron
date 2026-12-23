defmodule MirrorNeuron.Runtime.WorkflowRepair do
  @moduledoc """
  Opt-in auto-fix for terminal step failures.

  When a required step exhausts its retries and the workflow declares
  `auto_fix`, Core holds the step in `repairing` instead of failing the run and
  instantiates the admitted advisor template with a bounded failure summary.
  The advisor (an ordinary worker, usually LLM-backed) emits one
  `workflow_auto_fix_decision`. Core validates that decision against the
  declared actions, templates and budgets and then retries the step now or
  after a bounded delay, retries it with a hint, replaces it with admitted
  templates, skips it, or fails the run.

  Core records whether each repair worked, shows that history to the next
  advisor and refuses a strategy that already failed. When the advisor itself
  fails, Core follows the blueprint's declared `fallback` order. Core never
  invents a repair; the advisor never mutates the graph.
  """

  import MirrorNeuron.Runtime.WorkflowRepair.Records

  alias MirrorNeuron.Runtime.WorkflowLedger.Events
  alias MirrorNeuron.Runtime.WorkflowLedger.State
  alias MirrorNeuron.Runtime.WorkflowLedger.Values
  alias MirrorNeuron.Runtime.WorkflowRepair.Config
  alias MirrorNeuron.Runtime.WorkflowRepair.Decision
  alias MirrorNeuron.Runtime.WorkflowRepair.Outcomes
  alias MirrorNeuron.Runtime.WorkflowRepair.Strategies

  @region_id "auto_fix"
  @terminal_statuses ["completed", "partial", "skipped", "failed"]
  @history_limit 10
  @history_hint_limit 500
  @private_record_keys ["hint", "strategy", "result_steps", "plan_templates"]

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

  @doc "Public summary of the repair history, without template bodies or hints."
  def public_summary(%{"auto_fix" => %{"enabled" => true} = config}) do
    used = length(config["repairs"] || [])

    %{
      "enabled" => true,
      "max_repairs" => config["max_repairs"],
      "max_repairs_per_step" => config["max_repairs_per_step"],
      "repairs_used" => used,
      "repairs_remaining" => max(config["max_repairs"] - used, 0),
      "max_delay_seconds" => config["max_delay_seconds"],
      "max_elapsed_seconds" => config["max_elapsed_seconds"],
      "actions" => config["actions"],
      "fallback" => config["fallback"],
      "repairs" => Enum.map(config["repairs"] || [], &Map.drop(&1, @private_record_keys))
    }
    |> drop_nil()
  end

  def public_summary(_state), do: nil

  @doc """
  Called when a required step has failed terminally. Returns `:not_eligible`
  when the normal failure path applies, `{:exhausted, state, events}` when
  auto-fix is declared but its budget is spent, `{:repairing, state, events}` when the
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

      true ->
        # Whatever repair led here did not work. Record that before deciding
        # whether another one may start.
        state = Outcomes.close_failed(state, step, reason, now)

        case exhausted_budget(state, step, now) do
          nil ->
            start_repair(state, step, reason, error, now)

          budget ->
            {:exhausted, state,
             [
               Events.workflow_event(:workflow_auto_fix_exhausted, step, %{
                 "reason" => "auto-fix #{budget} exhausted",
                 "repairs_used" => length(repairs(state))
               })
             ]}
        end
    end
  end

  @doc "Applies one advisor decision to the repairing step."
  defdelegate apply_decision(state, advisor, payload, now), to: Decision

  @doc """
  Records finished repairs and ends those whose advisor reached a terminal
  state without a decision, for example a skipped optional advisor or one that
  completed silently.
  """
  def settle(state, now) do
    if enabled?(state) do
      {state, outcome_events} = Outcomes.settle(state, now)

      state
      |> repairs()
      |> Enum.filter(&(&1["status"] == "requested"))
      |> Enum.reduce({state, outcome_events, []}, fn record, {acc, events, actions} ->
        advisor = State.get_step(acc, record["advisor"])

        if is_map(advisor) and advisor["status"] in @terminal_statuses do
          {next, next_events, next_actions} =
            Decision.without_advisor(
              acc,
              record,
              "auto-fix advisor finished without a decision",
              now
            )

          {next, events ++ next_events, actions ++ next_actions}
        else
          {acc, events, actions}
        end
      end)
    else
      {state, [], []}
    end
  end

  @doc "Closes an unfinished advisor when a checkpoint is restored."
  def retire_advisor(%{"status" => status} = step, _now) when status in ["completed", "partial"],
    do: step

  def retire_advisor(step, now) do
    Map.merge(step, %{
      "status" => "skipped",
      "terminal_outcome" => "interrupted",
      "current_attempt" => nil,
      "deadline_at" => nil,
      "heartbeat_deadline_at" => nil,
      "retry_at" => nil,
      "ended_at" => step["ended_at"] || now
    })
  end

  @doc "Closes repairs that were waiting for an advisor. They still use the budget."
  def interrupt_requests(state, now) do
    state
    |> repairs()
    |> Enum.filter(&(&1["status"] == "requested"))
    |> Enum.reduce(
      state,
      &put_record(&2, Map.merge(&1, %{"status" => "interrupted", "decided_at" => now}))
    )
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

  defp exhausted_budget(state, step, now) do
    config = state["auto_fix"]
    root = root_id(step)
    used = repairs(state)

    cond do
      length(used) >= config["max_repairs"] -> "budget"
      Enum.count(used, &(&1["root"] == root)) >= config["max_repairs_per_step"] -> "step budget"
      window_closed?(config, now) -> "time"
      true -> nil
    end
  end

  defp window_closed?(%{"max_elapsed_seconds" => limit, "window_started_at" => start}, now)
       when is_integer(limit) and is_binary(start),
       do: Values.expired?(Values.iso_after_ms(start, limit * 1_000), now)

  defp window_closed?(_config, _now), do: false

  defp start_repair(state, step, reason, error, now) do
    config = state["auto_fix"]
    number = length(repairs(state)) + 1
    repair_id = "repair-#{number}"
    root = root_id(step)
    advisor_id = unique_step_id(state, "auto_fix_#{number}")
    template = Map.fetch!(config["templates"], config["advisor"])
    reason = bounded_text(reason)

    record = %{
      "id" => repair_id,
      "target" => step["id"],
      "root" => root,
      "advisor" => advisor_id,
      "status" => "requested",
      "failure" => reason,
      "substitutes" => Strategies.untried_substitutes(state, root),
      "plan_templates" => plan_templates_for(config, root),
      "requested_at" => now
    }

    actions = Strategies.allowed_actions(state, record)
    record = Map.put(record, "allowed_actions", actions)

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
      |> update_in(["auto_fix"], &Map.put_new(&1, "window_started_at", now))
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
      "substitutes" => Enum.map(record["substitutes"], &described_template(config, &1)),
      "plan_templates" =>
        if("replan" in record["allowed_actions"],
          do: Enum.map(record["plan_templates"], &described_template(config, &1))
        ),
      "previous_repairs" => repair_history(state, root),
      "max_plan_steps" => config["max_plan_steps"],
      "max_hint_bytes" => config["max_hint_bytes"],
      "max_delay_seconds" => config["max_delay_seconds"],
      "repairs_remaining" => repairs_remaining(state, root)
    }
    |> drop_nil()
  end

  defp described_template(config, template_id) do
    template = Map.get(config["templates"], template_id, %{})

    drop_nil(%{
      "template" => template_id,
      "helper" => if(template_id in helpers(config), do: true),
      "label" => template["label"] || template_id,
      "goal" => get_in(config, ["descriptions", template_id, "goal"])
    })
  end

  defp repair_history(state, root) do
    state
    |> repairs()
    |> Enum.filter(&(&1["root"] == root))
    |> Enum.take(-@history_limit)
    |> Enum.map(fn record ->
      record
      |> Map.take([
        "id",
        "action",
        "reason",
        "status",
        "failure",
        "template",
        "steps",
        "hint",
        "delay_seconds",
        "decided_by",
        "outcome",
        "outcome_reason"
      ])
      |> Map.replace_lazy("hint", &String.slice(&1, 0, @history_hint_limit))
    end)
  end

  # Counted after the repair being decided now.
  defp repairs_remaining(state, root) do
    config = state["auto_fix"]
    used = repairs(state)
    used_for_step = Enum.count(used, &(&1["root"] == root))

    max(
      min(config["max_repairs"] - length(used), config["max_repairs_per_step"] - used_for_step) -
        1,
      0
    )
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
          Decision.without_advisor(
            state,
            record,
            "auto-fix advisor failed: #{bounded_text(reason)}",
            now
          )

        # The run completes only when every step resolved. A lost advisor no
        # longer matters once the fallback repaired its target.
        state =
          if State.get_step(state, record["target"])["status"] == "failed",
            do: state,
            else:
              State.put_step(
                state,
                Map.merge(failed_advisor, %{
                  "status" => "skipped",
                  "terminal_outcome" => "failed"
                })
              )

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
