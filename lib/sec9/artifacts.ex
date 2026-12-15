defmodule Sec9.Artifacts do
  @moduledoc """
  Handles artifact storage, streaming secret redaction, crash recovery, and
  safe file snapshots for sandboxed agent runs.

  Artifacts live outside the agent's writable workspace. Regular-file `lstat`
  checks ensure symlinks created inside the sandbox can never exfiltrate host
  files during export or snapshot reads.
  """

  alias Sec9.{Run, Supervisor}

  @files ~w(request.json run.json result.json session.json sessions.json events.jsonl
            mcp.jsonl stdout.log stderr.log export.log export.stdout)

  @max_manifest_bytes 1_048_576

  @doc """
  Default root directory for run artifacts.
  """
  @spec root() :: Path.t()
  def root, do: Path.join(System.tmp_dir!(), "sec9")

  @doc """
  Reads exported artifact files into a JSON-serializable map.

  Valid UTF-8 text without null bytes uses `"utf8"` encoding; binary output
  uses `"base64"`. Non-regular files (such as symlinks) are skipped and
  recorded under `"file_errors"`.
  """
  @spec snapshot(Path.t()) :: map()
  def snapshot(directory) do
    Enum.reduce(@files, %{"files" => %{}, "file_errors" => %{}}, fn name, snapshot ->
      path = Path.join(directory, name)

      case read_regular(path) do
        {:ok, bytes} -> put_in(snapshot, ["files", name], encode_file(bytes))
        {:error, :enoent} -> snapshot
        {:error, reason} -> put_in(snapshot, ["file_errors", name], to_string(reason))
      end
    end)
  end

  @doc """
  Fetches the run manifest for `id` if it belongs to `owner`.

  Works even after the `Sec9` supervisor has stopped. If a manifest
  still reports `"running"` while no live run process exists, it is marked
  `"interrupted"`.
  """
  @spec fetch(term(), term()) :: {:ok, map()} | {:error, :not_found}
  def fetch(id, owner) do
    fetch(Sec9, id, owner, [])
  end

  @spec fetch(term(), term(), keyword()) :: {:ok, map()} | {:error, :not_found}
  @spec fetch(Supervisor.name(), term(), term()) :: {:ok, map()} | {:error, :not_found}
  def fetch(id, owner, opts) when is_list(opts) do
    fetch(Sec9, id, owner, opts)
  end

  def fetch(server, id, owner) when is_atom(server) do
    fetch(server, id, owner, [])
  end

  @spec fetch(Supervisor.name(), term(), term(), keyword()) ::
          {:ok, map()} | {:error, :not_found}
  def fetch(server, id, owner, opts) when is_atom(server) and is_list(opts) do
    artifacts_root = resolve_artifacts_root(server, opts)

    with true <- is_binary(id) and Regex.match?(~r/\A[a-f0-9]{32}\z/, id),
         path = Path.join([artifacts_root, id, "run.json"]),
         {:ok, %{"owner" => ^owner} = manifest} <- read_json(path, @max_manifest_bytes) do
      manifest =
        if manifest["status"] == "running" and is_nil(Run.lookup(server, id)) do
          # Re-read after checking the registry so a concurrent normal
          # completion cannot be overwritten as interrupted.
          interrupt(path, "run_process_exited")
        else
          manifest
        end

      {:ok, Map.drop(manifest, ["workspace", "owner"])}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Marks any `"running"` manifests belonging to `workspace_root` as interrupted.

  Called by `Sec9.Supervisor` at startup.
  """
  @spec recover(Path.t(), Path.t()) :: [map()]
  def recover(workspace_root, artifacts_root \\ root()) do
    File.mkdir_p!(artifacts_root)
    File.chmod!(artifacts_root, 0o700)

    for path <- Path.wildcard(Path.join(artifacts_root, "*/run.json")),
        {:ok, %{"workspace" => workspace}} <- [read_json(path, @max_manifest_bytes)],
        Path.dirname(workspace) == Path.join(workspace_root, "work") do
      interrupt(path, "application_restarted")
    end
  end

  @doc """
  Replaces every non-empty secret in `text` with `"[REDACTED]"`.
  """
  @spec redact(String.t(), [String.t()]) :: String.t()
  def redact(text, secrets) do
    Enum.reduce(secrets, text, fn secret, acc ->
      if is_binary(secret) and secret != "",
        do: String.replace(acc, secret, "[REDACTED]"),
        else: acc
    end)
  end

  @doc """
  Redacts secrets across streaming chunk boundaries.

  Returns `{safe_output, tail}` where `tail` retains enough trailing bytes to
  catch a secret split across consecutive reads.
  """
  @spec chunk(binary(), iodata(), [String.t()]) :: {binary(), binary()}
  def chunk(previous, bytes, secrets) do
    data = redact(previous <> IO.iodata_to_binary(bytes), secrets)
    keep = secrets |> Enum.map(&byte_size/1) |> Enum.max(fn -> 0 end)
    size = max(byte_size(data) - keep, 0)
    <<out::binary-size(^size), tail::binary>> = data
    {out, tail}
  end

  @doc """
  Atomically writes `value` as JSON with `0600` permissions.
  """
  @spec write_json(Path.t(), term()) :: :ok
  def write_json(path, value) do
    tmp = path <> "." <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    {:ok, file} = File.open(tmp, [:write, :binary, :exclusive])

    try do
      :ok = IO.binwrite(file, JSON.encode!(value))
    after
      File.close(file)
    end

    File.chmod!(tmp, 0o600)
    File.rename!(tmp, path)
  end

  @doc """
  Reads and decodes a regular JSON file up to `limit` bytes.

  Rejects symlinks, directories, and oversized files.
  """
  @spec read_json(Path.t(), non_neg_integer()) ::
          {:ok, term()} | {:error, :too_large | :not_regular | :missing_or_invalid_json}
  def read_json(path, limit) do
    with {:ok, %{type: :regular, size: size}} when size <= limit <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, value} <- JSON.decode(bytes) do
      {:ok, value}
    else
      {:ok, %{size: size}} when size > limit -> {:error, :too_large}
      {:ok, _} -> {:error, :not_regular}
      _ -> {:error, :missing_or_invalid_json}
    end
  end

  @doc """
  Copies a regular file while redacting `secrets` across stream chunks.

  Rejects symlinks and non-regular files.
  """
  @spec copy_regular(Path.t(), Path.t(), [String.t()]) ::
          :ok | {:error, :missing_or_unsafe_file}
  def copy_regular(source, target, secrets) do
    case File.lstat(source) do
      {:ok, %{type: :regular}} -> copy_file(source, target, secrets)
      _ -> {:error, :missing_or_unsafe_file}
    end
  end

  @doc """
  Builds the run manifest map for `run` and `status`.
  """
  @spec manifest(Run.t(), String.t(), map()) :: map()
  def manifest(%Run{} = run, status, extra \\ %{}) do
    agent_meta = run.agent.manifest_metadata(run.agent_config)

    base = %{
      "id" => run.id,
      "owner" => run.owner,
      "status" => status,
      "started_at" => run.started_at,
      "artifacts_dir" => run.artifacts,
      "workspace" => run.workspace
    }

    base
    |> Map.merge(agent_meta)
    |> Map.merge(run.manifest_extra || %{})
    |> Map.merge(extra)
  end

  @doc """
  Appends a redacted MCP tool call record to `mcp.jsonl`.
  """
  @spec audit_tool_call(Run.t(), term(), String.t(), term(), map()) :: :ok
  def audit_tool_call(%Run{} = run, request_id, name, args, result) do
    event = %{
      "at" => DateTime.to_iso8601(DateTime.utc_now()),
      "request_id" => request_id,
      "tool" => name,
      "arguments" => args,
      "response" => result
    }

    bytes = redact(JSON.encode!(event), run.secrets)
    File.write!(Path.join(run.artifacts, "mcp.jsonl"), bytes <> "\n", [:append])
  end

  @doc """
  Writes the manifest map to `run.json` inside `run.artifacts`.
  """
  @spec save(Run.t(), map()) :: :ok
  def save(%Run{} = run, manifest), do: write_json(Path.join(run.artifacts, "run.json"), manifest)

  defp resolve_artifacts_root(server, opts) do
    case Keyword.fetch(opts, :artifacts_root) do
      {:ok, path} ->
        Path.expand(path)

      :error ->
        case Supervisor.config(server) do
          {:ok, %{artifacts_root: path}} -> path
          :error -> root()
        end
    end
  end

  defp read_regular(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} -> File.read(path)
      {:ok, _} -> {:error, :not_regular}
      error -> error
    end
  end

  defp encode_file(bytes) do
    if String.valid?(bytes) and not String.contains?(bytes, <<0>>),
      do: %{"encoding" => "utf8", "content" => bytes},
      else: %{"encoding" => "base64", "content" => Base.encode64(bytes)}
  end

  defp interrupt(path, reason) do
    {:ok, manifest} = read_json(path, @max_manifest_bytes)

    if manifest["status"] == "running" do
      manifest =
        Map.merge(manifest, %{
          "status" => "interrupted",
          "session_complete" => false,
          "error" => reason,
          "ended_at" => DateTime.to_iso8601(DateTime.utc_now())
        })

      write_json(path, manifest)
      manifest
    else
      manifest
    end
  end

  defp copy_file(source, target, secrets) do
    File.open!(target, [:write, :binary], fn file ->
      tail =
        source
        |> File.stream!(65_536, [])
        |> Enum.reduce("", fn bytes, tail ->
          {out, tail} = chunk(tail, bytes, secrets)
          IO.binwrite(file, out)
          tail
        end)

      IO.binwrite(file, redact(tail, secrets))
    end)

    File.chmod!(target, 0o600)
    :ok
  end
end
