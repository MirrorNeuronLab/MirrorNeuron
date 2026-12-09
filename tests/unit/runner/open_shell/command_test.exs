defmodule MirrorNeuron.Runner.OpenShell.CommandTest do
  use ExUnit.Case, async: false
  alias MirrorNeuron.Runner.OpenShell.Command

  test "control credentials are never exported into the sandbox" do
    names = ~w(MN_RUNTIME_CONTROL_TOKEN MN_AUTH_TOKEN_FILE MN_GRPC_AUTH_TOKEN)
    previous = Map.new(names, &{&1, System.get_env(&1)})
    System.put_env(Map.new(names, &{&1, "core-#{&1}"}))

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    config = %{
      "command" => ["true"],
      "environment" => %{"MN_GRPC_ADMIN_TOKEN" => "saved-definition-value"},
      # Names are trimmed before export, so padding must not slip one through.
      "pass_env" => ["MN_RUNTIME_CONTROL_TOKEN", " MN_AUTH_TOKEN_FILE ", "MN_GRPC_AUTH_TOKEN"]
    }

    assert {:ok, ["bash", "-lc", wrapper]} =
             Command.build_command(config, "/sandbox/job", job_id: "job", agent_id: "worker")

    refute wrapper =~ "core-MN_RUNTIME_CONTROL_TOKEN"
    refute wrapper =~ "core-MN_AUTH_TOKEN_FILE"
    refute wrapper =~ "saved-definition-value"
    # The ordinary client credential stays: workers call Core with it.
    assert wrapper =~ "export MN_GRPC_AUTH_TOKEN='core-MN_GRPC_AUTH_TOKEN'"
  end

  test "environment names containing shell syntax are rejected before command execution" do
    for key <- ["BAD;echo injected", "$(echo injected)", "A=B", "1NAME", "A\nB"] do
      config = %{"command" => ["true"], "environment" => %{key => "value"}}

      assert {:error, reason} =
               Command.build_command(config, "/sandbox/job", job_id: "job", agent_id: "worker")

      assert reason =~ "environment variable name"
    end
  end

  test "ordinary environment names and quoted values remain valid" do
    config = %{"command" => ["true"], "environment" => %{"_NAME_1" => "one'two"}}

    assert {:ok, ["bash", "-lc", wrapper]} =
             Command.build_command(config, "/sandbox/job", job_id: "job", agent_id: "worker")

    assert wrapper =~ "export _NAME_1='one'\"'\"'two'"
  end
end
