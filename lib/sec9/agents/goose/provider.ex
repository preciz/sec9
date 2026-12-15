defmodule Sec9.Agents.Goose.Provider do
  @moduledoc """
  LLM provider configuration for `Sec9.Agents.Goose`.

  Describes which Goose CLI provider and model to run, which environment variable
  carries the secret API key inside the sandbox, and which extra settings to
  write into `.goose/config/config.yaml`.

  Secrets are passed over a clean pipe into the sandbox and redacted from all
  logs, artifacts, and tool outputs.

  ## Examples

      Sec9.Agents.Goose.Provider.openrouter(
        api_key: System.fetch_env!("OPENROUTER_API_KEY"),
        model: "anthropic/claude-sonnet-4"
      )

      Sec9.Agents.Goose.Provider.openai_compatible(
        name: "my_gateway",
        host: "https://api.example.com",
        base_path: "v1/chat/completions",
        api_key: api_key,
        model: "my-model"
      )
  """

  @env_name_pattern ~r/\A[A-Z][A-Z0-9_]*\z/
  @cli_provider_pattern ~r/\A[a-zA-Z0-9._-]+\z/

  @enforce_keys [:name, :cli_provider, :model, :api_key_env, :api_key]
  defstruct [
    :name,
    :cli_provider,
    :model,
    :api_key_env,
    :api_key,
    config: %{},
    extra_secrets: []
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          cli_provider: String.t(),
          model: String.t(),
          api_key_env: String.t(),
          api_key: String.t(),
          config: map(),
          extra_secrets: [String.t()]
        }

  @doc """
  Builds a `%Sec9.Agents.Goose.Provider{}` from a keyword list or map.

  ## Required fields

    * `:cli_provider` - Goose CLI `--provider` value (for example `"openrouter"`, `"openai"`, `"anthropic"`).
    * `:model` - model identifier passed to Goose `--model`.
    * `:api_key_env` - uppercase environment variable name for the API key (for example `"OPENAI_API_KEY"`).
    * `:api_key` - non-empty secret API key.

  ## Optional fields

    * `:name` - logical provider name stored in the run manifest (defaults to `:cli_provider`).
    * `:config` - map merged into `.goose/config/config.yaml` (default: `%{}`).
    * `:extra_secrets` - additional secret strings to redact from logs and artifacts (default: `[]`).
  """
  @spec new(keyword() | map()) :: t()
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    cli_provider = Map.fetch!(attrs, :cli_provider)

    %__MODULE__{
      name: Map.get(attrs, :name, cli_provider),
      cli_provider: cli_provider,
      model: Map.fetch!(attrs, :model),
      api_key_env: Map.fetch!(attrs, :api_key_env),
      api_key: Map.fetch!(attrs, :api_key),
      config: Map.get(attrs, :config, %{}),
      extra_secrets: Map.get(attrs, :extra_secrets, [])
    }
  end

  @doc """
  Builds an OpenRouter provider configuration.

  Accepts `:api_key`, `:model`, optional `:parameters` (written as
  `"OPENROUTER_PARAMETERS"`), optional `:config`, and optional `:name`.
  """
  @spec openrouter(keyword()) :: t()
  def openrouter(opts) when is_list(opts) do
    config =
      case Keyword.fetch(opts, :parameters) do
        {:ok, params} -> Map.put(Keyword.get(opts, :config, %{}), "OPENROUTER_PARAMETERS", params)
        :error -> Keyword.get(opts, :config, %{})
      end

    new(
      name: Keyword.get(opts, :name, "openrouter"),
      cli_provider: "openrouter",
      model: Keyword.fetch!(opts, :model),
      api_key_env: "OPENROUTER_API_KEY",
      api_key: Keyword.fetch!(opts, :api_key),
      config: config,
      extra_secrets: Keyword.get(opts, :extra_secrets, [])
    )
  end

  @doc """
  Builds an OpenAI provider configuration.

  Accepts `:api_key`, `:model`, optional `:config`, and optional `:name`.
  """
  @spec openai(keyword()) :: t()
  def openai(opts) when is_list(opts) do
    new(
      name: Keyword.get(opts, :name, "openai"),
      cli_provider: "openai",
      model: Keyword.fetch!(opts, :model),
      api_key_env: "OPENAI_API_KEY",
      api_key: Keyword.fetch!(opts, :api_key),
      config: Keyword.get(opts, :config, %{}),
      extra_secrets: Keyword.get(opts, :extra_secrets, [])
    )
  end

  @doc """
  Builds an OpenAI-compatible provider configuration with a custom host and path.

  Accepts `:api_key`, `:model`, `:host`, optional `:base_path` (default
  `"v1/chat/completions"`), optional `:name`, and optional `:config`.
  """
  @spec openai_compatible(keyword()) :: t()
  def openai_compatible(opts) when is_list(opts) do
    host = Keyword.fetch!(opts, :host)
    base_path = Keyword.get(opts, :base_path, "v1/chat/completions")

    config =
      opts
      |> Keyword.get(:config, %{})
      |> Map.put("OPENAI_HOST", host)
      |> Map.put("OPENAI_BASE_PATH", base_path)

    new(
      name: Keyword.get(opts, :name, "openai"),
      cli_provider: "openai",
      model: Keyword.fetch!(opts, :model),
      api_key_env: Keyword.get(opts, :api_key_env, "OPENAI_API_KEY"),
      api_key: Keyword.fetch!(opts, :api_key),
      config: config,
      extra_secrets: Keyword.get(opts, :extra_secrets, [])
    )
  end

  @doc """
  Builds an Anthropic provider configuration.

  Accepts `:api_key`, `:model`, optional `:config`, and optional `:name`.
  """
  @spec anthropic(keyword()) :: t()
  def anthropic(opts) when is_list(opts) do
    new(
      name: Keyword.get(opts, :name, "anthropic"),
      cli_provider: "anthropic",
      model: Keyword.fetch!(opts, :model),
      api_key_env: "ANTHROPIC_API_KEY",
      api_key: Keyword.fetch!(opts, :api_key),
      config: Keyword.get(opts, :config, %{}),
      extra_secrets: Keyword.get(opts, :extra_secrets, [])
    )
  end

  @doc """
  Validates a `%Sec9.Agents.Goose.Provider{}` struct before starting a run.
  """
  @spec validate(term()) :: :ok | {:error, atom()}
  def validate(%__MODULE__{} = provider) do
    cond do
      not non_blank?(provider.name) -> {:error, :invalid_provider}
      not valid_cli_provider?(provider.cli_provider) -> {:error, :invalid_provider}
      not non_blank?(provider.model) -> {:error, :invalid_model}
      not valid_env_name?(provider.api_key_env) -> {:error, :invalid_provider}
      not non_blank?(provider.api_key) -> {:error, :missing_api_key}
      not is_map(provider.config) -> {:error, :invalid_provider_config}
      not valid_secrets?(provider.extra_secrets) -> {:error, :invalid_provider}
      true -> :ok
    end
  end

  def validate(_), do: {:error, :invalid_provider}

  @doc false
  @spec secrets(t()) :: [String.t()]
  def secrets(%__MODULE__{api_key: key, extra_secrets: extra}) do
    [key | extra]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp non_blank?(value), do: is_binary(value) and String.trim(value) != ""

  defp valid_cli_provider?(value),
    do: is_binary(value) and Regex.match?(@cli_provider_pattern, value)

  defp valid_env_name?(value), do: is_binary(value) and Regex.match?(@env_name_pattern, value)

  defp valid_secrets?(secrets), do: is_list(secrets) and Enum.all?(secrets, &is_binary/1)
end
