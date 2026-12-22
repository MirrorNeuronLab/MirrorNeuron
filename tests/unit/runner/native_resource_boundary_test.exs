defmodule MirrorNeuron.NativeResourceBoundaryTest do
  use ExUnit.Case, async: false

  alias MirrorNeuron.Runner.{DockerWorker, Native}

  test "DockerWorker runner refuses unprepared ad hoc containers by default" do
    assert {:error, reason} =
             DockerWorker.run(
               %{},
               %{
                 "image" => "worker:latest",
                 "command" => ["sh", "-lc", "true"],
                 "reuse_shared_container" => false
               },
               job_id: "job-boundary",
               agent_id: "docker"
             )

    assert reason =~ "no prepared Docker worker sandbox"
  end

  test "Native refuses to create Python environments in Core by default" do
    assert {:error, reason} =
             Native.run(
               %{},
               %{
                 "command" => ["python", "-c", "print('unused')"],
                 "python_environment" => %{"packages" => ["requests"]}
               },
               job_id: "job-boundary",
               agent_id: "host"
             )

    assert reason =~ "python_environment preparation is owned by mn-python-sdk"
  end

  test "DockerWorker refuses image builds in Core by default" do
    assert {:error, reason} =
             DockerWorker.run(
               %{},
               %{
                 "docker_worker_image" => "bundle/docker_worker",
                 "command" => ["sh", "-lc", "true"]
               },
               job_id: "job-boundary",
               agent_id: "docker"
             )

    assert reason =~ "docker_worker image build is owned by mn-python-sdk"
  end
end
