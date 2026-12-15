defmodule Sec9.ToolTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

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

  property "sanitize_schema is idempotent, strips bare \\S, and preserves literal keys" do
    literal_keys = ["const", "enum", "default", "examples"]

    schema_gen =
      StreamData.tree(
        StreamData.one_of([
          StreamData.string(:printable, max_length: 10),
          StreamData.integer(),
          StreamData.boolean(),
          StreamData.constant(%{"pattern" => "\\S"})
        ]),
        fn child ->
          key_gen =
            StreamData.one_of([
              StreamData.member_of(["pattern", "properties", "items" | literal_keys]),
              StreamData.string(:alphanumeric, min_length: 1, max_length: 8)
            ])

          value_gen =
            StreamData.one_of([
              StreamData.constant("\\S"),
              StreamData.constant("^.+$"),
              child
            ])

          StreamData.one_of([
            StreamData.map_of(key_gen, value_gen, max_length: 4),
            StreamData.list_of(child, max_length: 3)
          ])
        end
      )

    check all(schema <- schema_gen) do
      sanitized = Tool.sanitize_schema(schema)
      assert Tool.sanitize_schema(sanitized) == sanitized
      assert_no_bare_pattern!(sanitized)
      assert_literals_preserved!(schema, sanitized)
    end
  end

  defp assert_no_bare_pattern!(map) when is_map(map) do
    refute map["pattern"] == "\\S"

    Enum.each(map, fn
      {key, _value} when key in ["const", "enum", "default", "examples"] -> :ok
      {_key, value} -> assert_no_bare_pattern!(value)
    end)
  end

  defp assert_no_bare_pattern!(list) when is_list(list),
    do: Enum.each(list, &assert_no_bare_pattern!/1)

  defp assert_no_bare_pattern!(_other), do: :ok

  defp assert_literals_preserved!(orig, sanitized) when is_map(orig) and is_map(sanitized) do
    Enum.each(orig, fn
      {key, value} when key in ["const", "enum", "default", "examples"] ->
        assert sanitized[key] == value

      {key, value} ->
        if Map.has_key?(sanitized, key), do: assert_literals_preserved!(value, sanitized[key])
    end)
  end

  defp assert_literals_preserved!(orig, sanitized) when is_list(orig) and is_list(sanitized) do
    Enum.zip(orig, sanitized)
    |> Enum.each(fn {a, b} -> assert_literals_preserved!(a, b) end)
  end

  defp assert_literals_preserved!(_orig, _sanitized), do: :ok
end
