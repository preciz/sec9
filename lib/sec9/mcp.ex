defmodule Sec9.MCP do
  @moduledoc """
  Stateless Streamable HTTP MCP server Plug with JSON responses.

  Supports initialization, ping, `tools/list`, and `tools/call` over JSON-RPC 2.0.
  Configure the Plug with `adapter: MyAdapter`, implementing `Sec9.MCP.Adapter`.

  ## Options

    * `:adapter` - (required) module implementing `Sec9.MCP.Adapter`.
    * `:authorize` - optional 1-arity authorization function that overrides
      `adapter.authorize/1`.
    * `:server_name` - server name advertised in `initialize` (default: `"sec9"`).
    * `:server_version` - server version advertised in `initialize` (default: `"1.0.0"`).
    * `:path` - HTTP request path to serve (default: `"/mcp"`).
    * `:allowed_origins` - list of permitted `Origin` header values
      (default: `[[], ["http://localhost"]]`).
    * `:max_request_bytes` - maximum request body size in bytes (default: `2_097_152`).
    * `:read_timeout_ms` - body read timeout in milliseconds (default: `5_000`).
  """

  import Plug.Conn

  @behaviour Plug

  @protocol_version "2025-06-18"
  @jsonrpc_version "2.0"

  @default_server_name "sec9"
  @default_server_version "1.0.0"
  @default_path "/mcp"
  @default_allowed_origins [[], ["http://localhost"]]
  @default_max_request_bytes 2_097_152
  @default_read_timeout_ms 5_000

  @status_ok 200
  @status_accepted 202
  @status_bad_request 400
  @status_forbidden 403
  @status_method_not_allowed 405
  @status_payload_too_large 413

  @invalid_request_code -32_600
  @method_not_found_code -32_601

  @type config :: %{
          adapter: module(),
          authorize: (String.t() -> {:ok, term()} | {:error, term()}),
          server_name: String.t(),
          server_version: String.t(),
          path: String.t(),
          allowed_origins: [[String.t()]],
          max_request_bytes: pos_integer(),
          read_timeout_ms: pos_integer()
        }

  @impl Plug
  @spec init(keyword()) :: config()
  def init(opts) do
    adapter = Keyword.fetch!(opts, :adapter)

    %{
      adapter: adapter,
      authorize: Keyword.get(opts, :authorize, &adapter.authorize/1),
      server_name: Keyword.get(opts, :server_name, @default_server_name),
      server_version: Keyword.get(opts, :server_version, @default_server_version),
      path: Keyword.get(opts, :path, @default_path),
      allowed_origins: Keyword.get(opts, :allowed_origins, @default_allowed_origins),
      max_request_bytes: Keyword.get(opts, :max_request_bytes, @default_max_request_bytes),
      read_timeout_ms: Keyword.get(opts, :read_timeout_ms, @default_read_timeout_ms)
    }
  end

  @impl Plug
  @spec call(Plug.Conn.t(), config()) :: Plug.Conn.t()
  def call(conn, config) do
    with true <- conn.request_path == config.path,
         true <- get_req_header(conn, "origin") in config.allowed_origins,
         ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, context} <- config.authorize.(token) do
      dispatch(conn, config, context)
    else
      _ -> send_resp(conn, @status_forbidden, "Forbidden")
    end
  end

  defp dispatch(%{method: "POST"} = conn, config, context) do
    with true <-
           get_req_header(conn, "mcp-protocol-version") in [[], [@protocol_version]],
         {:ok, bytes, conn} <-
           read_body(conn,
             length: config.max_request_bytes,
             read_timeout: config.read_timeout_ms
           ),
         {:ok, %{"jsonrpc" => @jsonrpc_version, "method" => method} = request} <-
           JSON.decode(bytes),
         true <- is_binary(method) and is_map(Map.get(request, "params", %{})) do
      if Map.has_key?(request, "id") do
        result = request(config, context, request["id"], method, Map.get(request, "params", %{}))

        json(
          conn,
          @status_ok,
          Map.merge(%{"jsonrpc" => @jsonrpc_version, "id" => request["id"]}, result)
        )
      else
        send_resp(conn, @status_accepted, "")
      end
    else
      {:more, _, conn} ->
        send_resp(conn, @status_payload_too_large, "Request too large")

      _ ->
        json(conn, @status_bad_request, %{
          "jsonrpc" => @jsonrpc_version,
          "id" => nil,
          "error" => %{"code" => @invalid_request_code, "message" => "Invalid request"}
        })
    end
  end

  defp dispatch(conn, _config, _context) do
    conn
    |> put_resp_header("allow", "POST")
    |> send_resp(@status_method_not_allowed, "Method not allowed")
  end

  defp request(config, _context, _id, "initialize", _params) do
    %{
      "result" => %{
        "protocolVersion" => @protocol_version,
        "capabilities" => %{"tools" => %{}},
        "serverInfo" => %{"name" => config.server_name, "version" => config.server_version}
      }
    }
  end

  defp request(_config, _context, _id, "ping", _params), do: %{"result" => %{}}

  defp request(config, context, _id, "tools/list", _params) do
    %{"result" => %{"tools" => config.adapter.list_tools(context)}}
  end

  defp request(config, context, id, "tools/call", %{"name" => name} = params) do
    result = config.adapter.call_tool(context, id, name, Map.get(params, "arguments", %{}))
    %{"result" => tool_result(result)}
  end

  defp request(_config, _context, _id, _method, _params) do
    %{"error" => %{"code" => @method_not_found_code, "message" => "Method not found"}}
  end

  @doc """
  Formats an adapter reply as an MCP tool result map.

  Also used when recording tool replies in audit logs.
  """
  @spec tool_result(Sec9.MCP.Adapter.tool_reply()) :: map()
  def tool_result({:ok, {:content, content}}) when is_list(content) do
    %{"content" => content, "isError" => false}
  end

  def tool_result({status, text}) when status in [:ok, :error] and is_binary(text) do
    %{"content" => [%{"type" => "text", "text" => text}], "isError" => status == :error}
  end

  defp json(conn, status, value) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(value))
  end
end
