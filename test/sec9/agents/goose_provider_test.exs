defmodule Sec9.Agents.Goose.ProviderTest do
  use ExUnit.Case, async: true

  alias Sec9.Agents.Goose.Provider

  test "constructs standard providers with expected env vars and config" do
    or_provider =
      Provider.openrouter(
        api_key: "sk-or-123",
        model: "anthropic/claude-sonnet-4",
        parameters: %{"reasoning" => %{"effort" => "low"}}
      )

    assert :ok = Provider.validate(or_provider)
    assert or_provider.name == "openrouter"
    assert or_provider.cli_provider == "openrouter"
    assert or_provider.api_key_env == "OPENROUTER_API_KEY"

    assert or_provider.config == %{
             "OPENROUTER_PARAMETERS" => %{"reasoning" => %{"effort" => "low"}}
           }

    compat =
      Provider.openai_compatible(
        name: "custom",
        host: "https://api.example.com",
        api_key: "sk-custom",
        model: "model-x"
      )

    assert :ok = Provider.validate(compat)
    assert compat.cli_provider == "openai"
    assert compat.api_key_env == "OPENAI_API_KEY"
    assert compat.config["OPENAI_HOST"] == "https://api.example.com"
    assert compat.config["OPENAI_BASE_PATH"] == "v1/chat/completions"

    anthropic = Provider.anthropic(api_key: "sk-ant", model: "claude-sonnet-4")
    assert :ok = Provider.validate(anthropic)
    assert anthropic.api_key_env == "ANTHROPIC_API_KEY"
  end

  test "rejects invalid provider fields" do
    base = Provider.openai(api_key: "secret", model: "gpt-4o")

    assert {:error, :missing_api_key} = Provider.validate(%{base | api_key: ""})
    assert {:error, :missing_api_key} = Provider.validate(%{base | api_key: "  "})
    assert {:error, :invalid_model} = Provider.validate(%{base | model: ""})
    assert {:error, :invalid_provider} = Provider.validate(%{base | api_key_env: "bad-env"})
    assert {:error, :invalid_provider} = Provider.validate(%{base | cli_provider: "bad;cmd"})
    assert {:error, :invalid_provider_config} = Provider.validate(%{base | config: []})
    assert {:error, :invalid_provider} = Provider.validate(:not_a_provider)
  end
end
