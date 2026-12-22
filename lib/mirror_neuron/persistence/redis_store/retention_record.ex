defmodule MirrorNeuron.Persistence.RedisStore.RetentionRecord do
  @moduledoc "The parts of a saved run that the retention sweep needs on every pass."

  alias MirrorNeuron.Artifacts.BlobRef
  alias MirrorNeuron.Persistence.RedisStore.Checkpoints
  alias MirrorNeuron.Persistence.RedisStore.Projections

  @expiry_fields ~w(status submitted_at updated_at retry_receipts retry_checkpoint_discarded)

  def list(job_ids), do: Projections.project(:job, job_ids, :retention, &build/2)

  def bundle_fingerprints(record) do
    [
      get_in(record, ["manifest_ref", "bundle_fingerprint"]),
      get_in(record, ["bundle_ref", "bundle_fingerprint"]),
      Map.get(record, "bundle_fingerprint")
    ]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
  end

  # A checkpoint that cannot be read may still name blobs that must be kept.
  defp build(job_id, job) do
    case Checkpoints.fetch_run_checkpoint(job_id) do
      {:ok, checkpoint} -> build_record(job, checkpoint)
      {:error, :checkpoint_not_found} -> build_record(job, %{})
      {:error, _reason} -> {:uncached, build_record(job, %{})}
    end
  end

  defp build_record(job, checkpoint) do
    %{
      expiry: Map.take(job, @expiry_fields),
      blob_refs: BlobRef.collect([job, checkpoint]),
      bundle_fingerprints: bundle_fingerprints(job)
    }
  end
end
