defmodule MirrorNeuron.Sandbox.WitServices do
  @moduledoc "Binds WIT imports to the physical execution and stable Job admitted by Core."
  alias MirrorNeuron.Artifacts.SharedStorage
  alias MirrorNeuron.ModelServices.Commands
  alias MirrorNeuron.Runtime.Interactions
  alias MirrorNeuron.Runner.Native.Context
  alias MirrorNeuron.Sandbox.Wasmtime
  alias MirrorNeuron.Sandbox.{WitAgentSkills, WitModelWait}
  alias MirrorNeuron.Sandbox.WitApprovalWait
  alias MirrorNeuron.Sandbox.WitArtifacts, as: Artifacts

  def dispatch(config, opts, message) do
    execution = Keyword.fetch!(opts, :job_id)
    coordinator = Keyword.get(opts, :coordinator_node, node())
    workflow = Context.workflow_context(message)["run_id"] || Keyword.get(opts, :run_id)
    runner = self()
    wit_ref = Keyword.get(opts, :wit_ref)

    model =
      Map.take(
        config["environment"] || %{},
        ~w(MN_LLM_MODEL MN_LLM_PROVIDER MN_LLM_BACKEND MN_LLM_CONTEXT_SIZE MN_BLUEPRINT_FAKE_LLM)
      )
      |> Map.put(
        "MN_LLM_TIMEOUT_SECONDS",
        to_string(
          min(
            config["timeout_seconds"] || Wasmtime.max_compute_seconds(),
            Wasmtime.max_compute_seconds()
          )
        )
      )

    native = %{
      skills: config["wit_skills"] || [],
      agent_skills: config["agent_skills"] || [],
      load_skills: "agent-skills.load" in (config["wasm_capabilities"] || []),
      package_exports: config["package_exports"] || %{},
      timeout_seconds: config["timeout_seconds"],
      executor: node(),
      access: get_in(config, ["environment", "MN_JOB_DATA_ACCESS"])
    }

    dispatch = fn key, args, observation ->
      native = Map.put(native, :observation, observation)

      if coordinator == node() do
        call(execution, workflow, key, args, model, native)
      else
        :rpc.call(
          coordinator,
          __MODULE__,
          :call,
          [execution, workflow, key, args, model, native],
          dispatch_timeout(key, observation)
        )
      end
    end

    fn key, args ->
      cond do
        is_reference(wit_ref) and key in ["approvals.request", "approvals.status"] ->
          case dispatch.(key, args, nil) do
            {:ok, %{"state" => "pending", "metadata" => %{"request_id" => id}} = record} ->
              timeout = MirrorNeuron.Runner.Native.Beacons.timeout_ms(config)
              WitModelWait.announce_wait(runner, wit_ref, record)

              WitModelWait.run_wait(runner, wit_ref, timeout, fn ->
                dispatch.("approvals.await", [id], nil)
              end)

            reply ->
              reply
          end

        is_reference(wit_ref) and
            (key == "model.generate-json" or String.starts_with?(key, "skill.") or
               key in ["agent-skills.run", "agent-skill-control.load", "packages.call"]) ->
          sdk_node = if key == "model.generate-json", do: coordinator, else: native.executor
          timeout = MirrorNeuron.Runner.Native.Beacons.timeout_ms(config)

          reply =
            WitModelWait.run(runner, wit_ref, sdk_node, timeout, fn id ->
              dispatch.(key, args, id)
            end)

          WitAgentSkills.announce(runner, wit_ref, key, reply)

        is_reference(wit_ref) and key == "agent-skill-control.unload" ->
          WitAgentSkills.announce(runner, wit_ref, key, dispatch.(key, args, nil))

        true ->
          dispatch.(key, args, nil)
      end
    end
  end

  def call(
        execution,
        workflow,
        key,
        args,
        model,
        native \\ %{skills: [], executor: nil, access: nil}
      ) do
    with {:ok, record} <- MirrorNeuron.inspect_job(execution),
         %{"submission_id" => submission, "run_id" => ^workflow} <-
           SharedStorage.run_data_ref(record),
         job when is_binary(job) <- record["stable_job_id"],
         true <- record["status"] not in ~w(failed cancelled completed stopped paused),
         {:ok, root} <-
           Artifacts.directory(SharedStorage.root(), ["submissions", submission], false),
         {:ok, dir} <- Artifacts.directory(root, ["outputs", "runs", workflow], true) do
      scope = %{"job_id" => job, "execution_id" => execution, "runtime_run_id" => workflow}

      case {key, args} do
        {"artifacts.import-block", [input]}
        when is_binary(input) and byte_size(input) <= 2_000_000 ->
          with {:ok, bundle} when is_map(bundle) <- Jason.decode(input),
               command = %{
                 "kind" => "wit_block_handoff",
                 "run_data_ref" => SharedStorage.run_data_ref(record),
                 "bundle" => bundle
               },
               {:ok, %{"value" => ref}} <- Commands.job_response_command(command, 90_000) do
            Jason.encode(ref)
          else
            _ -> {:error, :invalid_block_handoff}
          end

        {"packages.call", arguments} ->
          MirrorNeuron.Sandbox.WitPackages.call(record, scope, arguments, native)

        {"agent-skills." <> operation, arguments} when operation in ~w(list read run) ->
          WitAgentSkills.call(record, scope, operation, arguments, native)

        {"agent-skill-control." <> operation, arguments}
        when operation in ~w(available load unload) ->
          WitAgentSkills.call(record, scope, operation, arguments, native)

        {"skill." <> operation, [input]}
        when is_binary(input) and byte_size(input) <= 2_000_000 ->
          MirrorNeuron.Sandbox.WitNativeSkills.call(record, scope, operation, input, native)

        {"artifacts.publish", [refs]} when is_binary(refs) and byte_size(refs) <= 2_000_000 ->
          with {:ok, files} when is_map(files) <- Jason.decode(refs) do
            storage = get_in(record, ["manifest", "metadata", "mn_storage"])

            output =
              if Enum.any?(storage["output_copy"] || [], &(&1["layout"] in ["batch", "service"])),
                do: Path.join([root, "outputs", "user"])

            MirrorNeuron.Builtins.BlockEventPublication.publish_wit(
              dir,
              output,
              SharedStorage.root(),
              files
            )
          else
            _ -> {:error, :invalid_publication}
          end

        {"model.generate-json", [system, input, schema]} ->
          generate(system, input, schema, scope, model, native[:observation])

        _ ->
          perform(key, args, scope, dir, model)
      end
    else
      _ -> {:error, :run_scope_unavailable}
    end
  end

  defp perform("artifacts.read", [path, hash], _, dir, _), do: Artifacts.read(dir, path, hash)

  defp perform("artifacts.verify", [path, hash, size], _, dir, _),
    do: Artifacts.verify(dir, path, hash, size)

  defp perform("artifacts.commit-json", [path, kind, content], _, dir, _)
       when is_binary(kind) and byte_size(kind) in 1..64 do
    with {:ok, ref} <- Artifacts.commit(dir, path, "json", content),
         do: {:ok, Map.put(ref, "kind", kind)}
  end

  defp perform("artifacts.commit", [path, kind, content], _, dir, _),
    do: Artifacts.commit(dir, path, kind, content)

  defp perform("artifacts.static-report", [path, hash, title], _, dir, _),
    do: Artifacts.static_report(dir, path, hash, title)

  defp perform("approvals.request", [args], scope, _, _)
       when is_binary(args) and byte_size(args) <= 24_000 do
    with {:ok, %{"request_id" => id, "prompt" => prompt, "expires_at" => expiry} = body} <-
           Jason.decode(args),
         true <-
           is_binary(id) and byte_size(id) in 1..180 and is_binary(prompt) and is_integer(expiry),
         true <-
           Map.keys(body) --
             ~w(request_id prompt summary expires_at markdown_review snapshot_id rules_digest review_revision) ==
             [] do
      options =
        for action <- ~w(approve revise reject),
            do: %{"id" => action, "action" => action, "label" => String.capitalize(action)}

      metadata =
        Map.merge(body, %{
          "decision_type" => "markdown_review",
          "interaction_kind" => "approval",
          "blocking" => true,
          "options" => options
        })

      record = %{
        "id" => human_id(scope, id),
        "scope" => scope,
        "kind" => "approval",
        "presentation" => %{
          "widget" => "confirmation",
          "title" => String.slice(prompt, 0, 240),
          "text" => prompt
        },
        "options" => options,
        "blocking" => true,
        "expires_at" => expiry,
        "metadata" => metadata
      }

      existing = Interactions.command(%{"op" => "get", "id" => record["id"]})

      case existing do
        {:ok, %{"scope" => ^scope, "metadata" => ^metadata} = found} -> {:ok, found}
        {:error, "not_found"} -> Interactions.command(%{"op" => "create", "record" => record})
        _ -> {:error, :approval_revision_mismatch}
      end
    else
      _ -> {:error, :invalid_approval_request}
    end
  end

  defp perform("approvals.status", [id], scope, _, _)
       when is_binary(id) and byte_size(id) in 1..180 do
    with {:ok, %{"scope" => ^scope} = record} <-
           Interactions.command(%{"op" => "get", "id" => human_id(scope, id)}),
         do: {:ok, record}
  end

  # Internal continuation, never a guest capability. The pending interaction
  # has already been created/read under this invocation's exact scope.
  defp perform("approvals.await", [id], scope, _, _) when is_binary(id) do
    WitApprovalWait.await(human_id(scope, id), scope)
  end

  defp perform("mailbox.list", [filters], scope, _, _) do
    with {:ok, filters} when is_map(filters) <- Jason.decode(filters),
         do: mailbox(scope, "list_mailbox_messages", filters)
  end

  defp perform("mailbox.send", [message], scope, dir, _) do
    with {:ok, %{"value" => value} = args} <- Jason.decode(message),
         true <-
           Map.keys(args) -- ~w(recipient_job_id kind request_id reply_to subject text value) ==
             [],
         encoded = value <> "\n",
         {:ok, _} <- Jason.decode(value),
         hash = Artifacts.digest(encoded),
         {:ok, ref} <- Artifacts.commit(dir, "collaboration/" <> hash <> ".json", "json", encoded) do
      attachment = %{
        "run_id" => scope["execution_id"],
        "sha256" => hash,
        "size_bytes" => ref["size_bytes"]
      }

      mailbox(
        scope,
        "send_mailbox_message",
        args |> Map.delete("value") |> Map.put("attachment", attachment)
      )
    else
      _ -> {:error, :invalid_mailbox_message}
    end
  end

  defp perform("mailbox.acknowledge", [id], scope, _, _),
    do: mailbox(scope, "acknowledge_mailbox_message", %{"message_id" => id})

  defp perform("mailbox.attachment", [id, field], scope, _, _)
       when field in ~w(attachment assignment_attachment) do
    with {:ok, %{"items" => [row]}} <-
           mailbox(scope, "list_mailbox_messages", %{"message_id" => id, "limit" => 1}),
         true <- row["id"] == id and row["recipient_job_id"] == scope["job_id"],
         %{"size_bytes" => size, "sha256" => digest}
         when is_integer(size) and size in 1..15_000_000 <- row[field],
         {:ok, data} <- chunks(scope, id, field, size, 0, []),
         true <- Artifacts.digest(data) == digest and String.valid?(data) do
      {:ok, data}
    else
      _ -> {:error, :invalid_mailbox_attachment}
    end
  end

  defp perform(_, _, _, _, _), do: {:error, :invalid_service_request}

  defp generate(system, input, schema, scope, model, observation)
       when is_binary(system) and byte_size(system) <= 32_768 and is_binary(input) and
              byte_size(input) <= 100_000 and is_binary(schema) and byte_size(schema) <= 32_768 do
    with {:ok, _} <- Jason.decode(input),
         {:ok, spec} when is_map(spec) <- Jason.decode(schema),
         {:ok, %{"value" => value}} <-
           Commands.job_response_command(
             WitModelWait.bind(
               %{
                 "kind" => "wit_model",
                 "scope" => scope,
                 "model_binding" => model,
                 "system" => system,
                 "input" => input,
                 "schema" => spec
               },
               observation
             ),
             if(observation, do: :infinity, else: model_timeout_ms())
           ) do
      {:ok, Jason.encode!(value)}
    else
      _ -> {:error, :model_request_failed}
    end
  end

  defp generate(_, _, _, _, _, _), do: {:error, :model_request_failed}

  defp dispatch_timeout(_, id) when is_binary(id), do: :infinity
  defp dispatch_timeout("approvals.await", _), do: :infinity
  defp dispatch_timeout("skill." <> _, _), do: model_timeout_ms() + 5_000
  defp dispatch_timeout("agent-skill" <> _, _), do: model_timeout_ms() + 5_000
  defp dispatch_timeout("packages." <> _, _), do: model_timeout_ms() + 5_000
  defp dispatch_timeout("model.generate-json", _), do: model_timeout_ms() + 5_000
  defp dispatch_timeout(_, _), do: 100_000

  # First use may prepare model weights before the SDK starts its inference timer.
  # The runner still enforces the deadline of the enclosing step.
  defp model_timeout_ms, do: :timer.seconds(Wasmtime.max_compute_seconds())

  defp chunks(_, _, _, size, size, parts),
    do: {:ok, parts |> Enum.reverse() |> IO.iodata_to_binary()}

  defp chunks(scope, id, field, size, offset, parts) do
    with {:ok, %{"offset" => ^offset, "data" => b64}} <-
           mailbox(scope, "read_mailbox_attachment", %{
             "message_id" => id,
             "field" => field,
             "offset" => offset
           }),
         {:ok, data} <- Base.decode64(b64),
         true <- byte_size(data) in 1..(size - offset) do
      chunks(scope, id, field, size, offset + byte_size(data), [data | parts])
    else
      _ -> {:error, :invalid_mailbox_attachment}
    end
  end

  defp mailbox(scope, tool, args) do
    request = %Mirrorneuron.Job.V1.JobMailboxRequest{
      job_id: scope["job_id"],
      tool: tool,
      arguments_json: Jason.encode!(args),
      version: 1
    }

    # Same routed mailbox path as the SDK, including mutual group membership and
    # cross-owner attachment verification. The caller cannot choose a sender.
    response = MirrorNeuron.Grpc.Handlers.Job.Mailbox.job_mailbox(request, nil)
    Jason.decode(response.result_json)
  end

  defp human_id(scope, id), do: "human-" <> Artifacts.digest(scope["execution_id"] <> ":" <> id)
end
