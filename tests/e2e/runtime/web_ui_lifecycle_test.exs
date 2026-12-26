defmodule MirrorNeuron.Runtime.WebUiLifecycleTest do
  @moduledoc """
  A blueprint's own web UI is a service tagged `web_ui`. Clients open it only while
  discovery returns it as passing, so these tests follow that answer through a run.
  The page is a real listener on the port that the scheduler reserved.
  """
  use MirrorNeuron.RuntimeExecutionCase, async: false

  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Runtime.LocalRecovery
  alias MirrorNeuron.RuntimeTest.LongSleepRunner
  alias MirrorNeuron.ServiceMonitor
  alias MirrorNeuron.ServiceRegistry

  defmodule FinishOnSignal do
    @moduledoc "Runs until the test tells it how the work ends."
    def run(_payload, _config, _opts) do
      send(__MODULE__, {:working, self()})

      receive do
        :complete ->
          {:ok,
           %{
             "sandbox_name" => "web-ui",
             "exit_code" => 0,
             "stdout" => Jason.encode!(%{"complete_run" => %{"done" => true}}),
             "stderr" => "",
             "logs" => ""
           }}

        :fail ->
          {:error, %{"error" => "the worker failed", "exit_code" => 1}}
      end
    end
  end

  test "the page is published only while it answers" do
    job_id = start_job(LongSleepRunner)
    service = registration(job_id)

    # The worker is running, but nothing listens on its port yet.
    assert service["status"] == "warning"
    assert published(job_id) == []
    check()
    assert published(job_id) == []

    page = open_page(service["port"])
    wait_until(fn -> check() == :ok and published(job_id) == [service["port"]] end, 5_000)

    close_page(page)
    wait_until(fn -> check() == :ok and published(job_id) == [] end, 5_000)
    assert running_status?(job_id)

    # The same worker can bring its page back without a new run.
    open_page(service["port"])
    wait_until(fn -> check() == :ok and published(job_id) == [service["port"]] end, 5_000)

    {:ok, events} = MirrorNeuron.events(job_id)
    changes = for %{"type" => "service_health_changed"} = event <- events, do: event["status"]
    assert Enum.take(changes, -3) == ["passing", "critical", "passing"]
  end

  test "pause withdraws the page and resume waits for it to answer again" do
    job_id = start_job(LongSleepRunner)
    page = open_page(registration(job_id)["port"])
    wait_until(fn -> check() == :ok and published(job_id) != [] end, 5_000)

    assert {:ok, reply} = MirrorNeuron.pause(job_id)
    assert reply in ["paused", "pause_pending"]
    # Withdrawn before pause returns, although the page itself still answers.
    assert registrations(job_id) == []
    check()
    assert registrations(job_id) == []

    wait_until(
      fn ->
        match?({:ok, %{"pause_cleanup_status" => "complete"}}, RedisStore.fetch_job(job_id))
      end,
      5_000
    )

    close_page(page)
    assert {:ok, "resumed"} = MirrorNeuron.resume(job_id)

    # The health that was recorded before the pause does not carry over.
    resumed = registration(job_id)
    assert resumed["status"] == "warning"
    check()
    assert published(job_id) == []

    open_page(resumed["port"])
    wait_until(fn -> check() == :ok and published(job_id) == [resumed["port"]] end, 5_000)
  end

  test "a restarted worker does not inherit the page of the lost one" do
    job_id = start_job(LongSleepRunner)
    page = open_page(registration(job_id)["port"])
    wait_until(fn -> check() == :ok and published(job_id) != [] end, 5_000)

    [{worker, _}] =
      Horde.Registry.lookup(MirrorNeuron.DistributedRegistry, {:agent, job_id, "worker"})

    close_page(page)
    Process.exit(worker, :kill)
    # Losing a worker that is safe to retry restarts the run as a new attempt.
    wait_until(fn -> attempt_running?(job_id, 2) end, 12_000)

    restarted = registration(job_id)
    assert restarted["status"] == "warning"
    assert published(job_id) == []

    open_page(restarted["port"])
    wait_until(fn -> check() == :ok and published(job_id) == [restarted["port"]] end, 5_000)
  end

  test "a crash that needs a person to review it withdraws the page" do
    Process.register(self(), FinishOnSignal)
    job_id = start_job(FinishOnSignal, type: "batch", safe_to_retry: false)
    open_page(registration(job_id)["port"])
    wait_until(fn -> check() == :ok and published(job_id) != [] end, 5_000)

    assert_receive {:working, worker}, 5_000
    send(worker, :fail)

    # The run is paused, not failed. The periodic recovery scan withdraws its page.
    wait_until(
      fn -> match?({:ok, %{"status" => "paused"}}, MirrorNeuron.inspect_job(job_id)) end,
      5_000
    )

    assert {:ok, _} = LocalRecovery.recover_unfinished_jobs()
    assert registrations(job_id) == []
    check()
    assert registrations(job_id) == []
  end

  for {ending, status} <- [complete: "completed", fail: "failed", cancel: "cancelled"] do
    test "a run that ends as #{status} leaves no page behind" do
      Process.register(self(), FinishOnSignal)
      job_id = start_job(FinishOnSignal, type: "batch", restarts: 0)
      open_page(registration(job_id)["port"])
      wait_until(fn -> check() == :ok and published(job_id) != [] end, 5_000)

      assert_receive {:working, worker}, 5_000

      case unquote(ending) do
        :cancel -> assert {:ok, _} = MirrorNeuron.cancel(job_id)
        signal -> send(worker, signal)
      end

      assert {:ok, %{"status" => unquote(status)}} = MirrorNeuron.wait_for_job(job_id, 12_000)
      assert registrations(job_id) == []

      # The listener outlives the run here. A later check must not list it again.
      check()
      assert registrations(job_id) == []
    end
  end

  defp start_job(runner, options \\ []) do
    manifest = %{
      "manifest_version" => "1.0",
      "graph_id" => "web_ui_lifecycle",
      "type" => Keyword.get(options, :type, "service"),
      "entrypoints" => ["worker"],
      "initial_inputs" => %{"worker" => [%{}]},
      "nodes" => [
        %{
          "node_id" => "worker",
          "agent_type" => "executor",
          "role" => "root_coordinator",
          "config" => %{
            "runner_module" => runner,
            "output_message_type" => nil,
            "max_attempts" => 1,
            "safe_to_retry" => Keyword.get(options, :safe_to_retry, true)
          },
          "resources" => %{
            "ports" => [%{"label" => "web_ui", "port" => "auto", "protocol" => "http"}]
          },
          "services" => [
            %{
              "name" => "example-web-ui",
              "address" => "127.0.0.1",
              "port" => "${env.MN_PORT_WEB_UI}",
              "tags" => ["web_ui"],
              "checks" => [
                %{
                  "name" => "http-ready",
                  "type" => "http",
                  "path" => "/healthz",
                  "timeout_ms" => 1_000
                }
              ]
            }
          ]
        }
      ],
      "edges" => [],
      # A page's companion port, declared by the job instead of its worker.
      "services" => [
        %{
          "name" => "example-video",
          "address" => "127.0.0.1",
          "port" => 9,
          "tags" => ["web_ui_proxy"]
        }
      ],
      "policies" => %{
        "recovery_mode" => "local_restart",
        "restart" => %{
          "attempts" => Keyword.get(options, :restarts, 1),
          "interval_ms" => 60_000,
          "delay_ms" => 1,
          "delay_function" => "constant",
          "max_delay_ms" => 1,
          "mode" => "fail"
        },
        "reschedule" => %{"attempts" => 0}
      }
    }

    assert {:ok, job_id} = run_manifest(manifest, await: false)
    cleanup_job_on_exit(job_id)
    wait_until(fn -> running_status?(job_id) end, 5_000)
    job_id
  end

  defp check, do: ServiceMonitor.refresh_services()

  # The same question that `mn-sdk` asks to resolve a job's web UI.
  defp published(job_id) do
    {:ok, services} = ServiceRegistry.list(job_id: job_id, passing_only: true, tags: ["web_ui"])
    Enum.map(services, & &1["port"])
  end

  defp registrations(job_id) do
    {:ok, services} = ServiceRegistry.list(job_id: job_id, include_candidates: true)
    services
  end

  defp registration(job_id) do
    services = Enum.sort_by(registrations(job_id), & &1["name"])
    assert [%{"name" => "example-video"}, %{"name" => "example-web-ui"} = service] = services
    service
  end

  defp open_page(port) do
    options = [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]
    {:ok, listener} = :gen_tcp.listen(port, options)
    start_supervised!({Task, fn -> serve(listener) end}, id: listener)
    :ok = :gen_tcp.controlling_process(listener, self())
    listener
  end

  defp close_page(listener), do: :ok = :gen_tcp.close(listener)

  defp serve(listener) do
    with {:ok, socket} <- :gen_tcp.accept(listener) do
      _ = :gen_tcp.recv(socket, 0, 1_000)

      :gen_tcp.send(
        socket,
        "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok"
      )

      :gen_tcp.close(socket)
      serve(listener)
    end
  end
end
