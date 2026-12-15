defmodule Sec9.MCPTest do
  use ExUnit.Case, async: true

  import Plug.Conn

  alias Sec9.MCP

  defmodule Adapter do
    @behaviour Sec9.MCP.Adapter

    @impl true
    def authorize("test-token"), do: {:ok, {:client, self()}}
    def authorize(_), do: {:error, :unauthorized}

    @impl true
    def list_tools({:client, pid}) do
      send(pid, :tools_listed)
      [%{"name" => "echo", "inputSchema" => %{"type" => "object"}}]
    end

    @impl true
    def call_tool({:client, pid}, id, name, args) do
      send(pid, {:tool_called, id, name, args})
      if name == "echo", do: {:ok, JSON.encode!(args)}, else: {:error, "tool_not_authorized"}
    end
  end

  defp request(method, params \\ %{}) do
    %{"jsonrpc" => "2.0", "id" => 73, "method" => method, "params" => params}
  end

  defp call(body, opts \\ []) do
    body = if is_binary(body), do: body, else: JSON.encode!(body)

    conn =
      Plug.Test.conn(Keyword.get(opts, :method, "POST"), Keyword.get(opts, :path, "/mcp"), body)

    headers =
      Map.merge(
        %{"authorization" => "Bearer test-token"},
        Map.new(Keyword.get(opts, :headers, []))
      )

    conn =
      Enum.reduce(headers, conn, fn {name, value}, conn ->
        if value, do: put_req_header(conn, name, value), else: conn
      end)

    plug_opts = Keyword.get(opts, :plug_opts, adapter: Adapter)
    MCP.call(conn, MCP.init(plug_opts))
  end

  test "initializes the supported protocol with configurable server metadata" do
    conn =
      call(request("initialize", %{"protocolVersion" => "unsupported"}),
        plug_opts: [adapter: Adapter, server_name: "demo", server_version: "2.0.0"]
      )

    assert conn.status == 200

    assert %{
             "jsonrpc" => "2.0",
             "id" => 73,
             "result" => %{
               "protocolVersion" => "2025-06-18",
               "capabilities" => %{"tools" => %{}},
               "serverInfo" => %{"name" => "demo", "version" => "2.0.0"}
             }
           } = JSON.decode!(conn.resp_body)

    assert call(request("ping")).resp_body |> JSON.decode!() |> Map.fetch!("result") == %{}
  end

  test "delegates listing and calls with opaque context and preserves request identity" do
    conn = call(request("tools/list"), headers: [{"mcp-protocol-version", "2025-06-18"}])

    assert get_in(JSON.decode!(conn.resp_body), ["result", "tools"]) ==
             [%{"name" => "echo", "inputSchema" => %{"type" => "object"}}]

    assert_receive :tools_listed

    args = %{"message" => "hello"}
    conn = call(request("tools/call", %{"name" => "echo", "arguments" => args}))
    assert_receive {:tool_called, 73, "echo", ^args}

    assert %{"id" => 73, "result" => %{"isError" => false, "content" => [content]}} =
             JSON.decode!(conn.resp_body)

    assert content["type"] == "text"
    assert JSON.decode!(content["text"]) == args
  end

  test "formats adapter errors as MCP tool errors" do
    conn = call(request("tools/call", %{"name" => "denied"}))
    assert conn.status == 200
    assert_receive {:tool_called, 73, "denied", %{}}

    assert %{
             "id" => 73,
             "result" => %{
               "isError" => true,
               "content" => [%{"type" => "text", "text" => "tool_not_authorized"}]
             }
           } = JSON.decode!(conn.resp_body)
  end

  test "rejects missing or invalid credentials, disallowed origins, and other paths" do
    for opts <- [
          [headers: [{"authorization", nil}]],
          [headers: [{"authorization", "Bearer wrong"}]],
          [headers: [{"origin", "https://untrusted.example"}]],
          [path: "/other"]
        ] do
      assert call(request("tools/list"), opts).status == 403
    end

    refute_received :tools_listed
  end

  test "rejects unsupported protocol headers and malformed requests" do
    assert call(request("ping"), headers: [{"mcp-protocol-version", "2025-03-26"}]).status == 400

    for body <- ["not JSON", %{}, request("ping", nil), request(42)] do
      conn = call(body)
      assert conn.status == 400
      assert get_in(JSON.decode!(conn.resp_body), ["error", "code"]) == -32_600
    end
  end

  test "rejects unsupported methods and HTTP verbs" do
    conn = call(request("resources/list"))
    assert get_in(JSON.decode!(conn.resp_body), ["error", "code"]) == -32_601

    conn = call("", method: "GET")
    assert conn.status == 405
    assert get_resp_header(conn, "allow") == ["POST"]
  end

  test "notifications return 202 and do not execute tools" do
    notification = request("tools/call", %{"name" => "echo"}) |> Map.delete("id")
    conn = call(notification)
    assert conn.status == 202
    assert conn.resp_body == ""
    refute_received {:tool_called, _, _, _}
  end
end
