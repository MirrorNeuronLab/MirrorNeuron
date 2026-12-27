defmodule MirrorNeuron.Grpc.JobProjection do
  @moduledoc false

  alias MirrorNeuron.Grpc.JobWorkflowProjection
  alias MirrorNeuron.Runtime.JobResponse

  @summary_fields ~w(
    job_id blueprint_id graph_id job_name type owner_node status revision data_generation
    latest_run_id created_at updated_at bundle_ref retired_definition_resources
    resource_cleanup_errors relocation
  )
  @detail_fields @summary_fields ++
                   ~w(resolved_configuration schedules schedule_ids storage)
  @bundle_ref_fields ~w(
    bundle_fingerprint bundle_storage bundle_bytes graph_id manifest_version
  )
  @native_resource_fields ~w(kind scope external_id owner_node submission_id)
  @run_fields ~w(
    graph_id job_name status type job_type workflow_id attempt attempt_id
    data_generation job_data_access owner_node submitted_at started_at updated_at
    completed_at cancelled_at result_ref workflow_state_ref manifest_ref running_time
    admission delivery_version lifecycle run_control pause_cleanup_status
  )

  def summary(definition) when is_map(definition) do
    definition
    |> Map.take(@summary_fields)
    |> put_air_gapped(definition)
    |> put_definition_type(definition)
    |> put_counts(definition)
    |> compact_bundle_ref()
  end

  def detail(definition, include_skill_lock \\ false) when is_map(definition) do
    definition
    |> Map.take(@detail_fields)
    |> put_air_gapped(definition)
    |> put_definition_type(definition)
    |> put_counts(definition)
    |> put_recent_run_ids(definition)
    |> put_response_service(definition)
    |> put_mcp(definition)
    |> put_additional_integrations(definition)
    |> put_preparation_source(definition)
    |> put_third_party_dependencies(definition)
    |> put_native_resource_ownership(definition)
    |> Map.put(
      "workflow_definition",
      JobWorkflowProjection.from_definition(definition, include_skill_lock)
    )
    |> compact_bundle_ref()
  end

  def run(record, run_id \\ nil) when is_map(record),
    do: record |> run_record(run_id) |> observe_run()

  @doc "The part of a run projection that changes only when the saved run does."
  def run_record(record, run_id \\ nil) when is_map(record) do
    resolved_run_id = run_id || record["run_id"] || record["job_id"]

    stable_job_id = record["stable_job_id"]

    record
    |> Map.take(@run_fields)
    |> Map.put("record_source", "runtime")
    |> Map.put("observation", %{
      "revision" => projection_revision(record),
      "updated_at" => record["updated_at"]
    })
    |> Map.put("job_id", stable_job_id)
    |> Map.put("run_id", resolved_run_id)
    |> Map.put(
      "blueprint_id",
      get_in(record, ["manifest", "metadata", "blueprint_id"]) || record["graph_id"]
    )
    |> put_air_gapped(record)
    |> put_run_data_ref(record)
    |> Map.put_new("attempt_id", "#{resolved_run_id}:#{Map.get(record, "attempt", 1)}")
    |> compact_reference("manifest_ref")
  end

  @doc "Adds the observation time, retry eligibility and queue position of a run record."
  def observe_run(%{"run_id" => run_id} = run) do
    run
    |> put_in(["observation", "observed_at"], MirrorNeuron.Runtime.timestamp())
    |> Map.put("retry", retry_summary(run["status"], run_id))
    |> put_admission()
  end

  def run_detail(record, run_id) when is_map(record) do
    record
    |> run(run_id)
    |> put_live_workflow(run_id)
    |> put_failure(record)
    |> Map.put("placement", MirrorNeuron.Grpc.RunPlacement.read(record, run_id))
    |> Map.put(
      "controls",
      case MirrorNeuron.Persistence.RunControlStore.list(run_id) do
        {:ok, receipts} -> Enum.take(receipts, -16)
        _ -> []
      end
    )
  end

  # Finalization saves a bounded, redacted error envelope. The rest of the result stays private.
  defp put_failure(%{"status" => "failed"} = run, %{"result" => %{"error" => %{} = error}}),
    do: Map.put(run, "failure", error)

  defp put_failure(run, _record), do: run

  # The fenced running summary follows the coordinator between durable job writes.
  # Terminal runs have their own immutable, generation-bound ledger.
  defp put_live_workflow(%{"status" => status} = run, run_id)
       when status in ["queued", "pending", "running", "paused"] do
    with {:ok, summary} <- MirrorNeuron.Persistence.RedisStore.fetch_job_summary(run_id),
         true <- summary["attempt"] == run["attempt"],
         %{"enabled" => true, "steps" => steps} = state <- summary["workflow_state"],
         true <- summary["status"] in ["running", "paused"] do
      safe_steps =
        Map.new(steps, fn {id, step} ->
          {id, Map.drop(step, ~w(output_ref terminal_reason instance_input last_message))}
        end)

      projection =
        state
        |> Map.take(~w(enabled status graph_revision updated_at step_order edges))
        |> Map.put("steps", safe_steps)
        |> put_auto_fix(state)

      run
      |> Map.put("status", summary["status"])
      |> Map.put("workflow_progress_state", projection)
    else
      _ -> run
    end
  end

  defp put_live_workflow(run, _id), do: run

  defp put_auto_fix(projection, state) do
    case MirrorNeuron.Runtime.WorkflowRepair.public_summary(state) do
      nil -> projection
      summary -> Map.put(projection, "auto_fix", summary)
    end
  end

  defp projection_revision(record),
    do:
      record |> Jason.encode!() |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)

  defp put_admission(%{"status" => "queued"} = run) do
    case MirrorNeuron.Runtime.NodeAdmission.receipt(run["run_id"]) do
      {:ok, admission} -> Map.put(run, "admission", admission)
      _ -> run
    end
  end

  defp put_admission(run), do: run

  defp retry_summary("failed", run_id) do
    case MirrorNeuron.Persistence.RedisStore.fetch_run_checkpoint(run_id) do
      {:ok, checkpoint} ->
        %{
          "checkpoint_available" => true,
          "eligibility" => "requires_plan",
          "reason" => "Checkpoint retained. Plan a retry to verify recovery is available.",
          "checkpoint_revision" => checkpoint["revision"],
          "retained_bytes" => byte_size(Jason.encode!(checkpoint)),
          "retention" => "until_deleted"
        }

      _ ->
        %{
          "checkpoint_available" => false,
          "reason" => "No durable checkpoint remains. Review history or start a new run."
        }
    end
  end

  defp retry_summary(_status, _run_id), do: nil

  defp put_run_data_ref(projected, record) do
    case MirrorNeuron.Artifacts.SharedStorage.run_data_ref(record) do
      nil -> projected
      ref -> Map.put(projected, "run_data_ref", ref)
    end
  end

  def schedule(record) when is_map(record) do
    record
    |> Map.drop(["manifest", "dispatches", "active_run_ids"])
    |> Map.put("dispatch_count", list_count(record["dispatches"]))
    |> Map.put("active_run_count", active_run_count(record))
    |> compact_bundle_ref()
  end

  defp put_counts(projected, definition) do
    projected
    |> Map.put(
      "run_count",
      list_count(definition["run_ids"]) + list_count(definition["historical_run_ids"])
    )
    |> Map.put("schedule_count", list_count(definition["schedule_ids"]))
  end

  defp put_definition_type(projected, definition) do
    Map.put(projected, "type", definition["type"])
  end

  defp put_recent_run_ids(projected, definition) do
    recent =
      definition
      |> then(&((&1["historical_run_ids"] || []) ++ (&1["run_ids"] || [])))
      |> Enum.take(-5)
      |> Enum.reverse()

    Map.put(projected, "recent_run_ids", recent)
  end

  defp put_response_service(projected, definition) do
    Map.put(projected, "response_service", JobResponse.status(definition))
  end

  defp put_additional_integrations(projected, definition) do
    case get_in(definition, ["manifest", "metadata", "mn_job_integrations"]) do
      list when is_list(list) ->
        providers =
          Enum.filter(list, &(is_binary(&1) and String.match?(&1, ~r/^[a-z0-9]+(-[a-z0-9]+)*$/)))

        Map.put(projected, "additional_integrations", Enum.uniq(providers))

      _ ->
        projected
    end
  end

  defp put_preparation_source(projected, definition) do
    case get_in(definition, ["manifest", "metadata", "mn_uploaded_bundle"]) do
      id when is_binary(id) -> Map.put(projected, "source_bundle_id", id)
      _ -> projected
    end
  end

  defp put_third_party_dependencies(projected, definition) do
    records =
      for record <- get_in(definition, ["manifest", "skill_dependencies"]) || [],
          is_map(record) and record["type"] in ["npm", "agent_skill"],
          do: Map.take(record, ~w(type source name version repo ref integrations))

    if records == [], do: projected, else: Map.put(projected, "third_party_dependencies", records)
  end

  # The SDK sets this when it prepares the definition, and blocks the internet to match.
  defp put_air_gapped(projected, record) do
    Map.put(
      projected,
      "air_gapped",
      get_in(record, ["manifest", "metadata", "mn_air_gapped"]) == true
    )
  end

  defp put_mcp(projected, definition) do
    case get_in(definition, ["manifest", "mcp"]) do
      %{"profile" => "mn.mcp.supervision.v1"} = declaration ->
        Map.put(projected, "mcp", Map.take(declaration, ~w(
          profile manual manual_content manual_sha256 tools service preflight activity blueprint mailbox
        )))

      _ ->
        projected
    end
  end

  defp put_native_resource_ownership(projected, definition) do
    native = get_in(definition, ["manifest", "metadata", "mn_native_resources"])

    case native do
      %{} ->
        resources =
          native
          |> Map.get("resources", [])
          |> case do
            values when is_list(values) ->
              values
              |> Enum.filter(&is_map/1)
              |> Enum.map(&Map.take(&1, @native_resource_fields))

            _other ->
              []
          end

        Map.put(projected, "native_resource_ownership", %{
          "version" => native["version"],
          "submission_id" => native["submission_id"],
          "resources" => resources
        })

      _missing ->
        projected
    end
  end

  defp compact_bundle_ref(%{"bundle_ref" => bundle_ref} = definition)
       when is_map(bundle_ref) do
    Map.put(definition, "bundle_ref", Map.take(bundle_ref, @bundle_ref_fields))
  end

  defp compact_bundle_ref(definition), do: definition

  defp compact_reference(%{} = value, field) do
    case value[field] do
      reference when is_map(reference) ->
        Map.put(value, field, Map.take(reference, @bundle_ref_fields))

      _missing ->
        value
    end
  end

  defp active_run_count(record) do
    case record["active_run_ids"] do
      run_ids when is_list(run_ids) -> length(run_ids)
      _missing -> 0
    end
  end

  defp list_count(value) when is_list(value), do: length(value)
  defp list_count(_value), do: 0
end
