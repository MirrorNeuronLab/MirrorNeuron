defmodule MirrorNeuron.Runtime.WorkflowRepair.Strategies do
  @moduledoc """
  Hard rules about which repair may be tried next.

  A strategy is what a repair actually does: a retry with its hint and delay,
  or the ordered templates that replace a step. A strategy that already failed
  is never applied again, so an advisor has to try something different. The
  declared `fallback` order uses the same rules when no advisor decision is
  available.
  """

  import MirrorNeuron.Runtime.WorkflowRepair.Records

  @retry_actions ["retry", "retry_with_hint"]
  @replace_actions ["substitute", "replan"]
  @fallback_delay_seconds 5
  @signature_limit 300

  def retry_actions, do: @retry_actions
  def replace_actions, do: @replace_actions

  @doc "Stable identity of what a decision would do to this repair's target."
  def key(record, %{"action" => action} = decision) when action in @retry_actions do
    digest([
      "retry",
      record["target"],
      decision["hint"],
      decision["delay_seconds"] || 0,
      signature(record["failure"])
    ])
  end

  def key(_record, %{"action" => action} = decision) when action in @replace_actions,
    do: templates_key(decision["steps"])

  def key(_record, _decision), do: nil

  def failed?(state, root, key) when is_binary(key) do
    state
    |> repairs()
    |> Enum.any?(&(&1["root"] == root and &1["outcome"] == "failed" and &1["strategy"] == key))
  end

  def failed?(_state, _root, _key), do: false

  @doc "Admitted substitutes that have not already failed in place of this step."
  def untried_substitutes(state, root) do
    state["auto_fix"]
    |> substitutes_for(root)
    |> Enum.reject(&failed?(state, root, templates_key([&1])))
  end

  @doc "Declared actions that can still do something new. Abort is always possible."
  def allowed_actions(state, record) do
    config = state["auto_fix"]

    config["actions"]
    |> Enum.filter(fn
      "retry" ->
        config["max_delay_seconds"] > 0 or
          not failed?(state, record["root"], key(record, %{"action" => "retry"}))

      "substitute" ->
        record["substitutes"] != []

      "replan" ->
        record["plan_templates"] != []

      _ ->
        true
    end)
    |> then(&Enum.uniq(&1 ++ ["abort"]))
  end

  @doc """
  The first declared fallback that is still allowed and untried, or nil.
  This follows the blueprint's order and never invents an action.
  """
  def fallback(state, record) do
    Enum.find_value(state["auto_fix"]["fallback"], fn action ->
      if action in record["allowed_actions"], do: fallback_decision(state, record, action)
    end)
  end

  defp fallback_decision(state, record, "retry") do
    root = record["root"]
    max_delay = state["auto_fix"]["max_delay_seconds"]

    [0 | backoff(max_delay)]
    |> Enum.map(&%{"action" => "retry", "delay_seconds" => &1})
    |> Enum.find(&(not failed?(state, root, key(record, &1))))
  end

  defp fallback_decision(_state, %{"substitutes" => [template | _]}, "substitute"),
    do: %{"action" => "substitute", "template" => template, "steps" => [template]}

  defp fallback_decision(_state, _record, "skip"), do: %{"action" => "skip"}
  defp fallback_decision(_state, _record, _action), do: nil

  defp backoff(max_delay) when max_delay > 0 do
    @fallback_delay_seconds
    |> Stream.iterate(&(&1 * 2))
    |> Enum.take_while(&(&1 < max_delay))
    |> Kernel.++([max_delay])
  end

  defp backoff(_max_delay), do: []

  defp templates_key(templates), do: digest(["replace", templates])

  # Ports, counters, timestamps and request ids do not make a failure new.
  defp signature(failure) do
    failure
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[0-9a-f]{8,}|\d+/, "#")
    |> String.slice(0, @signature_limit)
  end

  defp digest(value) do
    :crypto.hash(:sha256, Jason.encode!(value)) |> Base.url_encode64(padding: false)
  end
end
