defmodule MirrorNeuron.Runtime.JobRelocationBoundaryTest do
  use MirrorNeuron.RuntimeCase, async: false

  alias MirrorNeuron.{JobData, Runtime}
  alias MirrorNeuron.Backup.DurableJob
  alias MirrorNeuron.Cluster.FederationRegistry
  alias MirrorNeuron.Persistence.RedisStore
  alias MirrorNeuron.Runtime.{JobRelocation, StableJob}
  alias Mirrorneuron.Job.V1.{JobBackupChunk, JobRelocationRequest, JsonResponse}

  @peer "runtime@relocation-fixture"
  @peer_token "relocation-fixture-credential"

  defmodule Peer do
    use GRPC.Server, service: Mirrorneuron.Job.V1.JobService.Service

    def relocate_job(request, stream) do
      {token, handler} = Agent.get(__MODULE__, & &1)

      unless MirrorNeuron.Grpc.Auth.authorized?(stream, token),
        do: raise(GRPC.RPCError, status: :unauthenticated, message: "bad fixture credential")

      %JsonResponse{version: 1, result_json: Jason.encode!(handler.(request))}
    end
  end

  setup %{root: root} do
    MirrorNeuron.RuntimeFixtures.Helpers.override_env("MN_HOME", Path.join(root, "mn-home"))
    MirrorNeuron.RedisStoreCase.suspend_process(MirrorNeuron.Cluster.FederationMonitor)
    initial = fn -> {@peer_token, fn _ -> %{} end} end
    start_supervised!(%{id: Peer, start: {Agent, :start_link, [initial, [name: Peer]]}})
    {:ok, _pid, port} = GRPC.Server.start(Peer, 0, ip: {127, 0, 0, 1})
    on_exit(fn -> GRPC.Server.stop(Peer) end)

    assert {:ok, _, "registered"} =
             FederationRegistry.register(
               @peer,
               %{
                 "grpc_host" => "127.0.0.1",
                 "grpc_port" => port,
                 "coordination_store" => %{"identity" => "peer-has-a-distinct-store"}
               },
               @peer_token
             )

    :ok
  end

  test "move fences writes before staging and commits the destination before activation", %{
    id: id,
    root: root
  } do
    create_job(id, root)
    owner = to_string(node())
    forward = relocation(id, owner, @peer)
    transfer = forward.transfer_id

    assert {:error, :relocation_target_is_owner} =
             JobRelocation.command(%{forward | target_node: owner})

    assert {:ok, schedule} = MirrorNeuron.create_job_schedule(id, future_schedule(true))
    assert {:error, :pause_schedules_before_relocation} = JobRelocation.command(forward)
    assert {:ok, _} = MirrorNeuron.pause_schedule(schedule["schedule_id"])

    # A stale receipt must not commit ownership.
    peer_replies(fn %JobRelocationRequest{action: "stage"} ->
      %{
        "job_id" => id,
        "status" => "relocation_staged",
        "relocation" => %{"transfer_id" => "stale"}
      }
    end)

    assert {:error, :invalid_relocation_state} = JobRelocation.command(forward)

    assert {:ok,
            %{
              "status" => "relocating",
              "owner_node" => ^owner,
              "relocation" => %{"phase" => "frozen"}
            }} =
             JobRelocation.command(%{forward | action: "inspect"})

    assert {:error, _} = StableJob.update(id, %{"job_name" => "Must stay frozen"})

    inventory = export(id) |> snapshot_inventory()
    digest = JobRelocation.data_digest(inventory)

    assert {:ok, %{"relocation" => %{"phase" => "frozen", "data_sha256" => ^digest}}} =
             JobRelocation.command(%{forward | action: "inspect"})

    assert {:ok, %{"status" => "active", "relocation" => %{"phase" => "aborted"}}} =
             JobRelocation.command(%{forward | action: "abort"})

    caller = self()

    peer_replies(fn request ->
      {:ok, state} = StableJob.get(id)
      send(caller, {:peer_phase, request.action, state["status"], state["owner_node"]})
      peer_state(request, request.action)
    end)

    # A new transfer ID owns the next attempt after the explicit abort.
    next = %{forward | transfer_id: String.duplicate("b", 32)}
    refute next.transfer_id == transfer

    assert {:ok,
            %{
              "status" => "relocated",
              "owner_node" => @peer,
              "relocation" => %{"phase" => "completed"}
            }} =
             JobRelocation.command(next)

    assert_receive {:peer_phase, "stage", "relocating", ^owner}
    assert_receive {:peer_phase, "activate", "relocated", @peer}
    assert {:error, _} = RedisStore.fetch_schedule(schedule["schedule_id"])

    assert {:error, :relocation_already_committed} =
             JobRelocation.command(%{next | action: "abort"})
  end

  test "an abort during a slow export wins over its attestation", %{id: id, root: root} do
    create_job(id, root)
    move = relocation(id, to_string(node()), @peer)
    peer_replies(fn _ -> %{} end)
    assert {:error, :invalid_relocation_state} = JobRelocation.command(move)
    # What the export read before its start gate ran out.
    assert {:ok, %{"status" => "relocating"} = exporting} = StableJob.get(id)
    assert {:ok, %{"status" => "active"}} = JobRelocation.command(%{move | action: "abort"})

    assert_raise ArgumentError, "source definition changed during its export", fn ->
      JobRelocation.attest_export(exporting, %{})
    end

    assert {:ok, %{"status" => "active", "relocation" => relocation}} = StableJob.get(id)
    assert relocation["phase"] == "aborted"
    refute relocation["data_sha256"]
  end

  test "verified restore rehydrates terminal evidence and stays fenced until activation", %{
    id: id,
    root: root,
    shared: shared
  } do
    create_job(id, root)
    assert {:ok, schedule} = MirrorNeuron.create_job_schedule(id, future_schedule(false))
    run = "run-#{id}"
    staging = Path.join([shared, "submissions", run])
    File.mkdir_p!(staging)
    File.write!(Path.join(staging, "input.txt"), "staged evidence")

    assert {:ok, _} =
             RedisStore.persist_terminal_job(run, %{
               "job_id" => run,
               "run_id" => run,
               "stable_job_id" => id,
               "status" => "completed",
               "manifest" => %{
                 "metadata" => %{"mn_storage" => %{"submission_path" => staging}},
                 "inputs" => [Path.join(staging, "input.txt")]
               }
             })

    assert :ok = Runtime.EventBus.publish(run, %{type: "job_completed"})
    assert {:ok, definition} = StableJob.get(id)
    assert {:ok, _} = RedisStore.persist_job_definition(id, Map.put(definition, "run_ids", [run]))
    assert {:ok, data} = JobData.path(id)
    File.write!(Path.join(data, "important.txt"), "persistent data")

    chunks = export(id)

    inventory = snapshot_inventory(chunks)

    # Clear the source records before receiving the portable snapshot. The
    # loopback peer supplies the source attestation and commit state.
    assert {:ok, _} = StableJob.delete(id, confirmed: true)
    refute File.exists?(data)
    assert {:error, _} = RedisStore.fetch_job(run)

    owner = to_string(node())
    request = relocation(id, @peer, owner)

    journal = %{
      "transfer_id" => request.transfer_id,
      "source_node" => @peer,
      "target_node" => owner,
      "phase" => "frozen",
      "source_data_generation" => 1,
      "data_sha256" => JobRelocation.data_digest(inventory)
    }

    peer_replies(fn %JobRelocationRequest{action: "inspect"} ->
      %{"job_id" => id, "status" => "relocating", "owner_node" => @peer, "relocation" => journal}
    end)

    assert {:error, :relocation_verification_failed} =
             JobRelocation.verify_restore(id, journal, %{})

    parent = self()
    previous = Application.get_env(:mirror_neuron, :native_sdk_grpc_native_resource_client)

    Application.put_env(:mirror_neuron, :native_sdk_grpc_native_resource_client, fn target,
                                                                                    rpc,
                                                                                    timeout ->
      case Jason.decode!(rpc.resource_json) do
        %{"operation" => "stage_job_relocation"} = attrs ->
          send(parent, {:native_stage, attrs})

          {:ok,
           %Mirrorneuron.Cluster.V1.SetResourceResponse{
             resource_json: ~s({"status":"relocation_staged"}),
             version: 1
           }}

        _ ->
          previous.(target, rpc, timeout)
      end
    end)

    on_exit(fn ->
      Application.put_env(:mirror_neuron, :native_sdk_grpc_native_resource_client, previous)
    end)

    stage = %{request | action: "stage"}
    assert {:ok, %{"status" => "relocation_staged"}} = JobRelocation.command(stage)
    assert_receive {:native_stage, %{"job_id" => ^id, "relocation" => ^journal} = attrs}
    refute Map.has_key?(attrs, "prepared_manifest_json")

    options = %JobBackupChunk{
      path: "restore.json",
      data: Jason.encode!(%{"job_id" => id, "relocation" => journal}),
      mode: 0o600,
      eof: true,
      version: 1
    }

    assert {:ok,
            %{
              "status" => "relocation_staged",
              "historical_run_ids" => [^run],
              "schedule_ids" => [new_schedule]
            }} =
             DurableJob.restore(chunks ++ [options])

    refute new_schedule == schedule["schedule_id"]

    assert {:ok, %{"enabled" => false, "active_run_ids" => []}} =
             RedisStore.fetch_schedule(new_schedule)

    assert {:ok,
            %{
              "run_id" => ^run,
              "status" => "completed",
              "restored_evidence" => true,
              "manifest" => saved
            }} = RedisStore.fetch_job(run)

    assert %{"inputs" => [input]} = saved
    refute Path.dirname(input) == staging
    assert File.read!(input) == "staged evidence"
    assert File.read!(Path.join(data, "important.txt")) == "persistent data"
    assert {:ok, [%{"type" => "job_completed"}]} = RedisStore.read_events(run)

    assert {:ok, %{"status" => "relocation_staged"}} = JobRelocation.command(stage)
    assert_receive {:native_stage, %{"job_id" => ^id, "prepared_manifest_json" => prepared}}
    assert Jason.decode!(prepared)["graph_id"] == "relocation-fixture"

    activate = %{request | action: "activate"}
    assert {:error, :invalid_relocation_state} = JobRelocation.command(activate)

    peer_replies(fn %JobRelocationRequest{action: "inspect"} ->
      %{
        "job_id" => id,
        "status" => "relocated",
        "owner_node" => owner,
        "relocation" => %{journal | "phase" => "committed"}
      }
    end)

    assert {:ok, %{"status" => "active", "owner_node" => ^owner}} =
             JobRelocation.command(activate)

    assert {:ok, %{"status" => "active", "owner_node" => ^owner}} =
             JobRelocation.command(activate)
  end

  defp create_job(id, root) do
    input = MirrorNeuron.RedisStoreCase.create_bundle(root, "relocation-fixture")
    assert {:ok, %{"job_id" => ^id}} = StableJob.create(input, job_id: id)
  end

  defp future_schedule(enabled) do
    future = DateTime.utc_now() |> DateTime.add(1, :day) |> DateTime.to_iso8601()
    %{"kind" => "delayed", "run_at" => future, "enabled" => enabled}
  end

  defp relocation(id, source, target) do
    %JobRelocationRequest{
      job_id: id,
      action: "move",
      source_node: source,
      target_node: target,
      transfer_id: String.duplicate("a", 32),
      version: 1
    }
  end

  defp peer_replies(handler), do: Agent.update(Peer, fn {token, _} -> {token, handler} end)

  defp peer_state(request, action) do
    {status, phase} =
      if action == "stage", do: {"relocation_staged", "staged"}, else: {"active", "active"}

    %{
      "job_id" => request.job_id,
      "status" => status,
      "owner_node" => request.target_node,
      "relocation" =>
        Map.take(Map.from_struct(request), [:transfer_id, :source_node, :target_node])
        |> Map.put(:phase, phase)
    }
  end

  defp export(id) do
    ref = make_ref()
    assert :ok = DurableJob.export(id, &send(self(), {ref, &1}))

    Stream.repeatedly(fn ->
      receive do
        {^ref, chunk} -> chunk
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(&(not is_nil(&1)))
  end

  defp snapshot_inventory(chunks) do
    chunks
    |> Enum.filter(&(&1.path == "mn-backup.json"))
    |> Enum.map_join(& &1.data)
    |> Jason.decode!()
    |> Map.fetch!("files")
  end
end
