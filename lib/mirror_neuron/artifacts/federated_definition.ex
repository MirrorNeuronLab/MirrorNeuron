defmodule MirrorNeuron.Artifacts.FederatedDefinition do
  @moduledoc false
  alias MirrorNeuron.Artifacts.{BlobRef, BlobStore, SharedStorage, SyncthingPublication}

  # Transfer only content-addressed payloads of this definition. Both installations
  # derive all paths from their own storage root and verify bytes before using them.
  def transfer!(json, direction) do
    case transfer(json, direction) do
      :ok ->
        :ok

      {:error, reason} ->
        raise GRPC.RPCError,
          status: :failed_precondition,
          message: "Federated Job staging: #{inspect(reason)}"
    end
  end

  def transfer("", _direction), do: :ok

  def transfer(manifest_json, direction) do
    with {:ok, manifest} when is_map(manifest) <- Jason.decode(manifest_json) do
      blobs = manifest |> BlobRef.collect() |> Enum.map(& &1["sha256"]) |> Enum.uniq()
      root = SharedStorage.root()
      deadline = System.monotonic_time(:millisecond) + 90_000

      result =
        Enum.reduce_while(blobs, :ok, fn digest, :ok ->
          relative = Path.join("definition-blobs", BlobStore.relative_path(digest))

          with {:ok, path} <- safe_path(root, relative),
               :ok <- transfer_blob(direction, digest, path, deadline) do
            {:cont, :ok}
          else
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)

      with :ok <- result do
        if direction == :publish do
          with :ok <- publish_blobs(root, blobs), do: publish_inputs(root, manifest)
        else
          :ok
        end
      end
    else
      _ -> {:error, "invalid federated Job manifest"}
    end
  end

  defp publish_blobs(_, []), do: :ok

  defp publish_blobs(root, _),
    do: SyncthingPublication.publish(root, Path.join(root, "definition-blobs"))

  defp publish_inputs(root, manifest) do
    case get_in(manifest, ["metadata", "mn_storage", "submission_id"]) do
      id when is_binary(id) ->
        if Regex.match?(~r/\A[a-zA-Z0-9_-]{1,128}\z/, id) do
          with {:ok, path} <- safe_path(root, Path.join("submissions", id)),
               do: SyncthingPublication.publish(root, path)
        else
          {:error, "invalid federated submission identity"}
        end

      _ ->
        :ok
    end
  end

  defp transfer_blob(:publish, digest, path, _) do
    cond do
      File.regular?(path) and BlobStore.sha256_file(path) == {:ok, digest} -> :ok
      BlobStore.valid?(digest) -> BlobStore.materialize_file(BlobStore.path(digest), path)
      true -> {:error, "source payload blob is missing or corrupt: #{digest}"}
    end
  end

  defp transfer_blob(:receive, digest, path, deadline) do
    if BlobStore.valid?(digest) do
      :ok
    else
      receive_blob(digest, path, deadline)
    end
  end

  defp receive_blob(digest, path, deadline) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} ->
        with {:ok, _} <- BlobStore.put_file(path, digest), do: :ok

      {:error, :enoent} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(250)
          receive_blob(digest, path, deadline)
        else
          {:error, "timed out waiting for federated payload blob #{digest}"}
        end

      _ ->
        {:error, "invalid federated payload blob"}
    end
  end

  defp safe_path(root, relative) do
    Enum.reduce_while(Path.split(relative), {:ok, root}, fn part, {:ok, directory} ->
      path = Path.join(directory, part)

      case File.lstat(path) do
        {:ok, %{type: type}} when type in [:regular, :directory] -> {:cont, {:ok, path}}
        {:error, :enoent} -> {:cont, {:ok, path}}
        _ -> {:halt, {:error, "invalid shared storage path"}}
      end
    end)
  end
end
