defmodule MirrorNeuron.Bundle.ArchiveRestoreTest do
  @moduledoc """
  Restoring a bundle archive from Redis writes only inside its cache entry,
  whatever paths the stored archive names.
  """
  use MirrorNeuron.RedisStoreCase, async: false

  alias MirrorNeuron.Bundle.Archive
  alias MirrorNeuron.Persistence.RedisStore

  setup do
    root = Path.join(System.tmp_dir!(), "mn-archive-#{System.unique_integer([:positive])}")
    cache = Path.join(root, "cache")
    File.mkdir_p!(cache)
    previous = System.get_env("MN_BUNDLE_CACHE_DIR")
    System.put_env("MN_BUNDLE_CACHE_DIR", cache)

    on_exit(fn ->
      if previous,
        do: System.put_env("MN_BUNDLE_CACHE_DIR", previous),
        else: System.delete_env("MN_BUNDLE_CACHE_DIR")

      File.rm_rf(root)
    end)

    {:ok, root: root, cache: cache}
  end

  defp file(path, contents), do: %{"path" => path, "data" => Base.encode64(contents)}

  test "traversal and absolute paths in a stored archive are never written", %{
    root: root,
    cache: cache
  } do
    fingerprint = String.duplicate("ab", 32)
    absolute = Path.join(root, "absolute.txt")

    assert {:ok, _} =
             RedisStore.persist_bundle_archive(fingerprint, %{
               "files" => [
                 file("payloads/inside.txt", "kept"),
                 file("../escape.txt", "x"),
                 file("../../escape-two.txt", "x"),
                 file("payloads/../../escape-three.txt", "x"),
                 file(absolute, "x"),
                 file("", "x")
               ]
             })

    # The archive holds no manifest, so loading fails after the restore; what
    # matters here is what the restore wrote.
    assert {:error, _} = Archive.load(fingerprint)

    entry = Path.join(cache, fingerprint)
    assert File.read!(Path.join(entry, "payloads/inside.txt")) == "kept"
    refute File.exists?(Path.join(cache, "escape.txt"))
    refute File.exists?(Path.join(root, "escape-two.txt"))
    refute File.exists?(Path.join(cache, "escape-three.txt"))
    refute File.exists?(absolute)

    written =
      Path.wildcard(Path.join(root, "**/*"), match_dot: true)
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.relative_to(&1, root))

    assert written == ["cache/#{fingerprint}/payloads/inside.txt"]
  end

  test "fingerprints that are not a sha256 hex digest never reach the cache" do
    for fingerprint <- ["../etc", String.duplicate("A", 64), "abc", String.duplicate("a", 65)] do
      assert {:error, :invalid_bundle_fingerprint} = Archive.load(fingerprint)
    end

    assert {:error, :missing_bundle_fingerprint} = Archive.load("")
  end
end
