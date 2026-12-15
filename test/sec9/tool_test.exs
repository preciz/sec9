defmodule Sec9.ToolTest do
  use ExUnit.Case, async: true

  alias Sec9.{MCPAdapter, Run, Tool}
  alias Sec9.TestTools.Echo
  alias Sec9.Tools.WriteResult

  test "sanitize_schema strips bare non-whitespace patterns while preserving literal values" do
    literal = %{"pattern" => "\\S"}

    schema = %{
      "type" => "object",
      "properties" => %{
        "query" => %{"type" => "string", "minLength" => 1, "pattern" => "\\S"},
        "email" => %{"type" => "string", "pattern" => "^.+@.+$"},
        "literal" => %{
          "const" => literal,
          "enum" => [literal],
          "default" => literal,
          "examples" => [literal]
        }
      }
    }

    sanitized = Tool.sanitize_schema(schema)
    refute Map.has_key?(sanitized["properties"]["query"], "pattern")
    assert sanitized["properties"]["query"]["minLength"] == 1
    assert sanitized["properties"]["email"]["pattern"] == "^.+@.+$"
    assert sanitized["properties"]["literal"] == schema["properties"]["literal"]
  end

  test "MCPAdapter.list_tools supports true, false, nil, and custom schema sanitizers" do
    base = %Run{
      tools: ["echo", "write_result", "missing"],
      tool_modules: %{"echo" => Echo, "write_result" => WriteResult},
      result_schema: %{"type" => "object"},
      sandbox: %{schema_sanitizer: true}
    }

    tools = Map.new(MCPAdapter.list_tools(base), &{&1["name"], &1["inputSchema"]})
    refute Map.has_key?(get_in(tools, ["echo", "properties", "query"]), "pattern")
    refute Map.has_key?(tools, "missing")

    for disabled <- [false, nil] do
      raw =
        Map.new(
          MCPAdapter.list_tools(%{base | sandbox: %{schema_sanitizer: disabled}}),
          &{&1["name"], &1["inputSchema"]}
        )

      assert get_in(raw, ["echo", "properties", "query", "pattern"]) == "\\S"
    end

    custom =
      Map.new(
        MCPAdapter.list_tools(%{
          base
          | sandbox: %{schema_sanitizer: fn schema -> Map.put(schema, "x-custom", true) end}
        }),
        &{&1["name"], &1["inputSchema"]}
      )

    assert get_in(custom, ["echo", "x-custom"]) == true
    assert {:error, :unauthorized} = MCPAdapter.authorize("invalid-token")
  end

  test "WriteResult enforces custom result_validator before saving" do
    run = %Run{
      id: "abc",
      server: Sec9,
      token: "abc.tok",
      result_schema: %{
        "type" => "object",
        "properties" => %{"ok" => %{"type" => "boolean"}},
        "required" => ["ok"]
      },
      result_validator: fn _run, result, _explanation ->
        if result["ok"], do: {:error, "custom_rejection"}, else: :ok
      end
    }

    assert {:error, "custom_rejection"} =
             WriteResult.call(run, %{"result" => %{"ok" => true}, "explanation" => "test"})
  end
end
