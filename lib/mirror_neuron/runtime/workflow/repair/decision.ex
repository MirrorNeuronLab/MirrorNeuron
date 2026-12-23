defmodule MirrorNeuron.Runtime.WorkflowRepair.Decision do
  @moduledoc false
  # Validates one advisor or fallback decision and applies it: retry now or
  # later, retry with a hint, replace the step with admitted templates, skip,
  # or abort.

  import MirrorNeuron.Runtime.WorkflowRepair.Records

  alias MirrorNeuron.Runtime.WorkflowLedger.Attempts
  alias MirrorNeuron.Runtime.WorkflowLedger.Events
  alias MirrorNeuron.Runtime.WorkflowLedger.Resolution
  alias MirrorNeuron.Runtime.WorkflowLedger.State
  alias MirrorNeuron.Runtime.WorkflowLedger.Values
  alias MirrorNeuron.Runtime.WorkflowRepair.Replacement
  alias MirrorNeuron.Runtime.WorkflowRepair.Strategies

  def apply_decision(state, advisor, payload, now) when is_map(payload) do
    with {:ok, record} <- active_record(state, advisor),
         target when is_map(target) <- State.get_step(state, record["target"]),
         :ok <- ensure_repairing(target),
         {:ok, decision} <- normalize_decision(state, record, payload) do
      apply_action(state, record, target, Map.put(decision, "decided_by", "advisor"), now)
    else
      {:error, reason} -> reject(state, advisor, reason, now)
      _ -> reject(state, advisor, "auto-fix target is no longer repairing", now)
    end
  end

  def apply_decision(state, advisor, _payload, now),
    do: reject(state, advisor, "auto-fix decision must be an object", now)

  @doc """
  Ends a repair whose advisor produced no usable decision: the blueprint's
  declared fallback applies if one is left, otherwise the run fails.
  """
  def without_advisor(state, record, reason, now) do
    target = State.get_step(state, record["target"])
    decision = Strategies.fallback(state, record)

    if is_map(decision) and is_map(target) and target["status"] == "repairing" do
      decision =
        Map.merge(decision, %{"decided_by" => "fallback", "reason" => bounded_text(reason)})

      apply_action(state, record, target, decision, now)
    else
      give_up(state, record, reason, now)
    end
  end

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
    action = payload["action"] |> text_or_nil() |> to_string() |> String.downcase()
    repair_id = text_or_nil(payload["repair_id"])

    with :ok <-
           ensure(
             is_nil(repair_id) or repair_id == record["id"],
             "auto-fix decision names repair #{repair_id}, expected #{record["id"]}"
           ),
         :ok <-
           ensure(
             action in record["allowed_actions"],
             "auto-fix action #{inspect(action)} is not allowed for this repair"
           ),
         {:ok, hint} <- normalize_hint(state, action, payload["hint"]),
         {:ok, delay} <- normalize_delay(state, action, payload["delay_seconds"]),
         {:ok, templates} <- normalize_templates(state, record, action, payload) do
      decision = %{
        "action" => action,
        "reason" => payload["reason"] |> text_or_nil() |> bounded_text(),
        "hint" => hint,
        "delay_seconds" => delay,
        "template" => if(action == "substitute", do: hd(templates)),
        "steps" => templates
      }

      if Strategies.failed?(state, record["root"], Strategies.key(record, decision)),
        do: {:error, "this #{action} already failed for the step; choose a different repair"},
        else: {:ok, decision}
    end
  end

  defp normalize_hint(state, action, value) do
    hint = text_or_nil(value)
    max_hint = state["auto_fix"]["max_hint_bytes"]

    cond do
      action == "retry_with_hint" and is_nil(hint) ->
        {:error, "retry_with_hint requires a hint"}

      is_binary(hint) and byte_size(hint) > max_hint ->
        {:error, "auto-fix hint exceeds #{max_hint} bytes"}

      action == "retry" ->
        {:ok, nil}

      true ->
        {:ok, hint}
    end
  end

  defp normalize_delay(state, action, value) when action in ["retry", "retry_with_hint"] do
    max_delay = state["auto_fix"]["max_delay_seconds"]

    cond do
      is_nil(value) -> {:ok, 0}
      is_integer(value) and value >= 0 and value <= max_delay -> {:ok, value}
      true -> {:error, "auto-fix delay_seconds must be an integer from 0 to #{max_delay}"}
    end
  end

  defp normalize_delay(_state, _action, _value), do: {:ok, 0}

  defp normalize_templates(_state, record, "substitute", payload) do
    template = text_or_nil(payload["template"])

    if template in record["substitutes"],
      do: {:ok, [template]},
      else: {:error, "auto-fix substitute #{inspect(template)} is not admitted for this step"}
  end

  defp normalize_templates(state, record, "replan", payload) do
    templates = payload["steps"]
    max_steps = state["auto_fix"]["max_plan_steps"]

    cond do
      not is_list(templates) or templates == [] or length(templates) > max_steps ->
        {:error, "replan requires a list of 1 to #{max_steps} steps"}

      unknown = Enum.find(templates, &(&1 not in record["plan_templates"])) ->
        {:error, "auto-fix plan step #{inspect(unknown)} is not admitted for this step"}

      # Its output takes the place of the failed step's output.
      List.last(templates) in helpers(state["auto_fix"]) ->
        {:error,
         "a replan must end with a substitute for the step; " <>
           "#{List.last(templates)} only prepares input for another step"}

      true ->
        {:ok, templates}
    end
  end

  defp normalize_templates(_state, _record, _action, _payload), do: {:ok, nil}

  defp ensure(true, _message), do: :ok
  defp ensure(_condition, message), do: {:error, message}

  defp apply_action(state, record, target, %{"action" => action} = decision, now)
       when action in ["retry", "retry_with_hint"] do
    attempts = target["attempt_count"] || length(target["attempts"] || [])
    delay = decision["delay_seconds"] || 0
    retry_at = if delay > 0, do: Values.iso_after_ms(now, delay * 1_000), else: now

    prepared =
      target
      |> Map.merge(%{
        "status" => "retry_wait",
        "max_attempts" => attempts + 1,
        "retry_at" => retry_at,
        "last_event_at" => now
      })
      |> put_repair_hint(record, decision)

    extra = %{"next_attempt" => attempts + 1, "result_steps" => [target["id"]]}

    if delay > 0 do
      # Reconciliation delivers the saved input once the delay has passed.
      extra = Map.merge(extra, %{"delay_seconds" => delay, "retry_at" => retry_at})
      state = State.put_step(state, prepared)
      {state, events} = applied(state, record, prepared, decision, now, extra)
      {state, events, []}
    else
      case Attempts.retry_message(state, prepared, now) do
        {:ok, message, queued} ->
          state = State.put_step(state, queued)
          {state, events} = applied(state, record, queued, decision, now, extra)
          {state, events, [{:redeliver, queued["id"], State.primary_agent_id(queued), message}]}

        {:error, reason} ->
          give_up(state, record, "auto-fix cannot retry: #{reason}", now)
      end
    end
  end

  defp apply_action(state, record, target, %{"action" => action} = decision, now)
       when action in ["substitute", "replan"] do
    {state, replaced, ids, delta} = Replacement.apply(state, record, target, decision, now)

    {state, events} =
      applied(state, record, replaced, decision, now, %{
        "substitute_step_id" => List.last(ids),
        "result_steps" => ids,
        "topology_delta" => delta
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
        "steps" => decision["steps"],
        "hint" => decision["hint"],
        "delay_seconds" => extra["delay_seconds"],
        "decided_by" => decision["decided_by"],
        "strategy" => Strategies.key(record, decision),
        "substitute" => extra["substitute_step_id"],
        "result_steps" => extra["result_steps"],
        "decided_at" => now
      })
      |> drop_nil()

    event =
      Events.workflow_event(
        :workflow_auto_fix_applied,
        target,
        %{
          "repair_id" => record["id"],
          "advisor_step_id" => record["advisor"],
          "action" => decision["action"],
          "reason" => decision["reason"],
          "template" => decision["template"],
          "plan" => if(decision["action"] == "replan", do: decision["steps"]),
          "decided_by" => decision["decided_by"],
          "hint_provided" => is_binary(decision["hint"])
        }
        |> Map.merge(Map.delete(extra, "result_steps"))
        |> drop_nil()
      )

    {put_record(state, updated) |> State.put_updated_at(now), [event]}
  end

  # A rejected decision fails the advisor's attempt. While its own retries last
  # it is asked again and told why; after that the declared fallback applies.
  defp reject(state, advisor, reason, now) do
    rejection =
      Events.workflow_event(
        :workflow_auto_fix_rejected,
        advisor,
        %{
          "repair_id" => get_in(record_for_advisor(state, advisor["id"]) || %{}, ["id"]),
          "reason" => reason
        }
        |> drop_nil()
      )

    case record_for_advisor(state, advisor["id"]) do
      %{"status" => "requested"} = record ->
        failure = "auto-fix decision rejected: #{reason}"

        {state, events, actions} =
          if is_map(advisor["current_attempt"]) do
            advisor = put_rejection(advisor, reason)
            Attempts.fail_current_attempt(State.put_step(state, advisor), advisor, failure, now)
          else
            without_advisor(state, record, failure, now)
          end

        {state, [rejection | events], actions}

      _ ->
        {state, [rejection], []}
    end
  end

  defp put_rejection(advisor, reason) do
    case advisor["last_message"] do
      %{"body" => %{"step_input" => input} = body} = message when is_map(input) ->
        body = Map.put(body, "step_input", Map.put(input, "rejected_decision", reason))
        Map.put(advisor, "last_message", Map.put(message, "body", body))

      _ ->
        advisor
    end
  end

  defp put_repair_hint(step, record, %{"hint" => hint} = decision) when is_binary(hint) do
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
end
