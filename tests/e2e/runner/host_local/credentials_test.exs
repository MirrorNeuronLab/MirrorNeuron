defmodule MirrorNeuron.Runner.HostLocalTest.CredentialsTest do
  use MirrorNeuron.HostLocalCase, async: false

  alias MirrorNeuron.Runner.HostLocal

  @control_credentials ~w(
    MN_AUTH_TOKEN MN_AUTH_TOKEN_FILE
    MN_GRPC_ADMIN_TOKEN MN_GRPC_ADMIN_TOKEN_FILE
    MN_RUNTIME_CONTROL_TOKEN MN_RUNTIME_CONTROL_TOKEN_FILE
  )

  test "workers never receive runtime control credentials, inherited or configured" do
    names = ["MN_GRPC_AUTH_TOKEN" | @control_credentials]
    previous = Map.new(names, &{&1, System.get_env(&1)})
    System.put_env(Map.new(names, &{&1, "core-value"}))

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "mirror_neuron_host_local_credentials_test_#{System.unique_integer([:positive])}"
      )

    bundle_dir = Path.join(tmp_dir, "job_bundle")
    payloads_dir = Path.join(bundle_dir, "payloads")
    File.mkdir_p!(Path.join(payloads_dir, "bundle"))
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    # A job saved before the SDK blanked these can still name them.
    config = %{
      "upload_path" => "bundle",
      "upload_as" => "bundle",
      "workdir" => "/sandbox/job/bundle",
      "command" => ["sh", "-c", "env | grep TOKEN | cut -d= -f1"],
      "environment" => %{"MN_GRPC_ADMIN_TOKEN" => "saved-definition-value"},
      "pass_env" => ["MN_RUNTIME_CONTROL_TOKEN", "MN_AUTH_TOKEN_FILE"]
    }

    assert {:ok, result} =
             HostLocal.run(
               %{},
               config,
               job_id: "job-credentials",
               agent_id: "agent-credentials",
               bundle_root: bundle_dir,
               payloads_path: payloads_dir
             )

    visible = String.split(result["stdout"])
    assert Enum.filter(@control_credentials, &(&1 in visible)) == []
    # The ordinary client credential stays: workers call Core with it.
    assert "MN_GRPC_AUTH_TOKEN" in visible
  end
end
