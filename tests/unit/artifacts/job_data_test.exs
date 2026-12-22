defmodule MirrorNeuron.JobDataTest do
  use ExUnit.Case, async: false

  alias MirrorNeuron.JobData

  setup do
    base = Path.join(System.tmp_dir!(), "mn-job-data-#{System.unique_integer([:positive])}")
    root = Path.join(base, "root")
    File.mkdir_p!(base)
    previous = System.get_env("MN_JOB_DATA_ROOT")
    System.put_env("MN_JOB_DATA_ROOT", root)

    on_exit(fn ->
      File.rm_rf(base)

      if previous do
        System.put_env("MN_JOB_DATA_ROOT", previous)
      else
        System.delete_env("MN_JOB_DATA_ROOT")
      end
    end)

    {:ok, root: root}
  end

  test "derives direct-child paths and rejects traversal", %{root: root} do
    assert {:ok, path} = JobData.path("job_alpha-1")
    assert path == Path.join(root, "job_alpha-1")
    assert {:error, :invalid_job_id} = JobData.path("../outside")
    assert {:error, :invalid_job_id} = JobData.path("nested/job")
  end

  test "seeds only once and reset creates a clean generation directory" do
    seed = Path.join(System.tmp_dir!(), "mn-job-seed-#{System.unique_integer([:positive])}")
    File.mkdir_p!(seed)
    File.write!(Path.join(seed, "knowledge.txt"), "v1")

    on_exit(fn -> File.rm_rf(seed) end)

    assert {:ok, path} = JobData.initialize("job_seed", %{"knowledge" => seed})
    copied = Path.join([path, "knowledge", "knowledge.txt"])
    assert File.read!(copied) == "v1"

    File.write!(copied, "user edit")
    assert {:ok, ^path} = JobData.initialize("job_seed", %{"knowledge" => seed})
    assert File.read!(copied) == "user edit"

    assert {:ok, ^path} = JobData.reset("job_seed")
    refute File.exists?(copied)
  end

  test "job and seeded resource roots inherit the bind mount owner", %{root: root} do
    seed = Path.join(System.tmp_dir!(), "mn-job-owner-seed-#{System.unique_integer([:positive])}")
    File.mkdir_p!(seed)
    File.write!(Path.join(seed, "knowledge.txt"), "seed")

    on_exit(fn -> File.rm_rf(seed) end)

    assert {:ok, path} = JobData.initialize("job_owner", %{"knowledge" => seed})
    assert {:ok, owner} = File.stat(Path.dirname(root))
    assert {:ok, job} = File.stat(path)
    assert {:ok, resource} = File.stat(Path.join(path, "knowledge"))

    assert {job.uid, job.gid} == {owner.uid, owner.gid}
    assert {resource.uid, resource.gid} == {owner.uid, owner.gid}
  end

  test "refuses a symlink job directory", %{root: root} do
    outside = Path.join(System.tmp_dir!(), "mn-job-outside-#{System.unique_integer([:positive])}")
    File.mkdir_p!(outside)
    File.mkdir_p!(root)
    File.ln_s!(outside, Path.join(root, "job_link"))

    on_exit(fn -> File.rm_rf(outside) end)

    assert {:error, :job_data_symlink_not_allowed} = JobData.initialize("job_link")
    assert {:error, :job_data_symlink_not_allowed} = JobData.delete("job_link")
  end

  test "refuses a symlink job-data root", %{root: root} do
    outside =
      Path.join(System.tmp_dir!(), "mn-job-root-outside-#{System.unique_integer([:positive])}")

    File.mkdir_p!(outside)
    File.ln_s!(outside, root)

    on_exit(fn -> File.rm_rf(outside) end)

    assert {:error, :job_data_symlink_not_allowed} = JobData.initialize("job_root_link")
    assert {:error, :job_data_symlink_not_allowed} = JobData.reset("job_root_link")
    assert {:error, :job_data_symlink_not_allowed} = JobData.delete("job_root_link")
  end

  test "refuses symlink escapes introduced inside existing job data" do
    assert {:ok, path} = JobData.initialize("job_inner_link")

    outside =
      Path.join(System.tmp_dir!(), "mn-job-inner-outside-#{System.unique_integer([:positive])}")

    File.mkdir_p!(outside)
    File.ln_s!(outside, Path.join(path, "escaped"))

    on_exit(fn -> File.rm_rf(outside) end)

    assert {:error, :job_data_symlink_not_allowed} = JobData.initialize("job_inner_link")
  end

  test "supports nested declared resource paths and rejects symlink seeds" do
    seed = Path.join(System.tmp_dir!(), "mn-job-seed-#{System.unique_integer([:positive])}")

    outside =
      Path.join(System.tmp_dir!(), "mn-job-seed-outside-#{System.unique_integer([:positive])}")

    File.mkdir_p!(seed)
    File.mkdir_p!(outside)
    File.write!(Path.join(seed, "rag.db"), "seed")

    on_exit(fn ->
      File.rm_rf(seed)
      File.rm_rf(outside)
    end)

    assert {:ok, path} = JobData.initialize("job_nested", %{"databases/rag" => seed})
    assert File.read!(Path.join([path, "databases", "rag", "rag.db"])) == "seed"

    linked =
      Path.join(System.tmp_dir!(), "mn-job-linked-seed-#{System.unique_integer([:positive])}")

    File.ln_s!(outside, linked)
    on_exit(fn -> File.rm_rf(linked) end)

    assert {:error, :seed_symlink_not_allowed} =
             JobData.initialize("job_linked_seed", %{"knowledge" => linked})
  end

  test "restores atomically and never overwrites another restore or user data" do
    assert {:ok, destination} =
             JobData.with_restore_staging(fn staging ->
               File.write!(Path.join(staging, "input.txt"), "verified")
               JobData.install_restore("restored-job", staging, "transfer-one")
             end)

    assert File.read!(Path.join(destination, "input.txt")) == "verified"
    File.write!(Path.join(destination, "input.txt"), "new user work")

    assert {:ok, ^destination} =
             JobData.with_restore_staging(fn staging ->
               File.write!(Path.join(staging, "input.txt"), "late retry")
               JobData.install_restore("restored-job", staging, "transfer-one")
             end)

    assert {:error, :job_data_already_exists} =
             JobData.with_restore_staging(fn staging ->
               JobData.install_restore("restored-job", staging, "another-transfer")
             end)

    assert File.read!(Path.join(destination, "input.txt")) == "new user work"
  end

  test "failed restore cleans only staging and refuses symlinks", %{root: root} do
    assert {:ok, destination} = JobData.initialize("existing-job")
    File.write!(Path.join(destination, "user.txt"), "keep")

    assert {:error, :job_data_symlink_not_allowed} =
             JobData.with_restore_staging(fn staging ->
               File.ln_s!(destination, Path.join(staging, "escape"))
               JobData.install_restore("new-job", staging, "transfer")
             end)

    assert File.read!(Path.join(destination, "user.txt")) == "keep"
    refute File.exists?(Path.join(root, "new-job"))
    assert Path.wildcard(Path.join(root, ".restore-*"), match_dot: true) == []

    assert_raise RuntimeError, fn ->
      JobData.with_restore_staging(fn _ -> raise "interrupted" end)
    end

    assert Path.wildcard(Path.join(root, ".restore-*"), match_dot: true) == []
  end

  test "return restores preserve the retired copy and reject a stale identity", %{root: root} do
    {:ok, destination} = JobData.initialize("return-job")
    File.write!(Path.join(destination, "input.txt"), "old recovery copy")
    expected = {:error, :enoent}

    assert {:ok, ^destination} =
             JobData.with_restore_staging(fn staging ->
               File.write!(Path.join(staging, "input.txt"), "new authoritative data")

               JobData.install_restore("return-job", staging, "new-transfer",
                 replace_identity: expected
               )
             end)

    assert File.read!(Path.join(destination, "input.txt")) == "new authoritative data"
    [retired] = Path.wildcard(Path.join(root, ".retired-*"), match_dot: true)
    assert File.read!(Path.join(retired, "input.txt")) == "old recovery copy"

    assert {:error, :job_data_already_exists} =
             JobData.with_restore_staging(fn staging ->
               File.write!(Path.join(staging, "input.txt"), "delayed stale import")

               JobData.install_restore("return-job", staging, "stale-transfer",
                 replace_identity: expected
               )
             end)

    assert File.read!(Path.join(destination, "input.txt")) == "new authoritative data"
  end

  test "a job's database can write its temporary files while a Run starts" do
    assert {:ok, path} = JobData.initialize("job-live")
    journal = Path.join(path, "work.sqlite3-journal")

    writer =
      Task.async(fn ->
        Stream.repeatedly(fn ->
          File.write!(journal, "page")
          File.rm!(journal)
        end)
        |> Stream.run()
      end)

    try do
      for _ <- 1..2_000, do: assert({:ok, ^path} = JobData.initialize("job-live"))
    after
      Task.shutdown(writer, :brutal_kill)
    end
  end
end
