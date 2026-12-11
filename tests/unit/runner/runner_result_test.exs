defmodule MirrorNeuron.Runner.ResultTest do
  use ExUnit.Case, async: false

  alias MirrorNeuron.Runner.Result

  setup do
    old_secret = System.get_env("MN_RUNNER_RESULT_SECRET")
    old_max_artifact_bytes = System.get_env("MN_MAX_ARTIFACT_BYTES")

    on_exit(fn ->
      restore_env("MN_RUNNER_RESULT_SECRET", old_secret)
      restore_env("MN_MAX_ARTIFACT_BYTES", old_max_artifact_bytes)
    end)
  end

  test "sanitize redacts sensitive environment values from string fields" do
    System.put_env("MN_RUNNER_RESULT_SECRET", "super-secret-value")
    System.put_env("MN_MAX_ARTIFACT_BYTES", "1000")

    result = Result.sanitize(%{"logs" => "token=super-secret-value", "status" => 0})

    assert result["logs"] == "token=[REDACTED]"
    assert result["status"] == 0
  end

  test "sanitize truncates oversized string fields" do
    System.put_env("MN_MAX_ARTIFACT_BYTES", "5")

    result = Result.sanitize(%{"artifact" => "abcdef"})

    assert result["artifact"] == "abcde\n[truncated by MN_MAX_ARTIFACT_BYTES]"
  end

  test "sanitize leaves non-map results unchanged" do
    assert Result.sanitize(:ok) == :ok
  end

  test "capability flags and token budgets do not corrupt structured worker output" do
    settings = %{
      "MN_ENABLE_HOST_SECRET_TESTS" => "1",
      "MN_CONTEXT_MAX_TOKENS" => "128",
      "MN_TOKENIZER_PARALLELISM" => "true"
    }

    previous = Map.new(settings, fn {key, _} -> {key, System.get_env(key)} end)
    on_exit(fn -> Enum.each(previous, fn {key, value} -> restore_env(key, value) end) end)
    System.put_env(settings)

    output = %{
      "outputs" => %{"contract" => "mn.context.text.v1", "count" => 128, "ok" => true},
      "artifacts" => [],
      "metrics" => %{},
      "status" => "completed"
    }

    result = Result.sanitize(%{"stdout" => Jason.encode!(output)})
    assert Jason.decode!(result["stdout"]) == output
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, value), do: System.put_env(key, value)
end
