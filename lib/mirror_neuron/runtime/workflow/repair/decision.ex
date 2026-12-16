defmodule MirrorNeuron.Runtime.WorkflowRepair.Decision do
  @moduledoc false
  # Validates one advisor decision and applies it: retry, retry with a hint,
  # substitute an admitted template, skip, or abort.

  import MirrorNeuron.Runtime.WorkflowRepair.Records

  alias MirrorNeuron.Runtime.WorkflowLedger.Attempts
  alias MirrorNeuron.Runtime.WorkflowLedger.Events
  alias MirrorNeuron.Runtime.WorkflowLedger.Resolution
  alias MirrorNeuron.Runtime.WorkflowLedger.State

  @region_id "auto_fix"
  @original_input_limit 32 * 1024

  def apply_decision(state, advisor, payload, now) when is_map(payload) do
    with {:ok, record} <- active_record(state, advisor),
         target when is_map(target) <- State.get_step(state, record["target"]),
         :ok <- ensure_repairing(target),
         {:ok, decision} <- normalize_decision(state, record, payload) do
      apply_action(state, record, target, decision, now)
    else
      {:error, reason} -> reject(state, advisor, reason, now)
      _ -> reject(state, advisor, "auto-fix target is no longer repairing", now)
    end
  end

  def apply_decision(state, advisor, _payload, now),
    do: reject(state, advisor, "auto-fix decision must be an object", now)

  defp active_record(state, advisor) do
    case record_for_advisor(state, advisor["id"]) do
      %{"status" => "requested"} = record -> {:ok, record}
      %{} -> {:error, "auto-fix repair was already decided"}
      nil -> {:error, "only an active auto-fix advisor may decide a repair"}
    end
  end

  defp ensure_repairing(%{"status" => "repairing"}), do: :ok
  defp ensure_repairing(_step), do: {:error, "auto-fix target is no longer repairing"}

  defp normalize_decision(state, record, payload) do
    action = payload |> Map.get("action") |> to_string() |> String.trim() |> String.downcase()
    hint = payload |> Map.get("hint") |> text_or_nil()
    template = payload |> Map.get("template") |> text_or_nil()
    max_hint = state["auto_fix"]["max_hint_bytes"]

    cond do
      repair_id = text_or_nil(payload["repair_id"]) ->
        if repair_id == record["id"],
          do: normalize_decision(state, record, Map.delete(payload, "repair_id")),
          else: {:error, "auto-fix decision names repair #{repair_id}, expected #{record["id"]}"}

      action not in record["allowed_actions"] ->
        {:error, "auto-fix action #{inspect(action)} is not allowed for this repair"}

      action == "retry_with_hint" and is_nil(hint) ->
        {:error, "retry_with_hint requires a hint"}

      is_binary(hint) and byte_size(hint) > max_hint ->
        {:error, "auto-fix hint exceeds #{max_hint} bytes"}

      action == "substitute" and template not in record["substitutes"] ->
        {:error, "auto-fix substitute #{inspect(template)} is not admitted for this step"}

      true ->
        {:ok,
         %{
           "action" => action,
           "reason" => payload |> Map.get("reason") |> text_or_nil() |> bounded_text(),
           "hint" => hint,
           "template" => if(action == "substitute", do: template)
         }}
    end
  end

  defp apply_action(state, record, target, %{"action" => action} = decision, now)
       when action in ["retry", "retry_with_hint"] do
    attempts = target["attempt_count"] || length(target["attempts"] || [])

    prepared =
      target
      |> Map.merge(%{
        "status" => "retry_wait",
        "max_attempts" => attempts + 1,
        "retry_at" => now,
        "last_event_at" => now
      })
      |> put_repair_hint(record, decision)

    case Attempts.retry_message(state, prepared, now) do
      {:ok, message, queued} ->
        state = State.put_step(state, queued)

        {state, events} =
          applied(state, record, queued, decision, now, %{
            "next_attempt" => attempts + 1
          })

        {state, events, [{:redeliver, queued["id"], State.primary_agent_id(queued), message}]}

      {:error, reason} ->
        give_up(state, record, "auto-fix cannot retry: #{reason}", now)
    end
  end

  defp apply_action(state, record, target, %{"action" => "substitute"} = decision, now) do
    config = state["auto_fix"]
    template_id = decision["template"]
    template = Map.fetch!(config["templates"], template_id)
    number = record["id"] |> String.replace_prefix("repair-", "")
    substitute_id = unique_step_id(state, "#{record["root"]}__fix_#{number}")
    incoming = Enum.filter(state["edges"], &(&1["to"] == target["id"]))
    outgoing = Enum.filter(state["edges"], &(&1["from"] == target["id"]))

    substitute =
      template
      |> Map.merge(%{
        "id" => substitute_id,
        "label" => "#{target["label"] || target["id"]} (#{template["label"] || template_id})",
        "status" => "pending",
        "dynamic_instance" => true,
        "template_id" => template_id,
        "region_id" => @region_id,
        "auto_fix_role" => "substitute",
        "auto_fix_root" => record["root"],
        "replaces" => target["id"],
        "repair_id" => record["id"],
        "instance_input" =>
          target
          |> original_input()
          |> Map.merge(%{
            "replaces" => target["id"],
            "original_step_id" => record["root"],
            "failure" => record["failure"],
            "hint" => decision["hint"]
          })
          |> drop_nil()
      })

    added_edges =
      Enum.map(incoming, &rewired_edge(&1, "to", substitute_id, number)) ++
        Enum.map(outgoing, &rewired_edge(&1, "from", substitute_id, number))

    removed_edge_ids = Enum.map(outgoing, & &1["id"])

    replaced =
      Map.merge(target, %{
        "status" => "skipped",
        "terminal_outcome" => "replaced",
        "ended_at" => now,
        "last_event_at" => now,
        "replaced_by" => substitute_id,
        "terminal_reason" => "replaced by auto-fix substitute #{template_id}"
      })

    state =
      state
      |> State.put_step(replaced)
      |> State.put_step(substitute)
      |> Map.update("step_order", [substitute_id], &(&1 ++ [substitute_id]))
      |> Map.update!("edges", fn edges ->
        Enum.reject(edges, &(&1["id"] in removed_edge_ids)) ++ added_edges
      end)

    {state, events} =
      applied(state, record, replaced, decision, now, %{
        "substitute_step_id" => substitute_id,
        "topology_delta" => %{
          "steps_added" => [public_step(substitute)],
          "steps_removed" => [],
          "edges_added" => Enum.map(added_edges, &public_edge/1),
          "edges_removed" => removed_edge_ids
        }
      })

    {state, events, []}
  end

  defp apply_action(state, record, target, %{"action" => "skip"} = decision, now) do
    {state, skip_events, actions} =
      Resolution.skip_step(state, target, "skipped by auto-fix: #{decision["reason"]}", now)

    {state, events} =
      applied(state, record, State.get_step(state, target["id"]), decision, now, %{})

    {state, events ++ skip_events, actions}
  end

  defp apply_action(state, record, _target, %{"action" => "abort"} = decision, now) do
    give_up(
      state,
      record,
      "auto-fix gave up: #{decision["reason"] || "no safe repair"}",
      now,
      decision
    )
  end

  defp applied(state, record, target, decision, now, extra) do
    updated =
      record
      |> Map.merge(%{
        "status" => "applied",
        "action" => decision["action"],
        "reason" => decision["reason"],
        "template" => decision["template"],
        "substitute" => extra["substitute_step_id"],
        "decided_at" => now
      })
      |> drop_nil()

    event =
      Events.workflow_event(
        :workflow_auto_fix_applied,
        target,
        Map.merge(
          %{
            "repair_id" => record["id"],
            "advisor_step_id" => record["advisor"],
            "action" => decision["action"],
            "reason" => decision["reason"],
            "template" => decision["template"],
            "hint_provided" => is_binary(decision["hint"])
          },
          extra
        )
        |> drop_nil()
      )

    {put_record(state, updated) |> State.put_updated_at(now), [event]}
  end

  defp reject(state, advisor, reason, now) do
    case record_for_advisor(state, advisor["id"]) do
      %{"status" => "requested"} = record ->
        {state, events, actions} =
          give_up(state, record, "auto-fix decision rejected: #{reason}", now)

        rejection =
          Events.workflow_event(:workflow_auto_fix_rejected, advisor, %{
            "repair_id" => record["id"],
            "reason" => reason
          })

        {state, [rejection | events], actions}

      _ ->
        {state,
         [
           Events.workflow_event(:workflow_auto_fix_rejected, advisor, %{"reason" => reason})
         ], []}
    end
  end

  defp put_repair_hint(step, record, %{"action" => "retry_with_hint", "hint" => hint} = decision) do
    marker = %{
      "repair_id" => record["id"],
      "hint" => hint,
      "reason" => decision["reason"]
    }

    case step["last_message"] do
      %{"body" => body} = message when is_map(body) ->
        Map.put(step, "last_message", put_in(message, ["body", "_mn_auto_fix"], drop_nil(marker)))

      _ ->
        step
    end
    |> Map.put("auto_fix_hint", hint)
  end

  defp put_repair_hint(step, _record, _decision), do: step

  # A substitute runs from a ledger trigger. Upstream outputs travel with that
  # trigger; the replaced step's own delivered input is carried when bounded.
  defp original_input(step) do
    body =
      case step["last_message"] do
        %{"body" => body} when is_map(body) -> Map.drop(body, ["_mn_auto_fix", "_mn_step"])
        _ -> nil
      end

    cond do
      is_nil(body) or body == %{} -> %{}
      byte_size(Jason.encode!(body)) <= @original_input_limit -> %{"original_input" => body}
      true -> %{"original_input_omitted" => true}
    end
  rescue
    _ -> %{"original_input_omitted" => true}
  end

  defp rewired_edge(edge, side, substitute_id, number) do
    edge
    |> Map.take(["id", "from", "to", "accepts", "required"])
    |> Map.put(side, substitute_id)
    |> Map.put("id", "#{edge["id"]}__fix_#{number}")
    |> Map.merge(%{"dynamic_region_id" => @region_id, "dynamic_added" => true})
  end
end
