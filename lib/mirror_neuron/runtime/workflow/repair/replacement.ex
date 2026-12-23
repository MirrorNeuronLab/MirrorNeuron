defmodule MirrorNeuron.Runtime.WorkflowRepair.Replacement do
  @moduledoc """
  Replaces a failed step with one admitted template or a short chain of them.

  The first new step takes over the failed step's inputs and the last one its
  consumers, so the rest of the graph is unchanged and stays acyclic.
  """

  import MirrorNeuron.Runtime.WorkflowRepair.Records

  alias MirrorNeuron.Runtime.WorkflowLedger.State

  @region_id "auto_fix"
  @original_input_limit 32 * 1024

  @doc "Returns `{state, replaced_step, new_step_ids, topology_delta}`."
  def apply(state, record, target, decision, now) do
    templates = decision["steps"]
    number = String.replace_prefix(record["id"], "repair-", "")
    ids = step_ids(state, "#{record["root"]}__fix_#{number}", length(templates))
    input = instance_input(record, target, decision)

    steps =
      ids
      |> Enum.zip(templates)
      |> Enum.with_index(1)
      |> Enum.map(fn {{id, template_id}, position} ->
        new_step(state, record, target, input, id, template_id, {position, length(ids)})
      end)

    incoming = Enum.filter(state["edges"], &(&1["to"] == target["id"]))
    outgoing = Enum.filter(state["edges"], &(&1["from"] == target["id"]))
    removed_edge_ids = Enum.map(outgoing, & &1["id"])

    added_edges =
      Enum.map(incoming, &rewired_edge(&1, "to", hd(ids), number)) ++
        chain_edges(ids) ++
        Enum.map(outgoing, &rewired_edge(&1, "from", List.last(ids), number))

    replaced =
      Map.merge(target, %{
        "status" => "skipped",
        "terminal_outcome" => "replaced",
        "ended_at" => now,
        "last_event_at" => now,
        "replaced_by" => List.last(ids),
        "terminal_reason" => "replaced by auto-fix with #{Enum.join(templates, ", ")}"
      })

    state =
      Enum.reduce([replaced | steps], state, &State.put_step(&2, &1))
      |> Map.update("step_order", ids, &(&1 ++ ids))
      |> Map.update!("edges", fn edges ->
        Enum.reject(edges, &(&1["id"] in removed_edge_ids)) ++ added_edges
      end)

    delta = %{
      "steps_added" => Enum.map(steps, &public_step/1),
      "steps_removed" => [],
      "edges_added" => Enum.map(added_edges, &public_edge/1),
      "edges_removed" => removed_edge_ids
    }

    {state, replaced, ids, delta}
  end

  defp step_ids(state, base, 1), do: [unique_step_id(state, base)]

  defp step_ids(state, base, count),
    do: Enum.map(1..count, &unique_step_id(state, "#{base}_#{&1}"))

  defp new_step(state, record, target, input, id, template_id, {position, count}) do
    template = Map.fetch!(state["auto_fix"]["templates"], template_id)

    step =
      Map.merge(template, %{
        "id" => id,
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
          if(count > 1,
            do: Map.put(input, "plan_step", %{"position" => position, "count" => count}),
            else: input
          )
      })

    # The first step stands where the failed one stood, so it starts on the
    # same upstream condition rather than the template's default.
    if position == 1 and is_map(target["trigger_rule"]),
      do: Map.put(step, "trigger_rule", target["trigger_rule"]),
      else: step
  end

  defp instance_input(record, target, decision) do
    target
    |> original_input()
    |> Map.merge(%{
      "replaces" => target["id"],
      "original_step_id" => record["root"],
      "failure" => record["failure"],
      "hint" => decision["hint"]
    })
    |> drop_nil()
  end

  # A new step runs from a ledger trigger. Upstream outputs travel with that
  # trigger; the replaced step's own delivered input is carried when bounded.
  # Replacing a substitute passes on the first step's input instead of nesting.
  defp original_input(%{"instance_input" => %{"original_input" => input}}),
    do: %{"original_input" => input}

  defp original_input(%{"instance_input" => %{"original_input_omitted" => true}}),
    do: %{"original_input_omitted" => true}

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

  defp chain_edges(ids) do
    ids
    |> Enum.zip(Enum.drop(ids, 1))
    |> Enum.map(fn {from, to} ->
      %{
        "id" => "#{from}__to__#{to}",
        "from" => from,
        "to" => to,
        "accepts" => ["done", "partial"],
        "dynamic_region_id" => @region_id,
        "dynamic_added" => true
      }
    end)
  end

  defp rewired_edge(edge, side, step_id, number) do
    edge
    |> Map.take(["id", "from", "to", "accepts", "required"])
    |> Map.put(side, step_id)
    |> Map.put("id", "#{edge["id"]}__fix_#{number}")
    |> Map.merge(%{"dynamic_region_id" => @region_id, "dynamic_added" => true})
  end
end
