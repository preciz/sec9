defmodule Sec9.Runner do
  @moduledoc """
  Executes a prepared sandboxed agent run, streams redacted output, exports
  optional session artifacts, validates `result.json`, and cleans up the
  workspace.
  """

  alias Sec9.{Artifacts, Run, Sandbox}

  @doc """
  Runs the full lifecycle for `run` and returns its final manifest map.
  """
  @spec run(Run.t()) :: map()
  def run(%Run{} = run) do
    Sandbox.prepare(run)
    execution = execute(run, run.agent.run_args(run), "stdout.log", "stderr.log", run.timeout_ms)
    :ok = Run.revoke(run.server, run.id, run.tool_timeout_ms + 5_000)
    capture_complete? = run.agent.normalize_events(run)
    session = export_session(run)
    result = collect_result(run)

    session_ok? = match?({:ok, _}, session) or session == :skip

    success? =
      execution == {:ok, 0} and session_ok? and result == :ok and capture_complete?

    status = run_status(execution, success?)

    session_id =
      case session do
        {:ok, id} -> id
        _ -> nil
      end

    manifest =
      Artifacts.manifest(run, status, %{
        "ended_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "session_id" => session_id,
        "session_complete" => match?({:ok, _}, session),
        "capture_complete" => capture_complete?,
        "execution" => describe(execution),
        "result_validation" => describe(result),
        "session_export" => describe(session),
        "history" =>
          "session.json (when supported) plus append-only events.jsonl and mcp.jsonl; events retain pre-compaction messages"
      })

    clean_workspace(run, session_ok?)
    manifest
  end

  @doc """
  Runs an agent command inside the sandbox with timeout and cancellation support.
  """
  @spec execute(Run.t(), [String.t()], String.t(), String.t(), pos_integer()) ::
          {:ok, non_neg_integer()} | {:error, atom()}
  def execute(%Run{} = run, args, stdout, stderr, timeout) do
    owner = self()
    task = Task.async(fn -> capture(run, args, stdout, stderr, owner) end)
    deadline = System.monotonic_time(:millisecond) + timeout
    await(task, nil, deadline)
  end

  defp export_session(run) do
    if function_exported?(run.agent, :export_session, 2) do
      run.agent.export_session(run, fn args, stdout, stderr, timeout ->
        execute(run, args, stdout, stderr, timeout)
      end)
    else
      :skip
    end
  end

  defp run_status({:error, :cancelled}, _success?), do: "cancelled"
  defp run_status({:error, :timeout}, _success?), do: "timed_out"
  defp run_status(_execution, true), do: "completed"
  defp run_status(_execution, false), do: "failed"

  defp clean_workspace(run, true) do
    File.rm_rf!(run.workspace)
  end

  defp clean_workspace(run, false) do
    # Keep the private workspace for manual recovery if session export failed
    # (including SQLite WAL files). Never expose it as a returned artifact dir.
    recovery = Path.join([Path.dirname(run.artifacts), ".recovery", run.id])
    File.mkdir_p!(Path.dirname(recovery))
    File.chmod!(Path.dirname(recovery), 0o700)

    case File.rename(run.workspace, recovery) do
      :ok -> :ok
      {:error, _} -> :ok
    end
  end

  defp describe(:ok), do: "ok"
  defp describe(:skip), do: "skipped"
  defp describe({:ok, value}), do: %{"ok" => value}
  defp describe({:error, reason}), do: %{"error" => to_string(reason)}

  defp collect_result(run) do
    with {:ok, result} <-
           Artifacts.read_json(Path.join(run.workspace, "result.json"), run.max_result_bytes),
         {:ok, _} <- JSV.validate(result, run.schema) do
      Artifacts.copy_regular(
        Path.join(run.workspace, "result.json"),
        Path.join(run.artifacts, "result.json"),
        run.secrets
      )
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :schema_validation_failed}
    end
  end

  defp await(task, process, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:sandbox_process, pid, exile} when pid == task.pid ->
        await(task, exile, deadline)

      {ref, value} when ref == task.ref ->
        Process.demonitor(ref, [:flush])
        value

      {:DOWN, ref, :process, _, _} when ref == task.ref ->
        {:error, :process_failed}

      :cancel ->
        stop(task, process, :cancelled)
    after
      remaining -> stop(task, process, :timeout)
    end
  end

  defp stop(task, process, reason) do
    process =
      process ||
        receive do
          {:sandbox_process, pid, exile} when pid == task.pid -> exile
        after
          3_000 -> nil
        end

    if process do
      try do
        Exile.Process.kill(process, :sigkill)
      catch
        :exit, _ -> :ok
      end
    end

    # Await Exile's exit so the reader flushes output. Killing PID 1 destroys
    # every descendant process in the sandbox's PID namespace.
    case Task.yield(task, 5_000) do
      nil -> Task.shutdown(task, :brutal_kill)
      _ -> :ok
    end

    {:error, reason}
  end

  defp capture(run, args, stdout, stderr, owner) do
    command = Sandbox.command(run, args)
    env_pairs = Sandbox.env(run)

    launcher_env =
      [{"SEC9_ENV_KEYS", Enum.map_join(env_pairs, " ", &elem(&1, 0))}] ++
        Enum.map(env_pairs, fn {key, value} -> {"SEC9_FWD_" <> key, value} end)

    {:ok, process} = Exile.Process.start_link(command, env: launcher_env, stderr: :consume)
    send(owner, {:sandbox_process, self(), process})
    Exile.Process.close_stdin(process)

    File.open!(Path.join(run.artifacts, stdout), [:write, :binary], fn out ->
      File.open!(Path.join(run.artifacts, stderr), [:append, :binary], fn err ->
        consume(process, %{stdout: out, stderr: err}, %{stdout: "", stderr: ""}, run.secrets)
        Exile.Process.await_exit(process, 5_000)
      end)
    end)
  rescue
    error ->
      message = Artifacts.redact(Exception.message(error), run.secrets)
      _ = File.write(Path.join(run.artifacts, stderr), message <> "\n", [:append])
      {:error, :process_failed}
  end

  defp consume(process, files, tails, secrets) do
    case Exile.Process.read_any(process) do
      {:ok, {channel, bytes}} ->
        {out, tail} = Artifacts.chunk(tails[channel], bytes, secrets)
        :ok = IO.binwrite(files[channel], out)
        consume(process, files, Map.put(tails, channel, tail), secrets)

      :eof ->
        Enum.each(files, fn {channel, file} ->
          IO.binwrite(file, Artifacts.redact(tails[channel], secrets))
        end)

      {:error, _} ->
        raise "Sandbox output pipe failed"
    end
  end
end
