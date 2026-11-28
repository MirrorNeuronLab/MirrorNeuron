defmodule MirrorNeuron.Grpc.Handlers.Job.RemoteTest do
  use MirrorNeuron.FederationRegistryCase, async: false
  alias MirrorNeuron.Cluster.FederationRegistry
  alias MirrorNeuron.Grpc.Handlers.Job.Remote

  test "a second federation hop is rejected before any connection attempt" do
    error =
      assert_raise GRPC.RPCError, fn ->
        Remote.forward_call("unused@unreachable", :get_job, %{}, %{
          metadata: %{"x-mn-federation-hop" => "1"}
        })
      end

    assert error.status == GRPC.Status.failed_precondition()
    assert error.message =~ "MN_FEDERATION_LOOP"
  end

  test "confirmed offline owners serve cached reads and preserve run pagination" do
    owner = "mirror_neuron@peer"
    {:ok, _, _} = FederationRegistry.register(owner, peer_info(), "scoped")
    {:ok, _, _} = FederationRegistry.put_projection(owner, [%{"job_id" => "j"}])

    {:ok, _, _} =
      FederationRegistry.put_run_projections(owner, [
        %{"job_id" => "j", "run_id" => "a"},
        %{"job_id" => "j", "run_id" => "b"},
        %{"job_id" => "other", "run_id" => "c"}
      ])

    {:ok, _, _} = FederationRegistry.mark_unavailable(owner)
    stream = %{metadata: %{}}

    for {id, method} <- [{"j", :get_job}, {"a", :get_run}] do
      response = Remote.remote_read(id, fn _ -> owner end, method, %{}, stream)

      assert %{"projection_stale" => true, "owner_available" => false} =
               Jason.decode!(response.result_json)
    end

    request = %{job_id: "j", page_size: 1, page_token: ""}
    first = Remote.remote_runs_read(owner, request, stream)
    assert %{"items" => [%{"run_id" => "a"}]} = Jason.decode!(first.result_json)
    assert first.next_page_token != ""
    last = Remote.remote_runs_read(owner, %{request | page_token: first.next_page_token}, stream)

    assert %{"items" => [%{"run_id" => "b"}], "next_page_token" => nil} =
             Jason.decode!(last.result_json)

    missing =
      assert_raise GRPC.RPCError, fn ->
        Remote.remote_read("unknown", fn _ -> owner end, :get_run, %{}, stream)
      end

    assert missing.status == GRPC.Status.unavailable()

    loop_error =
      assert_raise GRPC.RPCError, fn ->
        Remote.remote_runs_read(owner, request, %{metadata: %{"x-mn-federation-hop" => "1"}})
      end

    assert loop_error.status == GRPC.Status.failed_precondition()
  end
end
