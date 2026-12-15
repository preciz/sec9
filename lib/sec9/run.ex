defmodule Sec9.Run do
  @moduledoc """
  Represents a single sandboxed agent run and supervises its lifecycle.

  Each run executes inside its own GenServer registered under
  `Sec9.Supervisor.registry_name(server)`. The process owns:

    * Per-run bearer token authentication for MCP tool calls.
    * Independent `:research` and `:write_result` call budgets.
    * Synchronization (`begin_call/4`, `end_call/3`, `revoke/3`) so in-flight
      tool audit records finish before artifacts are finalized.
    * Caller monitoring so synchronous runs cancel automatically when the
      calling process exits.
  """

  use GenServer, restart: :temporary

  alias Sec9.{Artifacts, Runner, Supervisor}

  @max_prompt_bytes 262_144

  defstruct [
    :id,
    :server,
    :owner,
    :agent,
    :agent_config,
    :prompt,
    :scope,
    :tools,
    :tool_modules,
    :write_result_name,
    :result_schema,
    :schema,
    :result_validator,
    :token,
    :secrets,
    :workspace,
    :files,
    :artifacts,
    :socket_dir,
    :timeout_ms,
    :max_tool_calls,
    :max_result_attempts,
    :tool_timeout_ms,
    :max_result_bytes,
    :max_tool_bytes,
    :started_at,
    :expires_at,
    :caller,
    sandbox: %{},
    manifest_extra: %{}
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          server: Supervisor.name(),
          owner: String.t(),
          agent: module(),
          agent_config: term(),
          prompt: String.t(),
          scope: term(),
          tools: [String.t()],
          tool_modules: %{String.t() => module()},
          write_result_name: String.t(),
          result_schema: map(),
          schema: term(),
          result_validator: (t(), term(), String.t() -> :ok | {:error, String.t()}) | nil,
          token: String.t(),
          secrets: [String.t()],
          workspace: Path.t(),
          files: Path.t(),
          artifacts: Path.t(),
          socket_dir: Path.t(),
          timeout_ms: pos_integer(),
          max_tool_calls: non_neg_integer(),
          max_result_attempts: pos_integer(),
          tool_timeout_ms: pos_integer(),
          max_result_bytes: pos_integer(),
          max_tool_bytes: pos_integer(),
          started_at: String.t(),
          expires_at: integer(),
          caller: pid() | nil,
          sandbox: map(),
          manifest_extra: map()
        }

  @allowed_opts [
    :owner,
    :prompt,
    :agent,
    :agent_opts,
    :scope,
    :tools,
    :result_schema,
    :result_validator,
    :scope_validator,
    :manifest_extra,
    :timeout_ms,
    :max_tool_calls,
    :max_result_attempts,
    :tool_timeout_ms,
    :max_result_bytes,
    :max_tool_bytes
  ]

  @doc false
  def start_link(%__MODULE__{} = run) do
    registry = Supervisor.registry_name(run.server)
    GenServer.start_link(__MODULE__, run, name: {:via, Registry, {registry, run.id}})
  end

  @doc """
  Looks up the live GenServer PID for `id` on `server`, or `nil` if inactive.
  """
  @spec lookup(Supervisor.name(), String.t()) :: pid() | nil
  def lookup(server \\ Sec9, id) do
    case Registry.lookup(Supervisor.registry_name(server), id) do
      [{pid, _}] -> pid
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  Authorizes a bearer `token` for a live run on `server`.
  """
  @spec authorize(Supervisor.name(), term()) :: {:ok, t()} | {:error, :unauthorized}
  def authorize(server \\ Sec9, token)

  def authorize(server, token) when is_binary(token) do
    with [id, _secret] <- String.split(token, ".", parts: 2),
         {:ok, run} <- call(server, id, {:authorize, token}) do
      {:ok, run}
    else
      _ -> {:error, :unauthorized}
    end
  end

  def authorize(_server, _token), do: {:error, :unauthorized}

  @doc """
  Cancels a running job if `owner` matches the run owner.
  """
  @spec cancel(Supervisor.name(), String.t(), String.t()) ::
          :ok | {:error, :not_found | :unavailable}
  def cancel(server \\ Sec9, id, owner), do: call(server, id, {:cancel, owner})

  @doc false
  def begin_call(server, id, token, name), do: call(server, id, {:begin_call, token, name})

  @doc false
  def end_call(server, id, ref), do: call(server, id, {:end_call, ref})

  @doc """
  Validates, redacts, and writes the final `result.json` for a run.
  """
  @spec write_result(Supervisor.name(), String.t(), String.t(), term()) ::
          {:ok, map()} | {:error, String.t() | :not_found | :unavailable}
  def write_result(server \\ Sec9, id, token, result) do
    call(server, id, {:write_result, token, result})
  end

  @doc false
  def revoke(server, id, timeout), do: call(server, id, :revoke, timeout)

  @doc """
  Appends the standard `write_result`, call budget, and JSON Schema contract
  instructions to `run.prompt`.

  Agent adapters can use this helper to ensure consistent tool-use and result
  persistence instructions across different agent CLIs.
  """
  @spec prompt_with_instructions(t()) :: String.t()
  def prompt_with_instructions(%__MODULE__{} = run) do
    ext = run.sandbox.extension_name
    write_name = run.write_result_name

    run.prompt <>
      "\n\nReturn your final answer with the #{ext} #{write_name} tool. " <>
      "You have #{run.max_tool_calls} research tool calls and " <>
      "#{run.max_result_attempts} separate #{write_name} attempts. Invalid calls count. " <>
      "When research calls are exhausted, save your findings with #{write_name}. " <>
      "If the result is invalid, correct it and retry. Stop after a successful save. " <>
      "Pass exactly two arguments: result containing all output fields, and explanation " <>
      "containing a brief evidence summary. This JSON Schema applies to result: " <>
      JSON.encode!(run.result_schema)
  end

  @doc """
  Builds and validates a `%Sec9.Run{}` struct from `opts` and supervisor `config`.
  """
  @spec build(keyword(), map()) :: {:ok, t()} | {:error, atom()}
  def build(opts, config) when is_map(config) do
    with :ok <- validate_options(opts),
         {:ok, agent_mod, agent_config} <- resolve_agent(opts, config),
         :ok <- validate_basics(opts),
         {:ok, tool_names, tool_modules} <- resolve_tools(opts, config),
         :ok <- validate_scope(opts, config, tool_names, tool_modules),
         {:ok, schema} <- JSV.build(opts[:result_schema]) do
      id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      token = id <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      workspace_root = Path.expand(config.workspace_root)
      artifacts_root = Path.expand(config.artifacts_root)
      timeout_ms = Keyword.get(opts, :timeout_ms, config.timeout_ms)
      write_tool = config.write_result_tool
      write_name = write_tool.name()
      agent_secrets = agent_mod.secrets(agent_config)

      run = %__MODULE__{
        id: id,
        server: config.name,
        owner: opts[:owner],
        agent: agent_mod,
        agent_config: agent_config,
        prompt: opts[:prompt],
        scope: Keyword.get(opts, :scope, %{}),
        tools: Enum.uniq(tool_names ++ [write_name]),
        tool_modules: Map.put(tool_modules, write_name, write_tool),
        write_result_name: write_name,
        result_schema: opts[:result_schema],
        schema: schema,
        result_validator: Keyword.get(opts, :result_validator, config.result_validator),
        token: token,
        secrets:
          (agent_secrets ++ [token])
          |> Enum.filter(&(is_binary(&1) and &1 != ""))
          |> Enum.uniq(),
        workspace: Path.join([workspace_root, "work", id]),
        # Outside the agent's sandbox so host tools can cache files safely;
        # removed when the run process terminates.
        files: Path.join([workspace_root, "files", id]),
        artifacts: Path.join(artifacts_root, id),
        socket_dir: Path.join(workspace_root, "socket"),
        sandbox: %{
          socket_mount_dir: config.socket_mount_dir,
          extension_name: config.extension_name,
          token_env: config.token_env,
          mcp_path: config.mcp_path,
          schema_sanitizer: config.schema_sanitizer
        },
        timeout_ms: timeout_ms,
        max_tool_calls: Keyword.get(opts, :max_tool_calls, config.max_tool_calls),
        max_result_attempts: Keyword.get(opts, :max_result_attempts, config.max_result_attempts),
        tool_timeout_ms: Keyword.get(opts, :tool_timeout_ms, config.tool_timeout_ms),
        max_result_bytes: Keyword.get(opts, :max_result_bytes, config.max_result_bytes),
        max_tool_bytes: Keyword.get(opts, :max_tool_bytes, config.max_tool_bytes),
        manifest_extra: Keyword.get(opts, :manifest_extra, %{}),
        started_at: DateTime.to_iso8601(DateTime.utc_now()),
        expires_at: System.monotonic_time(:millisecond) + timeout_ms
      }

      {:ok, run}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :invalid_schema}
    end
  rescue
    _ -> {:error, :invalid_options}
  end

  def build(_opts, _config), do: {:error, :invalid_options}

  defp call(server, id, message, timeout \\ 5_000) do
    case lookup(server, id) do
      nil -> {:error, :not_found}
      pid -> GenServer.call(pid, message, timeout)
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  # -- GenServer callbacks -----------------------------------------------------

  @impl true
  def init(%__MODULE__{} = run) do
    Process.flag(:trap_exit, true)
    caller_ref = if run.caller, do: Process.monitor(run.caller)

    for dir <- [run.workspace, run.artifacts, run.files] do
      File.mkdir_p!(dir)
      File.chmod!(dir, 0o700)
    end

    Artifacts.save(run, Artifacts.manifest(run, "running"))

    Artifacts.write_json(Path.join(run.artifacts, "request.json"), %{
      "prompt" => Artifacts.redact(run.prompt, run.secrets),
      "scope" => run.scope,
      "tools" => run.tools,
      "result_schema" => run.result_schema
    })

    {:ok,
     %{
       run: run,
       caller_ref: caller_ref,
       task: nil,
       active: true,
       calls: MapSet.new(),
       remaining_calls: %{research: run.max_tool_calls, write_result: run.max_result_attempts},
       waiters: [],
       failure: nil,
       finished: false
     }, {:continue, :run}}
  end

  @impl true
  def handle_continue(:run, state) do
    tasks = Supervisor.tasks_name(state.run.server)
    # Link the task to its run owner so killing the run stops the agent too.
    # trap_exit lets us record a runner crash cleanly without restarting.
    task = Task.Supervisor.async(tasks, fn -> Runner.run(state.run) end)
    {:noreply, %{state | task: task}}
  end

  @impl true
  def handle_call({:authorize, token}, _from, state) do
    {:reply, authorized_run(state, token), state}
  end

  def handle_call({:write_result, token, result}, _from, state) do
    reply =
      with {:ok, run} <- authorized_run(state, token),
           {:ok, _} <- JSV.validate(result, run.schema),
           bytes = JSON.encode!(result),
           true <- byte_size(bytes) <= run.max_result_bytes do
        redacted = bytes |> Artifacts.redact(run.secrets) |> JSON.decode!()
        Artifacts.write_json(Path.join(run.workspace, "result.json"), redacted)

        {:ok,
         %{
           "status" => "saved",
           "path" => "/workspace/result.json",
           "message" =>
             "Result validated and saved. Stop now and do not call #{run.write_result_name} again."
         }}
      else
        _ -> {:error, "result_invalid_or_run_expired"}
      end

    {:reply, reply, state}
  end

  def handle_call({:begin_call, token, name}, {pid, _}, state) do
    case authorized_run(state, token) do
      {:ok, _run} ->
        {permission, state} = take_call(state, name)
        ref = Process.monitor(pid)
        {:reply, {:ok, ref, permission}, %{state | calls: MapSet.put(state.calls, ref)}}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:end_call, ref}, from, state) do
    Process.demonitor(ref, [:flush])
    GenServer.reply(from, :ok)
    finish_calls(%{state | calls: MapSet.delete(state.calls, ref)})
  end

  def handle_call(:revoke, from, state) do
    finish_calls(%{state | active: false, waiters: [from | state.waiters]})
  end

  def handle_call({:cancel, owner}, _from, state) do
    if state.run.owner == owner do
      {:reply, :ok, cancel_run(state)}
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  @impl true
  def handle_info({ref, manifest}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    complete(%{state | task: nil}, manifest)
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task: %{ref: ref}} = state) do
    manifest =
      Artifacts.manifest(state.run, "failed", %{
        "error" => "runner_crashed",
        "session_complete" => false,
        "ended_at" => DateTime.to_iso8601(DateTime.utc_now())
      })

    finish_calls(%{state | task: nil, active: false, failure: manifest})
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{caller_ref: ref} = state) do
    {:noreply, cancel_run(state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    finish_calls(%{state | calls: MapSet.delete(state.calls, ref)})
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.task, do: Task.shutdown(state.task, :brutal_kill)
    File.rm_rf(state.run.files)

    if !state.finished do
      Artifacts.save(
        state.run,
        Artifacts.manifest(state.run, "interrupted", %{
          "error" => "run_process_exited",
          "session_complete" => false,
          "ended_at" => DateTime.to_iso8601(DateTime.utc_now())
        })
      )
    end
  end

  @impl true
  def format_status(status) do
    Map.update(status, :state, nil, fn state ->
      %{id: state.run.id, active: state.active}
    end)
  end

  # -- Private helpers ---------------------------------------------------------

  defp complete(state, manifest) do
    Artifacts.save(state.run, manifest)
    {:stop, :normal, %{state | finished: true, active: false}}
  end

  defp cancel_run(state) do
    if state.active and state.task, do: send(state.task.pid, :cancel)
    %{state | active: false}
  end

  defp finish_calls(state) do
    if MapSet.size(state.calls) == 0 do
      Enum.each(state.waiters, &GenServer.reply(&1, :ok))
      state = %{state | waiters: []}
      if state.failure, do: complete(state, state.failure), else: {:noreply, state}
    else
      {:noreply, state}
    end
  end

  defp authorized_run(state, token) do
    if state.active and state.run.expires_at > System.monotonic_time(:millisecond) and
         is_binary(token) and Plug.Crypto.secure_compare(state.run.token, token) do
      {:ok, state.run}
    else
      {:error, :unauthorized}
    end
  end

  defp take_call(state, name) do
    write_name = state.run.write_result_name
    budget = if name == write_name, do: :write_result, else: :research
    remaining = state.remaining_calls[budget]

    cond do
      name not in state.run.tools ->
        {{:error, "tool_not_authorized"}, state}

      remaining <= 0 ->
        {{:error, budget_error(budget, write_name, state.run.max_result_attempts)}, state}

      true ->
        {:ok, put_in(state, [:remaining_calls, budget], remaining - 1)}
    end
  end

  defp budget_error(:research, write_name, _attempts) do
    "Research call limit reached. Stop research and call #{write_name} with your findings."
  end

  defp budget_error(:write_result, write_name, attempts) do
    "#{write_name} limit reached (#{attempts} attempts). Stop calling tools."
  end

  defp validate_options(opts) do
    cond do
      not (is_list(opts) and Keyword.keyword?(opts)) ->
        {:error, :invalid_options}

      Keyword.keys(opts) -- @allowed_opts != [] ->
        {:error, :unknown_options}

      not is_map(Keyword.get(opts, :manifest_extra, %{})) ->
        {:error, :invalid_options}

      true ->
        :ok
    end
  end

  defp resolve_agent(opts, config) do
    with {:ok, default_mod, default_opts} <- parse_default_agent(config.agent),
         {:ok, agent_mod, merged_opts} <-
           merge_run_agent(opts, default_mod, default_opts),
         true <- valid_agent_module?(agent_mod),
         {:ok, agent_config} <- agent_mod.validate(merged_opts) do
      {:ok, agent_mod, agent_config}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :invalid_agent}
    end
  end

  defp parse_default_agent(nil), do: {:ok, nil, []}
  defp parse_default_agent(fun) when is_function(fun, 0), do: parse_agent_spec(fun.())
  defp parse_default_agent(spec), do: parse_agent_spec(spec)

  defp parse_agent_spec({:ok, spec}), do: parse_agent_spec(spec)
  defp parse_agent_spec({:error, reason}) when is_atom(reason), do: {:error, reason}
  defp parse_agent_spec(mod) when is_atom(mod) and not is_nil(mod), do: {:ok, mod, []}

  defp parse_agent_spec({mod, opts})
       when is_atom(mod) and not is_nil(mod) and (is_list(opts) or is_map(opts)) do
    {:ok, mod, opts}
  end

  defp parse_agent_spec(_), do: {:error, :invalid_agent}

  defp merge_run_agent(opts, default_mod, default_opts) do
    extra_opts = Keyword.get(opts, :agent_opts)

    case Keyword.fetch(opts, :agent) do
      {:ok, spec} ->
        resolve_run_agent(spec, default_mod, default_opts, extra_opts)

      :error when not is_nil(default_mod) ->
        {:ok, default_mod, merge_agent_opts(default_opts, extra_opts)}

      :error ->
        {:error, :invalid_agent}
    end
  end

  defp resolve_run_agent(spec, default_mod, default_opts, extra_opts) do
    with {:ok, mod, run_opts} <- parse_agent_spec(spec) do
      base = if mod == default_mod, do: default_opts, else: []
      merged = merge_agent_opts(merge_agent_opts(base, run_opts), extra_opts)
      {:ok, mod, merged}
    end
  end

  defp merge_agent_opts(base, nil), do: base

  defp merge_agent_opts(base, override) when is_list(base) and is_list(override) do
    Keyword.merge(base, override)
  end

  defp merge_agent_opts(base, override) when is_map(base) and is_map(override) do
    Map.merge(base, override)
  end

  defp merge_agent_opts(base, override) when is_list(base) and is_map(override) do
    Map.merge(Map.new(base), override)
  end

  defp merge_agent_opts(base, override) when is_map(base) and is_list(override) do
    Map.merge(base, Map.new(override))
  end

  defp valid_agent_module?(mod) when is_atom(mod) do
    Code.ensure_loaded?(mod) and
      function_exported?(mod, :validate, 1) and
      function_exported?(mod, :secrets, 1) and
      function_exported?(mod, :manifest_metadata, 1) and
      function_exported?(mod, :entrypoint, 1) and
      function_exported?(mod, :prepare, 1) and
      function_exported?(mod, :env, 1) and
      function_exported?(mod, :run_args, 1) and
      function_exported?(mod, :normalize_events, 1)
  end

  defp valid_agent_module?(_), do: false

  defp validate_basics(opts) do
    cond do
      not (is_binary(opts[:owner]) and opts[:owner] != "") ->
        {:error, :owner_required}

      not (is_binary(opts[:prompt]) and byte_size(opts[:prompt]) in 1..@max_prompt_bytes) ->
        {:error, :invalid_prompt}

      not is_map(opts[:result_schema]) ->
        {:error, :invalid_schema}

      true ->
        :ok
    end
  end

  defp resolve_tools(opts, config) do
    case Keyword.get(opts, :tools, []) do
      requested when is_list(requested) -> collect_tools(requested, config.tool_modules)
      _ -> {:error, :invalid_tools}
    end
  end

  defp collect_tools(requested, registered) do
    Enum.reduce_while(requested, {:ok, [], %{}}, fn entry, {:ok, names, modules} ->
      case resolve_tool_entry(entry, registered) do
        {:ok, name, mod} -> {:cont, {:ok, [name | names], Map.put(modules, name, mod)}}
        :error -> {:halt, {:error, :invalid_tools}}
      end
    end)
    |> case do
      {:ok, names, modules} -> {:ok, Enum.reverse(names), modules}
      error -> error
    end
  end

  defp resolve_tool_entry(name, registered) when is_binary(name) do
    case Map.fetch(registered, name) do
      {:ok, mod} -> {:ok, name, mod}
      :error -> :error
    end
  end

  defp resolve_tool_entry(mod, _registered) when is_atom(mod) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :name, 0) and
         function_exported?(mod, :definition, 1) and function_exported?(mod, :call, 2) do
      {:ok, mod.name(), mod}
    else
      :error
    end
  end

  defp resolve_tool_entry(_, _), do: :error

  defp validate_scope(opts, config, tool_names, tool_modules) do
    scope = Keyword.get(opts, :scope, %{})
    validator = Keyword.get(opts, :scope_validator, config.scope_validator)

    with :ok <- run_scope_validator(validator, scope, tool_names),
         true <- tools_allowed_for_scope?(tool_modules, scope) do
      :ok
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      false -> {:error, :invalid_tools}
      _ -> {:error, :invalid_scope}
    end
  end

  defp run_scope_validator(nil, _scope, _tool_names), do: :ok

  defp run_scope_validator(fun, scope, tool_names) when is_function(fun, 2) do
    fun.(scope, tool_names)
  end

  defp run_scope_validator(fun, scope, _tool_names) when is_function(fun, 1) do
    fun.(scope)
  end

  defp tools_allowed_for_scope?(tool_modules, scope) do
    Enum.all?(tool_modules, fn {_name, mod} ->
      if function_exported?(mod, :allowed?, 1), do: mod.allowed?(scope), else: true
    end)
  end
end
