defmodule MirrorNeuron.Runtime.SchedulePolicyTest do
  use ExUnit.Case, async: true

  @moduletag :blueprint_runtime

  alias MirrorNeuron.Runtime.SchedulePolicy

  test "normalizes periodic schedules and computes next run" do
    now = ~U[2026-05-24 10:00:00Z]

    assert {:ok, schedule} =
             SchedulePolicy.normalize(%{"cron" => "5 10 * * *"}, nil, now: now)

    assert schedule["kind"] == "periodic"
    assert schedule["prohibit_overlap"] == true
    assert schedule["missed_policy"] == "skip"
    assert schedule["next_run_at"] == "2026-05-24T10:05:00Z"
    refute Map.has_key?(schedule, "retry_interval_ms")
  end

  test "normalizes delayed schedules from delay_ms" do
    now = ~U[2026-05-24 10:00:00Z]

    assert {:ok, schedule} =
             SchedulePolicy.normalize(%{"kind" => "delayed", "delay_ms" => 60_000}, nil, now: now)

    assert schedule["run_at"] == "2026-05-24T10:01:00.000Z"
    assert schedule["next_run_at"] == "2026-05-24T10:01:00.000Z"
    refute Map.has_key?(schedule, "retry_interval_ms")
  end

  test "normalizes resource wait schedules as active one-shot queue items" do
    now = ~U[2026-05-24 10:00:00Z]

    assert {:ok, schedule} =
             SchedulePolicy.normalize(
               %{"kind" => "resource_wait", "retry_interval_ms" => 5_000},
               nil,
               now: now
             )

    assert schedule["kind"] == "resource_wait"
    assert schedule["retry_interval_ms"] == 5_000
    assert schedule["next_run_at"] == "2026-05-24T10:00:00Z"
    assert [%{"reason" => "resource_wait"}] = SchedulePolicy.due_instances(schedule, now)
  end

  test "matches generic event triggers with payload filters" do
    assert {:ok, schedule} =
             SchedulePolicy.normalize(%{
               "kind" => "event",
               "trigger" => %{
                 "event_type" => "file_uploaded",
                 "filters" => %{"path" => %{"prefix" => "datasets/"}}
               }
             })

    assert SchedulePolicy.event_matches?(schedule, %{
             "event_type" => "file_uploaded",
             "payload" => %{"path" => "datasets/input.jsonl"}
           })

    refute SchedulePolicy.event_matches?(schedule, %{
             "event_type" => "file_uploaded",
             "payload" => %{"path" => "tmp/input.jsonl"}
           })
  end

  test "skip missed policy marks late cron windows missed" do
    schedule = %{
      "kind" => "periodic",
      "enabled" => true,
      "status" => "active",
      "next_run_at" => "2026-05-24T10:00:00Z",
      "missed_policy" => "skip",
      "missed_grace_ms" => 1_000
    }

    assert SchedulePolicy.missed?(schedule, ~U[2026-05-24 10:00:02Z])
  end

  test "catchup_all replays consecutive cron occurrences up to the configured limit" do
    assert {:ok, schedule} =
             SchedulePolicy.normalize(
               %{
                 crons: [" * * * * * ", ""],
                 missed_policy: "catchup_all",
                 catchup_limit: "3"
               },
               nil,
               now: ~U[2026-05-24 10:00:00Z]
             )

    assert [%{"scheduled_for" => "2026-05-24T10:01:00Z", "reason" => "periodic"}] =
             SchedulePolicy.due_instances(schedule, ~U[2026-05-24 10:01:30Z])

    assert Enum.map(
             SchedulePolicy.due_instances(schedule, ~U[2026-05-24 10:10:00Z]),
             & &1["scheduled_for"]
           ) == [
             "2026-05-24T10:01:00Z",
             "2026-05-24T10:02:00Z",
             "2026-05-24T10:03:00Z"
           ]
  end

  test "event filters can combine a source allowlist and a nested payload match" do
    assert {:ok, schedule} =
             SchedulePolicy.normalize(%{
               event_type: "file_uploaded",
               filters: %{
                 "source" => ["replica-a", "replica-b"],
                 "object.name" => %{"contains" => ".jsonl"},
                 "object.etag" => nil
               }
             })

    event = %{
      event_type: "file_uploaded",
      source: "replica-b",
      payload: %{object: %{name: "worker-1.jsonl"}}
    }

    assert SchedulePolicy.event_matches?(schedule, event)
    refute SchedulePolicy.event_matches?(schedule, %{event | source: "external"})
    refute SchedulePolicy.event_matches?(schedule, %{event | event_type: "file_deleted"})
    refute SchedulePolicy.event_matches?(%{schedule | "status" => "paused"}, event)
  end

  test "normalization reports missing event or timestamp fields and malformed cron expressions" do
    assert {:error, ["event schedules require trigger.event_type"]} =
             SchedulePolicy.normalize(%{trigger: %{filters: %{}}})

    assert {:error, ["delayed schedules require a valid run_at or delay_ms"]} =
             SchedulePolicy.normalize(%{run_at: "next week"})

    assert {:error, ["invalid cron expression \"invalid\""]} =
             SchedulePolicy.normalize(%{cron: "invalid"})

    assert {:error, ["schedule must be an object"]} = SchedulePolicy.normalize([])
  end

  test "service schedules use lifecycle windows that pause instead of cancel" do
    now = ~U[2026-05-24 10:00:00Z]
    manifest = %{"type" => "service", "job_name" => "continuous worker"}

    assert {:ok, schedule} =
             SchedulePolicy.normalize(
               %{
                 "cron" => "5 10 * * *",
                 "window" => %{"duration_ms" => 60_000, "end_action" => "cancel"}
               },
               manifest,
               now: now
             )

    assert schedule["target_type"] == "service"
    assert schedule["window"]["end_action"] == "pause"
  end

  test "batch schedule windows retain cancel semantics" do
    assert {:ok, schedule} =
             SchedulePolicy.normalize(
               %{
                 "kind" => "delayed",
                 "delay_ms" => 1_000,
                 "window" => %{"duration_ms" => 60_000, "end_action" => "cancel"}
               },
               %{"type" => "batch"},
               now: ~U[2026-05-24 10:00:00Z]
             )

    refute Map.has_key?(schedule, "target_type")
    assert schedule["window"]["end_action"] == "cancel"
  end
end
