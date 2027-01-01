defmodule MirrorNeuron.Cluster.FederatedJobRoutingTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Cluster.FederatedJobRouting

  test "a known projected owner avoids discovery for both jobs and runs" do
    for resolve <- [&FederatedJobRouting.job_owner/2, &FederatedJobRouting.run_owner/2] do
      assert resolve.("item",
               local_lookup: fn "item" -> {:error, :not_found} end,
               projection_owner: fn "item" -> "owner@test" end,
               discover_owner: fn _ -> flunk("unnecessary federation request") end
             ) == "owner@test"
    end
  end

  test "local relocation wins over stale projected ownership" do
    assert FederatedJobRouting.job_owner("moved",
             local_lookup: fn "moved" ->
               {:ok, %{"status" => "relocated", "owner_node" => "new@test"}}
             end,
             projection_owner: fn _ -> "old@test" end,
             discover_owner: fn _ -> flunk("authoritative relocation is already known") end
           ) == "new@test"
  end

  test "a relocated source redirects the job but keeps historical runs local" do
    assert FederatedJobRouting.job_owner("job-moved",
             local_lookup: fn _ ->
               {:ok, %{"status" => "relocated", "owner_node" => "target@pc"}}
             end
           ) == "target@pc"

    assert FederatedJobRouting.run_owner("old-run",
             local_lookup: fn _ -> {:ok, %{"status" => "completed"}} end
           ) == nil
  end

  test "keeps a locally owned job local" do
    owner =
      FederatedJobRouting.job_owner("job-local",
        local_lookup: fn "job-local" -> {:ok, %{}} end,
        projection_owner: fn _job_id -> flunk("local jobs must not use a projection") end,
        discover_owner: fn _job_id -> flunk("local jobs must not be discovered remotely") end
      )

    assert owner == nil
  end

  test "discovers a connected job owner when no projection has been synced yet" do
    assert FederatedJobRouting.job_owner("job-remote",
             local_lookup: fn "job-remote" -> {:error, :not_found} end,
             projection_owner: fn "job-remote" -> nil end,
             discover_owner: fn "job-remote" -> "mirror_neuron@spark" end
           ) == "mirror_neuron@spark"
  end

  test "discovers a run owner independently from its durable job definition" do
    assert FederatedJobRouting.run_owner("run-remote",
             local_lookup: fn "run-remote" -> {:error, :not_found} end,
             projection_owner: fn "run-remote" -> nil end,
             discover_owner: fn "run-remote" -> "mirror_neuron@spark" end
           ) == "mirror_neuron@spark"
  end
end
