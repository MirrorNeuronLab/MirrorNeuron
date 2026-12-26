defmodule MirrorNeuron.Backup.JobBackupUnitTest do
  use ExUnit.Case, async: false

  alias MirrorNeuron.JobBackup

  setup do
    tmp_root =
      Path.join(
        System.tmp_dir!(),
        "mn_job_backup_unit_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_root)
    previous_env_temp = System.get_env("MN_TEMP_DIR")
    previous_app_temp = Application.get_env(:mirror_neuron, :temp_dir)

    System.put_env("MN_TEMP_DIR", tmp_root)
    Application.put_env(:mirror_neuron, :temp_dir, tmp_root)

    on_exit(fn ->
      if is_nil(previous_env_temp) do
        System.delete_env("MN_TEMP_DIR")
      else
        System.put_env("MN_TEMP_DIR", previous_env_temp)
      end

      if is_nil(previous_app_temp) do
        Application.delete_env(:mirror_neuron, :temp_dir)
      else
        Application.put_env(:mirror_neuron, :temp_dir, previous_app_temp)
      end

      File.rm_rf!(tmp_root)
    end)

    %{tmp_root: tmp_root}
  end

  defp valid_backup_envelope(overrides \\ %{}) do
    base = %{
      "schema_version" => JobBackup.schema_version(),
      "created_at" => "2026-12-25T00:00:00Z",
      "source" => %{
        "job_id" => "job-source-123",
        "blueprint_id" => "bp-demo",
        "run_id" => "run-source-1"
      },
      "runtime" => %{
        "job" => %{
          "job_id" => "job-source-123",
          "graph_id" => "bp-demo",
          "status" => "paused"
        },
        "events" => []
      }
    }

    Map.merge(base, overrides)
  end

  test "export_job rejects missing, empty, or non-binary job identifiers" do
    assert {:error, "job_id is required"} = JobBackup.export_job("")
    assert {:error, "job_id is required"} = JobBackup.export_job(nil)
    assert {:error, "job_id is required"} = JobBackup.export_job(123)
  end

  test "restore_job validates payload types, schema_version, runtime sections, and required ids" do
    assert {:error, "invalid backup payload"} = JobBackup.restore_job(nil, %{})
    assert {:error, "invalid backup payload"} = JobBackup.restore_job(%{}, nil)

    assert {:error, "backup is missing schema_version"} =
             JobBackup.restore_job(%{}, %{})

    assert {:error, msg} =
             JobBackup.restore_job(%{"schema_version" => "mn.backup.v1"}, %{})

    assert msg =~ "unsupported backup schema"

    assert {:error, "backup is missing runtime state"} =
             JobBackup.restore_job(%{"schema_version" => JobBackup.schema_version()}, %{})

    assert {:error, "backup is missing runtime/job.json"} =
             JobBackup.restore_job(
               %{
                 "schema_version" => JobBackup.schema_version(),
                 "runtime" => %{}
               },
               %{}
             )

    no_job_id =
      valid_backup_envelope(%{
        "source" => %{"blueprint_id" => "bp-demo"},
        "runtime" => %{"job" => %{"job_id" => "   "}}
      })

    assert {:error, "backup is missing source job_id"} =
             JobBackup.restore_job(no_job_id, %{})

    no_blueprint_blank =
      valid_backup_envelope(%{
        "source" => %{"job_id" => "job-1", "blueprint_id" => "   "},
        "runtime" => %{"job" => %{"job_id" => "job-1", "graph_id" => ""}}
      })

    assert {:error, "restore requires a target blueprint_id"} =
             JobBackup.restore_job(no_blueprint_blank, %{})
  end

  test "restore_job rejects nil (omitted) job_id and blueprint_id instead of coercing nil atom to \"nil\"" do
    omitted_job_id = %{
      "schema_version" => JobBackup.schema_version(),
      "source" => %{"blueprint_id" => "bp-demo"},
      "runtime" => %{"job" => %{}}
    }

    assert {:error, "backup is missing source job_id"} =
             JobBackup.restore_job(omitted_job_id, %{})

    omitted_blueprint_id = %{
      "schema_version" => JobBackup.schema_version(),
      "source" => %{"job_id" => "job-1"},
      "runtime" => %{"job" => %{"job_id" => "job-1"}}
    }

    assert {:error, "restore requires a target blueprint_id"} =
             JobBackup.restore_job(omitted_blueprint_id, %{})
  end

  test "restore_job rejects malformed events before it writes a bundle", %{tmp_root: tmp_root} do
    backup =
      valid_backup_envelope(%{
        "runtime" => %{"job" => %{"job_id" => "job-source-123"}, "events" => %{}}
      })

    assert {:error, "runtime/events.jsonl must contain events"} =
             JobBackup.restore_job(backup, %{"manifest.json" => "{}"})

    refute File.exists?(Path.join(tmp_root, "restored_bundles"))
  end

  test "restore_job rejects unsafe bundle file paths, missing manifest.json, and corrupt JSON" do
    backup = valid_backup_envelope()

    for {bad_path, expected_pattern} <- [
          {"", ~r/must not be empty/},
          {".", ~r/must not be empty/},
          {"/etc/passwd", ~r/must be relative/},
          {"../escape.txt", ~r/must stay inside the bundle/},
          {"payloads/../../escape.txt", ~r/must stay inside the bundle/},
          {"payloads\\win.txt", ~r/must use forward slashes/},
          {123, ~r/must be a string/}
        ] do
      assert {:error, reason} =
               JobBackup.restore_job(backup, %{bad_path => "malicious"})

      assert reason =~ expected_pattern
    end

    assert {:error, "bundle is missing manifest.json"} =
             JobBackup.restore_job(backup, %{"payloads/readme.txt" => "hello"})

    assert {:error, invalid_json_reason} =
             JobBackup.restore_job(backup, %{"manifest.json" => "{not-json"})

    assert invalid_json_reason =~ "bundle manifest.json is invalid JSON"
  end

  test "failed restore_job cleans up partially written restored_bundles directory", %{
    tmp_root: tmp_root
  } do
    backup = valid_backup_envelope()

    assert {:error, reason} =
             JobBackup.restore_job(backup, %{
               "manifest.json" => "{corrupt-json",
               "payloads/partial.txt" => "partial-bytes"
             })

    assert reason =~ "invalid JSON"

    restored_root = Path.join(tmp_root, "restored_bundles")

    leftover_entries =
      if File.dir?(restored_root) do
        File.ls!(restored_root)
      else
        []
      end

    assert leftover_entries == [],
           "expected failed JobBackup.restore_job/3 to clean up staging directories under #{restored_root}, found: #{inspect(leftover_entries)}"
  end
end
