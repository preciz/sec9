defmodule Sec9.TestTools.Echo do
  @moduledoc false
  @behaviour Sec9.Tool

  @impl true
  def name, do: "echo"

  @impl true
  def definition(_run) do
    %{
      "name" => name(),
      "description" => "Echoes back a query string.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "query" => %{"type" => "string", "minLength" => 1, "pattern" => "\\S"}
        },
        "required" => ["query"]
      }
    }
  end

  @impl true
  def call(run, %{"query" => query} = args) when is_binary(query) do
    case JSV.validate(args, JSV.build!(definition(run)["inputSchema"])) do
      {:ok, _} ->
        maybe_notify(run.scope, query)
        if delay = Map.get(run.scope, :delay_ms), do: Process.sleep(delay)
        {:ok, %{"echo" => query, "secret_test" => Map.get(run.scope, :leak_secret, "")}}

      _ ->
        {:error, "invalid_arguments"}
    end
  end

  def call(_run, _args), do: {:error, "invalid_arguments"}

  defp maybe_notify(%{notify_name: name}, query) when is_atom(name) do
    if pid = Process.whereis(name), do: send(pid, {:tool_called, "echo", query})
  end

  defp maybe_notify(_scope, _query), do: :ok
end

defmodule Sec9.TestTools.ScopedOnly do
  @moduledoc false
  @behaviour Sec9.Tool

  @impl true
  def name, do: "scoped_only"

  @impl true
  def allowed?(%{allow_scoped: true}), do: true
  def allowed?(_), do: false

  @impl true
  def definition(_run) do
    %{
      "name" => name(),
      "description" => "Requires allow_scoped in scope.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false}
    }
  end

  @impl true
  def call(_run, _args), do: {:ok, %{"ok" => true}}
end
