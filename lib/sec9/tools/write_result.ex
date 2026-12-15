defmodule Sec9.Tools.WriteResult do
  @moduledoc """
  Built-in MCP tool that validates and persists the agent's final `result.json`.

  Automatically enabled on every `Sec9` run. Validates arguments
  against `run.result_schema` with `JSV`, runs an optional `run.result_validator`
  callback for host-specific provenance or quality checks, and atomically writes
  the redacted result into the run workspace.
  """

  @behaviour Sec9.Tool

  alias Sec9.Run

  @impl true
  def name, do: "write_result"

  @impl true
  def definition(run) do
    %{
      "name" => name(),
      "description" => "Write the final result.json and explain the evidence for your decision.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "result" => run.result_schema,
          "explanation" => %{"type" => "string", "minLength" => 1}
        },
        "required" => ["result", "explanation"]
      }
    }
  end

  @impl true
  def call(run, args) do
    with {:ok, _} <- JSV.validate(args, JSV.build!(definition(run)["inputSchema"])),
         :ok <- validate_custom(run, args["result"], args["explanation"]) do
      Run.write_result(run.server, run.id, run.token, args["result"])
    else
      {:error, %JSV.ValidationError{} = error} ->
        {:error, "invalid_arguments: " <> Exception.message(error)}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      _ ->
        {:error, "invalid_arguments"}
    end
  end

  defp validate_custom(%{result_validator: validator} = run, result, explanation)
       when is_function(validator, 3) do
    validator.(run, result, explanation)
  end

  defp validate_custom(_run, _result, _explanation), do: :ok
end
