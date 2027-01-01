defmodule MirrorNeuron.Execution.LeaseManager.QueueLimitsTest do
  use ExUnit.Case, async: false
  alias MirrorNeuron.Execution.LeaseManager.Settings
  @env "MN_TEST_POOL_LIMIT"

  test "a zero-length queue disables waiting but zero never becomes a timeout" do
    state = %{queue_timeout_ms: 37, max_queue_length: 4}

    for {input, timeout, limit} <- [
          {0, 37, 0},
          {"0", 37, 0},
          {"45", 45, 45},
          {"2s", 37, 4},
          {-2, 37, 4},
          {false, 37, 4}
        ] do
      assert Settings.queue_timeout_ms(state, queue_timeout_ms: input) == timeout
      assert Settings.max_queue_length(state, max_queue_length: input) == limit
    end

    assert Settings.normalize_capacities(%{gpu: 2, cpu: 0, other: -1}) == %{"gpu" => 2}
    assert Settings.normalize_capacities(%{cpu: 0}) == %{"default" => 4}
  end

  test "empty settings inherit configured limits and malformed overrides fall back to defaults" do
    old = Application.fetch_env(:mirror_neuron, :test_pool_limit)

    on_exit(fn ->
      case old do
        :error -> Application.delete_env(:mirror_neuron, :test_pool_limit)
        {:ok, v} -> Application.put_env(:mirror_neuron, :test_pool_limit, v)
      end
    end)

    Application.put_env(:mirror_neuron, :test_pool_limit, 17)
    MirrorNeuron.RuntimeFixtures.Helpers.override_env(@env, "")

    for {input, pos, nonneg} <- [
          {"", 17, 17},
          {"0", 8, 0},
          {"-1", 8, 8},
          {"25", 25, 25},
          {"9x", 8, 8}
        ] do
      System.put_env(@env, input)
      assert Settings.config_positive_integer(@env, :test_pool_limit, 8) == pos
      assert Settings.config_nonnegative_integer(@env, :test_pool_limit, 8) == nonneg
      assert Settings.parse_positive_integer(@env, 8) == if(input == "", do: 8, else: pos)
    end
  end
end
