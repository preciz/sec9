defmodule Sec9.Agents.Goose.ProviderTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sec9.Agents.Goose
  alias Sec9.Agents.Goose.Provider
  alias Sec9.Run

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

  test "Goose.validate/1 handles maps, provider callbacks, and invalid options" do
    provider = Provider.openai(api_key: "sk-test", model: "gpt-4o")

    assert {:ok, %{provider: ^provider, max_turns: 10}} =
             Goose.validate(%{provider: provider, max_turns: 10})

    assert {:ok, %{provider: ^provider}} = Goose.validate(provider: fn -> provider end)
    assert {:ok, %{provider: ^provider}} = Goose.validate(provider: fn -> {:ok, provider} end)
    assert {:error, :no_key} = Goose.validate(provider: fn -> {:error, :no_key} end)
    assert {:error, :invalid_provider} = Goose.validate(provider: fn -> :nope end)
    assert {:error, :unknown_options} = Goose.validate(provider: provider, bogus: true)
    assert {:error, :invalid_agent} = Goose.validate(provider: provider, max_turns: 0)
    assert {:error, :invalid_agent} = Goose.validate(provider: provider, executable: 123)
    assert {:error, :invalid_agent} = Goose.validate(:not_opts)
  end

  test "Goose.normalize_events/1 handles missing stdout and non-JSON diagnostic lines" do
    dir =
      Path.join(
        System.tmp_dir!(),
        "sec9-goose-events-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    run = %Run{artifacts: dir}
    refute Goose.normalize_events(run)

    File.write!(Path.join(dir, "stdout.log"), "plain diagnostic line\n{\"type\":\"complete\"}\n")
    assert Goose.normalize_events(run)

    events =
      Path.join(dir, "events.jsonl")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)

    assert [
             %{"type" => "diagnostic", "text" => "plain diagnostic line\n"},
             %{"type" => "complete"}
           ] =
             events
  end

  property "Goose.encode_recipe/1 escapes all Jinja delimiters and round-trips losslessly" do
    prompt_part =
      StreamData.one_of([
        StreamData.member_of(["{{", "}}", "{%", "%}", "{#", "#}", "\\", "\"", "\n"]),
        StreamData.string(:utf8, max_length: 24)
      ])

    check all(parts <- StreamData.list_of(prompt_part, max_length: 12)) do
      prompt = Enum.join(parts)
      recipe = %{"prompt" => prompt, "instructions" => "keep #{prompt}"}
      encoded = Goose.encode_recipe(recipe)

      refute String.contains?(encoded, "{{")
      refute String.contains?(encoded, "{%")
      refute String.contains?(encoded, "{#")
      assert JSON.decode!(encoded) == recipe
    end
  end
end
