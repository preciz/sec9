defmodule Sec9.ArtifactsTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Sec9.Agents.Goose
  alias Sec9.Artifacts

  defp with_tmp_dir(fun) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "sec9-artifacts-#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}"
      )

    File.mkdir_p!(dir)

    try do
      fun.(dir)
    after
      File.rm_rf!(dir)
    end
  end

  test "redacts secrets across arbitrary chunk boundaries" do
    secret = "a-secret-with-several-bytes"
    input = "before " <> secret <> " middle " <> secret <> " after"

    for width <- 1..byte_size(input) do
      chunks = for <<chunk::binary-size(^width) <- input>>, do: chunk
      consumed = length(chunks) * width
      chunks = chunks ++ [binary_part(input, consumed, byte_size(input) - consumed)]

      {output, tail} =
        Enum.reduce(chunks, {"", ""}, fn chunk, {output, tail} ->
          {out, tail} = Artifacts.chunk(tail, chunk, [secret])
          {output <> out, tail}
        end)

      assert output <> Artifacts.redact(tail, [secret]) ==
               "before [REDACTED] middle [REDACTED] after"
    end
  end

  test "rejects symlinks and enforces result size" do
    with_tmp_dir(fn dir ->
      file = Path.join(dir, "result.json")
      Artifacts.write_json(file, %{"ok" => true})
      assert {:ok, %{"ok" => true}} = Artifacts.read_json(file, 100)
      assert {:error, :too_large} = Artifacts.read_json(file, 1)

      link = Path.join(dir, "link")
      File.ln_s!(file, link)
      assert {:error, :not_regular} = Artifacts.read_json(link, 1000)

      assert {:error, :missing_or_unsafe_file} =
               Artifacts.copy_regular(link, Path.join(dir, "copy"), [])
    end)
  end

  test "session identity must be unambiguous" do
    assert {:ok, "a"} = Goose.session_id([%{"id" => "a"}])
    assert {:ok, "a"} = Goose.session_id(%{"sessions" => [%{"id" => "a"}]})
    assert {:error, _} = Goose.session_id([])
    assert {:error, _} = Goose.session_id([%{"id" => "a"}, %{"id" => "b"}])
  end

  test "snapshots exported files without reading private files or symlinks" do
    with_tmp_dir(fn dir ->
      files = ~w(request.json run.json result.json session.json sessions.json events.jsonl
                 mcp.jsonl stdout.log stderr.log export.log export.stdout)

      for name <- files, do: File.write!(Path.join(dir, name), "[REDACTED]\n")
      File.write!(Path.join(dir, "credentials"), "private")
      snapshot = Artifacts.snapshot(dir)

      assert map_size(snapshot["files"]) == length(files)
      assert snapshot["file_errors"] == %{}

      for name <- files do
        assert snapshot["files"][name] == %{
                 "encoding" => "utf8",
                 "content" => "[REDACTED]\n"
               }
      end

      File.rm!(Path.join(dir, "session.json"))
      File.ln_s!(Path.join(dir, "credentials"), Path.join(dir, "session.json"))
      File.rm!(Path.join(dir, "result.json"))

      snapshot = Artifacts.snapshot(dir)
      refute Map.has_key?(snapshot["files"], "session.json")
      refute Map.has_key?(snapshot["files"], "result.json")
      assert snapshot["file_errors"] == %{"session.json" => "not_regular"}
    end)
  end

  test "preserves invalid UTF-8 and null bytes using base64 encoding" do
    with_tmp_dir(fn dir ->
      for bytes <- [<<255, 254>>, "before\0after"] do
        File.write!(Path.join(dir, "stdout.log"), bytes)
        file = Artifacts.snapshot(dir)["files"]["stdout.log"]
        assert file["encoding"] == "base64"
        assert Base.decode64!(file["content"]) == bytes
        assert JSON.decode!(JSON.encode!(file)) == file
      end
    end)
  end

  property "streaming chunk redaction never leaks any secret across arbitrary splits" do
    secret_gen =
      StreamData.string(:alphanumeric, min_length: 4, max_length: 24)
      |> StreamData.filter(&(not String.contains?("[REDACTED]", &1)))

    check all(
            secrets <- StreamData.list_of(secret_gen, min_length: 1, max_length: 5),
            parts <-
              StreamData.list_of(
                StreamData.one_of([
                  StreamData.member_of(secrets),
                  StreamData.binary(max_length: 16)
                ]),
                min_length: 1,
                max_length: 12
              ),
            chunk_sizes <-
              StreamData.list_of(StreamData.integer(1..20), min_length: 1, max_length: 20)
          ) do
      input = IO.iodata_to_binary(parts)
      chunks = split_chunks(input, chunk_sizes)

      {output, tail} =
        Enum.reduce(chunks, {"", ""}, fn chunk, {acc, tail} ->
          {out, next_tail} = Artifacts.chunk(tail, chunk, secrets)
          {acc <> out, next_tail}
        end)

      final = output <> Artifacts.redact(tail, secrets)

      for secret <- secrets do
        refute String.contains?(final, secret)
      end
    end
  end

  property "snapshot encodes any binary losslessly and JSON-safely" do
    with_tmp_dir(fn dir ->
      path = Path.join(dir, "stdout.log")

      check all(bytes <- StreamData.binary(max_length: 128), max_runs: 50) do
        File.write!(path, bytes)
        file = Artifacts.snapshot(dir)["files"]["stdout.log"]
        assert JSON.decode!(JSON.encode!(file)) == file

        decoded =
          case file do
            %{"encoding" => "utf8", "content" => content} -> content
            %{"encoding" => "base64", "content" => content} -> Base.decode64!(content)
          end

        assert decoded == bytes
      end
    end)
  end

  defp split_chunks(<<>>, _sizes), do: []

  defp split_chunks(binary, [size | rest]) do
    take = min(size, byte_size(binary))
    <<head::binary-size(^take), tail::binary>> = binary
    [head | split_chunks(tail, if(rest == [], do: [size], else: rest))]
  end
end
