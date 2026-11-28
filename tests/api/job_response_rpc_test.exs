defmodule MirrorNeuron.Grpc.JobResponseRPCTest do
  use MirrorNeuron.GrpcRuntimeCase

  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Runtime.JobResponse
  alias Mirrorneuron.Cluster.V1.SetResourceResponse
  alias Mirrorneuron.Job.V1, as: Job
  alias Mirrorneuron.Job.V1.JobService.Stub

  setup %{id: id} do
    previous = Application.get_env(:mirror_neuron, :native_sdk_grpc_job_response_client)
    caller = self()
    override_env("MN_NATIVE_SDK_GRPC_TARGET", "127.0.0.1:1")

    Application.put_env(:mirror_neuron, :native_sdk_grpc_job_response_client, fn _, request, _ ->
      attrs = Jason.decode!(request.resource_json)
      send(caller, {:native_response_request, attrs})
      native_response(attrs)
    end)

    on_exit(fn ->
      JobResponse.stop(id)

      if previous,
        do: Application.put_env(:mirror_neuron, :native_sdk_grpc_job_response_client, previous),
        else: Application.delete_env(:mirror_neuron, :native_sdk_grpc_job_response_client)
    end)

    assert {:ok, _} =
             RedisStore.persist_job_definition(id, %{
               "job_id" => id,
               "owner_node" => to_string(node()),
               "status" => "active",
               "revision" => 1,
               "manifest" => %{
                 "response_service" => %{"enabled" => true, "agent" => %{"kind" => "bounded_mcp"}}
               }
             })

    :ok
  end

  test "a durable query polls one request identity and can fetch the response turn", %{
    id: id,
    channel: channel,
    rpc: rpc
  } do
    query = %Job.QueryJobResponseRequest{
      job_id: id,
      question: "What happened?",
      request_id: "fixture-question",
      context_json: ~s({"state":"active"}),
      version: 1
    }

    assert {:ok, %{result_json: body}} = Stub.query_job_response(channel, query, rpc)

    assert %{"request_id" => "fixture-question", "answer" => "Fixture answer"} =
             Jason.decode!(body)

    assert_receive {:native_response_request,
                    %{
                      "operation" => "query",
                      "request_id" => "fixture-question",
                      "durable" => true,
                      "context" => %{"state" => "active"}
                    }}

    assert_receive {:native_response_request,
                    %{
                      "operation" => "query",
                      "request_id" => "fixture-question",
                      "context" => %{"_mn_response_work" => %{"action" => "read"}}
                    }}

    turn_id = "b425086e-6ab8-4b7b-bd64-b67cbd9fa412"
    turn = %Job.GetJobResponseTurnRequest{job_id: id, turn_id: turn_id, version: 1}
    assert {:ok, %{result_json: body}} = Stub.get_job_response_turn(channel, turn, rpc)
    assert %{"turn_id" => ^turn_id, "state" => "completed"} = Jason.decode!(body)

    assert {:error, error} = Stub.query_job_response(channel, %{query | context_json: "[]"}, rpc)
    assert error.status == GRPC.Status.invalid_argument()

    assert {:error, error} =
             Stub.get_job_response_turn(channel, %{turn | turn_id: "invalid"}, rpc)

    assert error.status == GRPC.Status.invalid_argument()
  end

  test "saturation and conflicting requests stay explicit while an unavailable engine returns a bounded fallback",
       %{id: id, channel: channel, rpc: rpc} do
    query = %Job.QueryJobResponseRequest{
      job_id: id,
      request_id: "fixture-response",
      context_json: ~s({"state":"active","profile":{"name":"Sample job"}}),
      version: 1
    }

    assert {:error, error} = Stub.query_job_response(channel, %{query | question: "busy"}, rpc)
    assert error.status == GRPC.Status.resource_exhausted()

    assert {:error, error} =
             Stub.query_job_response(channel, %{query | question: "conflict"}, rpc)

    assert error.status == GRPC.Status.already_exists()

    assert {:ok, %{result_json: body}} =
             Stub.query_job_response(channel, %{query | question: "interrupted"}, rpc)

    assert %{"status" => "interrupted", "accepted" => true, "request_id" => "fixture-response"} =
             Jason.decode!(body)

    assert {:ok, %{result_json: body}} =
             Stub.query_job_response(channel, %{query | question: "unavailable"}, rpc)

    assert %{
             "job_id" => ^id,
             "answer" => answer,
             "service" => %{"state" => "degraded"},
             "model" => %{"fallback" => true},
             "effects" => []
           } = Jason.decode!(body)

    assert answer =~ "Sample job is currently active"
  end

  defp native_response(%{"operation" => "query", "question" => "busy"}), do: {:error, :saturated}

  defp native_response(%{"operation" => "query", "question" => "conflict"}),
    do: {:error, :request_conflict}

  defp native_response(%{"operation" => "query", "question" => "unavailable"}),
    do: {:error, :unavailable}

  defp native_response(%{"operation" => "query", "question" => "interrupted"}),
    do: json(%{"schema_version" => "mn.mcp.job_reply_operation.v1", "status" => "interrupted"})

  defp native_response(%{
         "operation" => "query",
         "context" => %{"_mn_response_work" => %{"action" => "read"}}
       }) do
    json(%{
      "schema_version" => "mn.mcp.job_reply_operation.v1",
      "status" => "completed",
      "response" => %{"answer" => "Fixture answer", "service" => %{"state" => "ready"}}
    })
  end

  defp native_response(%{"operation" => "query"}),
    do: json(%{"schema_version" => "mn.mcp.job_reply_operation.v1", "status" => "running"})

  defp native_response(%{"operation" => "turn", "turn_id" => turn_id}),
    do: json(%{"turn_id" => turn_id, "state" => "completed"})

  defp native_response(%{"operation" => operation}) when operation in ["start", "stop"],
    do: json(%{"state" => "ready"})

  defp json(value),
    do: {:ok, %SetResourceResponse{version: 1, resource_json: Jason.encode!(value)}}
end
