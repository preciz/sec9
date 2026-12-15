defmodule Sec9.Agent do
  @moduledoc """
  Behaviour for pluggable AI agent CLI adapters running inside a `Sec9` sandbox.

  `Sec9` owns Linux Bubblewrap + seccomp isolation, clean-env FD 4 credential
  transfer, the Unix-socket MCP server, call budgets, `write_result` validation,
  and secret redaction. An agent adapter owns only the CLI-specific glue:

    * Validating agent options and credentials (`validate/1`, `secrets/1`)
    * Reporting manifest metadata (`manifest_metadata/1`)
    * Declaring extra sandbox mounts and the entrypoint (`mounts/1`, `entrypoint/1`)
    * Preparing workspace config/prompts (`prepare/1`)
    * Declaring sandbox environment variables and CLI arguments (`env/1`, `run_args/1`)
    * Normalizing output events and optionally exporting sessions
      (`normalize_events/1`, `export_session/2`)
  """

  alias Sec9.Run

  @type agent_opts :: keyword() | map()
  @type agent_config :: term()
  @type mount :: {:ro | :rw, host_path :: Path.t(), sandbox_path :: Path.t()}
  @type execute_fn ::
          ([String.t()], String.t(), String.t(), pos_integer() ->
             {:ok, non_neg_integer()} | {:error, atom()})

  @callback validate(agent_opts()) :: {:ok, agent_config()} | {:error, atom()}
  @callback secrets(agent_config()) :: [String.t()]
  @callback manifest_metadata(agent_config()) :: map()
  @callback mounts(Run.t()) :: [mount()]
  @callback entrypoint(Run.t()) :: String.t()
  @callback prepare(Run.t()) :: :ok
  @callback env(Run.t()) :: [{String.t(), String.t()}]
  @callback run_args(Run.t()) :: [String.t()]
  @callback normalize_events(Run.t()) :: boolean()
  @callback export_session(Run.t(), execute_fn()) ::
              {:ok, String.t() | nil} | :skip | {:error, atom()}

  @optional_callbacks [mounts: 1, export_session: 2]
end
