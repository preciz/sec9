defmodule Sec9.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/preciz/sec9"

  def project do
    [
      app: :sec9,
      version: @version,
      elixir: "~> 1.18",
      elixirc_options: [check_cwd: false],
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      test_coverage: [
        summary: [threshold: 90],
        ignore_modules: [Sec9.TestTools.Echo, Sec9.TestTools.ScopedOnly]
      ],
      name: "Sec9",
      description: description(),
      source_url: @source_url,
      homepage_url: @source_url,
      package: package(),
      docs: docs()
    ]
  end

  def cli do
    [preferred_envs: [ci: :test]]
  end

  def application do
    [
      extra_applications: [:logger, :crypto]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp description do
    "Run AI agents inside a Linux Bubblewrap and seccomp sandbox over a Unix-socket MCP server with JSON Schema validation and redacted audit artifacts."
  end

  defp package do
    [
      name: "sec9",
      maintainers: ["Barna Kovacs"],
      licenses: ["MIT"],
      files: ~w(lib priv mix.exs README.md LICENSE CHANGELOG.md),
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      }
    ]
  end

  defp docs do
    [
      main: "Sec9",
      source_ref: "v#{@version}",
      source_url: @source_url,
      extras: ["README.md", "CHANGELOG.md", "LICENSE"],
      groups_for_modules: [
        "Core API": [
          Sec9,
          Sec9.Agent,
          Sec9.Run,
          Sec9.Tool,
          Sec9.Tools.WriteResult,
          Sec9.Artifacts
        ],
        "Agent Adapters": [
          Sec9.Agents.Goose,
          Sec9.Agents.Goose.Provider
        ],
        "MCP Server": [
          Sec9.MCP,
          Sec9.MCP.Adapter
        ],
        "Sandbox Internals": [
          Sec9.MCPAdapter,
          Sec9.Runner,
          Sec9.Sandbox,
          Sec9.Seccomp,
          Sec9.Supervisor
        ]
      ]
    ]
  end

  defp deps do
    [
      {:bandit, "~> 1.6"},
      {:plug, "~> 1.16"},
      {:exile, "~> 0.15"},
      {:jsv, "~> 0.28"},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mimic, "~> 2.0", only: :test},
      {:stream_data, "~> 1.2", only: :test}
    ]
  end

  defp aliases do
    [
      ci: [
        "format --check-formatted",
        "compile --warnings-as-errors",
        "credo --strict",
        "test --cover"
      ]
    ]
  end
end
