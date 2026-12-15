defmodule Sec9.RunTest do
  use ExUnit.Case, async: false
  use Mimic

  alias Sec9.Agents.Goose
  alias Sec9.Agents.Goose.Provider
  alias Sec9.{Run, Sandbox}
  alias Sec9.TestTools.{Echo, ScopedOnly}

  defmodule MinimalAgent do
    @moduledoc false
    @behaviour Sec9.Agent

    @impl true
    def validate(opts) do
      case Keyword.fetch(opts, :api_key) do
        {:ok, key} when is_binary(key) and key != "" -> {:ok, %{api_key: key}}
        _ -> {:error, :missing_api_key}
      end
    end

    @impl true
    def secrets(%{api_key: key}), do: [key]

    @impl true
    def manifest_metadata(_config), do: %{"agent" => "minimal"}

    @impl true
    def entrypoint(_run), do: "/bin/bash"

    @impl true
    def prepare(%Run{} = run) do
      socket = Path.join(run.sandbox.socket_mount_dir, "mcp.sock")

      script = """
      #!/bin/bash
      set -euo pipefail
      token=${#{run.sandbox.token_env}:?}
      printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"write_result","arguments":{"result":{"ok":true},"explanation":"Minimal agent"}}}' | \\
        curl --silent --show-error --noproxy '*' --unix-socket "#{socket}" \\
          -H "Authorization: Bearer $token" -H "Content-Type: application/json" \\
          --data-binary @- http://localhost#{run.sandbox.mcp_path} >/dev/null
      printf '%s\\n' "$MINIMAL_SECRET" >&2
      printf 'done\\n'
      """

      path = Path.join(run.workspace, "agent.sh")
      File.write!(path, script)
      File.chmod!(path, 0o700)
    end

    @impl true
    def env(%Run{agent_config: %{api_key: key}}) do
      [{"MINIMAL_SECRET", key}]
    end

    @impl true
    def run_args(_run), do: ["/workspace/agent.sh"]

    @impl true
    def normalize_events(%Run{} = run) do
      source = Path.join(run.artifacts, "stdout.log")
      content = if File.regular?(source), do: File.read!(source), else: ""
      File.write!(Path.join(run.artifacts, "events.jsonl"), content)
      String.trim(content) == "done"
    end
  end

  setup :set_mimic_global

  setup context do
    suffix = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    server = Module.concat(__MODULE__, "S#{suffix}")
    workspace_root = Path.join(System.tmp_dir!(), "sec9-work-#{suffix}")
    artifacts_root = Path.join(System.tmp_dir!(), "sec9-art-#{suffix}")
    fixture = Path.expand("../fixtures/goose.sh", __DIR__)
    File.chmod!(fixture, 0o755)

    sup_opts = [
      name: server,
      workspace_root: workspace_root,
      artifacts_root: artifacts_root,
      agent: {Goose, executable: fixture},
      tools: [Echo, ScopedOnly],
      timeout_ms: Map.get(context, :run_timeout_ms, 10_000),
      max_result_bytes: 1024,
      scope_validator: Map.get(context, :scope_validator),
      result_validator: Map.get(context, :result_validator),
      bandit_options: [thousand_island_options: [num_acceptors: 2]]
    ]

    start_supervised!({Sec9, sup_opts})

    on_exit(fn ->
      File.rm_rf!(workspace_root)
      File.rm_rf!(artifacts_root)
    end)

    %{
      server: server,
      workspace_root: workspace_root,
      artifacts_root: artifacts_root,
      sup_opts: sup_opts
    }
  end

  defp provider(opts \\ []) do
    Provider.openrouter(
      Keyword.merge(
        [
          api_key: "test-openrouter-secret-never-return",
          model: "test-model"
        ],
        opts
      )
    )
  end

  defp options(prompt, extra \\ []) do
    Keyword.merge(
      [
        owner: "test-owner",
        prompt: prompt,
        agent: {Goose, provider: provider()},
        tools: ["echo"],
        result_schema: %{
          "type" => "object",
          "properties" => %{"ok" => %{"const" => true}},
          "required" => ["ok"],
          "additionalProperties" => false
        }
      ],
      extra
    )
  end

  defp finish(server, id, attempts \\ 1_000)
  defp finish(_server, _id, 0), do: flunk("run did not finish")

  defp finish(server, id, attempts) do
    case Sec9.get_run(server, id, "test-owner") do
      {:ok, %{"status" => "running"}} ->
        Process.sleep(5)
        finish(server, id, attempts - 1)

      {:ok, manifest} ->
        manifest
    end
  end

  test "enforces sandbox isolation, MCP auth, redaction, and full artifact export",
       %{server: server, workspace_root: workspace_root, artifacts_root: artifacts_root} do
    {:ok, id} =
      Sec9.start_run(server, options("verify-sandbox {{ literal }} {% not a template %}"))

    manifest = finish(server, id)

    assert manifest["status"] == "completed",
           File.read!(Path.join(manifest["artifacts_dir"], "stderr.log"))

    assert manifest["agent"] == "goose"
    assert manifest["provider"] == "openrouter"
    assert manifest["model"] == "test-model"
    assert manifest["session_complete"]
    assert manifest["capture_complete"]

    artifacts = manifest["artifacts_dir"]
    assert artifacts == Path.join(artifacts_root, id)
    assert File.read!(Path.join(artifacts, "result.json")) |> JSON.decode!() == %{"ok" => true}
    assert File.read!(Path.join(artifacts, "events.jsonl")) =~ "before compaction"
    assert File.read!(Path.join(artifacts, "session.json")) =~ "compacted summary"
    assert File.read!(Path.join(artifacts, "mcp.jsonl")) =~ "hello sandbox"
    refute File.exists?(Path.join([workspace_root, "work", id]))

    for file <- Path.wildcard(Path.join(artifacts, "*")) do
      refute File.read!(file) =~ "test-openrouter-secret-never-return"
    end

    assert {:error, :not_found} = Sec9.get_run(server, id, "another-owner")

    assert {:error, :unknown_options} =
             Sec9.start_run(server, options("ok", unknown: true))
  end

  test "supports custom Sec9.Agent implementations without session export", %{server: server} do
    assert {:ok, %{id: id, result: %{"ok" => true}, artifacts_dir: artifacts}} =
             Sec9.run(
               server,
               options("custom agent run",
                 agent: {MinimalAgent, api_key: "minimal-agent-secret-token"}
               )
             )

    assert {:ok, manifest} = Sec9.get_run(server, id, "test-owner")
    assert manifest["status"] == "completed"
    assert manifest["agent"] == "minimal"
    assert manifest["session_export"] == "skipped"
    refute manifest["session_complete"]
    refute File.read!(Path.join(artifacts, "stderr.log")) =~ "minimal-agent-secret-token"
    assert File.read!(Path.join(artifacts, "stderr.log")) =~ "[REDACTED]"
  end

  test "rejects missing explicit goose executable and non-absolute mount paths", %{server: server} do
    assert {:error, :executable_not_found} =
             Sec9.start_run(
               server,
               options("ok", agent: {Goose, provider: provider(), executable: "/no/such/goose"})
             )

    defmodule BadMountAgent do
      @behaviour Sec9.Agent
      @impl true
      def validate(_), do: {:ok, %{}}
      @impl true
      def secrets(_), do: []
      @impl true
      def manifest_metadata(_), do: %{"agent" => "bad"}
      @impl true
      def mounts(_), do: [{:ro, "--bind", "/opt/bad"}]
      @impl true
      def entrypoint(_), do: "/bin/true"
      @impl true
      def prepare(_), do: :ok
      @impl true
      def env(_), do: []
      @impl true
      def run_args(_), do: []
      @impl true
      def normalize_events(_), do: false
    end

    assert {:error, %{"status" => "failed", "artifacts_dir" => artifacts}} =
             Sec9.run(server, options("ok", agent: BadMountAgent))

    assert File.read!(Path.join(artifacts, "stderr.log")) =~ "invalid sandbox mount path"
  end

  test "validates run options, default agent callbacks, and redacts GenServer status",
       %{server: server, artifacts_root: artifacts_root} do
    {:ok, config} = Sec9.Supervisor.config(server)

    assert {:error, :invalid_options} = Run.build(:not_a_list, config)
    assert {:error, :invalid_options} = Run.build(options("ok", manifest_extra: :bad), config)
    assert {:error, :owner_required} = Run.build(options("ok", owner: ""), config)
    assert {:error, :invalid_prompt} = Run.build(options(""), config)
    assert {:error, :invalid_schema} = Run.build(options("ok", result_schema: :bad), config)
    assert {:error, :invalid_tools} = Run.build(options("ok", tools: :bad), config)
    assert {:error, :invalid_tools} = Run.build(options("ok", tools: [String]), config)
    assert {:error, :invalid_agent} = Run.build(options("ok", agent: String), config)

    assert {:error, :bad_scope} =
             Run.build(
               options("ok", scope_validator: fn _scope -> {:error, :bad_scope} end),
               config
             )

    fn_config = %{config | agent: fn -> {:ok, {Goose, provider: provider()}} end}
    assert {:ok, _run} = Run.build(Keyword.delete(options("ok"), :agent), fn_config)

    assert {:error, :not_found} = Sec9.get_run("missing", "owner")
    assert {:error, :not_found} = Sec9.get_run("missing", "owner", artifacts_root: artifacts_root)
    assert {:error, :not_found} = Sec9.cancel("missing", "owner")

    {:ok, id} = Sec9.start_run(server, options("wait"))
    pid = Run.lookup(server, id)
    status = :sys.get_status(pid)
    refute inspect(status) =~ "test-openrouter-secret-never-return"
    assert {:error, :not_found} = Sec9.cancel(server, id, "wrong-owner")
    assert :ok = Sec9.cancel(server, id, "test-owner")
    assert finish(server, id)["status"] == "cancelled"
  end

  test "supports OpenAI-compatible and Anthropic providers", %{server: server} do
    compat =
      Provider.openai_compatible(
        name: "custom-llm",
        host: "https://api.example.com",
        api_key: "custom-secret-key-value",
        model: "custom-model"
      )

    assert {:ok, %{id: id, result: %{"ok" => true}, artifacts_dir: artifacts}} =
             Sec9.run(server, options("ok", agent: {Goose, provider: compat}))

    assert {:ok, manifest} = Sec9.get_run(server, id, "test-owner")
    assert manifest["provider"] == "custom-llm"
    assert manifest["model"] == "custom-model"

    for file <- Path.wildcard(Path.join(artifacts, "*")) do
      refute File.read!(file) =~ "custom-secret-key-value"
    end
  end

  test "enforces tool allowed?/1 and custom scope_validator", %{server: server} do
    assert {:error, :invalid_tools} =
             Sec9.start_run(server, options("ok", tools: ["scoped_only"], scope: %{}))

    assert {:ok, %{result: %{"ok" => true}}} =
             Sec9.run(
               server,
               options("ok", tools: ["scoped_only"], scope: %{allow_scoped: true})
             )

    assert {:error, :invalid_scope} =
             Sec9.start_run(
               server,
               options("ok",
                 scope: %{tenant: nil},
                 scope_validator: fn scope, _tools ->
                   if is_integer(scope[:tenant]), do: :ok, else: {:error, :invalid_scope}
                 end
               )
             )
  end

  test "enforces custom result_validator inside write_result", %{server: server} do
    validator = fn _run, _result, _explanation -> {:error, "provenance_missing"} end

    assert {:error, %{"status" => "failed", "artifacts_dir" => artifacts}} =
             Sec9.run(
               server,
               options("reject-validator", result_validator: validator)
             )

    assert File.read!(Path.join(artifacts, "mcp.jsonl")) =~ "provenance_missing"
    refute File.exists?(Path.join(artifacts, "result.json"))
  end

  test "disabled tools cannot be called while write_result remains enabled", %{server: server} do
    {:ok, id} = Sec9.start_run(server, options("disabled-tool", tools: []))
    manifest = finish(server, id)
    assert manifest["status"] == "completed"
    assert File.read!(Path.join(manifest["artifacts_dir"], "mcp.jsonl")) =~ "tool_not_authorized"
  end

  test "Bash ignores inherited startup hooks, functions, and private env vars",
       %{server: server, workspace_root: dir} do
    hook = Path.join(dir, "bash-env")
    File.write!(hook, "exit 97\n")

    inherited = %{
      "BASH_ENV" => hook,
      "ENV" => hook,
      "SHELLOPTS" => "xtrace",
      "BASH_FUNC_printf%%" => "() { exit 98; }",
      "GOOSE_MODEL" => "unexpected-model",
      "GOOSE_PROVIDER" => "unexpected-provider",
      "DATABASE_URL" => "private-database-setting",
      "GOOSE-PRIVATE-SETTING" => "not-a-shell-variable"
    }

    previous = Map.new(inherited, fn {name, _} -> {name, System.get_env(name)} end)
    System.put_env(inherited)

    on_exit(fn ->
      for {name, value} <- previous do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end
    end)

    {:ok, id} = Sec9.start_run(server, options("verify-sandbox"))
    manifest = finish(server, id)
    assert manifest["status"] == "completed", inspect(manifest)
    refute File.read!(Path.join(manifest["artifacts_dir"], "stderr.log")) =~ "+ "
  end

  test "unavailable service returns {:error, :unavailable}", %{server: server} do
    stop_supervised!(server)
    assert {:error, :unavailable} = Sec9.start_run(server, options("ok"))
    assert {:error, :unavailable} = Sec9.run(server, options("ok"))
  end

  test "synchronous runs return decoded results and clean up workspace and files",
       %{server: server, workspace_root: dir} do
    assert {:ok, %{id: id, result: %{"ok" => true}, artifacts_dir: artifacts}} =
             Sec9.run(server, options("ok"))

    assert {:ok, manifest} = Sec9.get_run(server, id, "test-owner")
    assert manifest["status"] == "completed"
    assert manifest["session_complete"]
    assert File.exists?(Path.join(artifacts, "session.json"))
    refute File.exists?(Path.join([dir, "work", id]))
    refute File.exists?(Path.join([dir, "files", id]))
    assert is_nil(Run.lookup(server, id))
  end

  @tag run_timeout_ms: 80
  test "deadlines revoke access and return timed_out status", %{server: server} do
    assert {:error, %{"status" => "timed_out", "artifacts_dir" => artifacts}} =
             Sec9.run(server, options("wait"))

    assert File.exists?(Path.join(artifacts, "events.jsonl"))
  end

  test "cancellation drains in-flight tool audit records before returning artifacts",
       %{server: server} do
    Process.register(self(), :sec9_cancel_test)

    {:ok, id} =
      Sec9.start_run(
        server,
        options("wait-tool", scope: %{notify_name: :sec9_cancel_test, delay_ms: 80})
      )

    assert_receive {:tool_called, "echo", "slow call"}, 2_000
    assert :ok = Sec9.cancel(server, id, "test-owner")
    manifest = finish(server, id)
    assert manifest["status"] == "cancelled"
    assert File.read!(Path.join(manifest["artifacts_dir"], "mcp.jsonl")) =~ "slow call"
  end

  test "exiting the synchronous caller cancels the run and stops its runner",
       %{server: server} do
    {caller, ref, id} = start_sync_run(server)
    state = :sys.get_state(Run.lookup(server, id))
    runner_ref = Process.monitor(state.task.pid)

    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}
    assert finish(server, id)["status"] == "cancelled"
    assert_receive {:DOWN, ^runner_ref, :process, _, _}, 1_000
    assert {:error, :unauthorized} = Run.authorize(server, state.run.token)
  end

  test "a killed run stops its runner and releases the synchronous caller", %{server: server} do
    {caller, ref, id} = start_sync_run(server)
    Process.exit(Run.lookup(server, id), :kill)

    assert_receive {:sync_result, {:error, %{"id" => ^id, "status" => "interrupted"}}}, 5_000
    assert_receive {:DOWN, ^ref, :process, ^caller, :normal}
  end

  test "runner crash finishes the run and manifest stays readable after shutdown",
       %{server: server, artifacts_root: artifacts_root} do
    {caller, ref, id} = start_sync_run(server)
    state = :sys.get_state(Run.lookup(server, id))
    Process.exit(state.task.pid, :kill)

    assert_receive {:sync_result,
                    {:error, %{"id" => ^id, "status" => "failed", "error" => "runner_crashed"}}},
                   5_000

    assert_receive {:DOWN, ^ref, :process, ^caller, :normal}

    stop_supervised!(server)

    assert {:ok, %{"status" => "failed"}} =
             Sec9.get_run(server, id, "test-owner", artifacts_root: artifacts_root)
  end

  test "invalid results fail while retaining the session", %{server: server} do
    for prompt <- ["missing", "malformed", "oversized", "symlink-result"] do
      {:ok, id} = Sec9.start_run(server, options(prompt))
      manifest = finish(server, id)
      assert manifest["status"] == "failed"
      assert manifest["session_complete"]
      refute File.exists?(Path.join(manifest["artifacts_dir"], "result.json"))
    end
  end

  test "export failures retain events and recovery state",
       %{server: server, artifacts_root: artifacts_root} do
    {:ok, id} = Sec9.start_run(server, options("export-failure"))
    manifest = finish(server, id)
    assert manifest["status"] == "failed"
    refute manifest["session_complete"]
    assert File.exists?(Path.join(manifest["artifacts_dir"], "events.jsonl"))
    assert File.dir?(Path.join([artifacts_root, ".recovery", id]))
  end

  test "exiting the PID namespace kills children that inherited output pipes",
       %{server: server} do
    {:ok, id} = Sec9.start_run(server, options("descendant"))
    assert finish(server, id)["status"] == "completed"
  end

  test "restart invalidates tokens and marks interrupted runs",
       %{server: server, sup_opts: sup_opts} do
    {:ok, id} = Sec9.start_run(server, options("wait"))
    entry = :sys.get_state(Run.lookup(server, id))
    stop_supervised!(server)
    start_supervised!({Sec9, sup_opts})

    assert {:error, :unauthorized} = Run.authorize(server, entry.run.token)

    assert {:ok, %{"status" => "interrupted", "session_complete" => false}} =
             Sec9.get_run(server, id, "test-owner")
  end

  defp start_sync_run(server) do
    test_pid = self()

    stub(Sandbox, :prepare, fn run ->
      Mimic.call_original(Sandbox, :prepare, [run])
      send(test_pid, {:run_started, run.id})
    end)

    {caller, ref} =
      spawn_monitor(fn ->
        send(test_pid, {:sync_result, Sec9.run(server, options("wait"))})
      end)

    on_exit(fn -> if Process.alive?(caller), do: Process.exit(caller, :kill) end)
    assert_receive {:run_started, id}, 1_000
    {caller, ref, id}
  end
end
