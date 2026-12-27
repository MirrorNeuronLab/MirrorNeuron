defmodule MirrorNeuron.Scheduler.ScheduleDispatchTest do
  use MirrorNeuron.RuntimeCase, async: false

  import MirrorNeuron.RedisStoreCase, only: [suspend_background_schedule_sweeps: 0]

  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Runtime.{ScheduleDispatcher, ScheduleOccurrence, StableJob}

  # The tests are the only dispatcher.
  setup %{id: id, root: root} do
    suspend_background_schedule_sweeps()
    MirrorNeuron.RuntimeFixtures.Helpers.override_env("MN_HOME", Path.join(root, "mn-home"))
    input = MirrorNeuron.RedisStoreCase.create_bundle(root, "dispatch-fixture")
    assert {:ok, %{"job_id" => ^id}} = StableJob.create(input, job_id: id)
    :ok
  end

  test "a repeated event starts one run", %{id: id} do
    schedule = event_schedule(id, %{"filters" => %{"source" => "camera", "zone.id" => 4}})
    opts = [event_id: "event-1", source: "camera"]

    assert {:ok, %{dispatched: 0, checked: 0}} =
             ScheduleDispatcher.emit_event("motion", %{"zone" => %{"id" => 5}}, opts)

    payload = %{"zone" => %{"id" => 4}}
    assert {:ok, %{dispatched: 1}} = ScheduleDispatcher.emit_event("motion", payload, opts)
    assert [run] = runs(id)

    # The same event arrives again after its run ended.
    finish(run)
    assert {:ok, _} = ScheduleDispatcher.emit_event("motion", payload, opts)
    assert runs(id) == [run]

    assert %{"counters" => %{"dispatched" => 1}, "dispatches" => [%{"run_id" => ^run}]} =
             saved(schedule)
  end

  test "an active run blocks the next occurrence until it ends", %{id: id} do
    schedule = event_schedule(id)
    assert {:ok, %{dispatched: 1}} = emit("event-1")
    [first] = runs(id)
    hold_open(first)

    assert {:ok, %{dispatched: 0, blocked: 1}} = emit("event-2")
    assert %{"last_blocked_reason" => "overlap"} = saved(schedule)
    assert runs(id) == [first]

    finish(first)
    assert {:ok, %{dispatched: 1}} = emit("event-3")
    assert length(runs(id)) == 2
  end

  test "another dispatcher's lease skips the occurrence", %{id: id} do
    schedule = event_schedule(id)

    token =
      ScheduleOccurrence.token(schedule, %{
        "reason" => "event",
        "event" => %{"event_id" => "event-1"}
      })

    name = "schedule:#{schedule["schedule_id"]}:#{token}"
    {:ok, lease} = RedisStore.acquire_fenced_lease(name, "another-node", 30_000)

    assert {:ok, %{dispatched: 0, skipped: 1, failed: 0}} = emit("event-1")
    assert runs(id) == []

    :ok = RedisStore.release_fenced_lease(name, "another-node", lease["epoch"])
    assert {:ok, %{dispatched: 1}} = emit("event-1")
  end

  test "a schedule of another node is left to its owner", %{id: id} do
    schedule = event_schedule(id)
    change(schedule, %{"owner_node" => "elsewhere@10.0.0.9"})
    assert {:ok, %{dispatched: 0, skipped: 1}} = emit("event-1")
    assert runs(id) == []
  end

  test "a start that failed after its reservation is held for review", %{id: id} do
    schedule = event_schedule(id)
    change(schedule, %{"authority_epoch" => "revoked"})
    assert {:ok, %{dispatched: 0, failed: 1}} = emit("event-1")

    assert %{"dispatches" => [%{"status" => "failed", "reason" => reason}]} = saved(schedule)
    assert reason =~ "authorization changed"

    # The reservation outlives the failure, so a retry can't start a second run.
    change(schedule, %{"authority_epoch" => schedule["authority_epoch"]})
    assert {:ok, %{dispatched: 0, failed: 1}} = emit("event-1")
    assert runs(id) == []
    assert %{"counters" => %{"failed" => 2}} = saved(schedule)

    # Later occurrences aren't affected.
    assert {:ok, %{dispatched: 1}} = emit("event-2")
  end

  test "a schedule without a stable job starts from its own manifest", %{id: id} do
    schedule = event_schedule(id)
    change(schedule, %{"job_id" => nil, "bundle_ref" => nil})
    assert {:ok, %{dispatched: 1, failed: 0}} = emit("event-1")
    assert %{"dispatches" => [%{"run_id" => run}]} = saved(schedule)

    assert {:ok, %{"manifest" => %{"metadata" => %{"schedule_dispatch" => metadata}}}} =
             RedisStore.fetch_job(run)

    assert metadata["schedule_id"] == schedule["schedule_id"]
    assert metadata["event"]["event_id"] == "event-1"
    MirrorNeuron.Runtime.terminate_local_job(run)
  end

  test "a missed periodic occurrence is counted and moved on", %{id: id} do
    {:ok, schedule} =
      MirrorNeuron.create_job_schedule(id, %{"kind" => "periodic", "cron" => "*/5 * * * *"})

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    change(schedule, %{"next_run_at" => DateTime.to_iso8601(DateTime.add(now, -3600))})

    assert {:ok, %{missed: 1, dispatched: 0}} = ScheduleDispatcher.process_due_schedules(now)
    assert runs(id) == []
    current = saved(schedule)
    assert current["counters"]["missed"] == 1
    {:ok, next, _} = DateTime.from_iso8601(current["next_run_at"])
    assert DateTime.compare(next, now) == :gt
  end

  test "schedules are listed by kind and state", %{id: id} do
    event = event_schedule(id)
    {:ok, delayed} = MirrorNeuron.create_job_schedule(id, delayed())
    {:ok, _} = MirrorNeuron.pause_schedule(delayed["schedule_id"], reason: "maintenance")

    assert listed(kind: "event") == [event["schedule_id"]]
    assert listed(enabled: false) == [delayed["schedule_id"]]
    assert listed(status: "paused") == [delayed["schedule_id"]]
    assert length(listed(kind: "", ignored: true)) == 2
    assert %{"last_status_reason" => "maintenance"} = saved(delayed)

    assert {:ok, %{"enabled" => true, "status" => "active"}} =
             MirrorNeuron.resume_schedule(delayed["schedule_id"])

    assert :ok = MirrorNeuron.delete_schedule(event["schedule_id"])
    assert {:error, _} = MirrorNeuron.get_schedule(event["schedule_id"])
  end

  defp event_schedule(id, trigger \\ %{}) do
    {:ok, schedule} =
      MirrorNeuron.create_job_schedule(id, %{
        "kind" => "event",
        "trigger" => Map.put(trigger, "event_type", "motion")
      })

    schedule
  end

  defp delayed do
    at = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()
    %{"kind" => "delayed", "run_at" => at}
  end

  defp emit(event_id), do: ScheduleDispatcher.emit_event("motion", %{}, event_id: event_id)

  defp saved(schedule) do
    {:ok, current} = MirrorNeuron.get_schedule(schedule["schedule_id"])
    current
  end

  defp change(schedule, attrs) do
    {:ok, _} =
      RedisStore.persist_schedule(schedule["schedule_id"], Map.merge(saved(schedule), attrs))
  end

  defp listed(opts) do
    {:ok, schedules} = MirrorNeuron.list_schedules(opts)
    Enum.map(schedules, & &1["schedule_id"])
  end

  defp runs(id) do
    {:ok, runs} = MirrorNeuron.list_runs(id)
    Enum.map(runs, & &1["run_id"])
  end

  defp finish(run), do: set_status(run, "completed")
  defp hold_open(run), do: set_status(run, "running")

  defp set_status(run, status) do
    MirrorNeuron.Runtime.terminate_local_job(run)
    {:ok, job} = RedisStore.fetch_job(run)

    {:ok, _} =
      if status == "completed",
        do: RedisStore.persist_terminal_job(run, Map.put(job, "status", status)),
        else: RedisStore.persist_job(run, Map.put(job, "status", status))
  end
end
