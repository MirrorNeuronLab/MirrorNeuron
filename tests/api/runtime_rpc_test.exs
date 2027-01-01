defmodule MirrorNeuron.Grpc.RuntimeRPCTest do
  use MirrorNeuron.GrpcRuntimeCase

  alias MirrorNeuron.Artifacts.JobStore
  alias MirrorNeuron.JobData
  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Runtime.EventBus
  alias MirrorNeuron.Runtime.Signals

  alias Mirrorneuron.Job.V1, as: Job
  alias Mirrorneuron.Job.V1.JobService.Stub, as: Jobs
  alias Mirrorneuron.Observability.V1.StreamEventsRequest
  alias Mirrorneuron.Observability.V1.ObservabilityService.Stub, as: Observability
  alias Mirrorneuron.Operations.V1, as: Operation
  alias Mirrorneuron.Operations.V1.OperationsService.Stub, as: Operations

  test "a create key cannot authorize changed job data or bypass authentication", %{
    channel: channel,
    rpc: rpc,
    id: id
  } do
    request = job_creation(id)

    assert %{"job_id" => ^id} =
             original = Jobs.create_job(channel, request, rpc) |> job_response()

    assert {:error, denied} = Jobs.create_job(channel, request, timeout: 5_000)
    assert denied.status == GRPC.Status.unauthenticated()

    for changed <- [
          %{request | job_id: id <> "-other"},
          %{request | resolved_configuration_json: ~s({"workers":2})},
          %{request | payloads: %{"worker.txt" => "changed"}}
        ] do
      assert {:error, conflict} = Jobs.create_job(channel, changed, rpc)
      assert conflict.status == GRPC.Status.already_exists()
    end

    assert Jobs.create_job(channel, request, rpc) |> job_response() == original

    assert %{"items" => [%{"job_id" => ^id, "revision" => revision}]} =
             Jobs.list_jobs(channel, %Job.ListJobsRequest{version: 1, local_only: true}, rpc)
             |> job_response()

    assert revision == original["revision"]
  end

  test "job revisions fence writes across definition and schedule lifecycle", %{
    channel: channel,
    rpc: rpc,
    id: id
  } do
    request = job_creation(id)
    assert {:error, error} = Jobs.create_job(channel, request, timeout: 5_000)
    assert error.status == GRPC.Status.unauthenticated()

    assert %{"job_id" => ^id, "revision" => initial, "run_count" => 0} =
             Jobs.create_job(channel, request, rpc) |> job_response()

    assert %{"job_id" => ^id, "revision" => ^initial} =
             Jobs.create_job(channel, request, rpc) |> job_response()

    update = %Job.UpdateJobRequest{
      job_id: id,
      expected_revision: initial,
      attrs_json: Jason.encode!(%{"job_name" => "Revised name"}),
      version: 1
    }

    assert %{"job_name" => "Revised name", "revision" => revision} =
             Jobs.update_job(channel, update, rpc) |> job_response()

    assert revision == initial + 1
    assert {:error, error} = Jobs.update_job(channel, update, rpc)
    assert error.status == GRPC.Status.failed_precondition()

    scheduled = create_schedule(channel, rpc, id)
    schedule_id = scheduled["schedule_id"]
    schedule_request = %Job.ScheduleRequest{schedule_id: schedule_id, version: 1}

    assert %{"items" => [%{"job_id" => ^id, "schedule_id" => ^schedule_id}]} =
             Jobs.list_schedules(channel, %Job.ScheduleRequest{version: 1}, rpc) |> job_response()

    assert %{"schedule_id" => ^schedule_id, "status" => "paused", "revision" => old_revision} =
             Jobs.get_schedule(channel, schedule_request, rpc) |> job_response()

    schedule_update = %{
      schedule_request
      | attrs_json: ~s({"enabled":true}),
        expected_revision: old_revision
    }

    assert %{"enabled" => true, "revision" => schedule_revision} =
             Jobs.update_schedule(channel, schedule_update, rpc) |> job_response()

    assert schedule_revision == old_revision + 1
    assert {:error, error} = Jobs.delete_schedule(channel, schedule_update, rpc)
    assert error.status == GRPC.Status.failed_precondition()

    assert %{"status" => "cancelled"} =
             Jobs.delete_schedule(
               channel,
               %{schedule_request | expected_revision: schedule_revision},
               rpc
             )
             |> job_response()

    job_request = %Job.JobRequest{job_id: id, version: 1}
    {:ok, data} = JobData.path(id)
    File.write!(Path.join(data, "run-output.txt"), "private test output")

    assert %{"data_generation" => 2} =
             Jobs.reset_job_data(channel, job_request, rpc) |> job_response()

    refute File.exists?(Path.join(data, "run-output.txt"))

    assert %{"status" => "archived", "revision" => archive_revision} =
             Jobs.archive_job(channel, job_request, rpc) |> job_response()

    assert %{"items" => []} =
             Jobs.list_jobs(channel, %Job.ListJobsRequest{version: 1, local_only: true}, rpc)
             |> job_response()

    assert %{"items" => [%{"job_id" => ^id, "status" => "archived"}]} =
             Jobs.list_jobs(
               channel,
               %Job.ListJobsRequest{version: 1, include_archived: true},
               rpc
             )
             |> job_response()

    deletion = %Job.DeleteJobRequest{job_id: id, expected_revision: archive_revision, version: 1}
    assert {:error, error} = Jobs.delete_job(channel, deletion, rpc)
    assert error.status == GRPC.Status.failed_precondition()

    assert %{"status" => "deleted"} =
             Jobs.delete_job(channel, %{deletion | confirmed: true}, rpc) |> job_response()

    assert {:error, error} = Jobs.get_job(channel, job_request, rpc)
    assert error.status == GRPC.Status.not_found()
  end

  test "restore checks the snapshot inventory and preserves data and history without replay", %{
    channel: channel,
    rpc: rpc,
    id: id
  } do
    assert %{"job_id" => ^id} = Jobs.create_job(channel, job_creation(id), rpc) |> job_response()
    schedule = create_schedule(channel, rpc, id)
    run = "run-#{id}"

    assert {:ok, run_record} =
             RedisStore.persist_job(run, %{
               "job_id" => run,
               "run_id" => run,
               "stable_job_id" => id,
               "status" => "running"
             })

    assert {:ok, definition} = MirrorNeuron.get_job(id)
    assert {:ok, _} = RedisStore.persist_job_definition(id, Map.put(definition, "run_ids", [run]))

    request = %Job.JobRequest{job_id: id, version: 1}
    assert {:error, error} = Jobs.export_job_backup(channel, request, rpc)
    assert error.status == GRPC.Status.failed_precondition()

    assert {:ok, _} =
             RedisStore.persist_terminal_job(run, %{run_record | "status" => "completed"})

    assert :ok = EventBus.publish(run, %{type: "job_completed", job_id: run})
    {:ok, data} = JobData.path(id)
    File.write!(Path.join(data, "notes.txt"), "durable notes")
    {:ok, artifacts} = JobStore.ensure_job_dir(run)
    File.write!(Path.join(artifacts, "result.txt"), "historical output")
    on_exit(fn -> File.rm_rf!(artifacts) end)

    assert {:ok, stream} = Jobs.export_job_backup(channel, request, rpc)
    chunks = Enum.map(stream, fn {:ok, chunk} -> chunk end)
    restored_id = "clone-#{id}"

    damaged =
      Enum.map(chunks, fn
        %Job.JobBackupChunk{path: "job-data/notes.txt", eof: false} = chunk ->
          %{chunk | data: "altered notes"}

        chunk ->
          chunk
      end)

    assert {:error, error} = restore(channel, rpc, restored_id, damaged)
    assert error.status == GRPC.Status.invalid_argument()
    assert error.message =~ "checksum mismatch"
    assert {:ok, false} = RedisStore.job_definition_exists?(restored_id)

    assert %{"job_id" => ^restored_id, "restored_from_job_id" => ^id} =
             restore(channel, rpc, restored_id, chunks) |> job_response()

    assert {:ok, []} = MirrorNeuron.list_runs(restored_id)

    assert {:ok, %{"schedule_ids" => [copied_id]}} = MirrorNeuron.get_job(restored_id)
    assert {:ok, copied} = RedisStore.fetch_schedule(copied_id)
    assert copied["job_id"] == restored_id

    assert copied["schedule_id"] != schedule["schedule_id"]
    assert copied["status"] == "paused"
    assert copied["run_at"] == schedule["run_at"]

    {:ok, clone} = JobData.path(restored_id)
    assert File.read!(Path.join(clone, "notes.txt")) == "durable notes"
    evidence = Path.join([clone, ".mn-restore", id])
    history = evidence |> Path.join("history.json") |> File.read!() |> Jason.decode!()

    assert [%{"run" => %{"run_id" => ^run}, "events" => [%{"type" => "job_completed"}]}] =
             history["runs"]

    assert File.read!(Path.join([evidence, "artifacts", run, "result.txt"])) ==
             "historical output"

    File.write!(Path.join(clone, "notes.txt"), "clone only")
    assert File.read!(Path.join(data, "notes.txt")) == "durable notes"
  end

  test "bundle replacement fences stale revisions and preserves the durable job identity", %{
    id: id,
    channel: channel,
    rpc: rpc
  } do
    creation = job_creation(id)

    assert %{"revision" => initial, "bundle_ref" => %{"bundle_fingerprint" => before}} =
             Jobs.create_job(channel, creation, rpc) |> job_response()

    definition = Jason.decode!(creation.manifest_json)

    update = %Job.UpdateJobRequest{
      job_id: id,
      expected_revision: initial,
      version: 1,
      manifest_json: Jason.encode!(Map.put(definition, "job_name", "Replacement")),
      payloads: %{"source.txt" => "fixture replacement"}
    }

    mismatch = %{
      update
      | manifest_json: Jason.encode!(Map.put(definition, "graph_id", "different"))
    }

    assert {:error, error} = Jobs.update_job(channel, mismatch, rpc)
    assert error.status == GRPC.Status.failed_precondition()

    assert %{
             "job_id" => ^id,
             "job_name" => "Replacement",
             "revision" => current,
             "bundle_ref" => %{"bundle_fingerprint" => after_update}
           } =
             Jobs.update_job(channel, update, rpc) |> job_response()

    assert current == initial + 1
    refute before == after_update

    assert {:error, error} = Jobs.update_job(channel, update, rpc)
    assert error.status == GRPC.Status.failed_precondition()

    assert %{
             "graph_id" => "rpc-test",
             "revision" => ^current,
             "bundle_ref" => %{"bundle_fingerprint" => ^after_update}
           } =
             Jobs.get_job(
               channel,
               %Job.JobRequest{job_id: id, include_skill_lock: true, version: 1},
               rpc
             )
             |> job_response()
  end

  test "job list page tokens advance without changing inclusion filters", %{
    id: id,
    channel: channel,
    rpc: rpc
  } do
    ids = for n <- 1..3, do: "#{id}-#{n}"
    for job <- ids, do: Jobs.create_job(channel, job_creation(job), rpc) |> job_response()

    list = %Job.ListJobsRequest{page_size: 2, local_only: true, version: 1}

    assert %{"items" => [one, two], "next_page_token" => cursor} =
             Jobs.list_jobs(channel, list, rpc) |> job_response()

    assert is_binary(cursor) and cursor != ""

    assert %{"items" => [three], "next_page_token" => nil} =
             Jobs.list_jobs(channel, %{list | page_token: cursor}, rpc) |> job_response()

    assert Enum.sort(Enum.map([one, two, three], & &1["job_id"])) == Enum.sort(ids)

    assert {:error, error} = Jobs.list_jobs(channel, %{list | page_token: "bad-token"}, rpc)
    assert error.status == GRPC.Status.invalid_argument()
  end

  test "operation follow and replay publish a completion receipt for the same durable operation",
       %{
         channel: channel,
         rpc: rpc,
         id: id
       } do
    assert {:ok, _} =
             RedisStore.persist_terminal_job(id, %{"job_id" => id, "status" => "completed"})

    request = %Operation.StartOperationRequest{kind: "clear_jobs", version: 1}

    assert {:ok, %{operation_json: body, version: 1}} =
             Operations.start_operation(channel, request, rpc)

    assert %{"operation_id" => op, "target_count" => 1} = Jason.decode!(body)

    follow = %Operation.StreamOperationEventsRequest{operation_id: op, follow: true, version: 1}
    assert {:ok, stream} = Operations.stream_operation_events(channel, follow, rpc)
    events = event_bodies(stream)
    assert [%{"type" => "operation_created"} | _] = events

    assert %{"sequence" => last, "type" => "operation_completed", "status" => "completed"} =
             List.last(events)

    assert Enum.any?(events, &match?(%{"type" => "item_completed", "item_id" => ^id}, &1))

    assert {:ok, stream} =
             Operations.stream_operation_events(
               channel,
               %{follow | follow: false, after_sequence: last - 1},
               rpc
             )

    assert event_bodies(stream) == [List.last(events)]

    assert {:ok, %{operation_json: body}} =
             Operations.get_operation(
               channel,
               %Operation.GetOperationRequest{operation_id: op, version: 1},
               rpc
             )

    assert %{"operation_id" => ^op, "status" => "completed"} = Jason.decode!(body)

    assert {:error, error} =
             Operations.start_operation(channel, %{request | kind: "unknown"}, rpc)

    assert error.status == GRPC.Status.invalid_argument()
  end

  test "event streams replay a bounded tail, heartbeat, and stop at a terminal event", %{
    channel: channel,
    rpc: rpc,
    id: id
  } do
    assert :ok = EventBus.publish(id, %{type: "job_pending"})
    assert :ok = EventBus.publish(id, %{type: "job_started"})

    request = %StreamEventsRequest{
      job_id: id,
      limit: 1,
      follow: true,
      heartbeat_interval_ms: 15,
      version: 1
    }

    assert {:ok, stream} = Observability.stream_events(channel, request, rpc)

    types =
      Enum.map(stream, fn {:ok, %{event_json: body, version: 1}} ->
        %{"type" => type, "job_id" => ^id} = Jason.decode!(body)

        if type == "stream_heartbeat" do
          assert :ok = EventBus.publish(id, %{type: "job_completed"})
        end

        type
      end)

    assert ["job_started", "stream_heartbeat", "job_completed"] = Enum.dedup(types)

    assert {:ok, stream} =
             Observability.stream_events(channel, %{request | follow: false, limit: 2}, rpc)

    assert Enum.map(event_bodies(stream), & &1["type"]) == ["job_started", "job_completed"]
  end

  test "protected error streams replay from the cursor and expose gaps explicitly", %{
    channel: channel,
    rpc: rpc,
    id: id
  } do
    assert {:ok, first} = Signals.error(id, "worker", "fixture-1", :runner_failed)
    assert {:ok, second} = Signals.error(id, "worker", "fixture-2", :runner_failed)
    cursor = first["sequence"]

    request = %StreamEventsRequest{
      job_id: id,
      channel: "errors",
      after_sequence: cursor,
      version: 1
    }

    assert {:ok, stream} = Observability.stream_events(channel, request, rpc)
    assert [^second] = event_bodies(stream)

    assert {:error, error} =
             Observability.stream_events(channel, %{request | after_sequence: -1}, rpc)

    assert error.status == GRPC.Status.invalid_argument()

    assert {:error, error} =
             Observability.stream_events(
               channel,
               %{request | after_sequence: second["sequence"] + 10},
               rpc
             )

    assert error.status == GRPC.Status.out_of_range()
    assert error.message =~ "signal_replay_gap"

    assert {:ok, follow} = Observability.stream_events(channel, %{request | follow: true}, rpc)
    assert [^second] = follow |> Enum.take(1) |> event_bodies()
    assert {:ok, third} = Signals.error(id, "worker", "fixture-3", :runner_failed)

    assert [^third] =
             follow
             |> Stream.reject(fn {:ok, frame} ->
               Jason.decode!(frame.event_json)["type"] == "stream_heartbeat"
             end)
             |> Enum.take(1)
             |> event_bodies()
  end

  test "operation recovery resumes a persisted clear request with one durable completion receipt",
       %{id: id} do
    assert {:ok, _} =
             RedisStore.persist_terminal_job(id, %{"job_id" => id, "status" => "completed"})

    assert {:ok, %{"operation_id" => operation}} =
             MirrorNeuron.Persistence.OperationStore.create("clear_jobs", [
               %{"id" => id, "job_id" => id}
             ])

    send(MirrorNeuron.Operations.Recovery, :recover)

    assert {:ok, %{"status" => "completed", "items" => %{^id => %{"status" => "cleared"}}}} =
             MirrorNeuron.Operations.await(operation, 5_000)

    assert {:ok, events} = MirrorNeuron.operation_events(operation)
    assert Enum.count(events, &(&1["type"] == "item_completed")) == 1
    assert {:error, _} = RedisStore.fetch_job(id)
  end

  test "cancel-all targets active runs and retains unrelated terminal history", %{id: id} do
    historical = "historical-#{id}"
    assert {:ok, _} = RedisStore.persist_job(id, %{"job_id" => id, "status" => "running"})

    assert {:ok, _} =
             RedisStore.persist_terminal_job(historical, %{
               "job_id" => historical,
               "status" => "completed"
             })

    assert {:ok,
            %{"cancelled_count" => 1, "failed_count" => 0, "results" => [%{"job_id" => ^id}]}} =
             MirrorNeuron.cancel_all()

    assert {:ok, %{"status" => "completed"}} = RedisStore.fetch_job(historical)
  end

  defp job_creation(id) do
    manifest = %{
      "apiVersion" => "mn.workflow/v1",
      "kind" => "Workflow",
      "manifest_version" => "1.0",
      "graph_id" => "rpc-test",
      "entrypoints" => ["worker"],
      "flow" => %{
        "nodes" => [
          %{"node_id" => "worker", "agent_type" => "router", "role" => "root_coordinator"}
        ],
        "edges" => []
      }
    }

    %Job.CreateJobRequest{
      job_id: id,
      idempotency_key: "create-#{id}",
      manifest_json: Jason.encode!(manifest),
      version: 1
    }
  end

  defp create_schedule(channel, rpc, id) do
    future = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()

    schedule = %Job.CreateJobScheduleRequest{
      job_id: id,
      schedule_json:
        Jason.encode!(%{"kind" => "delayed", "run_at" => future, "enabled" => false}),
      idempotency_key: "schedule-#{id}",
      version: 1
    }

    assert %{"job_id" => ^id, "schedule_id" => schedule_id} =
             created = Jobs.create_job_schedule(channel, schedule, rpc) |> job_response()

    assert %{"schedule_id" => ^schedule_id} =
             Jobs.create_job_schedule(channel, schedule, rpc) |> job_response()

    created
  end

  defp restore(channel, rpc, id, chunks) do
    options = %Job.JobBackupChunk{
      path: "restore.json",
      data: Jason.encode!(%{"job_id" => id}),
      eof: true,
      mode: 0o600,
      version: 1
    }

    stream = Jobs.restore_job_backup(channel, rpc)

    chunks
    |> Enum.reduce(stream, fn chunk, outgoing -> GRPC.Stub.send_request(outgoing, chunk) end)
    |> GRPC.Stub.send_request(options, end_stream: true)
    |> GRPC.Stub.recv(timeout: 5_000)
  end

  defp job_response({:ok, %{result_json: body, version: 1}}), do: Jason.decode!(body)

  defp event_bodies(events) do
    Enum.map(events, fn {:ok, %{event_json: body, version: 1}} -> Jason.decode!(body) end)
  end
end
