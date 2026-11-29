defmodule MirrorNeuron.Runtime.OwnerCheckpoint do
  @moduledoc "Restores the same logical Run after its execution owner has stopped."

  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Runtime
  alias MirrorNeuron.Runtime.{WorkflowLedger, WorkflowRetry}
  alias MirrorNeuron.Runtime.RunRetry.{Checkpoints, Planner}

  def workflow?(job), do: match?([_ | _], get_in(job, ["manifest", "flow", "steps"]))

  def mode(opts) do
    cond do
      opts[:owner_checkpoint] -> "owner_checkpoint"
      opts[:checkpoint_retry] -> "checkpoint_retry"
      true -> "clean_restart"
    end
  end

  def restoring?(opts), do: opts[:owner_checkpoint] != nil or opts[:checkpoint_retry] != nil

  def retry_request(opts) do
    case opts[:owner_checkpoint] || opts[:checkpoint_retry] do
      %{request: request} -> request
      _ -> nil
    end
  end

  def prepare(job, bundle, opts) do
    keep_paused =
      not Keyword.get(opts, :manual_resume, false) and
        (job["status"] == "paused" or job["recovery_policy"] == "manual_recover")

    if workflow?(job) and not keep_paused and not Keyword.get(opts, :force_paused, false) and
         ledger_execution?(job, bundle.manifest) do
      with {:ok, prepared} <- Planner.verified_checkpoint(job, %{}),
           {:ok, workflow} <-
             WorkflowRetry.restore(
               prepared.ledger,
               Runtime.timestamp(),
               prepared.bundle.manifest.nodes
             ) do
        checkpoint = %{
          job: Map.take(job, ["attempt", "status", "retry_request"]),
          workflow: workflow,
          revision: prepared.checkpoint["revision"],
          request: job["retry_request"] || %{}
        }

        {:ok, prepared.bundle, Keyword.put(opts, :owner_checkpoint, checkpoint)}
      end
    else
      {:ok, bundle, opts}
    end
  end

  defp ledger_execution?(job, manifest) do
    # Older manifests can describe presentation steps while every executable
    # node is event-driven. A checkpoint can only resume an owned boundary.
    ledger = WorkflowLedger.new(manifest, manifest.nodes)
    saved_steps = get_in(job, ["workflow_state", "steps"]) || %{}

    Enum.any?(saved_steps, fn {_id, step} ->
      (step["attempt_count"] || 0) > 0 or step["status"] in ["completed", "partial", "skipped"]
    end) or
      (WorkflowLedger.enabled?(ledger) and
         Enum.any?(manifest.nodes, &WorkflowLedger.step_for_agent(ledger, &1.node_id)))
  end

  # JobRunner has acquired a fresh ownership lease. Preserve the attempt and
  # checkpoint identity so a second crash during startup can repeat this safely.
  def begin_attempt(job_id, saved, lease) do
    with {:ok, current} <- RedisStore.fetch_job(job_id),
         true <-
           current["attempt"] == saved.job["attempt"] and
             current["status"] in [saved.job["status"], "pending"],
         {:ok, checkpoint} <- Checkpoints.load_checkpoint(current),
         :ok <- Checkpoints.checkpoint_identity(current, checkpoint),
         true <- checkpoint["revision"] == saved.revision do
      RedisStore.persist_terminal_job(job_id, %{
        "status" => "pending",
        "workflow_state" => saved.workflow,
        "workflow_run_id" => saved.workflow["run_id"],
        "recovery_mode" => "owner_checkpoint",
        "restart_reason" => "owner_checkpoint",
        "recovery_requires_review" => false,
        "result" => nil,
        "result_ref" => nil,
        "workflow_state_ref" => nil,
        "lease" => lease,
        "lease_epoch" => lease["epoch"],
        "lease_owner" => lease["owner_id"]
      })
    else
      false -> {:error, "Run changed before its owner checkpoint could be restored"}
      error -> error
    end
  end
end
