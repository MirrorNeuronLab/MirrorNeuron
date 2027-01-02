defmodule MirrorNeuron.Runner.DockerWorker.OutputTest do
  use ExUnit.Case, async: true
  alias MirrorNeuron.Runner.DockerWorker.Output

  test "crossing the cap emits one truncation marker and still counts discarded bytes" do
    assert {["ab"], 2} = Output.append_output([], 0, "ab", 4)
    {chunks, 5} = Output.append_output(["ab"], 2, "cde", 4)

    assert chunks |> Enum.reverse() |> IO.iodata_to_binary() ==
             "abcd\n[truncated by docker worker output cap]"

    assert {^chunks, 8} = Output.append_output(chunks, 5, "fgh", 4)
    assert {["cd", "ab"], 4} = Output.append_output(["ab"], 2, "cd", 4)
  end

  test "diagnostic tails keep the newest nonempty lines and mark omitted bytes" do
    data = Enum.join(1..24, "\n\n")
    assert Output.compact_output_tail(data) == Enum.join(5..24, "\n")
    assert Output.compact_output_tail(data, 17) == "[truncated]\n23\n24"
  end

  test "malformed bytes and a budget shorter than the marker still yield bounded JSON" do
    for limit <- 0..20 do
      tail = Output.compact_output_tail(<<255, 0, 65, 128, 66>>, limit)
      assert byte_size(tail) <= limit
      assert {:ok, _} = Jason.encode(tail)
    end
  end

  test "a truncated diagnostic remains valid for JSON when a character crosses the byte limit" do
    tail = Output.compact_output_tail(String.duplicate("界", 12) <> "!", 15)
    assert byte_size(tail) <= 15
    assert String.ends_with?(tail, "!")
    assert String.valid?(tail)
    assert {:ok, _} = Jason.encode(%{"tail" => tail})
  end
end
