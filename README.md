# Sec9

[![CI](https://github.com/preciz/sec9/actions/workflows/ci.yml/badge.svg)](https://github.com/preciz/sec9/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/sec9.svg)](https://hex.pm/packages/sec9)
[![HexDocs](https://img.shields.io/badge/docs-hexdocs-blue.svg)](https://hexdocs.pm/sec9)
[![License](https://img.shields.io/hexpm/l/sec9.svg)](https://github.com/preciz/sec9/blob/main/LICENSE)

Run AI agents inside a Linux Bubblewrap and seccomp sandbox, connected to your
Elixir application through a private Unix-socket MCP server.

Agent CLIs are pluggable via `Sec9.Agent` (with `Sec9.Agents.Goose` built in).

## Why Sec9

* **Kernel-level isolation:** Bubblewrap unshares user, PID, IPC, and UTS
  namespaces, drops all Linux capabilities, remounts `/` read-only, and installs
  an x86_64 BPF seccomp filter that blocks mount and nested namespace syscalls.
* **Pluggable agent adapters:** Implement `Sec9.Agent` to run any CLI agent
  inside the same sandbox, MCP server, call budget, and redaction pipeline.
* **Clean credential handling:** Agent credentials and per-run MCP tokens cross
  an `exec -c` boundary over file descriptor 4. They never appear in command
  arguments and are redacted across streaming chunk boundaries in logs,
  `mcp.jsonl`, `events.jsonl`, and `session.json`.
* **Schema-validated outputs:** Every run exposes a `write_result` MCP tool
  backed by `JSV` JSON Schema validation and an optional host `result_validator`
  callback (for example to verify output provenance against `mcp.jsonl`).
* **Separate call budgets:** Research tool calls and `write_result` attempts
  use separate counters, so exhausting research calls still lets the agent save
  its result.
* **Standalone MCP Plug:** `Sec9.MCP` can also be mounted on its own with any
  `Sec9.MCP.Adapter` implementation.

## Requirements

* Elixir `~> 1.18` (uses the built-in `JSON` module)
* Linux `x86_64` with user namespaces enabled
* `bwrap` (Bubblewrap), `bash`, and the CLI binary for your chosen `Sec9.Agent`
  (for example `goose` for `Sec9.Agents.Goose`)

## Installation

Add `sec9` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:sec9, "~> 0.1.0"}
  ]
end
```

## Quick Start

### 1. Define a tool

Implement `Sec9.Tool` in your host application. Tools run in your Elixir VM
under `Task.Supervisor`, outside the sandbox:

```elixir
defmodule MyApp.Tools.LookupOrder do
  @behaviour Sec9.Tool

  @impl true
  def name, do: "lookup_order"

  @impl true
  def definition(_run) do
    %{
      "name" => name(),
      "description" => "Looks up an order visible to the current scope.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{"order_id" => %{"type" => "integer"}},
        "required" => ["order_id"]
      }
    }
  end

  @impl true
  def call(run, %{"order_id" => id}) do
    case MyApp.Orders.fetch_for_tenant(run.scope.tenant_id, id) do
      {:ok, order} -> {:ok, order}
      :error -> {:error, "order_not_found"}
    end
  end
end
```

### 2. Supervise `Sec9`

Add `Sec9` to your `Application` supervision tree:

```elixir
children = [
  {Sec9,
   workspace_root: "/tmp/my_app/sec9",
   agent: Sec9.Agents.Goose,
   tools: [MyApp.Tools.LookupOrder]}
]
```

### 3. Run an agent

```elixir
provider =
  Sec9.Agents.Goose.Provider.openrouter(
    api_key: System.fetch_env!("OPENROUTER_API_KEY"),
    model: "anthropic/claude-sonnet-4"
  )

{:ok, %{id: id, result: result, artifacts_dir: dir}} =
  Sec9.run(
    owner: "tenant:42",
    prompt: "Inspect order 99 and report its shipping status.",
    agent: {Sec9.Agents.Goose, provider: provider},
    scope: %{tenant_id: 42},
    tools: ["lookup_order"],
    result_schema: %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["status"],
      "properties" => %{"status" => %{"type" => "string"}}
    }
  )
```

For asynchronous runs, call `Sec9.start_run/1`, poll with `Sec9.get_run/2`, and
stop early with `Sec9.cancel/2`.

## Custom Scope and Result Validation

Keep business rules in your host application using two callbacks:

```elixir
{Sec9,
 workspace_root: "/tmp/my_app/sec9",
 agent: Sec9.Agents.Goose,
 tools: [MyApp.Tools.LookupOrder],
 scope_validator: fn scope, tool_names ->
   if is_integer(scope[:tenant_id]), do: :ok, else: {:error, :invalid_scope}
 end,
 result_validator: fn run, result, _explanation ->
   # Optional provenance check against Path.join(run.artifacts, "mcp.jsonl")
   MyApp.Validator.check(run, result)
 end}
```

## Artifacts

Each run writes redacted audit files under `artifacts_root/<run_id>/`:

* `request.json` - prompt, scope, enabled tools, and result schema
* `run.json` - run manifest, status, timestamps, and export summary
* `result.json` - schema-validated output written by `write_result`
* `events.jsonl` - normalized stream events (retains pre-compaction messages)
* `mcp.jsonl` - append-only audit log of every MCP tool call and reply
* `session.json` - exported agent session snapshot (when supported by the agent)
* `stdout.log` / `stderr.log` - redacted process streams

Use `Sec9.Artifacts.snapshot/1` to bundle these files into a JSON-serializable
map for database or object storage.

## License

MIT. See [LICENSE](LICENSE).
