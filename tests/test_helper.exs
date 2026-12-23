temp_dir = Application.fetch_env!(:mirror_neuron, :temp_dir)
System.put_env("MN_TEMP_DIR", temp_dir)
File.mkdir_p!(temp_dir)

# Every component targets Python 3.12, but macOS puts an older `python3` first on PATH.
python =
  System.find_executable("python3.12") || raise "Python 3.12 is required to run these tests"

python_bin = Path.join(temp_dir, "python-bin")
File.mkdir_p!(python_bin)
File.rm(Path.join(python_bin, "python3"))
File.ln_s!(python, Path.join(python_bin, "python3"))
System.put_env("PATH", python_bin <> ":" <> System.fetch_env!("PATH"))

# Core's production runtime always has a node-local native SDK sidecar. Keep
# component tests deterministic while still exercising the ownership calls
# added to cancellation and runner cleanup: individual boundary tests replace
# this client when they need to assert a failure or exact wire payload.
System.put_env(
  "MN_NATIVE_SDK_GRPC_TARGET",
  System.get_env("MN_NATIVE_SDK_GRPC_TARGET") || "127.0.0.1:55052"
)

Application.put_env(
  :mirror_neuron,
  :native_sdk_grpc_native_resource_client,
  fn _target, request, _timeout ->
    attrs = Jason.decode!(request.resource_json)

    result =
      case attrs["operation"] do
        "register" ->
          external_id = attrs["external_id"] || "resource"
          %{"resource_id" => "test-native-resource:#{external_id}", "errors" => []}

        _operation ->
          %{"removed_count" => 0, "errors" => []}
      end

    {:ok,
     %Mirrorneuron.Cluster.V1.SetResourceResponse{
       resource_json: Jason.encode!(result),
       version: 1
     }}
  end
)

# Most tests cover the runners themselves. `:sandbox` tests use the launcher
# that the Core image installs. MN_TEST_SANDBOX=1 uses it for every test.
if System.get_env("MN_TEST_SANDBOX") == "1" do
  ExUnit.configure(exclude: [:host_pid])
else
  Application.put_env(:mirror_neuron, :sandbox_launcher, [
    Path.expand("support/passthrough_launcher.sh", __DIR__)
  ])
end

# Environments that install it (mn_test) set MN_TEST_REQUIRE_SANDBOX=1 so its
# absence fails instead.
unless File.exists?("/opt/mn-sandbox/launcher.mjs") do
  if System.get_env("MN_TEST_REQUIRE_SANDBOX") == "1",
    do: raise("The sandbox launcher is required (MN_TEST_REQUIRE_SANDBOX=1) but is not installed")

  IO.puts("Excluding :sandbox tests: this host has no /opt/mn-sandbox/launcher.mjs")
  ExUnit.configure(exclude: [:sandbox])
end

Code.require_file("support/runtime_case.exs", __DIR__)
Code.require_file("support/scheduler_case.ex", __DIR__)
Code.require_file("support/workflow_ledger_case.ex", __DIR__)
Code.require_file("support/auto_fix_case.ex", __DIR__)
Code.require_file("support/dynamic_workflow_case.ex", __DIR__)
Code.require_file("support/redis_store_case.ex", __DIR__)
Code.require_file("support/runtime/bundle_runners.ex", __DIR__)
Code.require_file("support/runtime/stream_runners.ex", __DIR__)
Code.require_file("support/runtime/restart_runners.ex", __DIR__)
Code.require_file("support/runtime/service_runners.ex", __DIR__)
Code.require_file("support/runtime/workflow_agents.ex", __DIR__)
Code.require_file("support/runtime/auto_fix_runners.ex", __DIR__)
Code.require_file("support/runtime/manifests.ex", __DIR__)
Code.require_file("support/runtime/helpers.ex", __DIR__)
Code.require_file("support/runtime_execution_case.ex", __DIR__)
Code.require_file("support/runtime_flow_case.ex", __DIR__)
Code.require_file("support/runtime_control_case.ex", __DIR__)
Code.require_file("support/reconciliation_case.ex", __DIR__)
Code.require_file("support/native_runner_case.ex", __DIR__)
Code.require_file("support/docker_worker_case.ex", __DIR__)
Code.require_file("support/manifest_case.ex", __DIR__)
Code.require_file("support/model_services_case.ex", __DIR__)
Code.require_file("support/hardware_case.ex", __DIR__)
Code.require_file("support/federation_registry_case.ex", __DIR__)
Code.require_file("support/monitor_case.ex", __DIR__)
Code.require_file("support/grpc_cluster_case.ex", __DIR__)
Code.require_file("support/grpc_runtime_case.ex", __DIR__)
ExUnit.start()
