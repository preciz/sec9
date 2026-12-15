defmodule Sec9.CallBudgetTest do
  use ExUnit.Case, async: false
  use Mimic

  alias Sec9.Agents.Goose
  alias Sec9.Agents.Goose.Provider
  alias Sec9.{Artifacts, MCPAdapter, Run, Runner, Supervisor}
  alias Sec9.TestTools.Echo

  defmodule RichContentTool do
    @behaviour Sec9.Tool
    @impl true
    def name, do: "rich"
    @impl true
    def definition(_run), do: %{"name" => "rich", "inputSchema" => %{"type" => "object"}}

    @impl true
    def call(_run, %{"mode" => "content"}) do
      {:ok, {:content, [%{"type" => "text", "text" => "leak: test-budget-key"}]}}
    end

    def call(_run, %{"mode" => "crash"}), do: raise("boom")
    def call(_run, %{"mode" => "slow"}), do: Process.sleep(200)
    def call(_run, %{"mode" => "large"}), do: {:ok, String.duplicate("x", 200)}
  end

  setup :set_mimic_global

  setup do
    test_pid = self()
    suffix = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    server = Module.concat(__MODULE__, "S#{suffix}")
    workspace_root = Path.join(System.tmp_dir!(), "sec9-budget-work-#{suffix}")
    artifacts_root = Path.join(System.tmp_dir!(), "sec9-budget-art-#{suffix}")

    stub(Runner, :run, fn run ->
      send(test_pid, {:run_ready, run.id})

      receive do
        :cancel -> Artifacts.manifest(run, "cancelled")
      end
    end)

    start_supervised!(
      {Sec9,
       name: server,
       workspace_root: workspace_root,
       artifacts_root: artifacts_root,
       agent: Goose,
       tools: [Echo, RichContentTool],
       bandit_options: [thousand_island_options: [num_acceptors: 2]]}
    )

    on_exit(fn ->
      File.rm_rf!(workspace_root)
      File.rm_rf!(artifacts_root)
    end)

    %{server: server}
  end

  test "research exhaustion leaves four write_result attempts including validation retries",
       %{server: server} do
    run = start_run(server, 2)
    assert hd(run.secrets) == "test-budget-key"
    assert {:ok, _} = tool(run, "echo", %{"query" => "hello"})
    assert {:error, error} = tool(run, "echo", %{"query" => 123})
    assert error =~ "invalid_arguments"

    assert {:error, error} = tool(run, "echo", %{})
    assert error =~ "Research call limit reached"
    assert error =~ "write_result"

    assert {:error, error} = tool(run, "write_result", %{"result" => %{"ok" => true}})
    assert error =~ "invalid_arguments"
    refute File.exists?(Path.join(run.workspace, "result.json"))

    assert {:ok, _} = tool(run, "write_result", result_args())
    saved = File.read!(Path.join(run.workspace, "result.json"))
    assert JSON.decode!(saved) == %{"ok" => true}

    assert {:ok, _} = tool(run, "write_result", result_args())
    assert {:ok, _} = tool(run, "write_result", result_args())

    assert {:error, error} = tool(run, "write_result", result_args())
    assert error =~ "write_result limit reached (4 attempts)"
    assert File.read!(Path.join(run.workspace, "result.json")) == saved

    audit = File.read!(Path.join(run.artifacts, "mcp.jsonl"))
    assert audit =~ "Research call limit reached"
    assert audit =~ "write_result limit reached"
  end

  test "concurrent research calls cannot exceed the shared budget", %{server: server} do
    run = start_run(server, 2)

    results = concurrent_calls(run, "echo", %{"query" => "hello"})
    assert Enum.count(results, &match?({:ok, _}, &1)) == 2
    assert Enum.count(results, &match?({:error, _}, &1)) == 8
    assert {:ok, _} = tool(run, "write_result", result_args())
  end

  test "concurrent invalid saves consume at most four attempts and leave research available",
       %{server: server} do
    run = start_run(server, 2)
    results = concurrent_calls(run, "write_result", %{})

    assert Enum.count(results, fn {:error, error} -> error =~ "invalid_arguments" end) == 4

    assert Enum.count(results, fn {:error, error} -> error =~ "write_result limit reached" end) ==
             6

    refute File.exists?(Path.join(run.workspace, "result.json"))
    assert {:ok, _} = tool(run, "echo", %{"query" => "hello"})
  end

  test "budgets are separate for each run and zero research calls still permit saving",
       %{server: server} do
    first = start_run(server, 0)
    second = start_run(server, 0)

    assert {:error, error} = tool(first, "echo", %{"query" => "hello"})
    assert error =~ "Research call limit reached"

    for _ <- 1..4, do: assert({:ok, _} = tool(first, "write_result", result_args()))
    assert {:error, _} = tool(first, "write_result", result_args())
    assert {:ok, _} = tool(second, "write_result", result_args())
  end

  test "MCPAdapter handles content blocks, crashes, timeouts, size limits, and expired runs",
       %{server: server} do
    {:ok, config} = Supervisor.config(server)

    {:ok, unstarted} =
      Run.build(
        [
          owner: "budget-test",
          prompt: "unstarted",
          agent_opts: [
            provider: Provider.openrouter(api_key: "test-budget-key", model: "test-model")
          ],
          tools: [RichContentTool],
          result_schema: %{"type" => "object"}
        ],
        config
      )

    assert {:error, "run_expired"} = tool(unstarted, "rich", %{"mode" => "content"})

    run =
      start_run(server, 10, tools: [RichContentTool], tool_timeout_ms: 40, max_tool_bytes: 100)

    assert {:ok, {:content, [%{"type" => "text", "text" => "leak: [REDACTED]"}]}} =
             tool(run, "rich", %{"mode" => "content"})

    assert {:error, "\"tool_failed\""} = tool(run, "rich", %{"mode" => "crash"})
    assert {:error, "tool_timeout_or_exit"} = tool(run, "rich", %{"mode" => "slow"})
    assert {:error, "tool_output_too_large"} = tool(run, "rich", %{"mode" => "large"})
  end

  defp start_run(server, max_tool_calls, extra \\ []) do
    {:ok, config} = Supervisor.config(server)

    {:ok, run} =
      Run.build(
        Keyword.merge(
          [
            owner: "budget-test",
            prompt: "Test tool budgets",
            agent_opts: [
              provider: Provider.openrouter(api_key: "test-budget-key", model: "test-model")
            ],
            tools: ["echo"],
            max_tool_calls: max_tool_calls,
            result_schema: %{
              "type" => "object",
              "properties" => %{"ok" => %{"const" => true}},
              "required" => ["ok"],
              "additionalProperties" => false
            }
          ],
          extra
        ),
        config
      )

    {:ok, _pid} = DynamicSupervisor.start_child(Supervisor.runs_name(server), {Run, run})
    assert_receive {:run_ready, id}
    assert id == run.id
    run
  end

  defp result_args, do: %{"result" => %{"ok" => true}, "explanation" => "Checked findings."}

  defp tool(run, name, args),
    do: MCPAdapter.call_tool(run, System.unique_integer([:positive]), name, args)

  defp concurrent_calls(run, name, args) do
    1..10
    |> Task.async_stream(fn _ -> tool(run, name, args) end, max_concurrency: 10)
    |> Enum.map(fn {:ok, result} -> result end)
  end
end
