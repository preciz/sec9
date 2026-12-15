defmodule Sec9.Sandbox do
  @moduledoc """
  Prepares the Bubblewrap and seccomp sandbox workspace, environment, and command.

  Agent-specific mounts, files, entrypoint, and environment variables are
  supplied by the run's `Sec9.Agent` implementation.
  """

  alias Sec9.{Run, Seccomp}

  @env_name_pattern ~r/\A[A-Z][A-Z0-9_]*\z/

  @ro_system_dirs ["/usr", "/bin", "/lib", "/lib64"]
  @ro_etc_files [
    "/etc/ssl/certs",
    "/etc/ssl/cert.pem",
    "/etc/ssl/openssl.cnf",
    "/etc/resolv.conf",
    "/etc/hosts",
    "/etc/nsswitch.conf"
  ]

  @doc """
  Builds the full argv list to launch the run's agent inside Bubblewrap with seccomp.
  """
  @spec command(Run.t(), [String.t()]) :: [String.t()]
  def command(%Run{} = run, args) do
    bwrap = System.find_executable("bwrap") || raise "bwrap executable missing"
    bash = System.find_executable("bash") || raise "bash executable missing"
    entrypoint = run.agent.entrypoint(run)

    mounts =
      Enum.flat_map(@ro_system_dirs, fn path ->
        if File.exists?(path), do: ["--ro-bind", path, path], else: []
      end) ++
        Enum.flat_map(@ro_etc_files, fn path ->
          if File.exists?(path), do: ["--ro-bind-try", path, path], else: []
        end) ++
        agent_mounts(run)

    [
      bash,
      "--noprofile",
      "--norc",
      "-p",
      launch_script(),
      Path.join(run.artifacts, ".seccomp.bpf"),
      bwrap,
      "--unshare-user",
      "--unshare-pid",
      "--unshare-ipc",
      "--unshare-uts",
      "--die-with-parent",
      "--as-pid-1",
      "--new-session",
      "--cap-drop",
      "ALL"
    ] ++
      mounts ++
      [
        "--dir",
        "/proc",
        "--dev",
        "/dev",
        "--remount-ro",
        "/dev",
        "--dir",
        "/tmp",
        "--bind",
        run.workspace,
        "/workspace",
        "--ro-bind",
        run.socket_dir,
        run.sandbox.socket_mount_dir,
        "--chdir",
        "/workspace",
        "--remount-ro",
        "/",
        "--",
        entrypoint
      ] ++ args
  end

  @doc """
  Writes the seccomp filter, creates standard workspace directories, and
  delegates agent-specific preparation to `run.agent.prepare/1`.
  """
  @spec prepare(Run.t()) :: :ok
  def prepare(%Run{} = run) do
    # Parent-controlled and never mounted into the agent's writable filesystem.
    filter = Path.join(run.artifacts, ".seccomp.bpf")
    File.write!(filter, Seccomp.filter(), [:binary, :exclusive])
    File.chmod!(filter, 0o600)

    Enum.each(["tmp", ".cache", ".data", ".state"], fn dir ->
      File.mkdir_p!(Path.join(run.workspace, dir))
    end)

    :ok = run.agent.prepare(run)
  end

  @doc """
  Builds the allowlisted environment pairs forwarded across the `exec -c`
  boundary into the sandbox.
  """
  @spec env(Run.t()) :: [{String.t(), String.t()}]
  def env(%Run{} = run) do
    defaults = %{
      "PATH" => "/usr/bin:/bin",
      "LANG" => "C.UTF-8",
      "TMPDIR" => "/workspace/tmp",
      "XDG_CACHE_HOME" => "/workspace/.cache",
      "XDG_DATA_HOME" => "/workspace/.data",
      "XDG_STATE_HOME" => "/workspace/.state"
    }

    agent_env = Map.new(run.agent.env(run))

    defaults
    |> Map.merge(agent_env)
    |> Map.put(run.sandbox.token_env, run.token)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {key, value} ->
      validate_env_pair!(key, value)
      {key, value}
    end)
  end

  @doc false
  @spec launch_script() :: Path.t()
  def launch_script do
    :sec9
    |> :code.priv_dir()
    |> to_string()
    |> Path.join("sec9/launch.sh")
  end

  defp agent_mounts(run) do
    mounts =
      if function_exported?(run.agent, :mounts, 1),
        do: run.agent.mounts(run),
        else: []

    Enum.flat_map(mounts, fn
      {:ro, host_path, sandbox_path} ->
        validate_mount_path!(host_path)
        validate_mount_path!(sandbox_path)
        ["--ro-bind", host_path, sandbox_path]

      {:rw, host_path, sandbox_path} ->
        validate_mount_path!(host_path)
        validate_mount_path!(sandbox_path)
        ["--bind", host_path, sandbox_path]
    end)
  end

  defp validate_mount_path!(path) do
    unless is_binary(path) and String.starts_with?(path, "/") and
             not String.contains?(path, <<0>>) do
      raise ArgumentError, "invalid sandbox mount path: #{inspect(path)}"
    end
  end

  defp validate_env_pair!(key, value) do
    unless is_binary(key) and Regex.match?(@env_name_pattern, key) do
      raise ArgumentError, "invalid sandbox environment variable name: #{inspect(key)}"
    end

    unless is_binary(value) and not String.contains?(value, <<0>>) do
      raise ArgumentError, "invalid sandbox environment variable value for #{key}"
    end
  end
end
