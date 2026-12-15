defmodule Sec9.Tool do
  @moduledoc """
  Behaviour for host-side MCP tools exposed to a sandboxed agent run.

  Tools execute in the host Elixir VM under `Task.Supervisor`, outside the
  Bubblewrap sandbox. Each call receives the `%Sec9.Run{}` struct
  (including `run.scope` and `run.files`) and the decoded JSON argument map.

  ## Return values

    * `{:ok, value}` - JSON-encoded and returned as MCP text content.
    * `{:ok, {:content, blocks}}` - returned directly as MCP content blocks
      (for example text and base64 image blocks).
    * `{:error, reason}` - JSON-encoded and returned with `isError: true`.

  ## Example

      defmodule MyApp.Tools.Echo do
        @behaviour Sec9.Tool

        @impl true
        def name, do: "echo"

        @impl true
        def definition(_run) do
          %{
            "name" => name(),
            "description" => "Echoes back a message.",
            "inputSchema" => %{
              "type" => "object",
              "additionalProperties" => false,
              "properties" => %{"text" => %{"type" => "string", "minLength" => 1}},
              "required" => ["text"]
            }
          }
        end

        @impl true
        def call(_run, %{"text" => text}) when is_binary(text) do
          {:ok, %{"echo" => text}}
        end

        def call(_run, _args), do: {:error, "invalid_arguments"}
      end
  """

  @type result :: {:ok, term()} | {:ok, {:content, [map()]}} | {:error, term()}

  @callback name() :: String.t()
  @callback definition(Sec9.Run.t()) :: map()
  @callback call(Sec9.Run.t(), map()) :: result()
  @callback allowed?(scope :: term()) :: boolean()

  @optional_callbacks [allowed?: 1]

  @doc """
  Removes bare `"pattern" => "\\\\S"` constraints from an advertised JSON Schema.

  Some LLM providers interpret `"pattern": "\\\\S"` as a full-string constraint
  and generate one-character values. Keeping `"pattern"` for server-side `JSV`
  validation while removing it from the advertised schema avoids that bug.
  Literal values inside `const`, `enum`, `default`, and `examples` are preserved.
  """
  @spec sanitize_schema(term()) :: term()
  def sanitize_schema(schema) when is_map(schema) do
    schema = if schema["pattern"] == "\\S", do: Map.delete(schema, "pattern"), else: schema

    Map.new(schema, fn
      {key, value} when key in ["const", "enum", "default", "examples"] -> {key, value}
      {key, value} -> {key, sanitize_schema(value)}
    end)
  end

  def sanitize_schema(schema) when is_list(schema), do: Enum.map(schema, &sanitize_schema/1)
  def sanitize_schema(schema), do: schema
end
