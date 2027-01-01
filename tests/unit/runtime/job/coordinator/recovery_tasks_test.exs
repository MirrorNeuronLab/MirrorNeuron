defmodule MirrorNeuron.Runtime.JobCoordinator.RecoveryTasksTest do
  use MirrorNeuron.RedisStoreCase, async: false
  alias MirrorNeuron.Runtime.JobCoordinator.RecoveryTasks
  alias MirrorNeuron.Runtime.JobCoordinator
  import ExUnit.CaptureLog

  test "a worker crash is reported to its coordinator without taking down the owner", %{
    namespace: id
  } do
    for {kind, work} <- [
          {:error, fn -> raise "failure" end},
          {:throw, fn -> throw(:lost) end},
          {:exit, fn -> exit(:closed) end}
        ] do
      task = RecoveryTasks.start_owned_recovery_task(work)
      state = %{job_id: id, recovery_tasks: %{task.ref => task}}
      ref = task.ref
      assert_receive {^ref, {:recovery_task_crashed, {^kind, reason, [_ | _]}}} = result, 1000
      assert reason in [%RuntimeError{message: "failure"}, :lost, :closed]

      log =
        capture_log(fn ->
          assert {:noreply, %{recovery_tasks: tasks}} = JobCoordinator.handle_info(result, state)
          assert tasks == %{}
        end)

      assert log =~ id
      refute_received {:DOWN, ^ref, _, _, _}
    end
  end

  test "cancelling outstanding work leaves a dropped task under the caller's control" do
    worker = fn ->
      receive do
        :finish -> :finished
      end
    end

    kept = RecoveryTasks.start_owned_recovery_task(worker)
    cancelled = RecoveryTasks.start_owned_recovery_task(worker)
    state = %{recovery_tasks: %{kept.ref => kept, cancelled.ref => cancelled}}
    remaining = RecoveryTasks.drop_recovery_task(state, kept.ref)
    assert %{recovery_tasks: tasks} = RecoveryTasks.cancel_recovery_tasks(remaining)
    assert tasks == %{}
    refute Process.alive?(cancelled.pid)
    send(kept.pid, :finish)
    assert :finished = Task.await(kept, 1000)
  end

  test "an empty plan does no work and a missing job is returned to the owner", %{namespace: id} do
    state = %{job_id: id, recovery_tasks: %{}}
    assert ^state = RecoveryTasks.start_reschedule_task(state, [], "lost")
    scheduled = RecoveryTasks.start_reschedule_task(state, ["worker"], "lost")
    assert [task] = Map.values(scheduled.recovery_tasks)
    assert {:error, reason} = Task.await(task, 1000)
    assert reason =~ id
  end
end
