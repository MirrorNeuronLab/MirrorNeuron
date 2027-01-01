defmodule MirrorNeuron.Monitor.DeadLetterTest do
  use MirrorNeuron.RedisStoreCase, async: false
  alias MirrorNeuron.Monitor.Actions
  alias MirrorNeuron.Persistence.RedisStore

  test "replay indexes dead letters only and preserves malformed evidence", %{namespace: id} do
    for payload <- [
          %{"type" => "started"},
          %{"type" => "dead_letter", "agent_id" => "worker"},
          %{"type" => "dead_letter", "agent_id" => "worker", "message" => "bad shape"}
        ] do
      assert {:ok, _} = RedisStore.append_event(id, payload)
    end

    assert {:ok, [first, second]} = Actions.dead_letters(id)
    assert first["agent_id"] == "worker"
    assert second["message"] == "bad shape"

    assert {:error, "dead letter is missing agent_id or message"} =
             Actions.replay_dead_letter(id, 0)

    assert {:error, reason} = Actions.replay_dead_letter(id, 1)
    assert reason =~ "failed to replay"
    assert {:error, "dead letter index 2 was not found"} = Actions.replay_dead_letter(id, 2)
    assert {:ok, [^first, ^second]} = Actions.dead_letters(id)
  end
end
