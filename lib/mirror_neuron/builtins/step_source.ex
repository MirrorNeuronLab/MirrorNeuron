defmodule MirrorNeuron.Builtins.StepSource do
  use MirrorNeuron.AgentTemplate

  alias MirrorNeuron.Builtins.StepContract
  alias MirrorNeuron.Artifacts.StagedArtifact
  alias MirrorNeuron.Message

  @impl true
  def init(node) do
    {:ok,
     %{
       config: node.config,
       run_inputs: nil,
       run_inputs_ref: nil,
       upstream_outputs: %{},
       upstream_artifacts: [],
       seen_message_ids: [],
       dispatched: false,
       attempt_id: nil
     }}
  end

  @impl true
  def handle_message(message, state, context) do
    attempt_id = Map.get(Message.headers(message), "mn.workflow.attempt_id")
    state = reset_for_attempt(state, attempt_id)
    message_id = Message.id(message)

    if message_id in state.seen_message_ids do
      {:ok, state, [{:event, :step_source_duplicate_ignored, event_payload(state)}]}
    else
      payload = payload(message) || %{}
      required = required_upstreams(state.config)
      boundaries = boundary_payloads(message, payload, required)

      metadata =
        Enum.reduce(boundaries, StepContract.metadata(payload), fn boundary, acc ->
          Map.merge(acc, StepContract.metadata(boundary))
        end)

      run_inputs_ref = state.run_inputs_ref || Map.get(metadata, "run_inputs_ref")

      run_inputs =
        state.run_inputs ||
          resolve_run_inputs(run_inputs_ref) ||
          Map.get(metadata, "run_inputs") ||
          if(required == [], do: StepContract.initial_input_payload(payload), else: %{})

      upstream_outputs =
        Enum.reduce(boundaries, state.upstream_outputs, fn boundary, outputs ->
          producer = Map.get(boundary, "step_id")

          if producer in required,
            do: Map.put(outputs, producer, StepContract.output_payload(boundary)),
            else: outputs
        end)

      next_state = %{
        state
        | run_inputs: run_inputs,
          run_inputs_ref: run_inputs_ref,
          upstream_outputs: upstream_outputs,
          upstream_artifacts:
            Enum.uniq(
              state.upstream_artifacts ++
                StepContract.artifacts(payload, artifacts(message)) ++
                Enum.flat_map(boundaries, &StepContract.artifacts(&1, []))
            ),
          seen_message_ids: Enum.uniq(state.seen_message_ids ++ [message_id])
      }

      with {:ok, staged_state} <- ensure_run_inputs_ref(next_state, context) do
        maybe_dispatch(staged_state, required)
      else
        {:error, reason} -> {:error, reason, next_state}
      end
    end
  end

  # Child-workflow completion is delivered by the ledger as a trigger carrying
  # authoritative parent outputs, rather than a second generated sink emission.
  defp boundary_payloads(message, payload, required) do
    if Message.from(message) == "workflow_ledger" and Message.type(message) == "workflow_trigger" do
      payload
      |> Map.get("parents", [])
      |> Enum.flat_map(fn parent ->
        declared = declared_step(parent, required)
        output = parent_output(parent)

        if declared && output,
          do: [output |> StagedArtifact.resolve_output!() |> Map.put("step_id", declared)],
          else: []
      end)
    else
      [Map.put(payload, "step_id", producer(message, payload, required))]
    end
  end

  # A step sink names its step. A step that runs one handler has no sink: its
  # executor sends the result itself, under the step's id or with the SDK's
  # `workflow_step_id`.
  defp producer(message, payload, required) do
    Enum.find(
      [payload["step_id"], payload["workflow_step_id"], Message.from(message)],
      &(&1 in required)
    )
  end

  # A repair can replace a declared step. Its replacement has another id and names
  # the step that it stands in for.
  defp declared_step(%{} = parent, required),
    do: Enum.find([parent["replaces"], parent["step_id"]], &(&1 in required))

  defp declared_step(_parent, _required), do: nil

  defp parent_output(%{"output" => output}) when is_map(output), do: output
  # The ledger already accepted the skip, so waiting for an output would never end.
  defp parent_output(%{"status" => "skipped"}), do: %{"outputs" => %{}}
  defp parent_output(_parent), do: nil

  defp maybe_dispatch(%{dispatched: true} = state, _required) do
    {:ok, state, [{:event, :step_source_already_dispatched, event_payload(state)}]}
  end

  defp maybe_dispatch(state, required) do
    if Enum.all?(required, &Map.has_key?(state.upstream_outputs, &1)) do
      context = %{
        "run_inputs" => state.run_inputs || %{},
        "upstream_outputs" => state.upstream_outputs
      }

      outputs = StepContract.resolve_fields(Map.get(state.config, "fields", %{}), context)

      case StepContract.validate_schema(outputs, Map.get(state.config, "schema", %{})) do
        :ok ->
          metadata =
            %{
              "step_id" => Map.get(state.config, "step_id"),
              "attempt_id" => state.attempt_id,
              "upstream_steps" => required
            }
            |> maybe_put_run_inputs_ref(state.run_inputs_ref)

          result = %{
            "outputs" => outputs,
            "artifacts" => state.upstream_artifacts,
            "_mn_step" => metadata
          }

          actions = [
            {:event, :step_source_dispatched, event_payload(state)},
            {:emit, Map.fetch!(state.config, "output_message_type"), result,
             [artifacts: state.upstream_artifacts]}
          ]

          {:ok, %{state | dispatched: true}, actions}

        {:error, reason} ->
          {:error, reason, state}
      end
    else
      {:ok, state, [{:event, :step_source_waiting, event_payload(state)}]}
    end
  end

  defp required_upstreams(config) do
    config
    |> Map.get("required_upstreams", [])
    |> List.wrap()
    |> Enum.map(&to_string/1)
  end

  defp event_payload(state) do
    %{
      "step_id" => Map.get(state.config, "step_id"),
      "received_upstream_count" => map_size(state.upstream_outputs),
      "dispatched" => state.dispatched
    }
  end

  defp ensure_run_inputs_ref(%{run_inputs_ref: reference} = state, _context)
       when is_map(reference),
       do: {:ok, state}

  defp ensure_run_inputs_ref(state, context) do
    case StepContract.stage_run_inputs(state.run_inputs, state.config["environment"], context) do
      {:ok, nil} ->
        {:ok, state}

      {:ok, reference} ->
        {:ok,
         %{
           state
           | run_inputs_ref: reference,
             upstream_artifacts: Enum.uniq(state.upstream_artifacts ++ [reference])
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_run_inputs(reference) do
    if StagedArtifact.ref?(reference), do: StagedArtifact.resolve!(reference), else: nil
  end

  defp maybe_put_run_inputs_ref(metadata, reference) do
    if StagedArtifact.ref?(reference),
      do: Map.put(metadata, "run_inputs_ref", reference),
      else: metadata
  end

  defp reset_for_attempt(%{attempt_id: nil} = state, attempt_id) do
    %{state | attempt_id: attempt_id}
  end

  defp reset_for_attempt(%{attempt_id: attempt_id} = state, attempt_id), do: state

  defp reset_for_attempt(state, attempt_id) do
    %{
      state
      | run_inputs: nil,
        run_inputs_ref: nil,
        upstream_outputs: %{},
        upstream_artifacts: [],
        seen_message_ids: [],
        dispatched: false,
        attempt_id: attempt_id
    }
  end
end
