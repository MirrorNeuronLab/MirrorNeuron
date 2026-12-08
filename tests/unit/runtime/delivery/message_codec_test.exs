defmodule MirrorNeuron.MessageCodecTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Message

  defp message(body, opts \\ []) do
    Message.new("job-1", "a", "b", "work", body, opts)
  end

  test "exposes envelope fields and sections" do
    built = message(%{"n" => 1}, causation_id: "cause", correlation_id: "corr")

    assert Message.envelope(built)["spec_version"] == Message.spec_version()
    assert Message.headers(built) == %{}
    assert Message.artifacts(built) == []
    assert Message.stream(built) == nil
    assert is_binary(Message.id(built))
    assert Message.job_id(built) == "job-1"
    assert Message.from(built) == "a"
    assert Message.to(built) == "b"
    assert Message.type(built) == "work"
    assert Message.class(built) == "event"
    assert Message.content_type(built) == "application/json"
    assert Message.content_encoding(built) == "identity"
    assert Message.correlation_id(built) == "corr"
    assert Message.causation_id(built) == "cause"
    assert Message.summary(built)["type"] == "work"
  end

  test "normalizes partial messages before reading them" do
    partial = %{"envelope" => %{"type" => "ping"}, "headers" => 1, "artifacts" => 2}

    assert Message.type(partial) == "ping"
    assert Message.headers(partial) == %{}
    assert Message.artifacts(partial) == []
    assert Message.type(%{envelope: %{type: "pong"}}) == "pong"
    assert Message.stream(%{"envelope" => %{}, "stream" => "bad"}) == nil
  end

  test "rejects values that are not enveloped messages" do
    assert Message.normalize("text") == {:error, "message must be a map"}
    assert {:error, reason} = Message.normalize(%{"body" => 1})
    assert reason =~ "envelope"
    assert_raise ArgumentError, fn -> Message.normalize!(%{}) end
  end

  test "round-trips through each wire format" do
    built = message(%{"n" => 1})

    assert {:ok, json} = Message.serialize(built)
    assert {:ok, ^built} = Message.deserialize(json)
    assert {:ok, ^json} = Message.json_encode(built)

    assert {:ok, ndjson} = Message.serialize([built, built], :ndjson)
    assert {:ok, [^built, ^built]} = Message.deserialize(ndjson, :ndjson)

    assert {:ok, binary} = Message.serialize(built, :erlang_binary)
    assert {:ok, ^built} = Message.deserialize(binary, :erlang_binary)
  end

  test "returns errors for undecodable input" do
    assert {:error, _} = Message.serialize(%{}, :json)
    assert {:error, _} = Message.serialize(%{}, :erlang_binary)
    assert {:error, _} = Message.ndjson_encode([%{}])
    assert {:error, _} = Message.ndjson_decode("not json\n")
    assert {:error, _} = Message.json_decode("not json")
    assert {:error, _} = Message.deserialize("not a term", :erlang_binary)
  end

  test "encodes the body according to its content type and encoding" do
    assert {:ok, ~s({"n":1})} = Message.body_binary(message(%{"n" => 1}))
    assert {:ok, ~s({"n":1})} = Message.json_body_binary(message(%{"n" => 1}))

    ndjson = [content_type: "application/x-ndjson"]
    assert {:ok, "1\n2\n"} = Message.body_binary(message([1, 2], ndjson))
    assert {:ok, "raw"} = Message.body_binary(message("raw", ndjson))
    assert {:ok, "3\n"} = Message.body_binary(message(3, ndjson))
    assert {:error, _} = Message.body_binary(message([{:tuple}], ndjson))
    assert {:error, _} = Message.body_binary(message({:tuple}, ndjson))

    octets = [content_type: "application/octet-stream"]
    assert {:ok, <<0, 1>>} = Message.body_binary(message(<<0, 1>>, octets))
    assert {:ok, ~s("x")} = Message.body_binary(message("x", content_type: "text/plain"))

    assert {:ok, zipped} = Message.body_binary(message("x", content_encoding: "gzip"))
    assert :zlib.gunzip(zipped) == ~s("x")

    assert {:error, reason} = Message.body_binary(message("x", content_encoding: "br"))
    assert reason =~ "unsupported content_encoding"
  end
end
