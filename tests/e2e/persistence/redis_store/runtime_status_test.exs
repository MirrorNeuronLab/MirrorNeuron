defmodule MirrorNeuron.Persistence.RedisStore.RuntimeStatusTest do
  use MirrorNeuron.RedisStoreCase, async: false

  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Persistence.RedisStore.RuntimeStatus

  test "node status consumers acknowledge independently and receive pending changes first" do
    publisher = "runtime@producer"
    first = "runtime@consumer-1"
    second = "runtime@consumer-2"
    jobs = %{"revision" => "jobs-1", "status" => %{"count" => 1}}
    schedules = %{"revision" => "schedules-1", "status" => %{"count" => 2}}

    assert {:ok, %{"runtime_status" => %{"jobs" => ^jobs}}} =
             RuntimeStatus.persist_node_runtime_status(publisher, "jobs", jobs)

    assert {:ok, %{"runtime_status" => %{"jobs" => ^jobs, "schedules" => ^schedules}}} =
             RuntimeStatus.persist_node_runtime_status(publisher, "schedules", schedules)

    assert {:ok, [job_event]} = RuntimeStatus.read_node_runtime_status_events(first, 1)

    assert %{"node" => ^publisher, "domain" => "jobs", "revision" => "jobs-1", "id" => job_id} =
             job_event

    assert {:ok, [^job_event, schedule_event]} =
             RuntimeStatus.read_node_runtime_status_events(first, 2)

    assert %{"domain" => "schedules", "revision" => "schedules-1"} = schedule_event

    assert {:ok, 1} = RuntimeStatus.ack_node_runtime_status_events(first, ["", job_id, job_id])
    assert {:ok, 0} = RuntimeStatus.ack_node_runtime_status_events(first, [job_id])
    assert {:ok, [^schedule_event]} = RuntimeStatus.read_node_runtime_status_events(first, 2)

    assert {:ok, [^job_event, ^schedule_event]} =
             RuntimeStatus.read_node_runtime_status_events(second, 2)

    assert {:ok, 0} = RuntimeStatus.ack_node_runtime_status_events(second, [])
  end

  test "cluster updates and deletes have a replayable entity identity and revision" do
    consumer = "runtime@consumer"

    first =
      RuntimeStatus.cluster_runtime_status_event_command("schedules", "sched-1", "upsert", "1")

    second =
      RuntimeStatus.cluster_runtime_status_event_command("schedules", "sched-1", "delete", "2")

    assert {:ok, [first_id, second_id]} =
             Redix.pipeline(MirrorNeuron.Redis.Connection, [first, second])

    assert {:ok, [upsert, delete]} =
             RuntimeStatus.read_node_cluster_runtime_status_events(consumer, 2)

    assert %{"id" => ^first_id, "entity_id" => "sched-1", "action" => "upsert", "revision" => "1"} =
             upsert

    assert %{
             "id" => ^second_id,
             "entity_id" => "sched-1",
             "action" => "delete",
             "revision" => "2"
           } = delete

    assert {:ok, 1} = RuntimeStatus.ack_node_cluster_runtime_status_events(consumer, [first_id])
    assert {:ok, [^delete]} = RuntimeStatus.read_node_cluster_runtime_status_events(consumer, 2)
  end

  test "snapshot revisions are stable for equal content and change when state changes" do
    for id <- ["job-b", "job-a"] do
      assert {:ok, _} = RedisStore.persist_job(id, %{"job_id" => id, "status" => "running"})
    end

    ids = ["job-a", "job-b"]

    assert {:ok, snapshots} =
             RuntimeStatus.runtime_status_snapshots([:jobs, "jobs", :schedules, :deployments])

    assert %{
             "jobs" => %{
               "revision" => revision,
               "status" => %{"count" => 2, "records" => records}
             }
           } = snapshots

    assert Enum.map(records, & &1["job_id"]) == ids
    assert %{"status" => %{"count" => 0}} = snapshots["schedules"]
    assert %{"status" => %{"count" => 0}} = snapshots["deployments"]

    assert {:ok, %{"jobs" => %{"revision" => ^revision}}} =
             RuntimeStatus.runtime_status_snapshots([:jobs])

    assert {:ok, _} =
             RedisStore.persist_job("job-a", %{"job_id" => "job-a", "status" => "paused"})

    assert {:ok, %{"jobs" => %{"revision" => changed}}} =
             RuntimeStatus.runtime_status_snapshots([:jobs])

    refute changed == revision

    assert {:error, {:unsupported_runtime_status_domain, "invalid"}} =
             RuntimeStatus.runtime_status_snapshots([:jobs, :invalid])
  end
end
