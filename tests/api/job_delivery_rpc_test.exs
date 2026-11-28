defmodule MirrorNeuron.Grpc.JobDeliveryRPCTest do
  use MirrorNeuron.GrpcRuntimeCase

  alias MirrorNeuron.JobData
  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Runtime.CommandReceipts
  alias Mirrorneuron.Job.V1, as: Job
  alias Mirrorneuron.Job.V1.JobService.Stub

  test "mailbox delivery scopes evidence and acknowledgements to jobs in the same group", %{
    id: id,
    shared: root,
    channel: channel,
    rpc: rpc
  } do
    sender = "author-#{id}"
    recipient = "reviewer-#{id}"
    prepare_mailbox(sender, "author", recipient, "reviewer")
    prepare_mailbox(recipient, "reviewer", sender, "author")

    input = "author-run"
    bytes = ~s({"evidence":"example"})
    hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    artifact_dir =
      Path.join([root, "submissions", "notes", "outputs", "runs", "logical", "collaboration"])

    File.mkdir_p!(artifact_dir)
    File.write!(Path.join(artifact_dir, hash <> ".json"), bytes)

    assert {:ok, _} =
             RedisStore.persist_terminal_job(input, %{
               "job_id" => input,
               "run_id" => input,
               "status" => "completed",
               "stable_job_id" => sender,
               "workflow_run_id" => "logical",
               "manifest" => %{"metadata" => %{"mn_storage" => %{"submission_id" => "notes"}}}
             })

    envelope = %{
      "recipient_job_id" => recipient,
      "request_id" => "scoped-delivery",
      "subject" => "Review the fixture evidence",
      "attachment" => %{"run_id" => input, "sha256" => hash, "size_bytes" => byte_size(bytes)}
    }

    send_request = mailbox(sender, "send_mailbox_message", envelope)

    assert %{"id" => receipt, "recipient_job_id" => ^recipient} =
             sent = Stub.job_mailbox(channel, send_request, rpc) |> result()

    assert Stub.job_mailbox(channel, send_request, rpc) |> result() == sent
    list = mailbox(recipient, "list_mailbox_messages", %{})
    assert %{"items" => [^sent]} = Stub.job_mailbox(channel, list, rpc) |> result()

    read =
      mailbox(recipient, "read_mailbox_attachment", %{
        "message_id" => receipt,
        "field" => "attachment",
        "offset" => 0
      })

    assert %{"offset" => 0, "data" => encoded} = Stub.job_mailbox(channel, read, rpc) |> result()
    assert Base.decode64!(encoded) == bytes
    assert {:error, error} = Stub.job_mailbox(channel, %{read | job_id: sender}, rpc)
    assert error.status == GRPC.Status.not_found()

    acknowledge = mailbox(recipient, "acknowledge_mailbox_message", %{"message_id" => receipt})

    assert %{"id" => ^receipt, "status" => "acknowledged"} =
             Stub.job_mailbox(channel, acknowledge, rpc) |> result()

    assert %{"items" => []} = Stub.job_mailbox(channel, list, rpc) |> result()

    peer_only = mailbox(sender, "prepare_mailbox_message", envelope)
    assert {:error, error} = Stub.job_mailbox(channel, peer_only, rpc)
    assert error.status == GRPC.Status.unauthenticated()
  end

  test "retry of an accepted live input reports its durable outcome even after cancellation", %{
    id: run,
    channel: channel,
    rpc: rpc
  } do
    declaration = %{
      "entrypoint" => "ingress",
      "message_type" => "observe",
      "schema" => %{"type" => "object", "properties" => %{"count" => %{"type" => "integer"}}}
    }

    record = %{
      "job_id" => run,
      "run_id" => run,
      "status" => "running",
      "delivery_version" => 2,
      "manifest" => %{
        "entrypoints" => ["ingress"],
        "contract" => %{"live_inputs" => %{"observe" => declaration}},
        "edges" => [
          %{"from_node" => "ingress", "to_node" => "worker", "message_type" => "observe"}
        ]
      }
    }

    assert {:ok, _} = RedisStore.persist_job(run, record)
    command = "observe-1"
    body = %{"count" => 2}
    assert {:ok, _} = CommandReceipts.prepare(run, command, "observe", body, declaration)
    assert {:ok, _} = CommandReceipts.update(run, command, "accepted")
    assert {:ok, _} = RedisStore.persist_terminal_job(run, %{record | "status" => "cancelled"})

    request = %Job.SendRunInputRequest{
      run_id: run,
      input_id: "observe",
      idempotency_key: command,
      payload_json: Jason.encode!(body),
      version: 1
    }

    assert %{"accepted" => true, "command_id" => ^command} =
             Stub.send_run_input(channel, request, rpc) |> result()

    status = %Job.GetRunInputStatusRequest{run_id: run, command_id: command, version: 1}

    assert %{"accepted" => true, "status" => "cancelled"} =
             Stub.get_run_input_status(channel, status, rpc) |> result()

    assert {:error, error} =
             Stub.send_run_input(channel, %{request | payload_json: ~s({"count":3})}, rpc)

    assert error.status == GRPC.Status.already_exists()

    assert {:error, error} =
             Stub.send_run_input(channel, %{request | idempotency_key: "fresh"}, rpc)

    assert error.status == GRPC.Status.failed_precondition()

    assert {:error, error} =
             Stub.get_run_input_status(channel, %{status | command_id: "missing"}, rpc)

    assert error.status == GRPC.Status.not_found()

    assert %{"run_id" => ^run, "status" => "cancelled"} =
             Stub.get_run(channel, %Job.RunRequest{run_id: run, version: 1}, rpc) |> result()
  end

  defp prepare_mailbox(job, role, peer, peer_role) do
    assert {:ok, _} = JobData.initialize(job)

    contract = %{
      "schema" => "mn.collaboration.group.v1",
      "delivery" => "mailbox",
      "topology" => "group",
      "protocol" => "verification.v1",
      "goalId" => "verify",
      "sameRuntime" => true,
      "maxMembers" => 2,
      "managerBlueprintId" => "author",
      "accepts" => [peer_role],
      "goalKey" => "inputs.payload.goal",
      "commonGoalKey" => "inputs.payload.mission",
      "peersKey" => "inputs.payload.peers",
      "groupKey" => "inputs.payload.group"
    }

    payload = %{
      "goal" => "verify",
      "group" => "sample",
      "mission" => "Review fixtures",
      "peers" => [%{"jobId" => peer, "blueprintId" => peer_role}]
    }

    assert {:ok, _} =
             RedisStore.persist_job_definition(job, %{
               "job_id" => job,
               "blueprint_id" => role,
               "owner_node" => to_string(node()),
               "status" => "active",
               "manifest" => %{"mcp" => %{"mailbox" => contract}},
               "resolved_configuration" => %{"inputs" => %{"payload" => payload}}
             })
  end

  defp mailbox(job, tool, args),
    do: %Job.JobMailboxRequest{
      job_id: job,
      tool: tool,
      arguments_json: Jason.encode!(args),
      version: 1
    }

  defp result(response) do
    assert {:ok, %{result_json: body, version: 1}} = response
    Jason.decode!(body)
  end
end
