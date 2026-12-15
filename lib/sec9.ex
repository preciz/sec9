defmodule Sec9 do
  @moduledoc """
  Runs AI agents inside an isolated Linux Bubblewrap and seccomp sandbox,
  exposing host Elixir functions as MCP tools over a private Unix domain socket.

  Agent CLIs are pluggable via the `Sec9.Agent` behaviour (for example
  `Sec9.Agents.Goose`).

  ## Features

    * **Kernel-enforced isolation:** Bubblewrap unshares user, PID, IPC, and UTS
      namespaces, drops all capabilities, mounts the root filesystem read-only,
      and installs an x86_64 BPF seccomp filter blocking mounts and nested
      namespaces.
    * **Clean credential transfer:** Agent credentials and per-run MCP bearer
      tokens cross an `exec -c` boundary over file descriptor 4, never appear in
      process arguments, and are redacted across streaming chunk boundaries in
      all logs, session exports, and audit files.
    * **Scoped MCP over Unix socket:** A stateless Streamable HTTP MCP server
      (`Sec9.MCP`) runs on a `0700` Unix domain socket. Each run gets a
      unique bearer token, separate `:research` and `:write_result` call budgets,
      and isolated `Task.Supervisor` tool timeouts.
    * **Pluggable agent adapters:** `Sec9.Agent` isolates CLI-specific config,
      mounts, environment variables, event parsing, and session export from the
      sandbox and MCP runtime.
    * **Schema-validated results:** Every run validates its final `result.json`
      with `JSV` and optionally runs a host `result_validator` callback with
      access to `mcp.jsonl` audit records.
    * **Full audit trail:** Each run exports `request.json`, `run.json`,
      `result.json`, `events.jsonl`, `mcp.jsonl`, optional `session.json`, and
      stdout/stderr logs.

  ## Supervision

  Add `Sec9` to your application supervision tree:

      children = [
        {Sec9,
         workspace_root: "/tmp/my_app/sec9",
         agent: Sec9.Agents.Goose,
         tools: [MyApp.Tools.WebSearch]}
      ]

  You can run multiple isolated instances concurrently by passing `:name`.

  ## Running an agent

      provider =
        Sec9.Agents.Goose.Provider.openrouter(
          api_key: System.fetch_env!("OPENROUTER_API_KEY"),
          model: "anthropic/claude-sonnet-4"
        )

      {:ok, %{id: id, result: result, artifacts_dir: dir}} =
        Sec9.run(
          owner: "user:42",
          prompt: "Summarize the latest release notes.",
          agent: {Sec9.Agents.Goose, provider: provider},
          tools: ["web_search"],
          result_schema: %{
            "type" => "object",
            "additionalProperties" => false,
            "required" => ["summary"],
            "properties" => %{"summary" => %{"type" => "string"}}
          }
        )

  For asynchronous execution, use `start_run/1`, poll `get_run/2`, and cancel
  with `cancel/2`.
  """

  alias Sec9.{Artifacts, Run, Supervisor}

  @type run_result ::
          {:ok, %{id: String.t(), result: term(), artifacts_dir: Path.t()}}
          | {:error, map() | atom()}

  @doc """
  Returns the child specification for supervising a `Sec9` instance.

  ## Options

    * `:name` - instance name (default: `Sec9`).
    * `:workspace_root` - directory for per-run workspaces, tool files, and the
      MCP Unix socket (default: `Path.join(System.tmp_dir!(), "sec9/work")`).
    * `:artifacts_root` - directory where run artifacts are written
      (default: `Path.join(System.tmp_dir!(), "sec9")`).
    * `:agent` - optional default agent module (`Sec9.Agent`), `{module, opts}`
      tuple, or 0-arity function returning one.
    * `:tools` - list of `Sec9.Tool` modules available by name.
    * `:write_result_tool` - tool module used for saving final results
      (default: `Sec9.Tools.WriteResult`).
    * `:scope_validator` - optional `(scope, tool_names) -> :ok | {:error, atom()}` callback.
    * `:result_validator` - optional `(run, result, explanation) -> :ok | {:error, String.t()}` callback.
    * `:schema_sanitizer` - `true` (default, strips bare `"pattern" => "\\\\S"` from advertised
      tool schemas), `false`/`nil`, or a custom 1-arity sanitizer function.
    * `:extension_name` - MCP server/extension name advertised to the agent (default: `"sec9"`).
    * `:token_env` - env var name for the MCP bearer token inside the sandbox
      (default: `"SEC9_TOKEN"`).
    * `:socket_mount_dir` - read-only mount path for the Unix socket inside the
      sandbox (default: `"/run/sec9"`).
    * `:mcp_path` - HTTP path for the MCP Plug (default: `"/mcp"`).
    * `:timeout_ms` - default run timeout in ms (default: `600_000`).
    * `:max_tool_calls` - default research tool call budget (default: `30`).
    * `:max_result_attempts` - default `write_result` call budget (default: `4`).
    * `:tool_timeout_ms` - per-tool execution timeout in ms (default: `180_000`).
    * `:max_result_bytes` - maximum `result.json` size in bytes (default: `1_048_576`).
    * `:max_tool_bytes` - maximum MCP tool response size in bytes (default: `4_194_304`).
    * `:bandit_options` - extra keyword options merged into `Bandit`.
  """
  defdelegate child_spec(opts), to: Supervisor

  @doc """
  Starts a `Sec9` supervisor directly.
  """
  defdelegate start_link(opts \\ []), to: Supervisor

  @doc """
  Starts a run on `server` and waits for its validated result and artifacts.

  Returns `{:ok, %{id: id, result: result, artifacts_dir: path}}` on success.
  Returns `{:error, manifest}` when the run fails, times out, is cancelled, or
  is interrupted, or `{:error, reason}` when startup or result loading fails.

  If the calling process exits, the run is cancelled automatically.
  """
  @spec run(Supervisor.name(), keyword()) :: run_result()
  def run(server \\ Sec9, opts) do
    with {:ok, run, pid} <- start(server, opts, self()) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> collect_run_result(server, run)
      end
    end
  end

  @doc """
  Starts an asynchronous run on `server` and returns `{:ok, run_id}`.

  Poll progress with `get_run/3` and stop early with `cancel/3`. Unlike `run/2`,
  an asynchronous run continues if the calling process exits.
  """
  @spec start_run(Supervisor.name(), keyword()) :: {:ok, String.t()} | {:error, atom()}
  def start_run(server \\ Sec9, opts) do
    with {:ok, run, _pid} <- start(server, opts, nil), do: {:ok, run.id}
  end

  @doc """
  Fetches the run manifest for `id` if it belongs to `owner`.

  Accepts either `(id, owner)`, `(id, owner, opts)`, `(server, id, owner)`, or
  `(server, id, owner, opts)`. See `Sec9.Artifacts.fetch/4`.
  """
  @spec get_run(term(), term()) :: {:ok, map()} | {:error, :not_found}
  def get_run(id, owner) do
    Artifacts.fetch(Sec9, id, owner, [])
  end

  @spec get_run(term(), term(), keyword()) :: {:ok, map()} | {:error, :not_found}
  @spec get_run(Supervisor.name(), term(), term()) :: {:ok, map()} | {:error, :not_found}
  def get_run(id, owner, opts) when is_list(opts) do
    Artifacts.fetch(Sec9, id, owner, opts)
  end

  def get_run(server, id, owner) when is_atom(server) do
    Artifacts.fetch(server, id, owner, [])
  end

  @spec get_run(Supervisor.name(), term(), term(), keyword()) ::
          {:ok, map()} | {:error, :not_found}
  def get_run(server, id, owner, opts) when is_atom(server) and is_list(opts) do
    Artifacts.fetch(server, id, owner, opts)
  end

  @doc """
  Cancels a running job if it belongs to `owner`.
  """
  @spec cancel(Supervisor.name(), String.t(), String.t()) ::
          :ok | {:error, :not_found | :unavailable}
  def cancel(server \\ Sec9, id, owner) do
    Run.cancel(server, id, owner)
  end

  defp start(server, opts, caller) do
    runs_sup = Supervisor.runs_name(server)

    with pid when is_pid(pid) <- Process.whereis(runs_sup),
         {:ok, config} <- Supervisor.config(server),
         {:ok, run} <- Run.build(opts, config),
         {:ok, run_pid} <-
           DynamicSupervisor.start_child(runs_sup, {Run, %{run | caller: caller}}) do
      {:ok, run, run_pid}
    else
      nil -> {:error, :unavailable}
      :error -> {:error, :unavailable}
      {:error, _} = error -> error
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp collect_run_result(server, run) do
    artifacts_root = Path.dirname(run.artifacts)

    with {:ok, %{"status" => "completed"} = manifest} <-
           Artifacts.fetch(server, run.id, run.owner, artifacts_root: artifacts_root),
         {:ok, result} <-
           Artifacts.read_json(Path.join(run.artifacts, "result.json"), run.max_result_bytes) do
      {:ok, %{id: run.id, result: result, artifacts_dir: manifest["artifacts_dir"]}}
    else
      {:ok, manifest} -> {:error, manifest}
      {:error, _} = error -> error
    end
  end
end
