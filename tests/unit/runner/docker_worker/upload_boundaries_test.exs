defmodule MirrorNeuron.Runner.DockerWorker.UploadBoundariesTest do
  use ExUnit.Case, async: true
  alias MirrorNeuron.Runner.DockerWorker.Uploads

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    root = Path.join(dir, "payloads")
    target = Path.join(dir, "work")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "ok.txt"), "in scope")
    File.mkdir_p!(root <> "-sibling")
    outside = Path.join(root <> "-sibling", "file")
    File.write!(outside, "outside")
    %{root: root, target: target, outside: outside}
  end

  test "absolute paths and parent segments cannot cross an input root even with the same prefix",
       ctx do
    for base <- ["skills_root", "workspace_root"],
        source <- [ctx.outside, "../payloads-sibling/file"] do
      config = %{
        "environment" => %{"MN_SKILLS_ROOT" => ctx.root, "MN_WORKSPACE_ROOT" => ctx.root},
        "build_context_upload_paths" => [%{"source" => source, "base" => base, "target" => "out"}]
      }

      assert {:error, reason} = Uploads.copy_build_context_uploads(ctx.target, config, [])
      assert reason =~ "must stay inside"
      refute File.exists?(Path.join(ctx.target, "out"))
    end
  end

  test "invalid source or destination stops later uploads and leaves the existing file untouched",
       ctx do
    for {source, target, diagnosis} <- [
          {ctx.outside, "out", "blueprint payloads"},
          {"ok.txt", "../payloads-sibling/file", "docker worker workspace"}
        ] do
      config = %{
        "upload_paths" => [%{"source" => source, "target" => target}, %{"source" => "ok.txt"}]
      }

      assert {:error, reason} = Uploads.copy_uploads(ctx.target, config, payloads_path: ctx.root)
      assert reason =~ diagnosis
      assert File.read!(ctx.outside) == "outside"
      refute File.exists?(Path.join(ctx.target, "ok.txt"))
    end
  end
end
