defmodule Sec9.MCPAdapter do
  @moduledoc """
  `Sec9.MCP.Adapter` implementation for sandboxed agent runs.

  Enforces run authorization, per-run call budgets, isolated `Task.Supervisor`
  execution with timeouts, byte limits, secret redaction, and `mcp.jsonl`
  audit logging.
  """

  @behaviour Sec9.MCP.Adapter

  alias Sec9.{Artifacts, MCP, Run, Supervisor, Tool}

  @impl true
  def authorize(token), do: Run.authorize(Sec9, token)

  @impl true
  def list_tools(%Run{} = run) do
    sanitizer = Map.get(run.sandbox, :schema_sanitizer, true)

    run.tools
    |> Enum.flat_map(fn name ->
      case Map.fetch(run.tool_modules, name) do
        {:ok, mod} ->
          definition = mod.definition(run)
          [maybe_sanitize(definition, sanitizer)]

        :error ->
          []
      end
    end)
  end

  @impl true
  def call_tool(%Run{} = run, id, name, args) do
    case Run.begin_call(run.server, run.id, run.token, name) do
      {:ok, ref, permission} ->
        try do
          result = if permission == :ok, do: execute(run, name, args), else: permission
          Artifacts.audit_tool_call(run, id, name, args, MCP.tool_result(result))
          result
        after
          Run.end_call(run.server, run.id, ref)
        end

      _ ->
        {:error, "run_expired"}
    end
  end

  defp execute(run, name, args) do
    tasks = Supervisor.tasks_name(run.server)

    task =
      Task.Supervisor.async_nolink(tasks, fn ->
        try do
          dispatch_tool(run, name, args)
        rescue
          _ -> {:error, "tool_failed"}
        end
      end)

    reply = Task.yield(task, run.tool_timeout_ms) || Task.shutdown(task, :brutal_kill)
    encode_reply(run, reply)
  end

  defp dispatch_tool(run, name, args) do
    case Map.fetch(run.tool_modules, name) do
      {:ok, mod} -> mod.call(run, args)
      :error -> {:error, "tool_not_authorized"}
    end
  end

  defp encode_reply(run, {:ok, {:ok, {:content, content}}}) do
    with {:ok, json} <- encode(run, content), do: {:ok, {:content, JSON.decode!(json)}}
  end

  defp encode_reply(run, {:ok, {status, value}}) when status in [:ok, :error] do
    with {:ok, json} <- encode(run, value), do: {status, json}
  end

  defp encode_reply(_run, _reply), do: {:error, "tool_timeout_or_exit"}

  defp encode(run, value) do
    json = JSON.encode!(value)

    if byte_size(json) <= run.max_tool_bytes,
      do: {:ok, Artifacts.redact(json, run.secrets)},
      else: {:error, "tool_output_too_large"}
  end

  defp maybe_sanitize(definition, nil), do: definition

  defp maybe_sanitize(definition, sanitizer) when is_function(sanitizer, 1) do
    update_in(definition, ["inputSchema"], sanitizer)
  end

  defp maybe_sanitize(definition, true) do
    update_in(definition, ["inputSchema"], &Tool.sanitize_schema/1)
  end

  defp maybe_sanitize(definition, false), do: definition
end
