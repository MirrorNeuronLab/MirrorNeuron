defmodule MirrorNeuron.Runner.DockerCommand do
  @moduledoc false

  @registry MirrorNeuron.Runner.DockerProcessRegistry

  alias MirrorNeuron.Runner.DockerWorker.Sandbox

  # OpenShell limits the size of an argument and of an environment value.
  @request ".mn-command.json"

  # An OpenShell client does not own the lifetime of the process in the sandbox.
  # So the supervisor of a command stops it on request, and holds a lock that
  # tells when nothing is left of it. OpenShell blocks signals to a process
  # group, so the supervisor signals each process.
  @supervisor """
  import errno, fcntl, json, os, signal, subprocess, sys, threading, time
  mode, root = sys.argv[1:]
  os.makedirs(root, exist_ok=True)
  path = lambda name: os.path.join(root, name)
  lock = open(path('.mn-command-lock'), 'a')
  if mode == 'stop':
      open(path('.mn-command-cancelled'), 'a').close()
      try:
          requests = os.open(path('.mn-command-stop'), os.O_WRONLY | os.O_NONBLOCK)
          os.write(requests, b'x')
      except OSError as error:
          if error.errno not in (errno.ENOENT, errno.ENXIO, errno.EAGAIN):
              raise
      deadline = time.monotonic() + 10
      while True:
          try:
              fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
              sys.exit(0)
          except BlockingIOError:
              if time.monotonic() > deadline:
                  sys.exit('The command is still running')
              time.sleep(0.02)
  fcntl.flock(lock, fcntl.LOCK_EX)
  os.mkfifo(path('.mn-command-stop'))
  requests = os.open(path('.mn-command-stop'), os.O_RDWR)
  if os.path.exists(path('.mn-command-cancelled')):
      sys.exit(125)
  # The request holds credentials, so it is gone before the command starts.
  with open(path('#{@request}')) as record:
      request = json.load(record)
  os.unlink(path('#{@request}'))
  # Podman on macOS reports the wrong owner for a moment, so an owner's mode isn't
  # enough for the files that steps share. Elsewhere an access list names the users
  # of these files, and a new file's group mode limits the list, not the group.
  # See `DockerWorker.Sandbox`.
  request['environment']['MN_PRIVATE_FILE_MODE'] = '660'
  with open('/proc/mounts') as mounts:
      if any(line.split()[2] == 'virtiofs' for line in mounts):
          os.umask(0)
          request['environment']['MN_PRIVATE_FILE_MODE'] = '666'
  child = subprocess.Popen(
      request['command'],
      cwd=request['directory'],
      env={**os.environ, **request['environment']},
      start_new_session=True,
  )
  reaping = threading.Lock()
  reaped = False
  def signal_session(number):
      found = False
      for pid in filter(str.isdigit, os.listdir('/proc')):
          try:
              with open(f'/proc/{pid}/stat') as record:
                  state, _, group, session = record.read().rpartition(')')[2].split()[:4]
              if state != 'Z' and str(child.pid) in (group, session):
                  os.kill(int(pid), number)
                  found = True
          except (FileNotFoundError, ProcessLookupError):
              pass
      return found
  def kill_session():
      # A process can start another one while this looks.
      while signal_session(signal.SIGKILL):
          time.sleep(0.01)
  def stop_on_request():
      os.read(requests, 1)
      with reaping:
          if not reaped:
              signal_session(signal.SIGTERM)
              time.sleep(0.2)
              kill_session()
  threading.Thread(target=stop_on_request, daemon=True).start()
  # Keep the PID of the child until its session is gone, to prevent PID reuse.
  os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOWAIT)
  with reaping:
      kill_session()
      code = child.wait()
      reaped = True
  sys.exit(code if code >= 0 else 128 - code)
  """

  @doc "Write what `wrap/1` runs into the directory of the invocation."
  def write_request(directory, command, workdir, environment) do
    path = Path.join(directory, @request)
    File.touch!(path)
    File.chmod!(path, 0o600)

    File.write!(
      path,
      Jason.encode!(%{command: command, directory: workdir, environment: environment})
    )
  end

  def wrap(directory), do: ["python3", "-c", @supervisor, "run", directory]

  def stop(sandbox, directory) do
    case Sandbox.exec(sandbox, ["python3", "-c", @supervisor, "stop", directory]) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        # A stopped sandbox has no processes. Any other failure keeps the
        # invocation owned, so that the caller tries again.
        case Sandbox.phase(sandbox["name"]) do
          {:ok, phase} when phase in ["Stopped", :missing] -> :ok
          _ -> {:error, reason}
        end
    end
  end

  def run(opts, function) do
    owner = self()
    result_ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        owner_ref = Process.monitor(owner)
        job_id = Keyword.fetch!(opts, :job_id)
        {:ok, _} = Registry.register(@registry, job_id, Keyword.get(opts, :agent_id))

        if Process.alive?(owner) do
          result = function.(Keyword.put(opts, :docker_owner_monitor, owner_ref))
          send(owner, {result_ref, result})
        end
      end)

    receive do
      {^result_ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, "DockerWorker command supervisor exited: #{inspect(reason)}"}
    end
  end

  def terminate_job(job_id) do
    terminate_agents(job_id, :all)
  end

  def terminate_agents(job_id, agent_ids) do
    runners =
      if Process.whereis(@registry), do: Registry.lookup(@registry, job_id), else: []

    runners =
      Enum.filter(runners, fn {_pid, agent_id} -> agent_ids == :all or agent_id in agent_ids end)

    monitors =
      Enum.map(runners, fn {pid, _} ->
        ref = Process.monitor(pid)
        send(pid, :terminate_docker_command)
        {pid, ref}
      end)

    deadline = System.monotonic_time(:millisecond) + 10_000

    Enum.reduce(monitors, :ok, fn {pid, ref}, result ->
      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> result
      after
        max(deadline - System.monotonic_time(:millisecond), 0) ->
          Process.demonitor(ref, [:flush])
          {:error, :docker_command_cleanup_timeout}
      end
    end)
  end
end
