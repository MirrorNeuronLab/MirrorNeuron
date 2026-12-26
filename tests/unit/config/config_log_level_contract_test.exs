defmodule MirrorNeuron.Config.ConfigLogLevelContractTest do
  use ExUnit.Case, async: false

  alias MirrorNeuron.Config
  alias MirrorNeuron.Config.Schema

  setup do
    tmp_storage =
      Path.join(
        System.tmp_dir!(),
        "mn_config_log_level_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_storage)

    keys = [
      "MN_LOG_LEVEL",
      "MN_GRPC_AUTH_TOKEN",
      "MN_GRPC_AUTH_TOKEN_FILE",
      "MN_SHARED_STORAGE_ROOT",
      "MN_RUNTIME_SHARED_STORAGE_ROOT"
    ]

    previous_env = Map.new(keys, &{&1, System.get_env(&1)})

    previous_app =
      Map.new(
        [:log_level, :grpc_auth_token, :grpc_auth_token_file, :shared_storage_root],
        &{&1, Application.get_env(:mirror_neuron, &1)}
      )

    System.put_env("MN_SHARED_STORAGE_ROOT", tmp_storage)
    Application.put_env(:mirror_neuron, :shared_storage_root, tmp_storage)

    on_exit(fn ->
      Enum.each(previous_env, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      Enum.each(previous_app, fn
        {k, nil} -> Application.delete_env(:mirror_neuron, k)
        {k, v} -> Application.put_env(:mirror_neuron, k, v)
      end)

      File.rm_rf!(tmp_storage)
    end)

    :ok
  end

  test "secret/4 falls back to *_FILE, trims trailing whitespace, and raises on unreadable file" do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "mn_config_secret_file_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    secret_path = Path.join(tmp_dir, "grpc.token")
    File.write!(secret_path, "  file-backed-token-value \n")

    System.delete_env("MN_GRPC_AUTH_TOKEN")
    System.put_env("MN_GRPC_AUTH_TOKEN_FILE", secret_path)

    assert Config.secret(
             "MN_GRPC_AUTH_TOKEN",
             :grpc_auth_token,
             "MN_GRPC_AUTH_TOKEN_FILE",
             :grpc_auth_token_file
           ) == "file-backed-token-value"

    System.put_env("MN_GRPC_AUTH_TOKEN_FILE", Path.join(tmp_dir, "missing.token"))

    assert_raise ArgumentError, ~r/MN_GRPC_AUTH_TOKEN_FILE could not be read/, fn ->
      Config.secret(
        "MN_GRPC_AUTH_TOKEN",
        :grpc_auth_token,
        "MN_GRPC_AUTH_TOKEN_FILE",
        :grpc_auth_token_file
      )
    end
  end

  test "MN_LOG_LEVEL declared in Config.Schema is populated in app_env! and readable via Config.string/2" do
    spec = Schema.spec_by_env("MN_LOG_LEVEL")
    assert spec != nil
    assert spec.key == :log_level
    assert spec.default == "info"

    System.delete_env("MN_LOG_LEVEL")
    app_env = Config.app_env!()

    assert Keyword.get(app_env, :log_level) == "info"
    Application.put_env(:mirror_neuron, :log_level, Keyword.get(app_env, :log_level))
    assert Config.string("MN_LOG_LEVEL", :log_level) == "info"
  end

  test "Config.validate! rejects invalid MN_LOG_LEVEL values" do
    System.put_env("MN_LOG_LEVEL", "not_a_valid_logger_level")

    assert_raise ArgumentError, ~r/MN_LOG_LEVEL/, fn ->
      Config.validate!()
    end
  end

  test "Config.log_level accepts only the names workers accept and leaves an unset level alone" do
    for level <- [:debug, :info, :warning, :error, :critical] do
      System.put_env("MN_LOG_LEVEL", Atom.to_string(level))
      assert Config.log_level() == level
    end

    # Core passes the value on, and a worker fails to start with any of these.
    for value <- ["INFO", "warn", "notice", "none"] do
      System.put_env("MN_LOG_LEVEL", value)
      assert_raise ArgumentError, ~r/MN_LOG_LEVEL must be one of/, &Config.log_level/0
    end

    for unset <- ["", nil] do
      if unset, do: System.put_env("MN_LOG_LEVEL", unset), else: System.delete_env("MN_LOG_LEVEL")
      assert Config.log_level() == nil
    end
  end
end
