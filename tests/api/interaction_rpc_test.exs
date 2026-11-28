defmodule MirrorNeuron.Grpc.InteractionRPCTest do
  use MirrorNeuron.GrpcRuntimeCase

  alias MirrorNeuron.Grpc.InteractionStub
  alias Mirrorneuron.Cluster.V1.SetResourceRequest

  test "snapshot and watch carry the same interaction revisions and resume without duplicates", %{
    id: id,
    channel: channel,
    rpc: rpc
  } do
    before = command(channel, rpc, %{"op" => "snapshot"})
    assert %{"items" => [], "cursor" => cursor, "capability" => "mn.interaction.v1"} = before

    record = %{
      "id" => id,
      "kind" => "approval",
      "scope" => %{"job_id" => id, "execution_id" => "run-#{id}"},
      "presentation" => %{"widget" => "confirmation", "title" => "Confirm fixture"},
      "options" => [%{"id" => "yes", "label" => "Confirm", "action" => "approve"}],
      "fields" => []
    }

    assert %{"state" => "pending", "revision" => initial} =
             created = command(channel, rpc, %{"op" => "create", "record" => record})

    assert command(channel, rpc, %{"op" => "get", "id" => id}) == created

    first = watch(channel, rpc, cursor)
    assert %{"data" => ^created, "id" => after_create} = first
    refute after_create == cursor

    decision = %{
      "op" => "respond",
      "id" => id,
      "command_id" => "fixture-decision",
      "expected_revision" => initial,
      "answer" => %{"option_id" => "yes"}
    }

    assert %{"state" => "responded", "effect" => "not_started"} =
             decided = command(channel, rpc, decision)

    assert command(channel, rpc, decision) == decided

    assert %{"error" => "revision_conflict"} =
             command(channel, rpc, %{decision | "command_id" => "another-decision"})

    assert %{"data" => %{"state" => "responded", "revision" => revision}} =
             watch(channel, rpc, after_create)

    assert revision == initial + 1
    assert %{"items" => [^decided]} = command(channel, rpc, %{"op" => "snapshot"})
  end

  test "missing interactions and invalid cursor are explicit", %{channel: channel, rpc: rpc} do
    assert %{"error" => "not_found"} = command(channel, rpc, %{"op" => "get", "id" => "missing"})
    assert {:error, error} = InteractionStub.watch(channel, request(%{"cursor" => "!"}), rpc)
    assert error.status == GRPC.Status.invalid_argument()
    assert error.message == "invalid_cursor"

    old_topology = Jason.encode!(%{}) |> Base.url_encode64(padding: false)

    assert {:error, error} =
             InteractionStub.watch(channel, request(%{"cursor" => old_topology}), rpc)

    assert error.status == GRPC.Status.failed_precondition()
    assert error.message == "cursor_expired"
  end

  defp watch(channel, rpc, cursor) do
    assert {:ok, events} = InteractionStub.watch(channel, request(%{"cursor" => cursor}), rpc)
    assert [{:ok, %{resource_json: body, version: 1}}] = Enum.take(events, 1)
    Jason.decode!(body)
  end

  defp command(channel, rpc, command) do
    assert {:ok, %{resource_json: body, version: 1}} =
             InteractionStub.command(channel, request(command), rpc)

    Jason.decode!(body)
  end

  defp request(body), do: %SetResourceRequest{resource_json: Jason.encode!(body), version: 1}
end
