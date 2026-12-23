defmodule MirrorNeuron.Runner.Native.ContextTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Runner.Native.Context

  test "only a sandboxed step is told to prepare its models through Core" do
    sandbox = {:sandbox, %{template: %{"network" => %{"allowedDomains" => ["${service:core}"]}}}}

    env = Map.new(Context.isolated_env([{"MN_JOB_ID", "job"}], sandbox, "/tmp/step"))
    assert env["MN_CORE_SANDBOX_WORKER"] == "1"
    assert env["HOME"] == "/tmp/step"

    bridge = Map.new(Context.isolated_env([{"MN_JOB_ID", "job"}], :bridge, "/tmp/step"))
    refute Map.has_key?(bridge, "MN_CORE_SANDBOX_WORKER")
  end
end
