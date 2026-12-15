defmodule Sec9.Supervisor do
  @moduledoc """
  Supervises the processes for a `Sec9` instance:

    * A `Registry` storing live run processes and the instance configuration.
    * A `Task.Supervisor` isolating runner tasks and MCP tool calls.
    * A `DynamicSupervisor` hosting one `Sec9.Run` GenServer per active run.
    * A `Bandit` listener serving `Sec9.MCP` over a private Unix domain socket.

  Uses `:one_for_all` so losing the registry stops active runners and the
  listener cleanly.
  """

  use Supervisor

  alias Sec9.{Artifacts, MCP, MCPAdapter, Run, Tools}

  @type name :: atom()

  @default_timeout_ms 600_000
  @default_max_tool_calls 30
  @default_max_result_attempts 4
  @default_tool_timeout_ms 180_000
  @default_max_result_bytes 1_048_576
  @default_max_tool_bytes 4_194_304

  @doc """
  Starts a `Sec9` supervisor tree.

  See `Sec9` for the supported options.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, Sec9)
    Supervisor.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc """
  Returns a child specification for adding `Sec9` to a supervision tree.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    name = Keyword.get(opts, :name, Sec9)

    %{
      id: name,
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @doc """
  Builds a normalized configuration map from `opts` without starting a supervisor.
  """
  @spec build_config(keyword()) :: map()
  def build_config(opts \\ []) do
    name = Keyword.get(opts, :name, Sec9)
    write_result_tool = Keyword.get(opts, :write_result_tool, Tools.WriteResult)

    tools =
      opts
      |> Keyword.get(:tools, [])
      |> Kernel.++([write_result_tool])
      |> Enum.uniq()

    tool_modules = Map.new(tools, fn mod -> {mod.name(), mod} end)

    %{
      name: name,
      workspace_root:
        opts
        |> Keyword.get(:workspace_root, Path.join(System.tmp_dir!(), "sec9/work"))
        |> Path.expand(),
      artifacts_root:
        opts
        |> Keyword.get(:artifacts_root, Artifacts.root())
        |> Path.expand(),
      agent: Keyword.get(opts, :agent),
      tool_modules: tool_modules,
      write_result_tool: write_result_tool,
      scope_validator: Keyword.get(opts, :scope_validator),
      result_validator: Keyword.get(opts, :result_validator),
      schema_sanitizer: Keyword.get(opts, :schema_sanitizer, true),
      extension_name: Keyword.get(opts, :extension_name, "sec9"),
      token_env: Keyword.get(opts, :token_env, "SEC9_TOKEN"),
      socket_mount_dir: Keyword.get(opts, :socket_mount_dir, "/run/sec9"),
      mcp_path: Keyword.get(opts, :mcp_path, "/mcp"),
      timeout_ms: Keyword.get(opts, :timeout_ms, @default_timeout_ms),
      max_tool_calls: Keyword.get(opts, :max_tool_calls, @default_max_tool_calls),
      max_result_attempts: Keyword.get(opts, :max_result_attempts, @default_max_result_attempts),
      tool_timeout_ms: Keyword.get(opts, :tool_timeout_ms, @default_tool_timeout_ms),
      max_result_bytes: Keyword.get(opts, :max_result_bytes, @default_max_result_bytes),
      max_tool_bytes: Keyword.get(opts, :max_tool_bytes, @default_max_tool_bytes),
      bandit_options: Keyword.get(opts, :bandit_options, [])
    }
  end

  @doc """
  Fetches the immutable configuration for a running `Sec9` instance.
  """
  @spec config(name()) :: {:ok, map()} | :error
  def config(server \\ Sec9) do
    Registry.meta(registry_name(server), :config)
  rescue
    ArgumentError -> :error
  end

  @doc false
  @spec registry_name(name()) :: atom()
  def registry_name(server), do: Module.concat(server, Registry)

  @doc false
  @spec tasks_name(name()) :: atom()
  def tasks_name(server), do: Module.concat(server, Tasks)

  @doc false
  @spec runs_name(name()) :: atom()
  def runs_name(server), do: Module.concat(server, Runs)

  @impl true
  def init(opts) do
    config = build_config(opts)
    socket_dir = Path.join(config.workspace_root, "socket")
    File.mkdir_p!(socket_dir)
    File.chmod!(config.workspace_root, 0o700)
    File.chmod!(socket_dir, 0o700)

    socket = Path.join(socket_dir, "mcp.sock")
    File.rm(socket)

    # Clear leftover tool download directories; no run survives a restart.
    File.rm_rf(Path.join(config.workspace_root, "files"))
    Artifacts.recover(config.workspace_root, config.artifacts_root)

    server = config.name

    mcp_plug =
      {MCP,
       adapter: MCPAdapter,
       authorize: &Run.authorize(server, &1),
       server_name: config.extension_name,
       path: config.mcp_path}

    bandit_opts =
      Keyword.merge(
        [plug: mcp_plug, ip: {:local, socket}, port: 0],
        config.bandit_options
      )

    children = [
      {Registry, keys: :unique, name: registry_name(server), meta: [config: config]},
      {Task.Supervisor, name: tasks_name(server)},
      {DynamicSupervisor, strategy: :one_for_one, name: runs_name(server)},
      {Bandit, bandit_opts}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end
