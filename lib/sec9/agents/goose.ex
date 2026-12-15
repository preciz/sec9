defmodule Sec9.Agents.Goose do
  @moduledoc """
  `Sec9.Agent` adapter for the [Goose](https://block.github.io/goose/) CLI.

  Mounts the `goose` binary read-only at `/opt/goose`, configures only the
  scoped Unix-socket `streamable_http` MCP extension in
  `.goose/config/config.yaml`, writes a Jinja-escaped `recipe.yaml`, streams
  `stream-json` events into `events.jsonl`, and exports the Goose session to
  `session.json`.

  ## Options

    * `:provider` - (required) `%Sec9.Agents.Goose.Provider{}` or 0-arity function
      returning one.
    * `:executable` - path to the `goose` CLI binary (defaults to `goose` on `PATH`).
    * `:max_turns` - Goose `--max-turns` limit (default: `30`).
    * `:recipe_title` - recipe title (default: `"Sec9 run"`).
    * `:recipe_description` - recipe description (default: `"Scoped MCP tools"`).
    * `:recipe_instructions` - optional custom recipe instructions.
  """

  @behaviour Sec9.Agent

  alias Sec9.Agents.Goose.Provider
  alias Sec9.{Artifacts, Run}

  @default_max_turns 30
  @export_timeout_ms 30_000
  @max_sessions_bytes 1_048_576

  @allowed_opts [
    :provider,
    :executable,
    :max_turns,
    :recipe_title,
    :recipe_description,
    :recipe_instructions
  ]

  @impl true
  def validate(opts) when is_map(opts), do: opts |> Map.to_list() |> validate()

  def validate(opts) when is_list(opts) do
    with :ok <- validate_options(opts),
         {:ok, provider} <- resolve_provider(opts),
         :ok <- Provider.validate(provider),
         {:ok, executable} <- validate_executable(Keyword.get(opts, :executable)),
         {:ok, max_turns} <- validate_max_turns(Keyword.get(opts, :max_turns, @default_max_turns)) do
      {:ok,
       %{
         provider: provider,
         executable: executable,
         max_turns: max_turns,
         recipe_title: Keyword.get(opts, :recipe_title, "Sec9 run"),
         recipe_description: Keyword.get(opts, :recipe_description, "Scoped MCP tools"),
         recipe_instructions: Keyword.get(opts, :recipe_instructions)
       }}
    end
  end

  def validate(_), do: {:error, :invalid_agent}

  @impl true
  def secrets(%{provider: provider}), do: Provider.secrets(provider)

  @impl true
  def manifest_metadata(%{provider: provider}) do
    %{
      "agent" => "goose",
      "provider" => provider.name,
      "model" => provider.model
    }
  end

  @impl true
  def mounts(%Run{agent_config: config}) do
    goose =
      config.executable || System.find_executable("goose") ||
        raise "goose executable missing"

    [{:ro, goose, "/opt/goose"}]
  end

  @impl true
  def entrypoint(_run), do: "/opt/goose"

  @impl true
  def prepare(%Run{agent_config: config} = run) do
    File.mkdir_p!(Path.join(run.workspace, ".goose/config"))

    ext = run.sandbox.extension_name
    socket_path = Path.join(run.sandbox.socket_mount_dir, "mcp.sock")

    extension = %{
      "name" => ext,
      "type" => "streamable_http",
      "enabled" => true,
      "uri" => "http://localhost#{run.sandbox.mcp_path}",
      "socket" => socket_path,
      "env_keys" => [run.sandbox.token_env],
      "headers" => %{"Authorization" => "Bearer ${#{run.sandbox.token_env}}"},
      # Give the host time to return its tool timeout before Goose gives up.
      "timeout" => div(run.tool_timeout_ms + 999, 1_000) + 5
    }

    # JSON is valid YAML. Only the scoped MCP extension is enabled: no shell,
    # delegation, or built-in developer tools.
    goose_config =
      %{
        "GOOSE_MODE" => "auto",
        "GOOSE_PROVIDER" => config.provider.cli_provider,
        "GOOSE_MODEL" => config.provider.model,
        "extensions" => %{ext => extension}
      }
      |> Map.merge(config.provider.config)

    File.write!(
      Path.join(run.workspace, ".goose/config/config.yaml"),
      JSON.encode!(goose_config)
    )

    recipe = %{
      "version" => "1.0.0",
      "title" => config.recipe_title,
      "description" => config.recipe_description,
      "instructions" =>
        config.recipe_instructions ||
          "Use only the provided #{ext} tools. Finish by calling #{run.write_result_name}.",
      "prompt" => Run.prompt_with_instructions(run),
      "extensions" => [extension]
    }

    File.write!(Path.join(run.workspace, "recipe.yaml"), encode_recipe(recipe))
  end

  @doc false
  @spec encode_recipe(map()) :: String.t()
  def encode_recipe(recipe) when is_map(recipe) do
    # Goose templates raw YAML before parsing it. Escape template delimiters
    # inside JSON strings so the prompt is data even when it contains Jinja syntax.
    recipe
    |> JSON.encode!()
    |> String.replace(["{{", "{%", "{#"], fn
      "{{" -> "\\u007b\\u007b"
      "{%" -> "\\u007b%"
      "{#" -> "\\u007b#"
    end)
  end

  @impl true
  def env(%Run{agent_config: %{provider: provider}}) do
    [
      {"GOOSE_PROVIDER", provider.cli_provider},
      {provider.api_key_env, provider.api_key},
      {"GOOSE_PATH_ROOT", "/workspace/.goose"},
      {"GOOSE_DISABLE_KEYRING", "true"},
      {"GOOSE_MODE", "auto"},
      {"XDG_CONFIG_HOME", "/workspace/.goose/config"}
    ]
  end

  @impl true
  def run_args(%Run{agent_config: config} = run) do
    [
      "run",
      "--name",
      run.id,
      "--recipe",
      "/workspace/recipe.yaml",
      "--provider",
      config.provider.cli_provider,
      "--model",
      config.provider.model,
      "--max-turns",
      to_string(config.max_turns),
      "--output-format",
      "stream-json"
    ]
  end

  @impl true
  def normalize_events(%Run{} = run) do
    source = Path.join(run.artifacts, "stdout.log")

    if File.regular?(source) do
      File.open!(
        Path.join(run.artifacts, "events.jsonl"),
        [:write, :binary],
        &write_events(source, &1)
      )
    else
      false
    end
  end

  @impl true
  def export_session(%Run{} = run, execute) do
    with {:ok, 0} <-
           execute.(
             ["session", "list", "--format", "json"],
             "sessions.json",
             "export.log",
             @export_timeout_ms
           ),
         {:ok, sessions} <-
           Artifacts.read_json(Path.join(run.artifacts, "sessions.json"), @max_sessions_bytes),
         {:ok, id} <- session_id(sessions),
         {:ok, 0} <-
           execute.(
             [
               "session",
               "export",
               "--session-id",
               id,
               "--format",
               "json",
               "--output",
               "/workspace/session.json"
             ],
             "export.stdout",
             "export.log",
             @export_timeout_ms
           ),
         :ok <-
           Artifacts.copy_regular(
             Path.join(run.workspace, "session.json"),
             Path.join(run.artifacts, "session.json"),
             run.secrets
           ) do
      {:ok, id}
    else
      _ -> {:error, :session_export_failed}
    end
  end

  @doc """
  Extracts an unambiguous session ID from `goose session list --format json` output.
  """
  @spec session_id(term()) :: {:ok, String.t()} | {:error, :ambiguous_or_missing_session}
  def session_id([%{"id" => id}]) when is_binary(id), do: {:ok, id}
  def session_id(%{"sessions" => sessions}), do: session_id(sessions)
  def session_id(_), do: {:error, :ambiguous_or_missing_session}

  defp write_events(source, output) do
    source
    |> File.stream!()
    |> Enum.reduce(false, fn line, complete ->
      event =
        case JSON.decode(line) do
          {:ok, %{"type" => _} = event} -> event
          _ -> %{"type" => "diagnostic", "text" => line}
        end

      IO.binwrite(output, [JSON.encode!(event), "\n"])
      complete or event["type"] == "complete"
    end)
  end

  defp validate_options(opts) do
    cond do
      not Keyword.keyword?(opts) ->
        {:error, :invalid_agent}

      Keyword.keys(opts) -- @allowed_opts != [] ->
        {:error, :unknown_options}

      true ->
        :ok
    end
  end

  defp resolve_provider(opts) do
    case Keyword.fetch(opts, :provider) do
      {:ok, %Provider{} = provider} -> {:ok, provider}
      {:ok, fun} when is_function(fun, 0) -> normalize_provider_result(fun.())
      _ -> {:error, :invalid_provider}
    end
  end

  defp normalize_provider_result(%Provider{} = provider), do: {:ok, provider}
  defp normalize_provider_result({:ok, %Provider{} = provider}), do: {:ok, provider}
  defp normalize_provider_result({:error, reason}) when is_atom(reason), do: {:error, reason}
  defp normalize_provider_result(_), do: {:error, :invalid_provider}

  defp validate_executable(nil), do: {:ok, nil}

  defp validate_executable(path) when is_binary(path) and path != "" do
    if File.regular?(path), do: {:ok, path}, else: {:error, :executable_not_found}
  end

  defp validate_executable(_), do: {:error, :invalid_agent}

  defp validate_max_turns(n) when is_integer(n) and n > 0, do: {:ok, n}
  defp validate_max_turns(_), do: {:error, :invalid_agent}
end
