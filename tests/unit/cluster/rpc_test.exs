defmodule MirrorNeuron.RPCTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.RPC

  test "a returned domain error stays distinct from a crashed RPC" do
    value = {:error, :stale_lease}
    assert ^value = RPC.call(node(), Map, :fetch!, [%{lease: value}, :lease], 1000)
    assert {:badrpc, {:EXIT, :expired}} = RPC.call(node(), :erlang, :exit, [:expired], 1000)
    assert :available = RPC.call(node(), Map, :get, [%{lease: :available}, :lease], 1000)
  end
end
