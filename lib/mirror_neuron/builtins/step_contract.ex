defmodule MirrorNeuron.Builtins.StepContract do
  @moduledoc false

  alias MirrorNeuron.Artifacts.StagedArtifact

  def resolve_fields(fields, context) when is_map(fields) and is_map(context) do
    Map.new(fields, fn {key, value} -> {to_string(key), resolve(value, context)} end)
  end

  def resolve_fields(_fields, _context), do: %{}

  def validate_schema(value, schema) when is_map(schema) and map_size(schema) > 0 do
    required = Map.get(schema, "required", [])

    cond do
      Map.get(schema, "type") == "object" and not is_map(value) ->
        {:error, "step contract requires an object"}

      is_list(required) and is_map(value) ->
        missing = Enum.reject(required, &Map.has_key?(value, to_string(&1)))

        if missing == [] do
          :ok
        else
          {:error, "step contract is missing required fields: #{Enum.join(missing, ", ")}"}
        end

      true ->
        :ok
    end
  end

  def validate_schema(_value, _schema), do: :ok

  def artifacts(payload, message_artifacts) do
    payload_artifacts =
      case payload do
        %{"artifacts" => values} when is_list(values) -> values
        _ -> []
      end

    (payload_artifacts ++ List.wrap(message_artifacts))
    |> Enum.filter(&is_map/1)
    |> Enum.uniq()
  end

  def metadata(payload) when is_map(payload) do
    case Map.get(payload, "_mn_step") do
      value when is_map(value) -> value
      _ -> %{}
    end
  end

  def metadata(_payload), do: %{}

  def reference_metadata(payload) do
    payload
    |> metadata()
    |> Map.drop(["run_inputs", "step_input"])
  end

  def output_payload(%{"outputs" => outputs}) when is_map(outputs),
    do: StagedArtifact.resolve_output!(outputs)

  def output_payload(payload) when is_map(payload), do: payload
  def output_payload(_payload), do: %{}

  @doc """
  Stages the inputs of a run, so that later steps can read them by reference.

  Returns no reference when there are no inputs or the node has no shared storage.
  """
  def stage_run_inputs(run_inputs, environment, context) do
    submission_path = is_map(environment) && environment["MN_JOB_SHARED_STORAGE_ROOT"]

    if is_map(run_inputs) and map_size(run_inputs) > 0 and
         is_binary(submission_path) and submission_path != "" do
      workflow = Map.get(context, :workflow, %{})

      StagedArtifact.stage(run_inputs,
        kind: "run_inputs",
        submission_path: submission_path,
        submission_id: environment["MN_STORAGE_SUBMISSION_ID"],
        run_id: Map.get(workflow, "run_id") || Map.get(context, :job_id) || "run"
      )
    else
      {:ok, nil}
    end
  end

  def initial_input_payload(payload) when is_map(payload) do
    Enum.find_value(["kwargs", "body", "payload", "data", "content", "input"], fn key ->
      case Map.get(payload, key) do
        nested when is_map(nested) -> initial_input_payload(nested)
        _ -> nil
      end
    end) || payload
  end

  def initial_input_payload(_payload), do: %{}

  defp resolve(%{"$ref" => "run_input"} = reference, context) do
    context
    |> Map.get("run_inputs", %{})
    |> resolve_path(Map.get(reference, "path", []))
  end

  defp resolve(%{"$ref" => "upstream", "step_id" => step_id} = reference, context) do
    context
    |> Map.get("upstream_outputs", %{})
    |> Map.get(to_string(step_id))
    |> resolve_path(Map.get(reference, "path", []))
  end

  defp resolve(%{"$ref" => "flow_output"} = reference, context) do
    context
    |> Map.get("flow_output", %{})
    |> resolve_path(Map.get(reference, "path", []))
  end

  defp resolve(value, context) when is_map(value) do
    Map.new(value, fn {key, item} -> {to_string(key), resolve(item, context)} end)
  end

  defp resolve(value, context) when is_list(value), do: Enum.map(value, &resolve(&1, context))
  defp resolve(value, _context), do: value

  defp resolve_path(value, path) when is_list(path) do
    value
    |> StagedArtifact.resolve_output!()
    |> then(fn resolved ->
      Enum.reduce(path, resolved, fn part, current ->
        current = StagedArtifact.resolve_output!(current)
        if is_map(current), do: Map.get(current, to_string(part)), else: nil
      end)
    end)
  end

  defp resolve_path(value, _path), do: value
end
