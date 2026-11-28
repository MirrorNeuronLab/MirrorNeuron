defmodule MirrorNeuron.Monitor.MetricsTest do
  use MirrorNeuron.RedisStoreCase, async: false

  alias MirrorNeuron.Persistence.RedisStore

  test "detailed metrics aggregate queue pressure and only recent events", %{namespace: namespace} do
    for {job, status} <- [{"running", "running"}, {"finished", "completed"}] do
      assert {:ok, _} = RedisStore.persist_job(job, %{"job_id" => job, "status" => status})
    end

    pressure = %{"queue_depth" => 4, "backpressure" => true}

    assert {:ok, _} =
             RedisStore.persist_agent("running", "source", %{
               "processed_messages" => 7,
               "mailbox_depth" => 20,
               "metadata" => %{"backpressure" => pressure}
             })

    assert {:ok, _} =
             RedisStore.persist_agent("running", "sink", %{
               "processed_messages" => 3,
               "mailbox_depth" => 2
             })

    for kind <- [
          "dead_letter",
          "backpressure_state",
          "backpressure_signal",
          "external_input_rejected",
          "sandbox_job_completed",
          "executor_lease_acquired",
          "redis_error"
        ] do
      assert {:ok, _} = RedisStore.append_event("running", %{"type" => kind})
    end

    assert {:ok, %{"metrics" => metrics}} =
             MirrorNeuron.cluster_overview(metrics: true, include_terminal: true)

    assert metrics["jobs"] == %{"total" => 2, "by_status" => %{"running" => 1, "completed" => 1}}

    assert metrics["agents"] == %{
             "total" => 2,
             "queue_depth_total" => 6,
             "queue_depth_max" => 4,
             "processed_messages_total" => 10,
             "pressured" => [pressure]
           }

    assert %{
             "recent_window" => 7,
             "dead_letters" => 1,
             "retry_later" => 1,
             "backpressure_signals" => 2,
             "sandbox_completed" => 1,
             "lease_wait_events" => 1,
             "redis_errors" => 1
           } = metrics["events"]

    assert %{"redis_namespace" => ^namespace} = metrics["runtime"]

    assert {:ok, %{"runtime" => %{"source" => "summary"}, "jobs" => %{"total" => 2}}} =
             MirrorNeuron.metrics()
  end
end
