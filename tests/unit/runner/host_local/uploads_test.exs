defmodule MirrorNeuron.Runner.HostLocal.UploadsTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Runner.HostLocal.Uploads

  setup do
    root = Path.join(System.tmp_dir!(), "mn-uploads-#{System.unique_integer([:positive])}")
    payloads = Path.join(root, "payloads")
    workspace = Path.join(root, "workspace")
    File.mkdir_p!(Path.join(payloads, "app/lib"))
    File.mkdir_p!(workspace)
    File.write!(Path.join(payloads, "app/main.py"), "main")
    File.write!(Path.join(payloads, "app/lib/util.py"), "util")
    on_exit(fn -> File.rm_rf!(root) end)

    %{payloads: payloads, workspace: workspace, opts: [payloads_path: payloads]}
  end

  test "does nothing when no upload is declared", %{workspace: workspace, opts: opts} do
    assert :ok = Uploads.copy_uploads(workspace, %{}, opts)
    assert :ok = Uploads.copy_uploads(workspace, %{"upload_paths" => []}, opts)
    assert File.ls!(workspace) == []
  end

  test "copies a single upload path under its default or explicit name", ctx do
    assert :ok = Uploads.copy_uploads(ctx.workspace, %{"upload_path" => "app"}, ctx.opts)
    assert File.read!(Path.join(ctx.workspace, "app/lib/util.py")) == "util"

    config = %{"upload_path" => "app/main.py", "upload_as" => "run.py"}
    assert :ok = Uploads.copy_uploads(ctx.workspace, config, ctx.opts)
    assert File.read!(Path.join(ctx.workspace, "run.py")) == "main"
  end

  test "copies every declared upload path", ctx do
    config = %{
      "upload_paths" => [
        %{"source" => "app/main.py"},
        %{"source" => "app/lib", "target" => "vendor/lib"}
      ]
    }

    assert :ok = Uploads.copy_uploads(ctx.workspace, config, ctx.opts)
    assert File.read!(Path.join(ctx.workspace, "main.py")) == "main"
    assert File.read!(Path.join(ctx.workspace, "vendor/lib/util.py")) == "util"
  end

  test "rejects sources and targets that escape their roots", ctx do
    assert {:error, source_error} =
             Uploads.copy_uploads(ctx.workspace, %{"upload_path" => "../outside"}, ctx.opts)

    assert source_error =~ "must stay inside blueprint payloads"

    config = %{"upload_path" => "app/main.py", "upload_as" => "../escape.py"}
    assert {:error, target_error} = Uploads.copy_uploads(ctx.workspace, config, ctx.opts)
    assert target_error =~ "must stay inside sandbox workspace"
  end

  test "reports a missing local source", ctx do
    assert {:error, reason} =
             Uploads.copy_uploads(ctx.workspace, %{"upload_path" => "missing.py"}, ctx.opts)

    assert reason =~ "does not exist locally"
  end

  test "reports a copy onto an incompatible target", ctx do
    File.mkdir_p!(Path.join(ctx.workspace, "main.py"))

    assert {:error, _reason} =
             Uploads.copy_uploads(ctx.workspace, %{"upload_path" => "app/main.py"}, ctx.opts)

    File.write!(Path.join(ctx.workspace, "app"), "already a file")

    assert {:error, _reason} =
             Uploads.copy_uploads(ctx.workspace, %{"upload_path" => "app"}, ctx.opts)
  end

  test "reports an unreachable coordinator node", ctx do
    opts = Keyword.put(ctx.opts, :coordinator_node, :"absent@127.0.0.1")

    assert {:error, reason} =
             Uploads.copy_uploads(ctx.workspace, %{"upload_path" => "app/main.py"}, opts)

    assert reason =~ "does not exist remotely on absent@127.0.0.1"
  end

  test "lists regular files recursively in a stable order", %{payloads: payloads} do
    assert Uploads.list_all_files(Path.join(payloads, "app")) == ["lib/util.py", "main.py"]
    assert Uploads.list_all_files(Path.join(payloads, "missing")) == []
  end
end
