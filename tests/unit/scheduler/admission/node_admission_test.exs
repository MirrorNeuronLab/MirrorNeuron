defmodule MirrorNeuron.Runtime.NodeAdmissionTest do
  use ExUnit.Case, async: false

  @moduletag :blueprint_runtime
  alias MirrorNeuron.Runtime.{NodeAdmission, NodeAdmissionState}

  defmodule Node do
    def self, do: Process.get(:admission_node, :spark@test)
  end

  defmodule UnavailableStore do
    def fetch_node_admission(_node), do: {:error, :unavailable}
  end

  defmodule Store do
    use Agent

    def start_link(_),
      do:
        Agent.start_link(fn -> %{states: %{}, schedules: %{}, jobs: [], cancellations: %{}} end,
          name: __MODULE__
        )

    def fetch_node_admission(node),
      do: {:ok, Agent.get(__MODULE__, &Map.get(&1.states, node, NodeAdmissionState.new()))}

    def stop_before_next_compare(parent), do: Process.put({__MODULE__, :compare_barrier}, parent)

    def compare_node_admission(node, expected, next, witness) do
      if parent = Process.delete({__MODULE__, :compare_barrier}) do
        send(parent, {:before_compare, self(), expected})

        receive do
          :commit -> :ok
        after
          5_000 -> raise "admission compare barrier timed out"
        end
      end

      Agent.get_and_update(__MODULE__, fn data ->
        current = Map.get(data.states, node, NodeAdmissionState.new())

        cond do
          current["version"] != expected ->
            {{:error, :admission_conflict}, data}

          witness && not Enum.member?(data.jobs, elem(witness, 1)) ->
            {{:error, :admission_run_changed}, data}

          true ->
            {:ok, put_in(data, [:states, node], next)}
        end
      end)
    end

    def fetch_resource_limits, do: Agent.get(__MODULE__, &Map.get(&1, :limits, {:ok, %{}}))
    def set_policy(result), do: Agent.update(__MODULE__, &Map.put(&1, :limits, result))

    def fetch_admission_job(id) do
      with {:ok, job} <- fetch_job(id), do: {:ok, job, {id, job}}
    end

    def list_schedules, do: {:ok, Agent.get(__MODULE__, &Map.values(&1.schedules))}

    def write_queue_schedule(node, version, {id, job}, expected, attrs) do
      Agent.get_and_update(__MODULE__, fn data ->
        key = "queue_" <> id
        state = Map.get(data.states, node, NodeAdmissionState.new())

        cond do
          (job == "missing" and Enum.any?(data.jobs, &(&1["job_id"] == id))) or
              (job != "missing" and job not in data.jobs) ->
            {{:error, :admission_run_changed}, data}

          state["version"] != version or data.schedules[key] != expected ->
            {{:error, :admission_conflict}, data}

          attrs ->
            {{:ok, attrs}, put_in(data, [:schedules, key], attrs)}

          true ->
            {{:ok, nil}, %{data | schedules: Map.delete(data.schedules, key)}}
        end
      end)
    end

    def list_active_job_ids,
      do: {:ok, Agent.get(__MODULE__, &Enum.map(&1.jobs, fn j -> j["job_id"] end))}

    def put_jobs(jobs), do: Agent.update(__MODULE__, &Map.put(&1, :jobs, jobs))

    def fetch_cancellation(id) do
      case Agent.get(__MODULE__, &Map.get(&1.cancellations, id)) do
        nil -> {:error, :not_found}
        record -> {:ok, record}
      end
    end

    def put_cancellation(id, record),
      do: Agent.update(__MODULE__, &put_in(&1, [:cancellations, id], record))

    def commit_reservation(node, id),
      do:
        Agent.update(
          __MODULE__,
          &put_in(&1, [:states, node, "reservations", id, "committed"], true)
        )

    def fetch_job(id) do
      case Agent.get(__MODULE__, &Enum.find(&1.jobs, fn job -> job["job_id"] == id end)) do
        nil -> {:error, :not_found}
        job -> {:ok, job}
      end
    end

    def coordination_store_status,
      do: {:ok, %{"identity" => "test-store", "healthy" => true, "writable_primary" => true}}

    def fetch_schedule(id) do
      case Agent.get(__MODULE__, & &1.schedules[id]) do
        nil -> {:error, :not_found}
        schedule -> {:ok, schedule}
      end
    end

    def persist_schedule(id, schedule) do
      Agent.update(__MODULE__, &put_in(&1, [:schedules, id], schedule))
      {:ok, schedule}
    end

    def roundtrip do
      Agent.update(__MODULE__, fn data ->
        %{data | states: data.states |> Jason.encode!() |> Jason.decode!()}
      end)
    end
  end

  setup do
    # These tests drive reconciliation explicitly against an injected store.
    # Suspend the application timer so it cannot reclaim their deliberately
    # unpersisted submissions in the middle of a transition assertion.
    admission = Process.whereis(NodeAdmission)
    if admission, do: :sys.suspend(admission)
    on_exit(fn -> if admission && Process.alive?(admission), do: :sys.resume(admission) end)
    start_supervised!(Store)
    MirrorNeuron.Cluster.Hardware.update_snapshot(%{})
    on_exit(fn -> MirrorNeuron.Cluster.Hardware.clear_snapshot() end)

    keys = [
      :node_admission_store,
      :cluster_node_adapter,
      :coordination_store,
      :resource_limits_store
    ]

    before = Map.new(keys, &{&1, Application.get_env(:mirror_neuron, &1)})
    Application.put_env(:mirror_neuron, :node_admission_store, Store)
    Application.put_env(:mirror_neuron, :resource_limits_store, Store)
    Application.put_env(:mirror_neuron, :cluster_node_adapter, Node)
    Application.put_env(:mirror_neuron, :coordination_store, Store)

    on_exit(fn ->
      Enum.each(before, fn {key, value} ->
        if value,
          do: Application.put_env(:mirror_neuron, key, value),
          else: Application.delete_env(:mirror_neuron, key)
      end)
    end)
  end

  defp job(id),
    do: %{
      "job_id" => id,
      "stable_job_id" => "job-" <> id,
      "job_name" => id,
      "submitted_at" => "2026-10-19T12:00:00Z"
    }

  test "credential rotation revokes waiting authorization without storing credentials" do
    previous = System.get_env("MN_GRPC_AUTH_TOKEN")

    on_exit(fn ->
      if previous,
        do: System.put_env("MN_GRPC_AUTH_TOKEN", previous),
        else: System.delete_env("MN_GRPC_AUTH_TOKEN")
    end)

    System.put_env("MN_GRPC_AUTH_TOKEN", "admission-test-original")
    epoch = NodeAdmission.authority_epoch()
    refute epoch =~ "admission-test-original"
    assert NodeAdmission.authorized?(epoch)
    System.put_env("MN_GRPC_AUTH_TOKEN", "admission-test-revoked")
    refute NodeAdmission.authorized?(epoch)
  end

  test "protected starts require the native owner's resource-admission capability" do
    alias MirrorNeuron.Cluster.Hardware
    on_exit(fn -> Hardware.clear_snapshot() end)
    Hardware.update_snapshot(%{capabilities: ["resource_admission_v2"]})
    assert {:error, message} = NodeAdmission.ensure_supported()
    assert message =~ "native runtime"
    Hardware.update_snapshot(%{native_sdk_grpc: %{capabilities: ["resource_admission_v2"]}})
    assert :ok = NodeAdmission.ensure_supported()
  end

  test "federation advertises the current holder and FIFO without private request claims" do
    alias MirrorNeuron.Grpc.Handlers.ClusterHandshake

    missing_config =
      Enum.filter(
        [runtime_shared_storage_root: System.tmp_dir!()] ++ MirrorNeuron.Config.app_env!(),
        fn {key, _} ->
          Application.fetch_env(:mirror_neuron, key) == :error
        end
      )

    Application.put_all_env(mirror_neuron: missing_config)

    on_exit(fn ->
      Enum.each(missing_config, fn {key, _} -> Application.delete_env(:mirror_neuron, key) end)
    end)

    {:ok, _} = NodeAdmission.submit(job("research"))
    {:ok, _} = NodeAdmission.submit(job("litigation"))
    token = String.duplicate("a", 32)

    assert {:ok, _} =
             NodeAdmission.command(%{
               "operation" => "node_admission",
               "action" => "request_acquire",
               "run_id" => "research",
               "generation" => 1,
               "token" => token
             })

    admission = ClusterHandshake.node_advertisement_info()["admission"]
    assert admission["capability"] == "resource_admission_v2"
    assert admission["reservations"]["research"]["run_id"] == "research"
    assert Enum.map(admission["queue"], & &1["run_id"]) == ["litigation"]
    assert admission["generation"] == 1
    refute Map.has_key?(admission, "requests")
    refute Jason.encode!(admission) =~ token

    assert {:ok, _} =
             NodeAdmission.command(%{
               "operation" => "node_admission",
               "action" => "request_release",
               "token" => token
             })

    assert :ok = NodeAdmission.retire("research")
    {:ok, _} = NodeAdmission.submit(job("next"))
    refreshed = ClusterHandshake.node_advertisement_info()["admission"]
    assert refreshed["reservations"]["litigation"]["run_id"] == "litigation"
    assert refreshed["generation"] == 2

    Application.put_env(:mirror_neuron, :node_admission_store, UnavailableStore)

    assert ClusterHandshake.node_advertisement_info()["admission"] == %{
             "capability" => "resource_admission_v2",
             "state" => "unavailable"
           }
  end

  test "concurrent starts from clients produce one holder and unique durable queue entries" do
    receipts =
      1..20
      |> Task.async_stream(fn n -> NodeAdmission.submit(job("run-#{n}")) end, max_concurrency: 20)
      |> Enum.map(fn {:ok, {:ok, receipt}} -> receipt end)

    assert Enum.count(receipts, &(&1["state"] == "preparing")) == 1
    {:ok, state} = NodeAdmission.snapshot()
    assert length(state["queue"]) == 19
    assert length(Enum.uniq(Enum.map(state["queue"], & &1["run_id"]))) == 19
    id = state["reservations"] |> Map.keys() |> hd()
    assert {:ok, %{"state" => "preparing"}} = NodeAdmission.submit(job(id))
    Store.roundtrip()
    assert {:ok, ^state} = NodeAdmission.snapshot()
  end

  test "competing Jobs cannot both spend the last GPU slice under the membership gate" do
    MirrorNeuron.Cluster.Hardware.update_snapshot(MirrorNeuron.RuntimeCase.gpu_hardware())

    profile = %{
      "mode" => "shared",
      "cpu_cores" => 1,
      "memory_mb" => 512,
      "devices" => [%{"driver" => "cuda", "sharing" => "shared", "reservation_memory_mb" => 4096}]
    }

    submit = fn id ->
      job(id)
      |> Map.put("manifest", %{"policies" => %{"resource_allocation" => profile}})
      |> NodeAdmission.submit()
    end

    assert {:ok, %{"state" => "preparing"} = first} = submit.("first")
    allocation = first["allocation"]
    assert [%{"id" => "gpu-test", "reservation_memory_mb" => 4096}] = allocation["devices"]

    # Multiple native users of this Job receive the same GPU allocation.
    for token <- [String.duplicate("a", 32), String.duplicate("b", 32)] do
      assert {:ok, %{"allocation" => ^allocation}} =
               NodeAdmission.command(%{
                 "operation" => "node_admission",
                 "action" => "request_acquire",
                 "run_id" => "first",
                 "generation" => first["generation"],
                 "token" => token
               })
    end

    parent = self()

    contenders =
      for id <- ["second", "third"] do
        Task.async(fn ->
          Store.stop_before_next_compare(parent)
          send(parent, {:contender_started, self()})
          {:ok, receipt} = submit.(id)
          {id, receipt}
        end)
      end

    assert_receive {:contender_started, _}, 5_000
    assert_receive {:contender_started, _}, 5_000
    assert_receive {:before_compare, caller1, version}, 5_000
    refute_receive {:before_compare, _, _}, 100
    send(caller1, :commit)
    assert_receive {:before_compare, caller2, next_version}, 5_000
    assert next_version > version
    send(caller2, :commit)

    {started, queued} =
      contenders
      |> Task.await_many()
      |> Enum.split_with(fn {_id, receipt} -> receipt["state"] == "preparing" end)

    assert [{winner, _}] = started
    assert [{waiter, %{"state" => "queued", "position" => 1, "queue_id" => queue_id}}] = queued
    assert {:ok, state} = NodeAdmission.snapshot()
    assert MapSet.new(Map.keys(state["reservations"])) == MapSet.new(["first", winner])
    assert state["reservations"]["first"]["allocation"] == allocation
    assert state["reservations"][winner]["allocation"]["devices"] == allocation["devices"]
    assert [%{"run_id" => ^waiter}] = state["queue"]
    assert {:error, :node_requests_active} = NodeAdmission.retire("first")
    assert {:ok, %{"state" => "queued", "queue_id" => ^queue_id}} = submit.(waiter)
    assert {:ok, ^state} = NodeAdmission.snapshot()
  end

  test "removal fences new reservations until reciprocal detach finishes" do
    parent = self()

    removal =
      Task.async(fn ->
        MirrorNeuron.Grpc.RuntimeMembership.detach(
          peers: fn -> [%{"node_name" => "peer@test"}] end,
          disconnect: fn _, _ ->
            send(parent, :disconnecting)

            receive do
              :finish -> :ok
            after
              5_000 -> {:error, :timeout}
            end
          end
        )
      end)

    assert_receive :disconnecting, 5_000

    arrival =
      Task.async(fn ->
        send(parent, :submitting)
        result = NodeAdmission.submit(job("after-removal"))
        send(parent, :admitted)
        result
      end)

    try do
      assert_receive :submitting
      refute_receive :admitted, 100
      assert {:ok, %{"reservations" => reservations}} = NodeAdmission.snapshot()
      assert reservations == %{}
    after
      send(removal.pid, :finish)
    end

    assert Task.await(removal).status == 200
    assert {:ok, %{"state" => "preparing"}} = Task.await(arrival)
  end

  test "a stale discovery cannot reconstruct a cancelled or reassigned Run ahead of a new arrival" do
    {:ok, _} = NodeAdmission.submit(job("holder"))

    queued =
      job("first")
      |> Map.merge(%{"status" => "queued", "admission" => %{"owner_node" => "spark@test"}})

    parent = self()

    for {id, changed} <- [
          {"arrival-1", %{queued | "status" => "cancelled"}},
          {"arrival-2", put_in(queued, ["admission", "owner_node"], "other@test")}
        ] do
      Store.put_jobs([queued])

      caller =
        Task.async(fn ->
          Store.stop_before_next_compare(parent)
          NodeAdmission.submit(job(id))
        end)

      assert_receive {:before_compare, pid, _version}, 5_000
      Store.put_jobs([changed])
      send(pid, :commit)
      assert {:ok, %{"state" => "queued"}} = Task.await(caller)
      {:ok, state} = NodeAdmission.snapshot()
      refute Enum.any?(state["queue"], &(&1["run_id"] == "first"))
      assert state["queue"] |> List.last() |> Map.fetch!("run_id") == id
      assert {:error, :not_found} = Store.fetch_schedule("queue_first")
    end
  end

  test "an active Run missing its current reservation blocks admission" do
    active =
      job("active")
      |> Map.merge(%{"status" => "paused", "admission" => %{"owner_node" => "spark@test"}})

    Store.put_jobs([active])
    assert {:error, :missing_node_reservation} = NodeAdmission.submit(job("arrival"))
    assert {:ok, %{"reservations" => %{}}} = NodeAdmission.snapshot()
  end

  test "a sweep keeps none of the saved runs it reads" do
    manifest = %{"nodes" => Enum.map(1..50_000, &%{"node_id" => "node-#{&1}"})}

    Store.put_jobs(
      for id <- 1..4 do
        Map.merge(job("finished-#{id}"), %{"status" => "completed", "manifest" => manifest})
      end
    )

    # Started without its registered name, beside the application's own.
    {:ok, pid} = GenServer.start_link(NodeAdmission, [])
    assert %{failure: nil} = :sys.get_state(pid)
    assert {:memory, bytes} = Process.info(pid, :memory)
    assert bytes < 1_000_000
  end

  test "absent resource policy defaults, outages deny new work and cleanup remains live" do
    MirrorNeuron.Cluster.Hardware.update_snapshot(%{
      cpu: %{logical_processors: 4},
      memory: %{total_mb: 4096, available_mb: 4096},
      disk: %{total_mb: 8192, available_mb: 8192}
    })

    submit = fn id ->
      profile = %{"mode" => "shared", "cpu_cores" => 2, "memory_mb" => 128}

      NodeAdmission.submit(
        Map.put(job(id), "manifest", %{"policies" => %{"resource_allocation" => profile}})
      )
    end

    Store.set_policy({:ok, %{"cpu" => 25, "memory" => 25}})
    assert {:ok, %{"state" => "preparing"}} = submit.("shared-host")
    Store.set_policy({:error, :not_found})
    assert {:ok, %{"state" => "preparing"}} = submit.("held")
    {:ok, before} = NodeAdmission.snapshot()

    for outage <- [{:error, :unavailable}, {:ok, %{"cpu" => "broken"}}] do
      Store.set_policy(outage)
      assert {:error, :node_admission_unavailable} = submit.("refused")
      assert {:ok, ^before} = NodeAdmission.snapshot()
    end

    assert :ok = NodeAdmission.retire("held")
    Store.set_policy({:ok, %{"cpu" => 50}})
    assert {:ok, %{"state" => "preparing"}} = submit.("after-recovery")
  end

  test "A and B on Spark, C on another PC, and B becomes the sole holder after A drains" do
    {:ok, _} = NodeAdmission.submit(job("a"))
    {:ok, receipt} = NodeAdmission.submit(job("b"))
    assert receipt["position"] == 1
    assert receipt["owner_node"] == "spark@test"
    Process.put(:admission_node, :other@test)
    assert {:ok, %{"state" => "preparing"}} = NodeAdmission.submit(job("c"))
    Process.put(:admission_node, :spark@test)
    token = String.duplicate("a", 32)

    assert {:ok, _} =
             NodeAdmission.command(%{
               "operation" => "node_admission",
               "action" => "request_acquire",
               "run_id" => "a",
               "generation" => 1,
               "token" => token
             })

    assert {:error, :node_requests_active} = NodeAdmission.retire("a")

    assert {:error, :node_reserved} =
             NodeAdmission.command(%{
               "operation" => "node_admission",
               "action" => "request_acquire",
               "run_id" => "b",
               "token" => String.duplicate("b", 32)
             })

    assert {:ok, _} =
             NodeAdmission.command(%{
               "operation" => "node_admission",
               "action" => "request_release",
               "token" => token
             })

    assert :ok = NodeAdmission.retire("a")
    {:ok, next} = NodeAdmission.submit(job("d"))
    assert next["position"] == 1
    {:ok, state} = NodeAdmission.snapshot()
    assert state["reservations"] |> Map.keys() |> hd() == "b"

    assert NodeAdmission.run(
             %{"node_admission_owner" => "spark@test", "node_admission_generation" => 1},
             "b",
             fn -> :started end
           ) == {:error, "This PC is not reserved for this run."}

    assert NodeAdmission.run(
             %{"node_admission_owner" => "spark@test", "node_admission_generation" => 2},
             "b",
             fn -> :started end
           ) == :started

    Process.put(:admission_node, :other@test)
    assert {:ok, %{"reservations" => %{"c" => %{"run_id" => "c"}}}} = NodeAdmission.snapshot()
  end

  test "a remote run's authoritative owner overrides historical placements on this PC" do
    remote = %{
      "job_id" => "remote-run",
      "status" => "running",
      "admission" => %{"owner_node" => "other@test"},
      "scheduler" => %{"placements" => [%{"node" => "spark@test"}]}
    }

    Store.put_jobs([remote])
    assert {:ok, %{"state" => "preparing"}} = NodeAdmission.submit(job("local"))
    {:ok, state} = NodeAdmission.snapshot()
    assert Map.keys(state["reservations"]) == ["local"]

    assert :ok = NodeAdmission.retire("local")
    Store.put_jobs([Map.delete(remote, "admission")])
    assert {:ok, %{"state" => "preparing"}} = NodeAdmission.submit(job("next"))
  end

  test "a retired run releases its committed reservation only with local cancellation proof" do
    run = "retired-service"
    assert {:ok, %{"state" => "preparing"}} = NodeAdmission.submit(job(run))
    Store.commit_reservation("spark@test", run)

    receipt = %{
      "status" => "acknowledged",
      "public_cleared_at" => "2026-11-04T14:00:00Z",
      "fence_epoch" => 2,
      "acknowledged_nodes" => ["spark@test"]
    }

    for unconfirmed <- [
          nil,
          Map.put(receipt, "status", "pending"),
          Map.delete(receipt, "public_cleared_at"),
          Map.put(receipt, "acknowledged_nodes", ["other@test"])
        ] do
      Store.put_cancellation(run, unconfirmed)
      NodeAdmission.reconcile()
      assert {:ok, state} = NodeAdmission.snapshot()
      assert state["reservations"][run]["cleanup_state"] == "pending"
    end

    Store.put_cancellation(run, receipt)
    NodeAdmission.reconcile()
    assert {:ok, state} = NodeAdmission.snapshot()
    refute Map.has_key?(state["reservations"], run)
    assert {:ok, %{"state" => "preparing"}} = NodeAdmission.submit(job("next"))
  end

  test "admission accepts a stored wire manifest without treating string keys as struct fields" do
    manifest = %{
      "apiVersion" => "mn.workflow/v1",
      "kind" => "Workflow",
      "manifest_version" => "1.0",
      "graph_id" => "stored-admission",
      "entrypoints" => ["worker"],
      "requirements" => %{
        "gpu" => %{"enforcement" => "hard", "min_count" => 1, "min_memory_mb" => 49152}
      },
      "flow" => %{
        "nodes" => [
          %{"node_id" => "worker", "agent_type" => "router", "role" => "root", "config" => %{}}
        ],
        "edges" => []
      }
    }

    assert {:ok, %{"status" => "not_runnable"}} = NodeAdmission.check(manifest)
    assert {:error, _} = NodeAdmission.check(%{"invalid" => "stored manifest"})
  end
end
