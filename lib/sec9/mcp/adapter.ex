defmodule Sec9.MCP.Adapter do
  @moduledoc """
  Application callbacks for `Sec9.MCP`.

  The protocol layer treats the authenticated context as opaque. Adapters own
  authorization, tool discovery, tool execution, limits, and auditing.
  """

  @type context :: term()
  @type tool_reply :: {:ok, String.t() | {:content, [map()]}} | {:error, String.t()}

  @callback authorize(String.t()) :: {:ok, context()} | {:error, term()}
  @callback list_tools(context()) :: [map()]
  @callback call_tool(context(), term(), String.t(), term()) :: tool_reply()
end
