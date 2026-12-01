defmodule Fil.AdapterCase do
  @schema NimbleOptions.new!(
            async: [
              type: :boolean,
              default: false,
              doc: "Passed straight to `ExUnit.Case`."
            ],
            tags: [
              type: {:list, :atom},
              default: [],
              doc: """
              Extra module tags. They're passed as an option because ExUnit needs module tags before the tests are
              registered, and this macro registers the suite.
              """
            ]
          )

  @moduledoc """
  The adapter conformance suite: an ExUnit case template that tests the whole `Fil.Adapter` contract against a live
  disk.

  A case using it provides the disks:

      defmodule Fil.Adapter.LocalTest do
        use Fil.AdapterCase, async: true

        def fil_disk(%{tmp_dir: tmp_dir}) do
          [adapter: Fil.Adapter.Local, root: Path.join(tmp_dir, "primary")]
          |> Fil.disk()
          |> Fil.Plugin.URL.attach(base_url: "http://localhost/storage", secret: "test-secret-of-at-least-32-bytes")
        end

        def fil_nested_disk(%{tmp_dir: tmp_dir}) do
          Fil.disk(adapter: Fil.Adapter.Local, root: Path.join(tmp_dir, "primary/nested"))
        end
      end

  `fil_other_disk/1` builds the second disk for the cross-disk tests. It defaults to a local disk in the test's
  temporary directory and can be overridden. Every case gets `@moduletag :tmp_dir`, so ExUnit gives each test its own
  directory.

  `fil_nested_disk/1` builds a disk of the same adapter whose root is the directory `nested` on the disk under test, for
  the tests of overlapping roots. It has no default, because only the adapter knows how to nest a root.

  `fil_request/4` sends the requests of the signed URL tests. It defaults to `plug_request/4`, which serves the disk
  with `Fil.Plug`, for disks that sign with `Fil.Plugin.URL`. Override it when the storage signs its own URLs, and send
  the request to the storage, as `Fil.Adapter.S3IntegrationTest` does.

  The suite is internal to `Fil` for now. Once it's public, third-party adapters can run it to show that they follow the
  contract.

  ## Options

  #{NimbleOptions.docs(@schema)}
  """

  @doc """
  The size of content that S3 uploads in parts on the integration disk (`part_size: 5_242_880`): 5.5 MiB, two parts.
  Only streams without a size reach the parts, because S3 sends a stream with its size as it's read.
  """
  @spec large() :: pos_integer()
  def large, do: 5_767_168

  @doc "Splits `content` into a stream of `size`-byte chunks, the way a file or an upload arrives."
  @spec chunked(binary(), pos_integer()) :: Enumerable.t()
  def chunked(content, size) do
    Stream.unfold(content, fn
      "" -> nil
      rest when byte_size(rest) <= size -> {rest, ""}
      rest -> {binary_part(rest, 0, size), binary_part(rest, size, byte_size(rest) - size)}
    end)
  end

  @doc "Compresses a stream with gzip, a transform that keeps state from one chunk to the next and adds a trailer."
  @spec gzip(Enumerable.t()) :: Enumerable.t()
  def gzip(chunks) do
    Stream.transform(
      chunks,
      fn ->
        z = :zlib.open()
        :ok = :zlib.deflateInit(z, :default, :deflated, 31, 8, :default)
        z
      end,
      fn chunk, z -> {[:zlib.deflate(z, chunk)], z} end,
      fn z -> {[:zlib.deflate(z, [], :finish)], z} end,
      &:zlib.close/1
    )
  end

  @doc "`disk` with a plugin that compresses writes with `gzip/1` and decompresses reads with `gunzip/1`."
  @spec compressing(Fil.Disk.t()) :: Fil.Disk.t()
  def compressing(disk) do
    Fil.attach(disk, :gzip, fn
      %Fil.Op{name: :write} = op, next, _opts ->
        op
        |> Fil.Op.update_content(iodata: &:zlib.gzip/1, stream: &gzip/1)
        |> next.()

      %Fil.Op{name: :read} = op, next, _opts ->
        op
        |> next.()
        |> Fil.Op.update_result(iodata: &:zlib.gunzip/1, stream: &gunzip/1)

      op, next, _opts ->
        next.(op)
    end)
  end

  @doc "Decompresses what `gzip/1` compressed."
  @spec gunzip(Enumerable.t()) :: Enumerable.t()
  def gunzip(chunks) do
    Stream.transform(
      chunks,
      fn ->
        z = :zlib.open()
        :ok = :zlib.inflateInit(z, 31)
        z
      end,
      fn chunk, z -> {[:zlib.inflate(z, chunk)], z} end,
      fn z -> {[], z} end,
      &:zlib.close/1
    )
  end

  @doc """
  Serves the URLs of `Fil.Plugin.URL` with `Fil.Plug`, the default `fil_request/4`. Sends the request the way an HTTP
  client does and returns the status, the response headers as lowercase `{name, value}` pairs, and the body.
  """
  @spec plug_request(Fil.Disk.t(), atom(), String.t(), keyword()) ::
          {pos_integer(), [{String.t(), String.t()}], binary()}
  def plug_request(disk, method, url, opts) do
    base_url =
      Fil.Plugin.URL.base_url(disk) ||
        raise ArgumentError, "the disk has no Fil.Plugin.URL to serve its URLs with Fil.Plug, override fil_request/4"

    %URI{path: path, query: query} = URI.parse(url)
    at = URI.parse(base_url).path || "/"
    body = Keyword.get(opts, :body)

    headers =
      opts
      |> Keyword.get(:headers, [])
      |> put_content_length(body)

    conn =
      method
      |> Plug.Test.conn(path <> "?" <> (query || ""), body)
      |> put_req_headers(headers)
      |> Fil.Plug.call(Fil.Plug.init(at: at, disk: disk))

    {conn.status, conn.resp_headers, conn.resp_body}
  end

  @doc """
  Sends a request to a storage that signs its URLs itself, with Req, for an adapter's `fil_request/4`. Returns what
  `plug_request/4` returns.
  """
  @spec req_request(Fil.Disk.t(), atom(), String.t(), keyword()) ::
          {pos_integer(), [{String.t(), String.t()}], binary()}
  def req_request(_disk, method, url, opts) do
    {:ok, response} =
      Req.request(
        method: method,
        url: url,
        body: Keyword.get(opts, :body),
        headers: Keyword.get(opts, :headers, []),
        retry: false,
        raw: true
      )

    headers = for {name, values} <- response.headers, value <- values, do: {name, value}
    {response.status, headers, response.body}
  end

  # Like an HTTP client, the request says how long its body is.
  defp put_content_length(headers, nil), do: headers

  defp put_content_length(headers, body) do
    length =
      body
      |> byte_size()
      |> Integer.to_string()

    [{"content-length", length} | headers]
  end

  defp put_req_headers(conn, headers) do
    Enum.reduce(headers, conn, fn {name, value}, conn -> Plug.Conn.put_req_header(conn, name, value) end)
  end

  @doc "Builds the disk under test."
  @callback fil_disk(map()) :: Fil.Disk.t()

  @doc "Builds the second disk, used by the cross-disk tests."
  @callback fil_other_disk(map()) :: Fil.Disk.t()

  @doc "Builds a disk of the same adapter whose root is the directory `nested` of the disk under test."
  @callback fil_nested_disk(map()) :: Fil.Disk.t()

  @doc """
  Sends a request to a URL the disk built, and returns `{status, headers, body}`. `opts` has the request's `:body` (a
  binary, or `nil`) and `:headers`. Defaults to `plug_request/4`. An adapter whose storage signs URLs itself overrides
  it and sends the request to the storage.
  """
  @callback fil_request(Fil.Disk.t(), atom(), String.t(), keyword()) ::
              {pos_integer(), [{String.t(), String.t()}], binary()}

  defmacro __using__(opts) do
    opts = NimbleOptions.validate!(opts, @schema)

    # Module tags have to be set before the tests below are registered, so extra ones are passed as an option:
    # `use Fil.AdapterCase, tags: [:integration]`.
    moduletags = for tag <- [:tmp_dir | opts[:tags]], do: quote(do: @moduletag(unquote(tag)))
    case_opts = [async: opts[:async]]

    # This quote block contains every test of the suite, which is why it's long.
    # credo:disable-for-next-line Credo.Check.Refactor.LongQuoteBlocks
    quote do
      @behaviour Fil.AdapterCase

      use ExUnit.Case, unquote(case_opts)

      alias Fil.Adapter.Local

      unquote_splicing(moduletags)

      def fil_other_disk(%{tmp_dir: tmp_dir}) do
        Fil.disk(adapter: Local, root: Path.join(tmp_dir, "other"))
      end

      def fil_request(disk, method, url, opts), do: Fil.AdapterCase.plug_request(disk, method, url, opts)

      defoverridable fil_other_disk: 1, fil_request: 4

      # Sends a signed upload with the headers it lists, which `opts[:headers]` replace one by one.
      defp upload_request(disk, %{url: _url} = upload, opts) do
        extra =
          opts
          |> Keyword.get(:headers, [])
          |> Map.new()

        headers =
          upload.headers
          |> Map.merge(extra)
          |> Enum.to_list()

        fil_request(disk, upload.method, upload.url, Keyword.put(opts, :headers, headers))
      end

      setup context do
        {:ok, disk: fil_disk(context), other_disk: fil_other_disk(context)}
      end

      ## ----------------------------------------------------------------
      ## Reading and writing
      ## ----------------------------------------------------------------

      test "writes and reads a file", %{disk: disk} do
        assert {:ok, ref} = Fil.write(disk, "hello.txt", "World")
        assert ref.path == "hello.txt"
        assert ref.disk == disk
        assert Fil.read(disk, "hello.txt") == {:ok, "World"}
      end

      test "writes iodata", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "iodata.txt", ["Hello", [", ", ?W], "orld"])
        assert Fil.read(disk, "iodata.txt") == {:ok, "Hello, World"}
      end

      test "writes arbitrary binary content", %{disk: disk} do
        content = :crypto.strong_rand_bytes(1024)
        assert {:ok, _} = Fil.write(disk, "random.bin", content)
        assert Fil.read(disk, "random.bin") == {:ok, content}
      end

      test "overwrites an existing file", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "hello.txt", "first")
        assert {:ok, _} = Fil.write(disk, "hello.txt", "second")
        assert Fil.read(disk, "hello.txt") == {:ok, "second"}
      end

      test "creates parent directories", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "deeply/nested/tree/file.txt", "here")
        assert Fil.read(disk, "deeply/nested/tree/file.txt") == {:ok, "here"}
      end

      test "handles unicode, spaces, plus signs and dots in paths", %{disk: disk} do
        paths = ["ünïcödé/ümlaut.txt", "with spaces/a file.txt", "plus/a+b.txt", "dotted/v1.2.3/notes.txt"]

        for path <- paths do
          assert {:ok, ref} = Fil.write(disk, path, path)
          assert ref.path == path
          assert Fil.read(disk, path) == {:ok, path}
        end

        assert {:ok, listed} = Fil.ls(disk, ".", recursive: true)
        assert Enum.map(listed, & &1.path) == Enum.sort(paths)
      end

      test "writes a file whose name is near the filesystem's limit", %{disk: disk} do
        # 244 bytes: a local temporary file named after it would be too long for most filesystems (255 bytes).
        overwritten = String.duplicate("o", 240) <> ".txt"
        exclusive = String.duplicate("e", 240) <> ".txt"
        streamed = Stream.map(["long", " name"], & &1)

        assert {:ok, _} = Fil.write(disk, overwritten, "long name")
        assert {:ok, _} = Fil.write(disk, overwritten, streamed)
        assert {:ok, _} = Fil.write(disk, exclusive, streamed, if_exists: :error)

        assert Fil.read(disk, overwritten) == {:ok, "long name"}
        assert Fil.read(disk, exclusive) == {:ok, "long name"}
      end

      test "reading a missing file is not found", %{disk: disk} do
        assert {:error, %Fil.NotFoundError{}} = Fil.read(disk, "nope.txt")
        assert {:error, %Fil.NotFoundError{}} = Fil.read(disk, "missing/nope.txt")
      end

      test "errors carry the operation, the path, the disk and a reason", %{disk: disk} do
        assert {:error, %Fil.NotFoundError{} = error} = Fil.read(disk, "missing/nope.txt")

        assert error.op == :read
        assert error.path == "missing/nope.txt"
        assert error.disk == disk
        refute error.reason == nil, "adapters must set :reason"

        assert {:error, %Fil.NotFoundError{op: :cp, path: "nope.txt"} = error} = Fil.cp(disk, "nope.txt", "target.txt")
        refute error.reason == nil, "adapters must set :reason"
      end

      test "stat of a missing file is not found", %{disk: disk} do
        assert {:error, %Fil.NotFoundError{}} = Fil.stat(disk, "nope.txt")
      end

      test "a path through a file is a missing file", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "report.txt", "report")

        assert {:error, %Fil.NotFoundError{}} = Fil.read(disk, "report.txt/nope.txt")
        assert {:error, %Fil.NotFoundError{}} = Fil.stat(disk, "report.txt/nope.txt")
        assert {:error, %Fil.NotFoundError{}} = Fil.cp(disk, "report.txt/nope.txt", "target.txt")
        assert {:ok, _} = Fil.rm(disk, "report.txt/nope.txt")
        refute Fil.exists?(disk, "report.txt/nope.txt")
      end

      test "reading a directory fails", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "tree/leaf.txt", "leaf")

        # A real directory (Local) or a prefix with no object of its own (S3, Memory).
        assert {:error, error} = Fil.read(disk, "tree")
        assert match?(%Fil.InvalidPathError{}, error) or match?(%Fil.NotFoundError{}, error)
      end

      test "writing or copying to a path under a file keeps the file", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "report.txt", "report")

        # A real file can't hold children (Local), a key prefix can (S3, Memory).
        written = Fil.write(disk, "report.txt/child.txt", "x")
        copied = Fil.cp(disk, "report.txt", "report.txt/copy.txt")

        for result <- [written, copied] do
          assert match?({:ok, _}, result) or match?({:error, %Fil.InvalidPathError{reason: :enotdir}}, result)
        end

        assert Fil.read(disk, "report.txt") == {:ok, "report"}
      end

      ## ----------------------------------------------------------------
      ## Streaming
      ## ----------------------------------------------------------------

      test "writes a stream, with or without its size", %{disk: disk} do
        content = :crypto.strong_rand_bytes(300_000)
        stream = Fil.AdapterCase.chunked(content, 10_000)

        assert {:ok, ref} = Fil.write(disk, "streamed.bin", stream)
        assert ref.path == "streamed.bin"
        assert Fil.read(disk, "streamed.bin") == {:ok, content}

        assert {:ok, _} = Fil.write(disk, "sized.bin", stream, size: byte_size(content))
        assert Fil.read(disk, "sized.bin") == {:ok, content}
        assert {:ok, %Fil.Stat{size: 300_000}} = Fil.stat(disk, "sized.bin")
      end

      test "writes a stream larger than a part, without its size", %{disk: disk} do
        content = :crypto.strong_rand_bytes(Fil.AdapterCase.large())

        assert {:ok, _} =
                 Fil.write(disk, "large.bin", Fil.AdapterCase.chunked(content, 65_536), content_type: "video/mp4")

        assert {:ok, %Fil.Stat{size: size, content_type: content_type}} = Fil.stat(disk, "large.bin")
        assert size == Fil.AdapterCase.large()
        assert content_type in ["video/mp4", nil]

        assert {:ok, read} = Fil.read(disk, "large.bin")
        assert :crypto.hash(:sha256, read) == :crypto.hash(:sha256, content)
      end

      test "streams a file in chunks, as often as it's read", %{disk: disk} do
        content = :crypto.strong_rand_bytes(1_000_000)
        assert {:ok, _} = Fil.write(disk, "big.bin", content)

        assert {:ok, stream} = Fil.stream(disk, "big.bin")
        chunks = Enum.to_list(stream)

        # How many chunks depends on the storage: a cloud adapter passes on what the connection delivers, which can be
        # the whole file. The adapters that choose their chunk size test it on their own.
        assert Enum.all?(chunks, &(is_binary(&1) and &1 != ""))
        assert IO.iodata_to_binary(chunks) == content

        assert [first] = Enum.take(stream, 1)
        assert String.starts_with?(content, first)
        assert Enum.join(stream) == content

        assert disk
               |> Fil.stream!("big.bin")
               |> Enum.join() == content
      end

      test "reads and streams part of a file", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "digits.txt", "0123456789")

        for {opts, part} <- [
              {[offset: 2, length: 3], "234"},
              {[offset: 7], "789"},
              {[length: 4], "0123"},
              {[offset: 0], "0123456789"},
              {[offset: 8, length: 5], "89"},
              {[offset: 9, length: 1], "9"},
              {[offset: 10], ""},
              {[offset: 20, length: 2], ""}
            ] do
          assert Fil.read(disk, "digits.txt", opts) == {:ok, part}, "read with #{inspect(opts)}"

          assert disk
                 |> Fil.stream!("digits.txt", opts)
                 |> Enum.join() == part,
                 "stream with #{inspect(opts)}"
        end
      end

      test "a part of an empty or a missing file", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "empty.txt", "")
        assert Fil.read(disk, "empty.txt", offset: 0, length: 1) == {:ok, ""}

        assert disk
               |> Fil.stream!("empty.txt", length: 1)
               |> Enum.to_list() == []

        assert {:error, %Fil.NotFoundError{op: :read}} = Fil.read(disk, "nope.txt", offset: 1)
        assert {:error, %Fil.NotFoundError{op: :read}} = Fil.stream(disk, "nope.txt", offset: 1, length: 2)
      end

      test "streams a part of a large file, with its size", %{disk: disk, other_disk: other_disk} do
        content = :crypto.strong_rand_bytes(300_000)
        assert {:ok, _} = Fil.write(disk, "big.bin", content)
        part = binary_part(content, 100_000, 150_000)

        assert {:ok, stream} = Fil.stream(disk, "big.bin", offset: 100_000, length: 150_000)
        assert Enum.join(stream) == part

        # A write checks a stream against the size its adapter found, so a wrong one would be a conflict.
        assert {:ok, _} = Fil.write(disk, "part.bin", stream)
        assert {:ok, _} = Fil.write(other_disk, "part.bin", stream)
        assert Fil.read(disk, "part.bin") == {:ok, part}
        assert Fil.read(other_disk, "part.bin") == {:ok, part}
      end

      test "plugins that transform reads get the whole file, and the part is cut from their result", %{disk: disk} do
        compressing = Fil.AdapterCase.compressing(disk)

        content = String.duplicate("all work and no play makes Jack a dull boy\n", 5_000)
        part = binary_part(content, 100_000, 50_000)
        assert {:ok, _} = Fil.write(compressing, "jack.txt.gz", content)

        assert Fil.read(compressing, "jack.txt.gz", offset: 100_000, length: 50_000) == {:ok, part}

        assert compressing
               |> Fil.stream!("jack.txt.gz", offset: 100_000, length: 50_000)
               |> Enum.join() == part

        assert Fil.read(compressing, "jack.txt.gz", offset: byte_size(content)) == {:ok, ""}
      end

      test "a plugin that answers a ranged read itself gets its answer cut", %{disk: disk} do
        caching =
          Fil.attach(disk, :cache, fn
            %Fil.Op{name: :read} = op, _next, _opts -> Fil.Op.put_result(op, {:ok, "cached content"})
            op, next, _opts -> next.(op)
          end)

        assert Fil.read(caching, "anything.txt", offset: 7) == {:ok, "content"}

        assert caching
               |> Fil.stream!("anything.txt", length: 6)
               |> Enum.join() == "cached"
      end

      test "a plugin that sets the result after next keeps the part", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "digits.txt", "0123456789")

        wrapping =
          Fil.attach(disk, :wrap, fn
            %Fil.Op{name: :read} = op, next, _opts ->
              case next.(op) do
                %Fil.Op{result: {:ok, content}} = op when is_binary(content) -> Fil.Op.put_result(op, {:ok, content})
                %Fil.Op{result: {:ok, content}} = op -> Fil.Op.put_result(op, {:ok, Stream.map(content, & &1)})
                op -> op
              end

            op, next, _opts ->
              next.(op)
          end)

        assert Fil.read(wrapping, "digits.txt", offset: 7) == {:ok, "789"}

        assert wrapping
               |> Fil.stream!("digits.txt", offset: 2, length: 3)
               |> Enum.join() == "234"
      end

      test "a stream goes straight into a write", %{disk: disk, other_disk: other_disk} do
        content = :crypto.strong_rand_bytes(200_000)
        assert {:ok, _} = Fil.write(disk, "source.bin", content)

        assert {:ok, stream} = Fil.stream(disk, "source.bin")
        assert {:ok, _} = Fil.write(disk, "copy.bin", stream)
        assert {:ok, _} = Fil.write(other_disk, "copy.bin", stream)

        assert Fil.read(disk, "copy.bin") == {:ok, content}
        assert Fil.read(other_disk, "copy.bin") == {:ok, content}
      end

      test "writes and streams empty content", %{disk: disk, tmp_dir: tmp_dir} do
        empty = Stream.map([], & &1)
        empty_file = Path.join(tmp_dir, "empty.txt")
        File.write!(empty_file, "")

        assert {:ok, _} = Fil.write(disk, "empty.txt", empty)
        assert {:ok, _} = Fil.write(disk, "empty-sized.txt", empty, size: 0)
        assert {:ok, _} = Fil.write(disk, "empty-chunks.txt", Stream.map(["", [], ""], & &1))
        assert {:ok, _} = Fil.write(disk, "empty-file.txt", File.stream!(empty_file, 2))

        for path <- ["empty.txt", "empty-sized.txt", "empty-chunks.txt", "empty-file.txt"] do
          assert Fil.read(disk, path) == {:ok, ""}
          assert {:ok, stream} = Fil.stream(disk, path)
          assert Enum.to_list(stream) == []
        end
      end

      test "streaming a missing file or a directory fails right away", %{disk: disk} do
        assert {:error, %Fil.NotFoundError{op: :read, path: "nope.txt"} = error} = Fil.stream(disk, "nope.txt")
        assert error.disk == disk
        assert_raise Fil.NotFoundError, fn -> Fil.stream!(disk, "nope.txt") end

        assert {:ok, _} = Fil.write(disk, "tree/leaf.txt", "leaf")
        assert {:error, error} = Fil.stream(disk, "tree")
        assert match?(%Fil.InvalidPathError{}, error) or match?(%Fil.NotFoundError{}, error)
      end

      test "a file removed before its stream is read raises with the context", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "gone.txt", "soon")
        assert {:ok, stream} = Fil.stream(disk, "gone.txt")
        assert {:ok, _} = Fil.rm(disk, "gone.txt")

        error = assert_raise Fil.NotFoundError, fn -> Enum.to_list(stream) end
        assert {error.op, error.path, error.disk} == {:read, "gone.txt", disk}
      end

      test "a stream that raises writes nothing", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "kept.txt", "original")

        failing =
          Stream.map(1..5, fn
            4 -> raise "the upload broke off"
            _other -> String.duplicate("x", 10_000)
          end)

        for opts <- [[], [size: 50_000], [if_exists: :error], [if_exists: :error, size: 50_000]] do
          assert_raise RuntimeError, "the upload broke off", fn -> Fil.write(disk, "kept.txt", failing, opts) end
          assert_raise RuntimeError, "the upload broke off", fn -> Fil.write(disk, "new.txt", failing, opts) end
        end

        # Past the first part, so S3 has started a multipart upload when the stream raises.
        large =
          <<0>>
          |> :binary.copy(65_536)
          |> List.duplicate(div(Fil.AdapterCase.large(), 65_536))
          |> Stream.concat(Stream.map([:broken], fn _chunk -> raise "the upload broke off" end))

        for opts <- [[], [if_exists: :error]] do
          assert_raise RuntimeError, "the upload broke off", fn -> Fil.write(disk, "kept.txt", large, opts) end
          assert_raise RuntimeError, "the upload broke off", fn -> Fil.write(disk, "new.txt", large, opts) end
        end

        assert Fil.read(disk, "kept.txt") == {:ok, "original"}
        refute Fil.exists?(disk, "new.txt")
        assert {:ok, [kept]} = Fil.ls(disk)
        assert kept.path == "kept.txt"
      end

      test "a stream that raises after its last chunk writes nothing", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "kept.txt", "original")

        # All of the content has come out when the stream raises, so storage that knows the size has all of it.
        failing =
          Stream.transform(
            1..5,
            fn -> :ok end,
            fn _n, :ok -> {[String.duplicate("x", 10_000)], :ok} end,
            fn :ok -> raise "the trailer is wrong" end,
            fn :ok -> :ok end
          )

        large =
          <<0>>
          |> :binary.copy(65_536)
          |> List.duplicate(div(Fil.AdapterCase.large(), 65_536))
          |> Stream.transform(fn -> :ok end, &{[&1], &2}, fn :ok -> raise "the trailer is wrong" end, & &1)

        cases = [
          {failing, []},
          {failing, [size: 50_000]},
          {failing, [if_exists: :error]},
          {failing, [if_exists: :error, size: 50_000]},
          {large, []},
          {large, [if_exists: :error]}
        ]

        for {stream, opts} <- cases do
          assert_raise RuntimeError, "the trailer is wrong", fn -> Fil.write(disk, "kept.txt", stream, opts) end
          assert_raise RuntimeError, "the trailer is wrong", fn -> Fil.write(disk, "new.txt", stream, opts) end
        end

        assert Fil.read(disk, "kept.txt") == {:ok, "original"}
        refute Fil.exists?(disk, "new.txt")
        assert {:ok, [kept]} = Fil.ls(disk)
        assert kept.path == "kept.txt"
      end

      test "a plugin that rejects a stream returns the error and writes nothing", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "kept.txt", "original")

        at_third_chunk = fn _chunk, count ->
          if count == 2, do: raise(%Fil.InvalidContentError{reason: :third}), else: count + 1
        end

        at_end = fn _count -> raise %Fil.InvalidContentError{reason: :at_end} end

        plugins = [
          third: &Fil.Op.scan_content(&1, 0, at_third_chunk),
          at_end: &Fil.Op.scan_content(&1, 0, fn _chunk, count -> count + 1 end, at_end)
        ]

        content = :binary.copy("x", 50_000)
        large = :binary.copy("l", Fil.AdapterCase.large())

        for {reason, scan} <- plugins,
            {stream, opts} <- [
              {Fil.AdapterCase.chunked(content, 10_000), []},
              {Fil.AdapterCase.chunked(content, 10_000), [size: 50_000]},
              {Fil.AdapterCase.chunked(content, 10_000), [if_exists: :error, size: 50_000]},
              {Fil.AdapterCase.chunked(large, 65_536), []}
            ],
            path <- ["kept.txt", "new.txt"] do
          rejecting =
            Fil.attach(disk, :reject, fn op, next, _opts ->
              op
              |> scan.()
              |> next.()
            end)

          assert {:error, %Fil.InvalidContentError{op: :write, path: ^path, reason: ^reason} = error} =
                   Fil.write(rejecting, path, stream, opts)

          assert error.disk == rejecting
        end

        assert Fil.read(disk, "kept.txt") == {:ok, "original"}
        refute Fil.exists?(disk, "new.txt")
        assert {:ok, [kept]} = Fil.ls(disk)
        assert kept.path == "kept.txt"
      end

      test "a plugin that rejects an empty stream of size 0 at its end writes nothing", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "kept.txt", "original")

        rejecting =
          Fil.attach(disk, :reject, fn op, next, _opts ->
            op
            |> Fil.Op.scan_content(0, fn _chunk, count -> count + 1 end, fn _count ->
              raise %Fil.InvalidContentError{reason: :empty}
            end)
            |> next.()
          end)

        for path <- ["kept.txt", "new.txt"] do
          assert {:error, %Fil.InvalidContentError{op: :write, path: ^path, reason: :empty} = error} =
                   Fil.write(rejecting, path, Stream.map([], & &1), size: 0)

          assert error.disk == rejecting
        end

        assert Fil.read(disk, "kept.txt") == {:ok, "original"}
        refute Fil.exists?(disk, "new.txt")
        assert {:ok, [kept]} = Fil.ls(disk)
        assert kept.path == "kept.txt"
      end

      test "scanning content keeps it, its chunks and its size", %{disk: disk} do
        test = self()
        content = :crypto.strong_rand_bytes(50_000)

        scanning =
          disk
          |> Fil.attach(:scan, fn op, next, _opts ->
            op
            |> Fil.Op.scan_content(0, fn chunk, size -> size + byte_size(chunk) end, &send(test, {:scanned, &1}))
            |> next.()
          end)
          |> Fil.attach(:spy, fn op, next, _opts ->
            send(test, {:size, Fil.Op.get_option(op, :size)})
            next.(op)
          end)

        assert {:ok, _} = Fil.write(scanning, "scanned.bin", Fil.AdapterCase.chunked(content, 10_000), size: 50_000)
        assert_received {:size, 50_000}
        assert_received {:scanned, 50_000}
        assert Fil.read(disk, "scanned.bin") == {:ok, content}

        assert {:ok, _} = Fil.write(scanning, "whole.bin", content)
        assert_received {:scanned, 50_000}
        assert Fil.read(disk, "whole.bin") == {:ok, content}
      end

      test "a rejected write of content in memory never reaches the adapter", %{disk: disk} do
        rejecting =
          Fil.attach(disk, :reject, fn op, next, _opts ->
            op
            |> Fil.Op.scan_content(nil, fn _chunk, _acc -> raise %Fil.InvalidContentError{reason: :nope} end)
            |> next.()
          end)

        assert {:error, %Fil.InvalidContentError{op: :write, reason: :nope}} = Fil.write(rejecting, "a.txt", "content")
        refute Fil.exists?(disk, "a.txt")
      end

      test "a stream of another size than :size raises and writes nothing", %{disk: disk, tmp_dir: tmp_dir} do
        path = Path.join(tmp_dir, "hello.txt")
        File.write!(path, "hello")

        # The :size option wins over the size of a file stream.
        for stream <- [Fil.AdapterCase.chunked("hello", 2), File.stream!(path, 2)] do
          assert_raise ArgumentError, "the content has 5 bytes, but the :size option is 6", fn ->
            Fil.write(disk, "sized.txt", stream, size: 6)
          end

          assert_raise ArgumentError, "the content has more than 4 bytes, but the :size option is 4", fn ->
            Fil.write(disk, "sized.txt", stream, size: 4)
          end
        end

        refute Fil.exists?(disk, "sized.txt")
      end

      test "writes a file stream without its size", %{disk: disk, tmp_dir: tmp_dir} do
        content = :crypto.strong_rand_bytes(Fil.AdapterCase.large())
        path = Path.join(tmp_dir, "source.bin")
        File.write!(path, content)

        assert {:ok, _} = Fil.write(disk, "file.bin", File.stream!(path, 65_536))
        assert {:ok, %Fil.Stat{size: size}} = Fil.stat(disk, "file.bin")
        assert size == Fil.AdapterCase.large()
        assert {:ok, read} = Fil.read(disk, "file.bin")
        assert :crypto.hash(:sha256, read) == :crypto.hash(:sha256, content)

        assert {:ok, _} =
                 Fil.write(disk, "offset.bin", File.stream!(path, 65_536, read_offset: Fil.AdapterCase.large() - 5))

        assert Fil.read(disk, "offset.bin") == {:ok, binary_part(content, Fil.AdapterCase.large() - 5, 5)}

        assert {:ok, _} =
                 Fil.write(
                   disk,
                   "past-the-end.bin",
                   File.stream!(path, 65_536, read_offset: Fil.AdapterCase.large() + 1)
                 )

        assert Fil.read(disk, "past-the-end.bin") == {:ok, ""}
      end

      test "writes a file stream of lines, or one that changes the file's bytes", %{disk: disk, tmp_dir: tmp_dir} do
        lines = Path.join(tmp_dir, "lines.txt")
        File.write!(lines, "one\ntwo\n")
        compressed = Path.join(tmp_dir, "lines.txt.gz")
        File.write!(compressed, :zlib.gzip("one\ntwo\n"))
        bom = Path.join(tmp_dir, "bom.txt")
        File.write!(bom, "\uFEFFone\ntwo\n")

        assert {:ok, _} = Fil.write(disk, "lines.txt", File.stream!(lines))
        assert {:ok, _} = Fil.write(disk, "gunzipped.txt", File.stream!(compressed, 4, [:compressed]))
        assert {:ok, _} = Fil.write(disk, "trimmed.txt", File.stream!(bom, 4, [:trim_bom]))
        assert {:ok, _} = Fil.write(disk, "latin1.txt", File.stream!(bom, 4, encoding: :latin1))

        for path <- ["lines.txt", "gunzipped.txt", "trimmed.txt"] do
          assert Fil.read(disk, path) == {:ok, "one\ntwo\n"}
        end

        # Read as Latin-1, each byte of the BOM becomes a character of two bytes in UTF-8.
        assert {:ok, <<"\u00EF\u00BB\u00BF", "one\ntwo\n">>} = Fil.read(disk, "latin1.txt")
      end

      test "a file that changes size while it's written is a conflict and writes nothing", %{
        disk: disk,
        tmp_dir: tmp_dir
      } do
        path = Path.join(tmp_dir, "changing.txt")

        for change <- [&File.write!(&1, "more", [:append]), &File.write!(&1, "short")] do
          File.write!(path, "content")

          # The file changes after `Fil.write/4` found its size, before the adapter reads it.
          changing =
            Fil.attach(disk, :change, fn op, next, _opts ->
              change.(path)
              next.(op)
            end)

          assert {:error, %Fil.ConflictError{op: :write, path: "changed.txt", reason: :size_changed} = error} =
                   Fil.write(changing, "changed.txt", File.stream!(path, 2))

          assert error.disk == changing
          refute Fil.exists?(disk, "changed.txt")
        end
      end

      test "size: :unknown writes a file stream as it's read", %{disk: disk, tmp_dir: tmp_dir} do
        path = Path.join(tmp_dir, "log.txt")
        File.write!(path, "first\n")

        # A log that's appended to after `Fil.write/4` looked at it, before the adapter reads it.
        appending =
          Fil.attach(disk, :append, fn op, next, _opts ->
            File.write!(path, "second\n", [:append])
            next.(op)
          end)

        assert {:ok, _} = Fil.write(appending, "log.txt", File.stream!(path, 2), size: :unknown)
        assert Fil.read(disk, "log.txt") == {:ok, "first\nsecond\n"}

        assert {:ok, _} = Fil.write(disk, "iodata.txt", "content", size: :unknown)
        assert Fil.read(disk, "iodata.txt") == {:ok, "content"}
      end

      test "if_exists: :error applies to streams", %{disk: disk} do
        first = Fil.AdapterCase.chunked("first", 2)
        second = Fil.AdapterCase.chunked("second", 2)

        assert {:ok, _} = Fil.write(disk, "once.txt", first, if_exists: :error)
        assert {:error, %Fil.AlreadyExistsError{}} = Fil.write(disk, "once.txt", second, if_exists: :error)
        assert {:error, %Fil.AlreadyExistsError{}} = Fil.write(disk, "once.txt", second, if_exists: :error, size: 6)
        assert Fil.read(disk, "once.txt") == {:ok, "first"}

        large = :binary.copy("l", Fil.AdapterCase.large())

        assert {:ok, _} = Fil.write(disk, "large.txt", Fil.AdapterCase.chunked(large, 65_536), if_exists: :error)

        assert {:error, %Fil.AlreadyExistsError{}} =
                 Fil.write(disk, "large.txt", Fil.AdapterCase.chunked(large, 65_536), if_exists: :error)

        assert {:error, %Fil.AlreadyExistsError{}} =
                 Fil.write(disk, "once.txt", Fil.AdapterCase.chunked(large, 65_536), if_exists: :error)

        assert Fil.read(disk, "once.txt") == {:ok, "first"}
      end

      test "if_exists: :error checks when the stream has ended", %{disk: disk} do
        # A file that appears while the stream is written, after S3 has uploaded the first part, wins.
        race =
          Stream.flat_map([:race], fn _race ->
            Fil.write!(disk, "race.txt", "second")
            ["r"]
          end)

        racing =
          "r"
          |> :binary.copy(Fil.AdapterCase.large())
          |> Fil.AdapterCase.chunked(65_536)
          |> Stream.concat(race)

        assert {:error, %Fil.AlreadyExistsError{}} = Fil.write(disk, "race.txt", racing, if_exists: :error)
        assert Fil.read(disk, "race.txt") == {:ok, "second"}
      end

      test "plugins transform a stream chunk by chunk", %{disk: disk} do
        test = self()

        shouting =
          Fil.attach(disk, :shout, fn
            %Fil.Op{name: :write} = op, next, _opts ->
              op
              |> Fil.Op.update_content(
                stream:
                  &Stream.map(&1, fn chunk ->
                    send(test, {:chunk, chunk})
                    String.upcase(chunk)
                  end)
              )
              |> next.()

            %Fil.Op{name: :read} = op, next, _opts ->
              op
              |> next.()
              |> Fil.Op.update_result(stream: &Stream.map(&1, fn chunk -> String.downcase(chunk) end))

            op, next, _opts ->
              next.(op)
          end)

        # The transform drops `:size`, and a size that no longer holds wouldn't matter.
        assert {:ok, _} = Fil.write(shouting, "shout.txt", Fil.AdapterCase.chunked("hello world", 4), size: 11)
        assert_received {:chunk, "hell"}
        assert_received {:chunk, "o wo"}
        assert_received {:chunk, "rld"}

        assert Fil.read(disk, "shout.txt") == {:ok, "HELLO WORLD"}
        assert Fil.read(shouting, "shout.txt") == {:ok, "hello world"}

        assert shouting
               |> Fil.stream!("shout.txt")
               |> Enum.join() == "hello world"
      end

      test "plugins keep state across the chunks of a stream", %{disk: disk} do
        compressing = Fil.AdapterCase.compressing(disk)

        content = String.duplicate("all work and no play makes Jack a dull boy\n", 5_000)
        stream = Fil.AdapterCase.chunked(content, 1_000)

        assert {:ok, _} = Fil.write(compressing, "jack.txt.gz", stream)
        assert {:ok, compressed} = Fil.read(disk, "jack.txt.gz")
        assert byte_size(compressed) < byte_size(content)
        assert :zlib.gunzip(compressed) == content

        assert Fil.read(compressing, "jack.txt.gz") == {:ok, content}

        assert compressing
               |> Fil.stream!("jack.txt.gz")
               |> Enum.join() == content

        assert {:ok, _} = Fil.write(compressing, "iodata.txt.gz", content)

        assert compressing
               |> Fil.stream!("iodata.txt.gz")
               |> Enum.join() == content
      end

      test "stores and verifies checksums of streams", %{disk: disk} do
        content = :crypto.strong_rand_bytes(100_000)
        stream = Fil.AdapterCase.chunked(content, 10_000)

        checksum =
          :sha256
          |> :crypto.hash(content)
          |> Base.encode64()

        assert {:ok, _} = Fil.write(disk, "checked.bin", stream, checksum: :sha256)
        assert {:ok, %Fil.Stat{checksum: {:sha256, ^checksum}}} = Fil.stat(disk, "checked.bin", checksum: :sha256)
        assert Fil.read(disk, "checked.bin", verify_checksum: true) == {:ok, content}

        assert disk
               |> Fil.stream!("checked.bin", verify_checksum: true)
               |> Enum.join() == content
      end

      test "stores and verifies a CRC32 of a stream larger than a part", %{disk: disk} do
        content = :crypto.strong_rand_bytes(Fil.AdapterCase.large())
        checksum = Base.encode64(<<:erlang.crc32(content)::32>>)

        assert {:ok, _} = Fil.write(disk, "checked.bin", Fil.AdapterCase.chunked(content, 65_536), checksum: :crc32)
        assert {:ok, %Fil.Stat{checksum: {:crc32, ^checksum}}} = Fil.stat(disk, "checked.bin", checksum: :crc32)
        assert Fil.read(disk, "checked.bin", verify_checksum: true) == {:ok, content}

        assert disk
               |> Fil.stream!("checked.bin", verify_checksum: true)
               |> Enum.join() == content
      end

      ## ----------------------------------------------------------------
      ## Deleting
      ## ----------------------------------------------------------------

      test "deletes a file and is idempotent", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "bye.txt", "later")
        assert {:ok, ref} = Fil.rm(disk, "bye.txt")
        assert ref.path == "bye.txt"
        assert {:error, %Fil.NotFoundError{}} = Fil.read(disk, "bye.txt")
        assert {:ok, ^ref} = Fil.rm(disk, "bye.txt")
        assert {:ok, _} = Fil.rm(disk, "never/existed.txt")
      end

      test "deletes everything under a prefix", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "keep.txt", "keep")
        assert {:ok, _} = Fil.write(disk, "trash/a.txt", "a")
        assert {:ok, _} = Fil.write(disk, "trash/nested/b.txt", "b")
        assert {:ok, _} = Fil.write(disk, "trash.txt", "sibling file")
        assert {:ok, _} = Fil.write(disk, "trashcan/c.txt", "sibling directory")

        assert {:ok, 2} = Fil.rm_rf(disk, "trash")
        assert {:error, %Fil.NotFoundError{}} = Fil.read(disk, "trash/a.txt")
        assert {:error, %Fil.NotFoundError{}} = Fil.read(disk, "trash/nested/b.txt")
        assert Fil.read(disk, "keep.txt") == {:ok, "keep"}
        assert Fil.read(disk, "trash.txt") == {:ok, "sibling file"}
        assert Fil.read(disk, "trashcan/c.txt") == {:ok, "sibling directory"}
      end

      test "deleting a missing prefix removes nothing", %{disk: disk} do
        assert {:ok, 0} = Fil.rm_rf(disk, "never/existed")
      end

      test "deleting a directory removes nothing", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "tree/leaf.txt", "leaf")

        # Local refuses, object stores have nothing to delete under that exact key.
        result = Fil.rm(disk, "tree")
        assert match?({:ok, _}, result) or match?({:error, %Fil.InvalidPathError{reason: :eisdir}}, result)
        assert Fil.read(disk, "tree/leaf.txt") == {:ok, "leaf"}
      end

      ## ----------------------------------------------------------------
      ## Predicates and metadata
      ## ----------------------------------------------------------------

      test "exists? and dir?", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "tree/leaf.txt", "leaf")

        assert Fil.exists?(disk, "tree/leaf.txt")
        assert Fil.exists?(disk, "tree")
        refute Fil.exists?(disk, "tree/other.txt")
        refute Fil.exists?(disk, "nope")

        refute Fil.dir?(disk, "tree/leaf.txt")
        assert Fil.dir?(disk, "tree")
        refute Fil.dir?(disk, "nope")
        assert Fil.dir?(disk, ".")
      end

      test "the root is a directory, so reading, writing, removing, copying, moving or signing it as a file is :eisdir",
           %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "a.txt", "a")

        for result <- [
              Fil.read(disk, "."),
              Fil.stream(disk, "."),
              Fil.write(disk, ".", "x"),
              Fil.rm(disk, "."),
              Fil.cp(disk, "a.txt", "."),
              Fil.rename(disk, "a.txt", "."),
              Fil.cp(disk, ".", "b.txt"),
              Fil.rename(disk, ".", "b.txt"),
              Fil.url(disk, "."),
              Fil.signed_url(disk, "."),
              Fil.signed_upload(disk, ".")
            ] do
          assert {:error, %Fil.InvalidPathError{reason: :eisdir, path: "."}} = result
        end

        assert Fil.read(disk, "a.txt") == {:ok, "a"}
        refute Fil.exists?(disk, "b.txt")
        assert Fil.dir?(disk, ".")
      end

      test "exists? with a type, regular? and dir?", %{disk: disk} do
        assert {:ok, leaf} = Fil.write(disk, "tree/leaf.txt", "leaf")
        tree = Fil.ref(disk, "tree")

        assert Fil.exists?(disk, "tree/leaf.txt", type: :regular)
        refute Fil.exists?(disk, "tree/leaf.txt", type: :directory)
        assert Fil.exists?(tree, type: :directory)
        refute Fil.exists?(tree, type: :regular)
        refute Fil.exists?(disk, "nope", type: :regular)
        refute Fil.exists?(disk, "nope", type: :directory)

        assert Fil.regular?(leaf)
        assert Fil.regular?(disk, "tree/leaf.txt")
        refute Fil.regular?(tree)
        refute Fil.regular?(disk, "nope")
        refute Fil.regular?(disk, ".")
        assert Fil.dir?(tree)
        refute Fil.dir?(leaf)
      end

      test "stat with a type is not found for the other type", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "tree/leaf.txt", "leaf")

        assert {:ok, %Fil.Stat{type: :regular, size: 4}} = Fil.stat(disk, "tree/leaf.txt", type: :regular)
        assert {:ok, %Fil.Stat{type: :directory}} = Fil.stat(disk, "tree", type: :directory)

        assert {:error, %Fil.NotFoundError{op: :stat, path: "tree"}} = Fil.stat(disk, "tree", type: :regular)

        assert {:error, %Fil.NotFoundError{op: :stat, path: "tree/leaf.txt"}} =
                 Fil.stat(disk, "tree/leaf.txt", type: :directory)
      end

      test "stat describes a file", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "stat.txt", "0123456789")
        assert {:ok, stat} = Fil.stat(disk, "stat.txt")

        assert stat.size == 10
        assert stat.type == :regular
        assert %DateTime{} = stat.mtime
        assert is_binary(stat.etag)
      end

      test "stat describes a directory", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "statdir/file.txt", "x")
        assert {:ok, stat} = Fil.stat(disk, "statdir")
        assert stat.type == :directory

        assert {:ok, %Fil.Stat{type: :directory, checksum: nil}} = Fil.stat(disk, "statdir", checksum: :crc32)
      end

      test "the etag changes when the size changes", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "etag.txt", "small")
        assert {:ok, first} = Fil.stat(disk, "etag.txt")

        assert {:ok, _} = Fil.write(disk, "etag.txt", "considerably larger content")
        assert {:ok, second} = Fil.stat(disk, "etag.txt")

        assert first.etag != second.etag
      end

      ## ----------------------------------------------------------------
      ## Listing
      ## ----------------------------------------------------------------

      test "lists one level by default", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "root.txt", "root")
        assert {:ok, _} = Fil.write(disk, "sub/child.txt", "child")
        assert {:ok, _} = Fil.write(disk, "sub/deeper/grandchild.txt", "grandchild")

        assert {:ok, refs} = Fil.ls(disk)
        assert Enum.map(refs, & &1.path) == ["root.txt", "sub"]
        assert Enum.map(refs, & &1.stat.type) == [:regular, :directory]
        assert Enum.all?(refs, &(&1.disk == disk))

        assert {:ok, refs} = Fil.ls(disk, "sub")
        assert Enum.map(refs, & &1.path) == ["sub/child.txt", "sub/deeper"]
      end

      test "lists recursively", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "root.txt", "root")
        assert {:ok, _} = Fil.write(disk, "sub/child.txt", "child")
        assert {:ok, _} = Fil.write(disk, "sub/deeper/grandchild.txt", "grandchild")

        assert {:ok, refs} = Fil.ls(disk, ".", recursive: true)

        assert Enum.map(refs, & &1.path) == [
                 "root.txt",
                 "sub/child.txt",
                 "sub/deeper/grandchild.txt"
               ]

        assert Enum.all?(refs, &(&1.stat.type == :regular))

        assert {:ok, refs} = Fil.ls(disk, "sub", recursive: true)
        assert Enum.map(refs, & &1.path) == ["sub/child.txt", "sub/deeper/grandchild.txt"]
      end

      test "lists only files or only directories", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "root.txt", "root")
        assert {:ok, _} = Fil.write(disk, "sub/child.txt", "child")

        assert {:ok, [file]} = Fil.ls(disk, ".", type: :regular)
        assert file.path == "root.txt"

        assert {:ok, [directory]} = Fil.ls(disk, ".", type: :directory)
        assert directory.path == "sub"
        assert directory.stat.type == :directory
      end

      test "lists the directories of a subtree", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "root.txt", "root")
        assert {:ok, _} = Fil.write(disk, "sub/child.txt", "child")
        assert {:ok, _} = Fil.write(disk, "sub/deeper/grandchild.txt", "grandchild")
        assert {:ok, _} = Fil.write(disk, "other/nested/file.txt", "file")

        assert {:ok, refs} = Fil.ls(disk, ".", recursive: true, type: :directory)
        assert Enum.map(refs, & &1.path) == ["other", "other/nested", "sub", "sub/deeper"]
        assert Enum.all?(refs, &(&1.stat.type == :directory))

        assert {:ok, refs} = Fil.ls(disk, "sub", recursive: true, type: :directory)
        assert Enum.map(refs, & &1.path) == ["sub/deeper"]

        assert {:ok, refs} = Fil.ls(disk, "sub", recursive: true, type: :regular)
        assert Enum.map(refs, & &1.path) == ["sub/child.txt", "sub/deeper/grandchild.txt"]
      end

      test "lists the paths that match a pattern", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "media/a/withText/x.mp4", "x")
        assert {:ok, _} = Fil.write(disk, "media/a/other/y.mp4", "y")
        assert {:ok, _} = Fil.write(disk, "media/b/withoutText/z.mp4", "z")
        assert {:ok, _} = Fil.write(disk, "media/b.txt", "b")

        assert {:ok, refs} = Fil.wildcard(disk, "media/*/{withText,withoutText}")
        assert Enum.map(refs, & &1.path) == ["media/a/withText", "media/b/withoutText"]
        assert Enum.all?(refs, &(&1.stat.type == :directory))

        assert {:ok, refs} = Fil.wildcard(disk, "media/**/*.mp4")

        assert Enum.map(refs, & &1.path) == [
                 "media/a/other/y.mp4",
                 "media/a/withText/x.mp4",
                 "media/b/withoutText/z.mp4"
               ]

        assert Enum.all?(refs, &(&1.stat.type == :regular))

        assert {:ok, refs} = Fil.wildcard(disk, "media/b*", type: :regular)
        assert Enum.map(refs, & &1.path) == ["media/b.txt"]

        assert {:ok, refs} = Fil.wildcard(disk, "media/**", type: :directory)

        assert Enum.map(refs, & &1.path) == [
                 "media/a",
                 "media/a/other",
                 "media/a/withText",
                 "media/b",
                 "media/b/withoutText"
               ]
      end

      test "listing fills in a stat snapshot", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "sized.txt", "12345")
        assert {:ok, [ref]} = Fil.ls(disk)
        assert ref.stat.size == 5
        assert ref.stat.type == :regular
      end

      test "listing a missing prefix is empty", %{disk: disk} do
        assert Fil.ls(disk, "never/existed") == {:ok, []}
      end

      test "listed refs feed straight back into other operations", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "listed.txt", "content")
        assert {:ok, [ref]} = Fil.ls(disk)

        assert Fil.read(ref) == {:ok, "content"}
        assert {:ok, copied} = Fil.cp(ref, "listed-copy.txt")
        assert copied.stat == nil
        assert {:ok, deleted} = Fil.rm(ref)
        assert deleted.stat == nil
        refute Fil.exists?(disk, "listed.txt")
      end

      ## ----------------------------------------------------------------
      ## Copying and renaming
      ## ----------------------------------------------------------------

      test "copies within a disk", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "source.txt", "content")
        assert {:ok, ref} = Fil.cp(disk, "source.txt", "copies/target.txt")

        assert ref.path == "copies/target.txt"
        assert Fil.read(disk, "copies/target.txt") == {:ok, "content"}
        assert Fil.read(disk, "source.txt") == {:ok, "content"}
      end

      test "copying or renaming a missing file is not found", %{disk: disk} do
        assert {:error, %Fil.NotFoundError{}} = Fil.cp(disk, "nope.txt", "target.txt")
        assert {:error, %Fil.NotFoundError{}} = Fil.rename(disk, "nope.txt", "target.txt")
        refute Fil.exists?(disk, "target.txt")
      end

      test "renames within a disk", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "draft.txt", "content")
        assert {:ok, ref} = Fil.rename(disk, "draft.txt", "final/report.txt")

        assert ref.path == "final/report.txt"
        assert Fil.read(disk, "final/report.txt") == {:ok, "content"}
        assert {:error, %Fil.NotFoundError{}} = Fil.read(disk, "draft.txt")
      end

      test "a copy keeps the checksum and the content type", %{disk: disk} do
        checksum =
          :sha256
          |> :crypto.hash("hello")
          |> Base.encode64()

        assert {:ok, _} = Fil.write(disk, "a.txt", "hello", checksum: :sha256, content_type: "text/plain")
        assert {:ok, _} = Fil.cp(disk, "a.txt", "b.txt")

        assert {:ok, source} = Fil.stat(disk, "a.txt")
        assert {:ok, %Fil.Stat{checksum: {:sha256, ^checksum}} = copy} = Fil.stat(disk, "b.txt", checksum: :sha256)

        # `nil` on both where the storage keeps no content type.
        assert copy.content_type == source.content_type
        assert Fil.read(disk, "b.txt", verify_checksum: true) == {:ok, "hello"}
      end

      test "a copy or a move onto itself leaves the file as it is, also from another disk of the same storage",
           %{disk: disk} do
        assert {:ok, source} = Fil.write(disk, "a.txt", "a", content_type: "text/markdown")
        assert {:ok, %Fil.Stat{content_type: content_type}} = Fil.stat(source)
        attached = Fil.PluginHelper.same_storage(disk)

        for copy_or_move <- [&Fil.cp/3, &Fil.rename/3], dest <- [source, Fil.ref(attached, "a.txt")] do
          assert {:ok, %Fil.Ref{path: "a.txt"}} = copy_or_move.(source, dest, [])
          assert {:error, %Fil.AlreadyExistsError{path: "a.txt"}} = copy_or_move.(source, dest, if_exists: :error)

          assert Fil.read(disk, "a.txt") == {:ok, "a"}
          # A copy through a stream would have written the file again, without its content type.
          assert {:ok, %Fil.Stat{content_type: ^content_type}} = Fil.stat(source)
        end
      end

      test "a copy or a move onto itself from a disk rooted inside the other leaves the file as it is", context do
        %{disk: disk} = context
        nested = fil_nested_disk(context)
        assert {:ok, source} = Fil.write(disk, "nested/a.txt", "a")
        nested_source = Fil.ref(nested, "a.txt")

        for copy_or_move <- [&Fil.cp/3, &Fil.rename/3],
            {src, dest} <- [{source, nested_source}, {nested_source, source}] do
          assert {:ok, ^dest} = copy_or_move.(src, dest, [])
          assert {:error, %Fil.AlreadyExistsError{}} = copy_or_move.(src, dest, if_exists: :error)
          assert Fil.read(disk, "nested/a.txt") == {:ok, "a"}
        end

        assert {:error, %Fil.NotFoundError{}} = Fil.rename(disk, "nested/nope.txt", Fil.ref(nested, "nope.txt"))
      end

      test "a copy or a move of a missing file or a directory onto itself is not found", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "dir/a.txt", "a")
        attached = Fil.PluginHelper.same_storage(disk)

        for path <- ["nope.txt", "dir"],
            copy_or_move <- [&Fil.cp/3, &Fil.rename/3],
            dest <- [Fil.ref(disk, path), Fil.ref(attached, path)],
            if_exists <- [:overwrite, :error] do
          src = Fil.ref(disk, path)
          assert {:error, %Fil.NotFoundError{path: ^path}} = copy_or_move.(src, dest, if_exists: if_exists)
        end

        refute Fil.exists?(disk, "nope.txt")
        assert Fil.read(disk, "dir/a.txt") == {:ok, "a"}
      end

      test "a copy or a move that fails on its destination has the destination's path", %{disk: disk} do
        assert {:ok, source} = Fil.write(disk, "source.txt", "source")
        assert {:ok, _} = Fil.write(disk, "dir/file.txt", "content")
        dest = Fil.ref(disk, "dir")

        # A directory can't be replaced by a file (Local), a key prefix can share its name with a file (S3, Memory).
        for copy_or_move <- [&Fil.cp/3, &Fil.rename/3] do
          result = copy_or_move.(source, dest, [])
          assert match?({:ok, _}, result) or match?({:error, %{path: "dir"}}, result)
        end

        assert Fil.read(disk, "dir/file.txt") == {:ok, "content"}
      end

      test "an error across disks names the call", %{disk: disk, other_disk: other_disk} do
        assert {:error, %Fil.NotFoundError{op: :cp, path: "nope.txt"}} =
                 Fil.cp(disk, "nope.txt", Fil.ref(other_disk, "target.txt"))

        assert {:error, %Fil.NotFoundError{op: :rename, path: "nope.txt"}} =
                 Fil.rename(disk, "nope.txt", Fil.ref(other_disk, "target.txt"))
      end

      test "copies across disks", %{disk: disk, other_disk: other_disk} do
        assert {:ok, source} = Fil.write(disk, "shared/report.txt", "content")
        assert {:ok, ref} = Fil.cp(source, Fil.ref(other_disk, "backups/report.txt"))

        assert ref.disk == other_disk
        assert Fil.read(other_disk, "backups/report.txt") == {:ok, "content"}
        assert Fil.read(disk, "shared/report.txt") == {:ok, "content"}
      end

      test "renames across disks", %{disk: disk, other_disk: other_disk} do
        assert {:ok, source} = Fil.write(disk, "moving.txt", "content")
        assert {:ok, ref} = Fil.rename(source, Fil.ref(other_disk, "moved.txt"))

        assert ref.disk == other_disk
        assert Fil.read(other_disk, "moved.txt") == {:ok, "content"}
        assert {:error, %Fil.NotFoundError{}} = Fil.read(disk, "moving.txt")
      end

      test "a copy or a move across disks keeps the content type, as does a write of a stream", %{disk: disk} do
        # The destination stores every content type it's given, so it shows what the source passed on.
        Fil.Adapter.Memory.checkout()
        copies = Fil.disk(adapter: Fil.Adapter.Memory, root: "copies")

        assert {:ok, source} = Fil.write(disk, "image.bin", "PNG", content_type: "image/png")
        # `nil` where the storage keeps no content type.
        assert {:ok, %Fil.Stat{content_type: content_type}} = Fil.stat(source)
        assert content_type in ["image/png", nil]

        assert {:ok, copy} = Fil.cp(source, Fil.ref(copies, "copy.bin"))
        assert {:ok, %Fil.Stat{content_type: ^content_type}} = Fil.stat(copy)

        assert {:ok, stream} = Fil.stream(source)
        assert {:ok, written} = Fil.write(copies, "written.bin", stream)
        assert {:ok, %Fil.Stat{content_type: ^content_type}} = Fil.stat(written)

        assert {:ok, moved} = Fil.rename(source, Fil.ref(copies, "moved.bin"))
        assert {:ok, %Fil.Stat{content_type: ^content_type}} = Fil.stat(moved)
      end

      ## ----------------------------------------------------------------
      ## Exclusive writes
      ## ----------------------------------------------------------------

      test "if_exists: :error never replaces a file", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "once.txt", "first", if_exists: :error)
        assert {:ok, _} = Fil.write(disk, "existing.txt", "original")

        assert {:error, %Fil.AlreadyExistsError{}} = Fil.write(disk, "once.txt", "second", if_exists: :error)
        assert {:error, %Fil.AlreadyExistsError{}} = Fil.write(disk, "existing.txt", "clobber", if_exists: :error)

        assert Fil.read(disk, "once.txt") == {:ok, "first"}
        assert Fil.read(disk, "existing.txt") == {:ok, "original"}
      end

      test "if_exists: :error never replaces a file on a copy or a move", %{disk: disk, other_disk: other_disk} do
        assert {:ok, _} = Fil.write(disk, "source.txt", "source")
        assert {:ok, _} = Fil.write(disk, "taken.txt", "taken")
        assert {:ok, _} = Fil.write(other_disk, "taken.txt", "other")

        assert {:error, %Fil.AlreadyExistsError{op: :cp, path: "taken.txt", disk: ^disk}} =
                 Fil.cp(disk, "source.txt", "taken.txt", if_exists: :error)

        assert {:error, %Fil.AlreadyExistsError{op: :rename, path: "taken.txt", disk: ^disk}} =
                 Fil.rename(disk, "source.txt", "taken.txt", if_exists: :error)

        assert {:error, %Fil.AlreadyExistsError{op: :rename, path: "taken.txt", disk: ^other_disk}} =
                 Fil.rename(disk, "source.txt", Fil.ref(other_disk, "taken.txt"), if_exists: :error)

        assert Fil.read(disk, "source.txt") == {:ok, "source"}
        assert Fil.read(disk, "taken.txt") == {:ok, "taken"}
        assert Fil.read(other_disk, "taken.txt") == {:ok, "other"}
      end

      test "if_exists: :error lets one of several concurrent copies and moves win", %{disk: disk} do
        for i <- 1..8, do: assert({:ok, _} = Fil.write(disk, "sources/#{i}.txt", "#{i}"))

        results =
          1..8
          |> Task.async_stream(
            fn
              i when rem(i, 2) == 0 -> Fil.cp(disk, "sources/#{i}.txt", "target.txt", if_exists: :error)
              i -> Fil.rename(disk, "sources/#{i}.txt", "target.txt", if_exists: :error)
            end,
            max_concurrency: 8
          )
          |> Enum.map(fn {:ok, result} -> result end)

        {won, lost} = Enum.split_with(results, &match?({:ok, _}, &1))

        assert [_winner] = won
        assert Enum.all?(lost, &match?({:error, %Fil.AlreadyExistsError{}}, &1))

        assert {:ok, content} = Fil.read(disk, "target.txt")
        winner = String.to_integer(content)

        for i <- 1..8 do
          moved? = i == winner and rem(i, 2) == 1
          assert Fil.exists?(disk, "sources/#{i}.txt") == not moved?
        end
      end

      test "if_exists: :error copies and moves onto a missing file", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "source.txt", "source")

        assert {:ok, copy} = Fil.cp(disk, "source.txt", "copies/source.txt", if_exists: :error)
        assert {:ok, moved} = Fil.rename(disk, "source.txt", "moved/source.txt", if_exists: :error)

        assert Fil.read(copy) == {:ok, "source"}
        assert Fil.read(moved) == {:ok, "source"}
        refute Fil.exists?(disk, "source.txt")
      end

      test "copies and moves replace a file by default", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "first.txt", "first")
        assert {:ok, _} = Fil.write(disk, "second.txt", "second")
        assert {:ok, _} = Fil.write(disk, "taken.txt", "taken")

        assert {:ok, _} = Fil.cp(disk, "first.txt", "taken.txt")
        assert Fil.read(disk, "taken.txt") == {:ok, "first"}

        assert {:ok, _} = Fil.rename(disk, "second.txt", "taken.txt", if_exists: :overwrite)
        assert Fil.read(disk, "taken.txt") == {:ok, "second"}
        refute Fil.exists?(disk, "second.txt")
      end

      ## ----------------------------------------------------------------
      ## Checksums
      ## ----------------------------------------------------------------

      test "stores and reports checksums", %{disk: disk} do
        content = "0123456789"

        expected = [
          sha256:
            :sha256
            |> :crypto.hash(content)
            |> Base.encode64(),
          sha1:
            :sha
            |> :crypto.hash(content)
            |> Base.encode64(),
          crc32: Base.encode64(<<:erlang.crc32(content)::32>>)
        ]

        for {algorithm, checksum} <- expected do
          path = "checksum-#{algorithm}.txt"

          assert {:ok, _} = Fil.write(disk, path, content, checksum: algorithm)
          assert Fil.read(disk, path, verify_checksum: true) == {:ok, content}
          assert {:ok, %Fil.Stat{checksum: {^algorithm, ^checksum}}} = Fil.stat(disk, path, checksum: algorithm)
        end

        assert {:ok, %Fil.Stat{checksum: nil}} = Fil.stat(disk, "checksum-sha256.txt")
      end

      ## ----------------------------------------------------------------
      ## URLs
      ## ----------------------------------------------------------------

      test "builds public URLs", %{disk: disk} do
        assert {:ok, url} = Fil.url(disk, "public/a file.txt")

        assert %URI{scheme: scheme, path: path, query: nil} = URI.parse(url)
        assert scheme in ["http", "https"]
        assert String.ends_with?(path, "/public/a%20file.txt")
      end

      test "signs download and upload URLs", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "signed/file.txt", "content")
        assert {:ok, get_url} = Fil.signed_url(disk, "signed/file.txt", expires_in: 300)
        assert {:ok, %{url: put_url}} = Fil.signed_upload(disk, "signed/file.txt")

        assert %URI{scheme: scheme, path: path} = URI.parse(get_url)
        assert scheme in ["http", "https"]
        assert String.ends_with?(path, "/signed/file.txt")
        assert get_url != put_url
      end

      test "signs a content disposition into download URLs", %{disk: disk} do
        assert {:ok, plain} = Fil.signed_url(disk, "cv.pdf")
        assert {:ok, inline} = Fil.signed_url(disk, "cv.pdf", disposition: :inline)
        assert {:ok, attachment} = Fil.signed_url(disk, "cv.pdf", disposition: :attachment)
        assert {:ok, renamed} = Fil.signed_url(disk, "cv.pdf", disposition: {:attachment, "Lebenslauf.pdf"})

        # S3 names the parameter `response-content-disposition`, `Fil.Plugin.URL` just `disposition`.
        query_values = fn url ->
          url
          |> URI.parse()
          |> Map.fetch!(:query)
          |> URI.decode_query()
          |> Map.values()
        end

        assert "inline" in query_values.(inline)
        assert ~s(attachment; filename="cv.pdf") in query_values.(attachment)
        assert ~s(attachment; filename="Lebenslauf.pdf") in query_values.(renamed)

        refute plain
               |> query_values.()
               |> Enum.any?(&String.contains?(&1, "attachment"))

        assert_raise ArgumentError, ~r/disposition/, fn ->
          Fil.signed_upload(disk, "cv.pdf", disposition: :attachment)
        end

        assert_raise ArgumentError, ~r/if_exists/, fn ->
          Fil.signed_url(disk, "cv.pdf", if_exists: :error)
        end
      end

      # Azure can't sign them, and refuses.
      test "signs extra query parameters into URLs", %{disk: disk} do
        case Fil.signed_url(disk, "index.html", query: [{"trackingInfo", "7-42-a b"}]) do
          {:ok, url} ->
            assert {:ok, %{url: put_url}} = Fil.signed_upload(disk, "index.html", query: [{"trackingInfo", "7"}])

            assert url
                   |> URI.parse()
                   |> Map.fetch!(:query)
                   |> URI.decode_query()
                   |> Map.get("trackingInfo") == "7-42-a b"

            assert put_url =~ "trackingInfo=7"

          {:error, %Fil.UnsupportedError{reason: :unsigned_query}} ->
            assert {:error, %Fil.UnsupportedError{reason: :unsigned_query}} =
                     Fil.signed_upload(disk, "index.html", query: [{"trackingInfo", "7"}])
        end

        for name <- ~w(expires Signature disposition content_type size if_exists X-Amz-Date response-content-type) do
          assert_raise ArgumentError, ~r/can't set/, fn -> Fil.signed_url(disk, "index.html", query: [{name, "x"}]) end
        end
      end

      test "signs an upload's content type and if_exists into its headers", %{disk: disk} do
        opts = [content_type: "image/png", size: 3, if_exists: :error]

        assert {:ok, %{method: :put, url: url, headers: headers}} =
                 Fil.signed_upload(disk, "a.png", opts)

        assert headers["content-type"] == "image/png"
        assert headers["if-none-match"] == "*"
        refute Map.has_key?(headers, "content-length")
        assert %URI{path: path} = URI.parse(url)
        assert String.ends_with?(path, "/a.png")

        assert {:ok, %{headers: plain}} = Fil.signed_upload(disk, "a.png")
        refute Map.has_key?(plain, "content-type")
        refute Map.has_key?(plain, "if-none-match")
      end

      test "a signed upload says when it was signed and when it expires", %{disk: disk} do
        assert {:ok, %{method: :put, fields: [], signed_at: signed_at, expires_at: expires_at}} =
                 Fil.signed_upload(disk, "a.png", expires_in: 300)

        assert DateTime.diff(expires_at, signed_at) == 300
        assert DateTime.compare(signed_at, DateTime.utc_now()) != :gt

        for {name, value} <- [content_type: "image/png", size: 3, if_exists: :error] do
          assert_raise ArgumentError, ~r/unknown options/, fn ->
            Fil.signed_url(disk, "a.png", [{name, value}])
          end
        end
      end

      test "signed URLs expire after 7 days at most", %{disk: disk} do
        assert {:ok, _} = Fil.signed_url(disk, "a.txt", expires_in: 7 * 24 * 60 * 60)

        assert_raise ArgumentError, ~r/expires_in/, fn ->
          Fil.signed_url(disk, "a.txt", expires_in: 7 * 24 * 60 * 60 + 1)
        end
      end

      test "signed URLs in the same window are the same, and download the file", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "logos/acme.png", "PNG")

        {_start, {first, second}} =
          Fil.WindowHelper.within(3600, fn ->
            first = Fil.signed_url!(disk, "logos/acme.png", window: 3600, expires_in: 1800)
            # Without a window, URLs signed within the same second are the same too.
            Process.sleep(1100)
            {first, Fil.signed_url!(disk, "logos/acme.png", window: 3600, expires_in: 1800)}
          end)

        assert first == second
        assert {200, _headers, "PNG"} = fil_request(disk, :get, second, [])
      end

      test "a signed URL downloads the file", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "signed/a file.txt", "content")
        assert {:ok, url} = Fil.signed_url(disk, "signed/a file.txt", expires_in: 60)

        assert {200, _headers, "content"} = fil_request(disk, :get, url, [])
      end

      test "a signed URL downloads a byte range", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "signed/digits.txt", "0123456789")
        assert {:ok, url} = Fil.signed_url(disk, "signed/digits.txt", expires_in: 60)

        assert {206, headers, "234"} = fil_request(disk, :get, url, headers: [{"range", "bytes=2-4"}])
        assert {"content-range", "bytes 2-4/10"} in headers
      end

      test "a signed upload uploads a file", %{disk: disk} do
        assert {:ok, upload} = Fil.signed_upload(disk, "inbox/new.txt", expires_in: 60)

        assert {status, _headers, _body} = upload_request(disk, upload, body: "uploaded")
        assert status in 200..299
        assert Fil.read(disk, "inbox/new.txt") == {:ok, "uploaded"}
      end

      test "a signed URL works only for its path and its method", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "report.txt", "report")
        assert {:ok, _} = Fil.write(disk, "resume.txt", "resume")
        assert {:ok, url} = Fil.signed_url(disk, "report.txt")

        other_path = String.replace(url, "report.txt", "resume.txt")
        assert {status, _headers, body} = fil_request(disk, :get, other_path, [])
        assert status in 400..499
        refute body == "resume"

        assert {status, _headers, _body} = fil_request(disk, :put, url, body: "replaced")
        assert status in 400..499
        assert Fil.read(disk, "report.txt") == {:ok, "report"}
      end

      test "a signed URL downloads with the signed disposition", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "7f3a.pdf", "PDF")
        assert {:ok, plain} = Fil.signed_url(disk, "7f3a.pdf")
        assert {:ok, url} = Fil.signed_url(disk, "7f3a.pdf", disposition: {:attachment, "Rechnung März.pdf"})

        assert {200, headers, "PDF"} = fil_request(disk, :get, url, [])

        assert for({"content-disposition", value} <- headers, do: value) == [
                 ~s(attachment; filename="Rechnung M_rz.pdf"; filename*=UTF-8''Rechnung%20M%C3%A4rz.pdf)
               ]

        assert {200, headers, "PDF"} = fil_request(disk, :get, plain, [])
        refute List.keymember?(headers, "content-disposition", 0)
      end

      test "a signed URL with query parameters works only with their signed values", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "index.html", "<html>")

        case Fil.signed_url(disk, "index.html", query: [{"trackingInfo", "7-42-a b"}]) do
          {:ok, url} ->
            assert {200, _headers, "<html>"} = fil_request(disk, :get, url, [])

            changed = String.replace(url, "trackingInfo=7", "trackingInfo=8")
            assert {status, _headers, _body} = fil_request(disk, :get, changed, [])
            assert status in 400..499

          {:error, %Fil.UnsupportedError{reason: :unsigned_query}} ->
            :ok
        end
      end

      test "a signed upload with if_exists: :error writes the file once", %{disk: disk} do
        opts = [content_type: "image/png", size: 3, if_exists: :error, expires_in: 60]
        assert {:ok, upload} = Fil.signed_upload(disk, "avatars/a.png", opts)

        assert {status, _headers, _body} = upload_request(disk, upload, body: "png")
        assert status in 200..299
        assert {:ok, %Fil.Stat{size: 3, content_type: content_type}} = Fil.stat(disk, "avatars/a.png")
        assert content_type in ["image/png", nil]

        # S3 answers 412, Fil.Plug 409.
        assert {status, _headers, _body} = upload_request(disk, upload, body: "new")
        assert status in 400..499
        assert Fil.read(disk, "avatars/a.png") == {:ok, "png"}
      end

      # S3 and Fil.Plug refuse both, Azure takes them (see the adapters' own tests).
      test "a signed upload with another content type or size than it was signed for", %{disk: disk} do
        opts = [content_type: "image/png", size: 3, expires_in: 60]

        for {path, headers, body} <- [{"a.png", [{"content-type", "text/html"}], "png"}, {"b.png", [], "pngs"}] do
          assert {:ok, upload} = Fil.signed_upload(disk, path, opts)
          assert {status, _headers, _body} = upload_request(disk, upload, body: body, headers: headers)

          if status in 200..299 do
            assert Fil.read(disk, path) == {:ok, body}
          else
            assert status in 400..499
            refute Fil.exists?(disk, path)
          end
        end
      end

      ## ----------------------------------------------------------------
      ## The path jail
      ## ----------------------------------------------------------------

      test "rejects paths escaping the disk root", %{disk: disk} do
        assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.read(disk, "../escape.txt")
        assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.read(disk, "a/../../escape.txt")
        assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.write(disk, "../escape.txt", "nope")
        assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.rm(disk, "../escape.txt")
        assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.ls(disk, "..")
        assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.stat(disk, "../escape.txt")
        assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.cp(disk, "../escape.txt", "here.txt")
        assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.rm_rf(disk, "..")
        refute Fil.exists?(disk, "../escape.txt")
      end

      test "rejects paths with control characters", %{disk: disk} do
        assert {:ok, _} = Fil.write(disk, "here.txt", "content")

        for path <- ["a\nb.txt", "a\rb.txt", "a\tb.txt", "a\0b.txt", "a\x7Fb.txt"] do
          assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.write(disk, path, "nope")
          assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.read(disk, path)
          assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.stat(disk, path)
          assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.rm(disk, path)
          assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.rm_rf(disk, path)
          assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.ls(disk, path)
          assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.cp(disk, "here.txt", path)
          assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.rename(disk, "here.txt", path)
          assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.signed_url(disk, path)
          assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.signed_upload(disk, path)
          refute Fil.exists?(disk, path)
        end

        assert {:ok, [here]} = Fil.ls(disk, ".")
        assert here.path == "here.txt"
      end

      test "normalizes paths before the adapter sees them", %{disk: disk} do
        assert {:ok, ref} = Fil.write(disk, "./a//b/../c.txt", "content")
        assert ref.path == "a/c.txt"
        assert Fil.read(disk, "a/c.txt") == {:ok, "content"}
        assert Fil.read(disk, "/a/c.txt") == {:ok, "content"}
      end

      ## ----------------------------------------------------------------
      ## Telemetry
      ## ----------------------------------------------------------------

      test "emits the same events for every operation", %{disk: disk} do
        :ok = Fil.TelemetryHelper.attach([[:fil, :op, :stop], [:fil, :stream, :stop]])

        assert {:ok, _} = Fil.write(disk, "events/a.txt", "content")
        assert {:ok, "content"} = Fil.read(disk, "events/a.txt")
        assert {:ok, stream} = Fil.stream(disk, "events/a.txt")
        assert Enum.join(stream) == "content"
        assert {:ok, _} = Fil.stat(disk, "events/a.txt")
        assert {:ok, _} = Fil.ls(disk, "events")
        assert {:ok, _} = Fil.cp(disk, "events/a.txt", "events/b.txt")
        assert {:ok, _} = Fil.rename(disk, "events/b.txt", "events/c.txt")
        assert {:ok, _} = Fil.rm(disk, "events/c.txt")
        assert {:ok, _} = Fil.url(disk, "events/a.txt")
        assert {:ok, _} = Fil.signed_url(disk, "events/a.txt")
        assert {:error, _} = Fil.read(disk, "events/nope.txt")
        assert {:error, _} = Fil.read(disk, "../escape.txt")
        assert {:ok, 1} = Fil.rm_rf(disk, "events")

        events = Fil.TelemetryHelper.events()

        assert Enum.map(events, fn {event, measurements, metadata} ->
                 error = if metadata[:error], do: metadata.error.__struct__
                 {Enum.at(event, 1), metadata.op, metadata.streaming, measurements[:bytes], error}
               end) == [
                 {:op, :write, false, 7, nil},
                 {:op, :read, false, 7, nil},
                 {:op, :read, true, nil, nil},
                 {:stream, :read, true, 7, nil},
                 {:op, :stat, false, nil, nil},
                 {:op, :ls, false, nil, nil},
                 {:op, :cp, false, nil, nil},
                 {:op, :rename, false, nil, nil},
                 {:op, :rm, false, nil, nil},
                 {:op, :url, false, nil, nil},
                 {:op, :signed_url, false, nil, nil},
                 {:op, :read, false, nil, Fil.NotFoundError},
                 {:op, :read, false, nil, Fil.InvalidPathError},
                 {:op, :rm_rf, false, nil, nil}
               ]

        adapter = Fil.Disk.adapter(disk)

        for {[:fil, :op, :stop], _measurements, metadata} <- events do
          assert %{disk: ^disk, adapter: ^adapter} = metadata

          assert metadata
                 |> Map.keys()
                 |> Enum.sort() ==
                   [:adapter, :dest, :dest_disk, :disk, :error, :op, :path, :streaming, :telemetry_span_context]
        end
      end

      ## ----------------------------------------------------------------
      ## Argument forms
      ## ----------------------------------------------------------------

      test "accepts disk and path, or a ref", %{disk: disk} do
        ref = Fil.ref(disk, "forms.txt")

        assert {:ok, _} = Fil.write(disk, "forms.txt", "one")

        assert disk
               |> Fil.ref("forms.txt")
               |> Fil.read() == {:ok, "one"}

        assert Fil.read(ref) == {:ok, "one"}

        assert {:ok, _} =
                 disk
                 |> Fil.ref("forms.txt")
                 |> Fil.write("two")

        assert Fil.read(disk, "forms.txt") == {:ok, "two"}

        assert {:ok, _} = Fil.write(ref, "three", [])
        assert Fil.read(disk, "forms.txt", []) == {:ok, "three"}

        assert {:ok, _} = Fil.cp(ref, Fil.ref(disk, "forms-copy.txt"))
        assert Fil.read(disk, "forms-copy.txt") == {:ok, "three"}

        assert {:ok, _} = Fil.rename(ref, "forms-renamed.txt")
        assert Fil.read(disk, "forms-renamed.txt") == {:ok, "three"}

        assert disk
               |> Fil.ref("forms-renamed.txt")
               |> Fil.exists?()

        assert {:ok, %Fil.Stat{}} =
                 disk
                 |> Fil.ref("forms-copy.txt")
                 |> Fil.stat()

        assert {:ok, _} =
                 disk
                 |> Fil.ref(".")
                 |> Fil.ls()
      end

      ## ----------------------------------------------------------------
      ## Same storage
      ## ----------------------------------------------------------------

      test "a disk is the same storage when built again or with other plugins, and not as another disk", context do
        %{disk: disk, other_disk: other_disk} = context
        attached = Fil.PluginHelper.same_storage(disk)

        assert Fil.Disk.same_storage?(disk, fil_disk(context))
        assert Fil.Disk.same_storage?(disk, attached)
        refute Fil.Disk.same_storage?(disk, other_disk)
      end

      ## ----------------------------------------------------------------
      ## Bang variants
      ## ----------------------------------------------------------------

      test "bang variants return bare results", %{disk: disk} do
        assert %Fil.Ref{path: "bang.txt"} = Fil.write!(disk, "bang.txt", "content")
        assert Fil.read!(disk, "bang.txt") == "content"
        assert %Fil.Stat{} = Fil.stat!(disk, "bang.txt")
        assert [%Fil.Ref{}] = Fil.ls!(disk)
        assert %Fil.Ref{} = Fil.cp!(disk, "bang.txt", "bang-copy.txt")
        assert %Fil.Ref{} = Fil.rename!(disk, "bang-copy.txt", "bang-moved.txt")
        assert %Fil.Ref{} = Fil.rm!(disk, "bang-moved.txt")
        assert Fil.rm_rf!(disk, ".") >= 1
      end

      test "bang variants raise the error", %{disk: disk} do
        error = assert_raise(Fil.NotFoundError, fn -> Fil.read!(disk, "nope.txt") end)

        assert error.op == :read
        assert error.path == "nope.txt"
        assert error.disk == disk
        assert Exception.message(error) =~ ~s|could not read "nope.txt" on #{inspect(disk)}|

        assert_raise Fil.InvalidPathError, fn ->
          disk
          |> Fil.ref("../escape.txt")
          |> Fil.read!()
        end

        assert_raise Fil.NotFoundError, fn -> Fil.stat!(disk, "nope.txt") end
        assert_raise Fil.NotFoundError, fn -> Fil.cp!(disk, "nope.txt", "target.txt") end
      end
    end
  end
end
