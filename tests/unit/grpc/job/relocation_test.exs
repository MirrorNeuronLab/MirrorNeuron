defmodule MirrorNeuron.Grpc.Handlers.Job.RelocationTest do
  use MirrorNeuron.RedisStoreCase, async: false

  alias MirrorNeuron.Grpc.Handlers.Job.Relocation
  alias MirrorNeuron.Persistence.RedisStore
  alias Mirrorneuron.Job.V1.{JobRelocationRequest, JsonResponse}

  @owner "runtime@destination"
  @forwarded %{metadata: %{"x-mn-federation-hop" => "1"}}

  setup %{namespace: id} do
    request = %JobRelocationRequest{
      job_id: id,
      action: "inspect",
      version: 1,
      target_node: @owner,
      transfer_id: String.duplicate("a", 32)
    }

    journal = %{
      "phase" => "committed",
      "target_node" => @owner,
      "transfer_id" => request.transfer_id
    }

    assert {:ok, saved} =
             RedisStore.persist_job_definition(id, %{
               "revision" => 3,
               "status" => "relocated",
               "owner_node" => @owner,
               "relocation" => journal,
               "manifest" => %{"private" => "private data"}
             })

    {:ok, request: request, journal: journal, saved: saved}
  end

  test "inspection reads the physical source journal without redirecting or leaking the manifest",
       %{request: request, journal: journal} do
    assert %JsonResponse{result_json: json} = Relocation.relocate_job(request, @forwarded)

    assert Jason.decode!(json) == %{
             "job_id" => request.job_id,
             "status" => "relocated",
             "owner_node" => @owner,
             "relocation" => journal
           }
  end

  test "abort at the committed destination is rejected locally and leaves the source intact",
       %{request: request, saved: saved} do
    error =
      assert_raise GRPC.RPCError, fn ->
        Relocation.relocate_job(%{request | action: "abort"}, @forwarded)
      end

    assert error.status == GRPC.Status.failed_precondition()
    assert error.message =~ "relocation_already_committed"
    assert {:ok, ^saved} = RedisStore.fetch_job_definition(request.job_id)
  end

  test "a new move or abort cannot pass through a second owner", %{request: request} do
    for action <- ["move", "abort"] do
      error =
        assert_raise GRPC.RPCError, fn ->
          Relocation.relocate_job(
            %{request | action: action, target_node: "runtime@other"},
            @forwarded
          )
        end

      assert error.status == GRPC.Status.failed_precondition()
      assert error.message =~ "MN_FEDERATION_LOOP"
    end
  end

  test "malformed transfer phases fail validation on the addressed node", %{
    request: request,
    saved: saved
  } do
    for action <- ["stage", "activate", "unknown"] do
      error =
        assert_raise GRPC.RPCError, fn ->
          Relocation.relocate_job(
            %{request | action: action, target_node: "", transfer_id: ""},
            @forwarded
          )
        end

      assert error.status == GRPC.Status.invalid_argument()
      assert {:ok, ^saved} = RedisStore.fetch_job_definition(request.job_id)
    end
  end
end
