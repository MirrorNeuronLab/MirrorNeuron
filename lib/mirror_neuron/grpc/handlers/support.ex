defmodule MirrorNeuron.Grpc.Handlers.Support do
  @moduledoc false

  alias MirrorNeuron.Bundle.{Archive, Fingerprint}
  alias MirrorNeuron.JobBundle

  @interface_version 1

  def interface_version, do: @interface_version

  def require_interface_version!(%{version: @interface_version}), do: :ok

  def require_interface_version!(request) do
    version = if is_map(request), do: Map.get(request, :version), else: nil

    raise GRPC.RPCError,
      status: GRPC.Status.invalid_argument(),
      message:
        "unsupported MirrorNeuron interface version #{inspect(version)}; expected #{@interface_version}"
  end

  def write_payloads(_payloads_dir, nil), do: :ok

  def write_payloads(payloads_dir, payloads) do
    Enum.reduce_while(payloads, :ok, fn {path, content}, :ok ->
      case MirrorNeuron.Grpc.Validation.safe_payload_path(payloads_dir, path) do
        {:ok, full_path} ->
          with :ok <- File.mkdir_p(Path.dirname(full_path)),
               :ok <- File.write(full_path, content) do
            {:cont, :ok}
          else
            {:error, reason} -> {:halt, {:error, reason}}
          end

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  def request_bundle_dir(manifest_json, payloads, opts \\ []) do
    bundle_id = "bundle_#{System.unique_integer([:positive])}"
    tmp_dir = Path.join(Keyword.get(opts, :tmp_root, System.tmp_dir!()), bundle_id)
    payloads_dir = Path.join(tmp_dir, "payloads")

    try do
      result =
        with :ok <- File.mkdir_p(payloads_dir),
             :ok <- File.write(Path.join(tmp_dir, "manifest.json"), manifest_json),
             :ok <- write_payloads(payloads_dir, payloads) do
          {:ok, tmp_dir}
        end

      case result do
        {:ok, ^tmp_dir} = success ->
          success

        {:error, _reason} = error ->
          _ = File.rm_rf(tmp_dir)
          error
      end
    rescue
      exception ->
        _ = File.rm_rf(tmp_dir)
        {:error, Exception.message(exception)}
    end
  end

  def with_request_bundle(manifest_json, payloads, callback) when is_function(callback, 1) do
    with {:ok, tmp_dir} <- request_bundle_dir(manifest_json, payloads) do
      try do
        callback.(tmp_dir)
      after
        cleanup_archived_request_bundle(tmp_dir)
      end
    end
  end

  def versioned_json(value) when is_map(value) do
    value
    |> Map.put_new("version", @interface_version)
    |> Jason.encode!()
  end

  def versioned_json(value), do: Jason.encode!(value)

  def decode_json_map(nil), do: %{}
  def decode_json_map(""), do: %{}

  def decode_json_map(json) do
    case Jason.decode(json) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  def blank_to_nil(""), do: nil
  def blank_to_nil(value), do: value

  def maybe_put_opt(opts, _key, nil), do: opts
  def maybe_put_opt(opts, _key, ""), do: opts
  def maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)

  def raise_runtime_error!({:retry_later, details}) when is_map(details) do
    raise GRPC.RPCError,
      status: GRPC.Status.resource_exhausted(),
      message: "MN_OVERLOAD:" <> Jason.encode!(details)
  end

  def raise_runtime_error!({:delivery_backpressure, scope, _depth}) do
    raise_runtime_error!(
      {:retry_later, %{"accepted" => false, "scope" => to_string(scope), "retry_after_ms" => 250}}
    )
  end

  def raise_runtime_error!({:backpressure, _details}) do
    raise_runtime_error!(
      {:retry_later, %{"accepted" => false, "scope" => "data", "retry_after_ms" => 250}}
    )
  end

  def raise_runtime_error!({:command_acceptance_unconfirmed, id, _reason}) do
    raise GRPC.RPCError,
      status: GRPC.Status.unavailable(),
      message:
        "MN_UNCONFIRMED:" <>
          Jason.encode!(%{"command_id" => id, "accepted" => nil, "scope" => "commands"})
  end

  def raise_runtime_error!(reason) do
    raise GRPC.RPCError,
      status: runtime_error_status(reason),
      message: MirrorNeuron.Runtime.error_message(reason)
  end

  def backup_error_status(reason) do
    text = inspect(reason)

    cond do
      String.contains?(text, "not found") -> GRPC.Status.not_found()
      String.contains?(text, "must be paused") -> GRPC.Status.failed_precondition()
      true -> GRPC.Status.invalid_argument()
    end
  end

  defp cleanup_archived_request_bundle(tmp_dir) do
    with {:ok, fingerprint} <- Fingerprint.compute(tmp_dir),
         {:ok, _bundle} <- fingerprint |> Archive.cache_path() |> JobBundle.load() do
      _ = File.rm_rf(tmp_dir)
      :ok
    else
      _ -> :ok
    end
  end

  defp runtime_error_status({:job_not_running, _job_id}), do: GRPC.Status.not_found()
  defp runtime_error_status({:agent_not_running, _details}), do: GRPC.Status.not_found()
  defp runtime_error_status(:not_found), do: GRPC.Status.not_found()

  defp runtime_error_status(reason) when reason in [:job_already_exists, :run_already_exists],
    do: GRPC.Status.already_exists()

  defp runtime_error_status(:confirmation_required), do: GRPC.Status.failed_precondition()
  defp runtime_error_status(:job_not_active), do: GRPC.Status.failed_precondition()

  defp runtime_error_status(reason)
       when reason in [
              :pause_cleanup_pending,
              :retry_pause_cleanup,
              :relocation_requires_idle_job,
              :relocation_cleanup_pending,
              :pause_schedules_before_relocation,
              :relocation_requires_portable_storage,
              :relocation_target_is_owner,
              :invalid_relocation_state,
              :relocation_already_committed,
              :relocation_verification_failed,
              :job_relocation_in_progress
            ],
       do: GRPC.Status.failed_precondition()

  defp runtime_error_status(:invalid_relocation_request), do: GRPC.Status.invalid_argument()
  defp runtime_error_status({:run_retry_blocked, _}), do: GRPC.Status.failed_precondition()
  defp runtime_error_status({:invalid_run_retry, _}), do: GRPC.Status.invalid_argument()

  defp runtime_error_status(:invalid_run_control), do: GRPC.Status.invalid_argument()
  defp runtime_error_status({:run_control, "conflict"}), do: GRPC.Status.already_exists()
  defp runtime_error_status({:run_control, "full"}), do: GRPC.Status.resource_exhausted()
  defp runtime_error_status({:run_control, "missing"}), do: GRPC.Status.not_found()

  defp runtime_error_status(:invalid_mailbox_request), do: GRPC.Status.invalid_argument()
  defp runtime_error_status(:mailbox_group_mismatch), do: GRPC.Status.failed_precondition()
  defp runtime_error_status(:mailbox_request_conflict), do: GRPC.Status.failed_precondition()
  defp runtime_error_status(:mailbox_full), do: GRPC.Status.resource_exhausted()
  defp runtime_error_status(:mailbox_unavailable), do: GRPC.Status.unavailable()
  defp runtime_error_status(:mailbox_message_not_found), do: GRPC.Status.not_found()
  defp runtime_error_status(:invalid_job_update), do: GRPC.Status.invalid_argument()

  defp runtime_error_status({:job_call_timeout, _job_id, _timeout_ms}),
    do: GRPC.Status.deadline_exceeded()

  defp runtime_error_status({:job_registry_unavailable, _job_id, _reason}),
    do: GRPC.Status.unavailable()

  defp runtime_error_status({:runtime_lookup_unavailable, _job_id, _reason}),
    do: GRPC.Status.unavailable()

  defp runtime_error_status({:job_call_failed, _job_id, _reason}), do: GRPC.Status.unavailable()

  defp runtime_error_status({:agent_registry_unavailable, _details}),
    do: GRPC.Status.unavailable()

  defp runtime_error_status({:agent_unavailable, _details}), do: GRPC.Status.unavailable()
  defp runtime_error_status({:admission_blocked, _}), do: GRPC.Status.resource_exhausted()

  defp runtime_error_status({:resource_requirement_unmet, _}),
    do: GRPC.Status.failed_precondition()

  defp runtime_error_status(:invalid_admission_policy), do: GRPC.Status.invalid_argument()
  defp runtime_error_status(:invalid_resource_allocation), do: GRPC.Status.invalid_argument()
  defp runtime_error_status({:retry_later, _details}), do: GRPC.Status.resource_exhausted()
  defp runtime_error_status({:invalid_live_input, _reason}), do: GRPC.Status.invalid_argument()
  defp runtime_error_status({:inactive_run, _status}), do: GRPC.Status.failed_precondition()
  defp runtime_error_status({:active_runs, _run_ids}), do: GRPC.Status.failed_precondition()

  defp runtime_error_status({:service_run_exists, _run_ids}),
    do: GRPC.Status.failed_precondition()

  defp runtime_error_status(:replacement_requires_service_job), do: GRPC.Status.invalid_argument()
  defp runtime_error_status(:replacement_run_id_required), do: GRPC.Status.invalid_argument()
  defp runtime_error_status(:replacement_run_id_must_be_fresh), do: GRPC.Status.invalid_argument()

  defp runtime_error_status({:service_run_cleanup_failed, _run_id, _reason}),
    do: GRPC.Status.failed_precondition()

  defp runtime_error_status(reason)
       when reason in [
              :run_already_admitted,
              :run_not_queued,
              :stale_node_reservation,
              :node_requests_active
            ],
       do: GRPC.Status.failed_precondition()

  defp runtime_error_status(:node_admission_unavailable), do: GRPC.Status.unavailable()
  defp runtime_error_status(:revision_mismatch), do: GRPC.Status.failed_precondition()
  defp runtime_error_status(:invalid_revision), do: GRPC.Status.invalid_argument()
  defp runtime_error_status(:invalid_page_token), do: GRPC.Status.invalid_argument()
  defp runtime_error_status(:invalid_turn_id), do: GRPC.Status.invalid_argument()
  defp runtime_error_status("body must be a JSON object"), do: GRPC.Status.invalid_argument()
  defp runtime_error_status("body must be valid JSON" <> _), do: GRPC.Status.invalid_argument()
  defp runtime_error_status(:idempotency_key_reused), do: GRPC.Status.already_exists()
  defp runtime_error_status(:request_conflict), do: GRPC.Status.already_exists()

  defp runtime_error_status({:job_bundle_identity_mismatch, _current, _replacement}),
    do: GRPC.Status.failed_precondition()

  defp runtime_error_status(reason) do
    message = reason |> MirrorNeuron.Runtime.error_message() |> String.downcase()

    cond do
      String.contains?(message, "coordination_store_mismatch") ->
        GRPC.Status.failed_precondition()

      String.contains?(message, "single_node_manifest_spans_multiple_nodes") ->
        GRPC.Status.failed_precondition()

      String.contains?(message, "not running") ->
        GRPC.Status.not_found()

      String.contains?(message, "not found") ->
        GRPC.Status.not_found()

      String.contains?(message, "timed out") ->
        GRPC.Status.deadline_exceeded()

      String.contains?(message, "timeout") ->
        GRPC.Status.deadline_exceeded()

      String.contains?(message, "backpressure") ->
        GRPC.Status.resource_exhausted()

      String.contains?(message, "retry later") ->
        GRPC.Status.resource_exhausted()

      String.contains?(message, "not paused") ->
        GRPC.Status.failed_precondition()

      String.contains?(message, "terminal state") ->
        GRPC.Status.failed_precondition()

      String.contains?(message, "unavailable") ->
        GRPC.Status.unavailable()

      true ->
        GRPC.Status.internal()
    end
  end
end
