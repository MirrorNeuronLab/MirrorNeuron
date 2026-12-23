defmodule MirrorNeuron.Runtime.WorkflowRepair.Config do
  @moduledoc """
  Normalizes and validates the opt-in `flow.auto_fix` declaration.

  Auto-fix never creates code or resources at runtime. The source compiler
  admits the advisor and every substitute as templates before the run starts;
  Core only instantiates those templates within the declared bounds.
  """

  @actions ["retry", "retry_with_hint", "substitute", "replan", "skip", "abort"]
  @default_actions ["retry", "retry_with_hint", "substitute", "abort"]
  @fallback_actions ["retry", "substitute", "skip"]
  @default_max_repairs 3
  @max_repairs_cap 100
  @default_max_repairs_per_step 1
  @max_repairs_per_step_cap 20
  @default_plan_steps 3
  @plan_steps_cap 8
  @delay_seconds_cap 86_400
  @elapsed_seconds_cap 30 * 86_400
  @default_hint_bytes 4_096
  @hint_bytes_cap 16_384
  @id_pattern ~r/^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}$/

  def actions, do: @actions

  @doc "The declared configuration, or nil when auto-fix is absent or disabled."
  def declared(flow) when is_map(flow) do
    case Map.get(flow, "auto_fix") do
      %{"enabled" => true} = auto_fix -> auto_fix
      _ -> nil
    end
  end

  def declared(_flow), do: nil

  @doc "Template specifications admitted for auto-fix: the advisor and substitutes."
  def template_specs(flow) do
    case declared(flow) do
      nil -> []
      auto_fix -> normalize_templates(Map.get(auto_fix, "templates"))
    end
  end

  def normalize(flow, templates) when is_map(flow) and is_map(templates) do
    case declared(flow) do
      nil ->
        nil

      auto_fix ->
        advisor = string_value(auto_fix, "advisor")
        template_ids = MapSet.new(Enum.map(template_specs(flow), &string_value(&1, "id")))

        %{
          "enabled" => true,
          "advisor" => advisor,
          "max_repairs" =>
            bounded(auto_fix["max_repairs"], @default_max_repairs, @max_repairs_cap),
          "max_repairs_per_step" =>
            bounded(
              auto_fix["max_repairs_per_step"],
              @default_max_repairs_per_step,
              @max_repairs_per_step_cap
            ),
          "max_hint_bytes" =>
            bounded(auto_fix["max_hint_bytes"], @default_hint_bytes, @hint_bytes_cap),
          "max_plan_steps" =>
            bounded(auto_fix["max_plan_steps"], @default_plan_steps, @plan_steps_cap),
          "max_delay_seconds" => bounded(auto_fix["max_delay_seconds"], 0, @delay_seconds_cap),
          "max_elapsed_seconds" =>
            bounded(auto_fix["max_elapsed_seconds"], nil, @elapsed_seconds_cap),
          "fallback" => optional_string_list(auto_fix["fallback"]) || [],
          "steps" => optional_string_list(auto_fix["steps"]),
          "actions" => actions_value(auto_fix["actions"]),
          "substitutes" => substitutes_value(auto_fix["substitutes"]),
          "descriptions" => descriptions_value(auto_fix["descriptions"]),
          "templates" =>
            templates
            |> Map.take(MapSet.to_list(template_ids))
            |> Map.new(fn {id, step} -> {id, Map.drop(step, ["status"])} end),
          "repairs" => []
        }
    end
  end

  def normalize(_flow, _templates), do: nil

  @doc "Manifest validation errors for an enabled auto-fix declaration."
  def validation_errors(flow, node_ids) when is_map(flow) do
    case Map.get(flow, "auto_fix") do
      nil ->
        []

      %{"enabled" => false} ->
        []

      %{"enabled" => true} = auto_fix ->
        validate(flow, auto_fix, MapSet.new(node_ids))

      %{} ->
        ["auto_fix.enabled must be true or false"]

      _ ->
        ["auto_fix must be an object"]
    end
  end

  def validation_errors(_flow, _node_ids), do: []

  defp validate(flow, auto_fix, node_ids) do
    step_ids =
      flow
      |> Map.get("steps", [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.map(&string_value(&1, "id"))
      |> MapSet.new()

    templates = normalize_templates(auto_fix["templates"])
    template_ids = MapSet.new(Enum.map(templates, &string_value(&1, "id")))
    advisor = string_value(auto_fix, "advisor")
    dynamic_ids = dynamic_template_ids(flow)

    []
    |> error(advisor == "", "auto_fix.advisor is required")
    |> error(
      advisor != "" and not MapSet.member?(template_ids, advisor),
      "auto_fix.advisor #{advisor} must be an admitted auto_fix template"
    )
    |> Kernel.++(template_errors(templates, step_ids, dynamic_ids, node_ids))
    |> Kernel.++(action_errors(auto_fix["actions"]))
    |> Kernel.++(fallback_errors(auto_fix["fallback"], auto_fix["actions"]))
    |> Kernel.++(step_errors(auto_fix["steps"], step_ids))
    |> Kernel.++(substitute_errors(auto_fix["substitutes"], step_ids, template_ids, advisor))
    |> Kernel.++(limit_errors(auto_fix))
  end

  defp template_errors(templates, step_ids, dynamic_ids, node_ids) do
    if templates == [] do
      ["auto_fix.templates must declare the advisor template"]
    else
      Enum.flat_map(templates, fn template ->
        id = string_value(template, "id")
        agent_id = string_value(template, "agent_id")
        run = string_value(template, "run")

        []
        |> error(not valid_id?(id), "auto_fix template id #{inspect(id)} is invalid")
        |> error(
          MapSet.member?(step_ids, id) or MapSet.member?(dynamic_ids, id),
          "auto_fix template #{id} collides with a workflow step or dynamic template"
        )
        |> error(run == "" and agent_id == "", "auto_fix template #{id} requires run or agent_id")
        |> error(
          agent_id != "" and MapSet.size(node_ids) > 0 and not MapSet.member?(node_ids, agent_id),
          "auto_fix template #{id} references unknown agent #{agent_id}"
        )
      end)
    end
  end

  defp action_errors(nil), do: []

  defp action_errors(actions) when is_list(actions) do
    unknown = Enum.map(actions, &to_string/1) -- @actions

    []
    |> error(actions == [], "auto_fix.actions must not be empty")
    |> error(
      unknown != [],
      "auto_fix.actions contains unsupported actions #{Enum.join(unknown, ", ")}"
    )
  end

  defp action_errors(_actions), do: ["auto_fix.actions must be a list"]

  defp fallback_errors(nil, _actions), do: []

  defp fallback_errors(fallback, actions) when is_list(fallback) do
    fallback = Enum.map(fallback, &to_string/1)
    unsupported = fallback -- @fallback_actions
    undeclared = Enum.reject(fallback -- unsupported, &(&1 in actions_value(actions)))

    []
    |> error(
      unsupported != [],
      "auto_fix.fallback contains unsupported actions #{Enum.join(unsupported, ", ")}"
    )
    |> error(
      undeclared != [],
      "auto_fix.fallback actions #{Enum.join(undeclared, ", ")} must also be in auto_fix.actions"
    )
  end

  defp fallback_errors(_fallback, _actions), do: ["auto_fix.fallback must be a list"]

  defp step_errors(nil, _step_ids), do: []

  defp step_errors(steps, step_ids) when is_list(steps) do
    steps
    |> Enum.map(&to_string/1)
    |> Enum.reject(&MapSet.member?(step_ids, &1))
    |> Enum.map(&"auto_fix.steps references unknown step #{&1}")
  end

  defp step_errors(_steps, _step_ids), do: ["auto_fix.steps must be a list of step ids"]

  defp substitute_errors(nil, _step_ids, _template_ids, _advisor), do: []

  defp substitute_errors(substitutes, step_ids, template_ids, advisor)
       when is_map(substitutes) do
    Enum.flat_map(substitutes, fn {step_id, choices} ->
      choices = List.wrap(choices) |> Enum.map(&to_string/1)

      []
      |> error(
        not MapSet.member?(step_ids, to_string(step_id)),
        "auto_fix.substitutes references unknown step #{step_id}"
      )
      |> error(choices == [], "auto_fix.substitutes.#{step_id} must list templates")
      |> Kernel.++(
        choices
        |> Enum.filter(&(&1 == advisor or not MapSet.member?(template_ids, &1)))
        |> Enum.map(&"auto_fix.substitutes.#{step_id} references unadmitted template #{&1}")
      )
    end)
  end

  defp substitute_errors(_substitutes, _step_ids, _template_ids, _advisor),
    do: ["auto_fix.substitutes must map step ids to template lists"]

  defp limit_errors(auto_fix) do
    [
      {"max_repairs", 1, @max_repairs_cap},
      {"max_repairs_per_step", 1, @max_repairs_per_step_cap},
      {"max_hint_bytes", 1, @hint_bytes_cap},
      {"max_plan_steps", 1, @plan_steps_cap},
      {"max_delay_seconds", 0, @delay_seconds_cap},
      {"max_elapsed_seconds", 1, @elapsed_seconds_cap}
    ]
    |> Enum.flat_map(fn {key, least, cap} ->
      case Map.get(auto_fix, key) do
        nil -> []
        value when is_integer(value) and value >= least and value <= cap -> []
        _ -> ["auto_fix.#{key} must be an integer from #{least} to #{cap}"]
      end
    end)
  end

  defp dynamic_template_ids(flow) do
    flow
    |> get_in(["dynamic", "templates"])
    |> normalize_templates()
    |> Enum.map(&string_value(&1, "id"))
    |> MapSet.new()
  end

  def normalize_templates(templates) when is_map(templates) do
    Enum.map(templates, fn {id, spec} ->
      if is_map(spec),
        do: Map.put_new(spec, "id", to_string(id)),
        else: %{"id" => to_string(id)}
    end)
  end

  def normalize_templates(templates) when is_list(templates),
    do: Enum.filter(templates, &is_map/1)

  def normalize_templates(_templates), do: []

  defp actions_value(actions) when is_list(actions) and actions != [] do
    actions |> Enum.map(&to_string/1) |> Enum.filter(&(&1 in @actions)) |> Enum.uniq()
  end

  defp actions_value(_actions), do: @default_actions

  defp substitutes_value(substitutes) when is_map(substitutes) do
    Map.new(substitutes, fn {step_id, choices} ->
      {to_string(step_id), choices |> List.wrap() |> Enum.map(&to_string/1) |> Enum.uniq()}
    end)
  end

  defp substitutes_value(_substitutes), do: %{}

  defp descriptions_value(descriptions) when is_map(descriptions) do
    Map.new(descriptions, fn {step_id, description} ->
      value =
        if is_map(description),
          do: Map.take(description, ["label", "goal"]),
          else: %{"goal" => to_string(description)}

      {to_string(step_id), value}
    end)
  end

  defp descriptions_value(_descriptions), do: %{}

  defp optional_string_list(values) when is_list(values),
    do: values |> Enum.map(&to_string/1) |> Enum.uniq()

  defp optional_string_list(_values), do: nil

  defp bounded(value, _default, cap) when is_integer(value) and value > 0, do: min(value, cap)
  defp bounded(_value, default, _cap), do: default

  defp error(errors, true, message), do: errors ++ [message]
  defp error(errors, _condition, _message), do: errors

  defp valid_id?(value), do: is_binary(value) and Regex.match?(@id_pattern, value)

  defp string_value(map, key) when is_map(map) do
    case Map.get(map, key) do
      value when is_binary(value) ->
        value

      value when is_atom(value) and not is_nil(value) and not is_boolean(value) ->
        to_string(value)

      _ ->
        ""
    end
  end
end
