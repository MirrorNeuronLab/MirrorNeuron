defmodule MirrorNeuron.Runner.CoreEnvironmentTest do
  use ExUnit.Case, async: true
  alias MirrorNeuron.Runner.CoreEnvironment

  test "host processes unset control credentials in map or list form" do
    for environment <- [
          %{"MN_RUNTIME_CONTROL_TOKEN" => "control", "MN_JOB_ID" => "job-1"},
          [{"MN_RUNTIME_CONTROL_TOKEN", "control"}, {"MN_JOB_ID", "job-1"}]
        ] do
      bound = CoreEnvironment.host_process(environment, :trusted)

      assert bound["MN_JOB_ID"] == "job-1"

      for name <- ~w(MN_AUTH_TOKEN MN_GRPC_ADMIN_TOKEN MN_RUNTIME_CONTROL_TOKEN),
          variable <- [name, name <> "_FILE"] do
        assert Map.fetch!(bound, variable) == nil
      end

      refute Map.has_key?(bound, "MN_GRPC_AUTH_TOKEN")
    end
  end

  test "an execution owner replaces the complete submitted Core connection" do
    saved = %{
      "MN_GRPC_TARGET" => "127.0.0.1:1",
      "MN_RUNTIME_MODEL_CONTROL_TARGET" => "submitter:55051",
      "MN_GRPC_AUTH_TOKEN" => "submitter-credential",
      "MN_AUTH_TOKEN" => "legacy-credential",
      "MN_GRPC_ADMIN_TOKEN" => "admin-credential",
      "MN_RUNTIME_CONTROL_TOKEN" => "surface-credential",
      "MN_JOB_ID" => "job-1"
    }

    bound =
      CoreEnvironment.docker_worker(
        saved,
        %{
          "core" => ["host.openshell.internal:55351"],
          "web-browser" => ["host.openshell.internal:47810"]
        },
        "owner-credential"
      )

    assert bound["MN_MICROSERVICE_WEB_BROWSER_URL"] == "http://host.openshell.internal:47810"

    assert bound["MN_GRPC_TARGET"] == "host.openshell.internal:55351"
    assert bound["MN_RUNTIME_MODEL_CONTROL_TARGET"] == bound["MN_GRPC_TARGET"]
    assert bound["MN_GRPC_AUTH_TOKEN"] == "owner-credential"
    assert bound["MN_JOB_ID"] == "job-1"

    refute Enum.any?(
             ~w(MN_AUTH_TOKEN MN_GRPC_ADMIN_TOKEN MN_RUNTIME_CONTROL_TOKEN),
             &Map.has_key?(bound, &1)
           )
  end

  test "address and credential rotation apply to every invocation" do
    services = %{"core" => ["host.openshell.internal:55051"]}
    first = CoreEnvironment.docker_worker(%{}, services, "first")
    second = CoreEnvironment.docker_worker(first, services, "rotated")
    assert second["MN_GRPC_TARGET"] == "host.openshell.internal:55051"
    assert second["MN_GRPC_AUTH_TOKEN"] == "rotated"
    # A development node without auth must never keep another node's credential.
    assert CoreEnvironment.docker_worker(second, services, nil)["MN_GRPC_AUTH_TOKEN"] == ""
  end

  test "a sandboxed command inherits only listed names from Core" do
    core = %{
      "PATH" => "/usr/bin",
      "HOME" => "/root",
      "MN_GRPC_AUTH_TOKEN" => "client",
      "MN_NODE_GPU_NAME" => "gpu",
      "MN_COOKIE" => "private",
      "MN_REDIS_PASSWORD" => "private",
      "SLACK_BOT_TOKEN" => "private"
    }

    # `pass_env` can name a service credential, but not a runtime credential.
    configured = %{
      "SLACK_BOT_TOKEN" => "asked",
      "MN_REDIS_PASSWORD" => "asked",
      "MN_REDIS_URL" => "asked",
      "HOME" => "/workspace"
    }

    bound = CoreEnvironment.host_process(configured, {:sandbox, %{}}, core)
    assert bound["SLACK_BOT_TOKEN"] == "asked"
    assert bound["HOME"] == "/workspace"

    for name <- ~w(PATH MN_GRPC_AUTH_TOKEN MN_NODE_GPU_NAME),
        do: refute(Map.has_key?(bound, name))

    for name <- ~w(MN_COOKIE MN_REDIS_PASSWORD MN_REDIS_URL),
        do: assert({:ok, nil} = Map.fetch(bound, name))

    # The bridge to a host worker reads its credential from Core's home.
    refute Map.has_key?(CoreEnvironment.host_process(%{}, :bridge, core), "HOME")
    assert {:ok, nil} = Map.fetch(CoreEnvironment.host_process(%{}, :bridge, core), "MN_COOKIE")
  end
end
