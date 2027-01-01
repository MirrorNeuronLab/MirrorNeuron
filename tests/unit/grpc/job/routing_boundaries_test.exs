defmodule MirrorNeuron.Grpc.Handlers.Job.RoutingBoundariesTest do
  use MirrorNeuron.RedisStoreCase, async: false

  alias MirrorNeuron.Grpc.Handlers.{Job.Mailbox, RunAdmission}
  alias MirrorNeuron.Persistence.RedisStore
  alias Mirrorneuron.Job.V1.{JobMailboxRequest, RunAdmissionRequest}

  test "mailbox validation rejects invalid envelopes before looking up a recipient", %{
    namespace: id
  } do
    for {tool, json} <- [
          {"send_mailbox_message", "{}"},
          {"send_mailbox_message", ~s({"recipient_job_id":"../other"})},
          {"unknown", "{}"},
          {"list_mailbox_messages", "[]"},
          {"list_mailbox_messages", String.duplicate(" ", 8191) <> "{}"}
        ] do
      request = %JobMailboxRequest{job_id: id, tool: tool, arguments_json: json}
      error = assert_raise GRPC.RPCError, fn -> Mailbox.job_mailbox(request, %{metadata: %{}}) end
      assert error.status == GRPC.Status.invalid_argument()
    end
  end

  test "a normal client cannot use either peer-only mailbox operation", %{namespace: id} do
    for tool <- ["read_mailbox_owner_chunk", "prepare_mailbox_message"] do
      request = %JobMailboxRequest{job_id: id, tool: tool, arguments_json: "{}"}
      error = assert_raise GRPC.RPCError, fn -> Mailbox.job_mailbox(request, %{metadata: %{}}) end
      assert error.status == GRPC.Status.unauthenticated()
    end
  end

  test "admission hides runs belonging to other jobs and rejects inactive definitions first", %{
    namespace: id
  } do
    foreign = id <> "-other"

    assert {:ok, _} =
             RedisStore.persist_job(foreign, %{"status" => "running", "stable_job_id" => "other"})

    for {status, run, expected} <- [
          {"active", foreign, GRPC.Status.not_found()},
          {"active", id <> "-missing", GRPC.Status.not_found()},
          {"archived", foreign, GRPC.Status.failed_precondition()}
        ] do
      assert {:ok, _} =
               RedisStore.persist_job_definition(id, %{"status" => status, "revision" => 1})

      request = %RunAdmissionRequest{job_id: id, run_id: run}

      error =
        assert_raise GRPC.RPCError, fn ->
          RunAdmission.check_run_admission(request, %{metadata: %{}})
        end

      assert error.status == expected
    end
  end
end
