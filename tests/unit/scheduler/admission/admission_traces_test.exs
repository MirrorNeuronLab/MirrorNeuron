defmodule MirrorNeuron.Runtime.AdmissionTracesTest do
  use ExUnit.Case, async: true
  alias MirrorNeuron.Runtime.NodeAdmissionState, as: Ledger

  @capacity %{
    "resources" => %{"cpu_cores" => 4, "memory_mb" => 8, "disk_mb" => 1024},
    "available" => %{"memory_mb" => 8, "disk_mb" => 1024},
    "devices" => [],
    "gpu_ratio" => 1,
    "managed_usage" => %{}
  }

  @demand %{"cpu" => {3, 1}, "balanced" => {2, 4}, "ram" => {1, 7}, "tiny" => {1, 1}}
  # CPU/RAM are shared eligibility limits. Disk and listener bindings are reserved.
  @disk %{"cpu" => 256, "balanced" => 512, "ram" => 896, "tiny" => 128}
  @port %{"cpu" => 8080, "balanced" => 8081, "ram" => 8082, "tiny" => 8080}

  defp entry(id) do
    {cpu, mb} = @demand[id]

    %{
      "run_id" => id,
      "job_name" => id,
      "capacity" => @capacity,
      "request" => %{
        "mode" => "shared",
        "cpu_cores" => cpu,
        "memory_mb" => mb,
        "disk_mb" => @disk[id],
        "ports" => [
          %{
            "label" => "service",
            "port" => @port[id],
            "protocol" => if(id == "cpu", do: "http", else: "tcp")
          }
        ],
        "devices" => []
      }
    }
  end

  defp orders([]), do: [[]]
  defp orders(items), do: for(x <- items, tail <- orders(List.delete(items, x)), do: [x | tail])

  defp check_accounting(state, remaining) do
    active = Map.keys(state["reservations"])
    waiting = Enum.map(state["queue"], & &1["run_id"])
    assert Enum.sort(active ++ waiting) == Enum.sort(remaining)
    assert Enum.sum(for id <- active, do: @disk[id]) <= 1024
    ports = Enum.map(active, &@port[&1])
    assert Enum.uniq(ports) == ports

    for id <- active do
      resources = state["reservations"][id]["allocation"]["resources"]
      assert resources["disk_mb"] == @disk[id]
      assert [port] = state["reservations"][id]["allocation"]["ports"]
      assert port["port"] == @port[id]
      assert {resources["cpu_cores"], resources["memory_mb"]} == @demand[id]
    end

    assert Enum.uniq_by(Map.values(state["reservations"]), & &1["generation"]) |> length() ==
             length(active)
  end

  test "every arrival and completion preference preserves capacity and drains after recovery" do
    permutations = orders(Map.keys(@demand))
    assert length(permutations) == 24

    for arrivals <- permutations do
      {state, _} =
        Enum.reduce(arrivals, {Ledger.new(), []}, fn id, {state, ids} ->
          attrs = entry(id)
          assert {:ok, next, receipt} = Ledger.transition(state, "submit", attrs)
          assert {:ok, ^next, ^receipt} = Ledger.transition(next, "submit", attrs)
          check_accounting(next, [id | ids])
          {next, [id | ids]}
        end)

      for preference <- permutations do
        final =
          Enum.reduce(1..4, {state, preference}, fn _, {state, ids} ->
            assert {:ok, restored} =
                     state |> Jason.encode!() |> Jason.decode!() |> Ledger.decode()

            id = Enum.find(ids, &Map.has_key?(restored["reservations"], &1))
            assert id, "admission stalled for #{inspect({arrivals, preference, ids})}"
            attrs = Map.take(restored["reservations"][id], ["run_id", "generation"])
            assert {:ok, released, _} = Ledger.transition(restored, "release", attrs)

            assert {:ok, next, _} =
                     Ledger.transition(released, "promote", %{"capacity" => @capacity})

            remaining = List.delete(ids, id)
            check_accounting(next, remaining)
            {next, remaining}
          end)

        assert {%{"generation" => 4, "queue" => [], "reservations" => empty}, []} = final
        assert empty == %{}
      end
    end
  end

  test "an in-flight request fences every removal path through restart and token replay" do
    {:ok, held, _} = Ledger.transition(Ledger.new(), "submit", entry("cpu"))
    fence = %{"run_id" => "cpu", "generation" => 1}
    request = Map.put(fence, "token", String.duplicate("e", 32))
    {:ok, active, receipt} = Ledger.transition(held, "request_acquire", request)
    assert {:ok, restored} = active |> Jason.encode!() |> Jason.decode!() |> Ledger.decode()
    assert {:ok, ^restored, ^receipt} = Ledger.transition(restored, "request_acquire", request)

    for {op, attrs} <- [
          {"release", fence},
          {"cancel", Map.put(fence, "before_start", true)},
          {"defer", Map.put(fence, "not_before", "2040-01-01T00:00:00Z")}
        ] do
      assert {:error, :node_requests_active} = Ledger.transition(restored, op, attrs)
    end

    assert {:error, :stale_node_reservation} =
             Ledger.transition(restored, "request_release", %{request | "run_id" => "tiny"})

    assert {:ok, drained, _} = Ledger.transition(restored, "request_release", request)
    assert {:ok, ^drained, _} = Ledger.transition(drained, "request_release", request)
    assert {:ok, free, _} = Ledger.transition(drained, "release", fence)
    assert {:ok, reused, %{"generation" => 2}} = Ledger.transition(free, "submit", entry("cpu"))

    for op <- ~w(commit cleanup_pending release request_acquire) do
      assert {:error, :stale_node_reservation} = Ledger.transition(reused, op, request)
    end
  end
end
