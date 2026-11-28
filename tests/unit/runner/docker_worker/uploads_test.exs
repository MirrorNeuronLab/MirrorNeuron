defmodule MirrorNeuron.Runner.DockerWorker.UploadsTest do
  use ExUnit.Case, async: true

  alias MirrorNeuron.Runner.DockerWorker.Uploads

  @tag :tmp_dir
  test "build contexts keep payloads, workspace files, and skills at their declared targets", %{
    tmp_dir: root
  } do
    payloads = Path.join(root, "payloads")
    skills = Path.join(root, "skills")
    workspace = Path.join(root, "workspace")
    target = Path.join(root, "build-context")

    for {base, name, data} <- [
          {payloads, "dir/note.txt", "payload"},
          {skills, "skill.md", "skill"},
          {workspace, "lock.txt", "lock"}
        ] do
      path = Path.join(base, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, data)
    end

    config = %{
      "environment" => %{"MN_SKILLS_ROOT" => skills, "MN_WORKSPACE_ROOT" => workspace},
      "build_context_upload_paths" => [
        %{"source" => "dir", "target" => "inputs"},
        %{"source" => "skill.md", "base" => "skills_root", "target" => "built/skill.md"},
        %{
          "source" => Path.join(workspace, "lock.txt"),
          "base" => "workspace_root",
          "target" => "built/lock.txt"
        }
      ]
    }

    assert :ok = Uploads.copy_build_context_uploads(target, config, payloads_path: payloads)
    assert File.read!(Path.join(target, "inputs/note.txt")) == "payload"
    assert File.read!(Path.join(target, "built/skill.md")) == "skill"
    assert File.read!(Path.join(target, "built/lock.txt")) == "lock"

    old = %{"upload_path" => "dir/note.txt", "upload_as" => "legacy.txt"}
    assert :ok = Uploads.copy_uploads(target, old, payloads_path: payloads)
    assert File.read!(Path.join(target, "legacy.txt")) == "payload"

    current = %{"upload_paths" => [%{"source" => "dir/note.txt"}]}
    assert :ok = Uploads.copy_uploads(target, current, payloads_path: payloads)
    assert File.read!(Path.join(target, "note.txt")) == "payload"
  end

  @tag :tmp_dir
  test "an unavailable build input stops staging before a later entry is copied", %{tmp_dir: root} do
    payloads = Path.join(root, "payloads")
    target = Path.join(root, "build-context")
    File.mkdir_p!(payloads)
    File.write!(Path.join(payloads, "later.txt"), "later")

    for {entry, message} <- [
          {%{"source" => "missing.txt", "target" => "missing.txt"},
           "upload source does not exist"},
          {%{"source" => "missing.txt", "base" => "skills_root", "target" => "missing.txt"},
           "skills source does not exist"},
          {%{"source" => "missing.txt", "base" => "workspace_root", "target" => "missing.txt"},
           "workspace source does not exist"},
          {%{"source" => "later.txt"}, "requires target"},
          {%{"source" => "", "target" => "missing.txt"}, "requires source"},
          {"not an entry", "entries must be objects"}
        ] do
      config = %{
        "environment" => %{"MN_SKILLS_ROOT" => payloads, "MN_WORKSPACE_ROOT" => payloads},
        "build_context_upload_paths" => [
          entry,
          %{"source" => "later.txt", "target" => "later.txt"}
        ]
      }

      assert {:error, reason} =
               Uploads.copy_build_context_uploads(target, config, payloads_path: payloads)

      assert reason =~ message
      refute File.exists?(Path.join(target, "later.txt"))
    end
  end
end
