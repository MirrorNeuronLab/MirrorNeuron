defmodule MirrorNeuron.Artifacts.WorkerPointerTest do
  use ExUnit.Case, async: false
  alias MirrorNeuron.Artifacts.StagedArtifact
  alias MirrorNeuron.Artifacts.StagedArtifact.{IntegrityError, NotReadyError}

  @moduletag :tmp_dir
  setup %{tmp_dir: root} do
    opts = [submission_path: root, submission_id: "batch", timeout_ms: 0]
    {:ok, ref} = StagedArtifact.stage(%{"n" => 1}, opts)

    %{
      ref: ref,
      opts: opts,
      path: Path.join(root, ref["relative_path"]),
      pointer: Path.join(root, "result.json")
    }
  end

  test "missing pointers remain retryable while malformed pointers fail integrity", ctx do
    assert_raise NotReadyError, fn -> StagedArtifact.resolve_pointer!(ctx.pointer, ctx.opts) end

    for bytes <- ["{", "{}", ~s({"result_ref":null})] do
      File.write!(ctx.pointer, bytes)

      assert_raise IntegrityError, ~r/pointer is invalid/, fn ->
        StagedArtifact.resolve_pointer!(ctx.pointer, ctx.opts)
      end
    end

    File.write!(ctx.pointer, Jason.encode!(%{"result_ref" => ctx.ref}))
    assert StagedArtifact.resolve_pointer!(ctx.pointer, ctx.opts) == %{"n" => 1}
    File.write!(ctx.path, Jason.encode!(%{"n" => 2}))

    assert_raise IntegrityError, ~r/checksum mismatch/, fn ->
      StagedArtifact.resolve_pointer!(ctx.pointer, ctx.opts)
    end
  end

  test "matching content digest alone does not make invalid JSON consumable", ctx do
    invalid = String.duplicate("!", ctx.ref["size_bytes"])
    File.write!(ctx.path, invalid)
    digest = :crypto.hash(:sha256, invalid) |> Base.encode16(case: :lower)
    ref = Map.put(ctx.ref, "sha256", digest)

    assert_raise IntegrityError, ~r/not valid JSON/, fn ->
      StagedArtifact.resolve!(ref, ctx.opts)
    end
  end

  test "submission references cannot escape the staging root", ctx do
    ref = Map.put(ctx.ref, "relative_path", "../neighbor/output.json")

    assert_raise ArgumentError, ~r/escapes shared storage/, fn ->
      StagedArtifact.resolve!(ref, ctx.opts)
    end

    assert {:error, :shared_storage_unavailable} =
             StagedArtifact.stage_from_manifest("payload", nil)
  end
end
