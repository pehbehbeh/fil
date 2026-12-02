defmodule Fil.Op do
  @moduledoc """
  One call to a `Fil` function, as plugins see it.

  Every operation builds a `%Fil.Op{}` and passes it through the disk's plugins to the adapter. See the
  [Plugins guide](plugins.md) for how to write a plugin. Each run emits the events in `Fil.Telemetry`, and their
  duration includes the plugins.

    * `:disk`: the `Fil.Disk` the operation runs on
    * `:name`: the operation, `:read`, `:write`, `:stat`, `:ls`, `:rm`, `:rm_rf`, `:cp`, `:rename`, `:url`,
      `:signed_url` or `:signed_upload`
    * `:path`: the normalized path, relative to the disk root
    * `:dest`: the destination path of a `:cp` or `:rename` on the same disk, `nil` otherwise
    * `:content`: the content of a `:write`, `nil` otherwise: iodata, or a stream of it. Change it with
      `update_content/2`, and read it without changing it with `scan_content/4`
    * `:streaming`: `true` for a `:read` from `Fil.stream/3`, whose result is a stream instead of a binary
    * `:options`: the validated options of the call
    * `:result`: `nil` on the way in, then `{:ok, value}` or `{:error, exception}` with the same value the `Fil`
      function returns. Change a read result with `update_result/2`, and read it with `scan_result/4`
    * `:private`: a map for plugins to pass data along
  """

  alias Fil.Disk
  alias Fil.Ref
  alias Fil.Stat
  alias Fil.Support.ByteRange
  alias Fil.Support.Content
  alias Fil.Support.Sized
  alias Fil.Support.Telemetry

  # Tags a `Fil` error raised while a write's content is read, on its way to `run_chain/2`.
  @content_error {__MODULE__, :content_error}

  # Marks a write whose content `update_content/2` replaced (see `found_size/2`).
  @content_updated {__MODULE__, :content_updated}

  # The private key of a ranged read's result as the adapter returned it: the range of the file, not all of it. Holds
  # the function that reads the whole file (see `ranged_read/2`).
  @ranged {__MODULE__, :ranged}

  # The operations that take the root as what it is, a directory. Every other one takes a file (see
  # `check_not_root/3`), so a new operation is refused at the root unless it's listed here.
  @directory_ops [:stat, :ls, :rm_rf]

  @enforce_keys [:disk, :name, :path]
  defstruct [:disk, :name, :path, :dest, :content, :result, streaming: false, options: [], private: %{}]

  @type name :: :read | :write | :stat | :ls | :rm | :rm_rf | :cp | :rename | :url | :signed_url | :signed_upload

  @type t :: %__MODULE__{
          disk: Disk.t(),
          name: name(),
          path: Path.t(),
          dest: Path.t() | nil,
          content: iodata() | Enumerable.t() | nil,
          streaming: boolean(),
          options: keyword(),
          result: {:ok, term()} | {:error, Exception.t()} | nil,
          private: map()
        }

  @type transform :: [iodata: (binary() -> iodata()), stream: (Enumerable.t() -> Enumerable.t())]

  ## ------------------------------------------------------------------
  ## Options, results and private data
  ## ------------------------------------------------------------------

  @doc """
  Returns an option of the call.

      iex> op = %Fil.Op{disk: nil, name: :write, path: "a.txt", options: [content_type: "text/plain"]}
      iex> Fil.Op.get_option(op, :content_type)
      "text/plain"
      iex> Fil.Op.get_option(op, :missing, :default)
      :default

  """
  @spec get_option(t(), atom(), term()) :: term()
  def get_option(%__MODULE__{options: options}, key, default \\ nil) when is_atom(key) do
    Keyword.get(options, key, default)
  end

  @doc """
  Sets an option before the adapter sees it.

      iex> op = %Fil.Op{disk: nil, name: :write, path: "a.txt", options: [content_type: "text/plain"]}
      iex> op |> Fil.Op.put_option(:content_type, "text/csv") |> Fil.Op.get_option(:content_type)
      "text/csv"

  """
  @spec put_option(t(), atom(), term()) :: t()
  def put_option(%__MODULE__{options: options} = op, key, value) when is_atom(key) do
    %{op | options: Keyword.put(options, key, value)}
  end

  @doc """
  Sets an option unless the call already has it.

      iex> op = %Fil.Op{disk: nil, name: :write, path: "a.txt", options: [content_type: "text/plain"]}
      iex> op |> Fil.Op.put_new_option(:content_type, "text/csv") |> Fil.Op.get_option(:content_type)
      "text/plain"

  """
  @spec put_new_option(t(), atom(), term()) :: t()
  def put_new_option(%__MODULE__{options: options} = op, key, value) when is_atom(key) do
    %{op | options: Keyword.put_new(options, key, value)}
  end

  @doc """
  Sets the result.

  A plugin that sets the result instead of calling `next` answers the call itself, and the adapter never runs. An error
  is an exception: one of `Fil`'s (see [Errors](Fil.Adapter.html#module-errors)) or the plugin's own. `Fil` fills in
  the `:op`, `:path` and `:disk` of its own errors where the plugin left them `nil`. On a read with `offset:` or
  `length:`, content set instead of calling `next` is taken as the whole file, and `Fil` cuts the part from it. Content
  set after `next` returned the part (to wrap the stream, say) stays the part (see [Ranges](plugins.md#ranges)).
  """
  @spec put_result(t(), {:ok, term()} | {:error, Exception.t()}) :: t()
  def put_result(%__MODULE__{} = op, {tag, _value} = result) when tag in [:ok, :error] do
    %{op | result: result}
  end

  @doc """
  Returns a private value.

      iex> op = %Fil.Op{disk: nil, name: :read, path: "a.txt"}
      iex> Fil.Op.get_private(op, :seen, false)
      false

  """
  @spec get_private(t(), term(), term()) :: term()
  def get_private(%__MODULE__{private: private}, key, default \\ nil), do: Map.get(private, key, default)

  @doc """
  Stores a private value, for a later plugin or for the way back.

      iex> op = %Fil.Op{disk: nil, name: :read, path: "a.txt"}
      iex> op |> Fil.Op.put_private(:seen, true) |> Fil.Op.get_private(:seen)
      true

  """
  @spec put_private(t(), term(), term()) :: t()
  def put_private(%__MODULE__{private: private} = op, key, value) do
    %{op | private: Map.put(private, key, value)}
  end

  ## ------------------------------------------------------------------
  ## Content
  ## ------------------------------------------------------------------

  @doc """
  Transforms the content of a `:write`. Other operations are returned unchanged.

  The content is iodata or a stream, and each has its transform:

      Fil.Op.update_content(op, iodata: &:zlib.gzip/1, stream: &MyApp.Gzip.stream/1)

    * `iodata:` gets all of the content as one binary and returns iodata. Without `stream:`, it gets a stream too:
      `Fil` collects the stream into memory first
    * `stream:` gets the stream, an enumerable of binaries, and returns an enumerable of iodata. A transform of each
      chunk on its own is `&Stream.map(&1, fun)`. Without `iodata:`, it gets content in memory too, as a stream of one
      chunk (none if it's empty), and the result is collected again

  The [Plugins guide](plugins.md#streams) describes what a chunk is. A transform drops the `:size` option of the
  write, because the size can change. A plugin that knows the new size declares it again with
  `put_option(op, :size, size)`.
  """
  @spec update_content(t(), transform()) :: t()
  def update_content(%__MODULE__{name: :write, content: content} = op, funs) do
    funs = validate_transform!(funs)

    content =
      reading_content(fn ->
        if Content.iodata?(content), do: transform_iodata(content, funs), else: transform_stream(content, funs)
      end)

    %{op | content: content}
    |> drop_size()
    |> put_private(@content_updated, true)
  end

  def update_content(%__MODULE__{} = op, funs) do
    _ = validate_transform!(funs)
    op
  end

  @doc """
  Transforms the content returned by a successful `:read`. Other operations and errors are returned unchanged.

  Takes the same `iodata:` and `stream:` functions as `update_content/2`. The result of `Fil.stream/3` is a stream, and
  the transforms run when the caller reads it. With only `iodata:`, the stream is collected then too.

  On a read with `offset:` or `length:`, the adapter reads only that part of the file, but a transform gets the whole
  file (it's read again) and `Fil` cuts the part from what the plugins return. So the `scan_result/4` of a plugin
  attached before this one reads the file from its start too, and one attached after it doesn't run on a ranged
  `Fil.stream/3`, because the file is read again past it. See [Ranges](plugins.md#ranges).

  A transform that raises one of `Fil`'s errors, such as `Fil.ChecksumMismatchError` for content that fails a check,
  turns a read that returns a binary into that error. On a stream, the error is raised when the caller reads it, with
  the operation, the path and the disk filled in.
  """
  @spec update_result(t(), transform()) :: t()
  def update_result(%__MODULE__{name: :read, result: {:ok, _content}} = op, funs) do
    funs = validate_transform!(funs)

    case read_whole(op) do
      %__MODULE__{result: {:ok, content}} = op -> transform_result(op, content, funs)
      op -> op
    end
  end

  def update_result(%__MODULE__{} = op, funs) do
    _ = validate_transform!(funs)
    op
  end

  defp transform_result(op, content, funs) do
    if Content.iodata?(content) do
      %{op | result: transform_iodata_result(content, funs)}
    else
      %{op | result: {:ok, transform_result_stream(content, funs)}}
    end
  end

  # A ranged read whose result is still the range the adapter read (see `ranged_read/2`). A transform needs the whole
  # file, so it's read again, and `run_chain/2` slices the result once the plugins are done.
  defp read_whole(%__MODULE__{private: %{@ranged => read}} = op), do: %{whole(op) | result: read.()}
  defp read_whole(op), do: op

  # The result is the whole file from here on, because the plugin transformed it.
  defp whole(%__MODULE__{private: private} = op), do: %{op | private: Map.delete(private, @ranged)}

  # A transform that fails with one of `Fil`'s errors (a decryption that finds the content tampered with, say) turns
  # the read into that error. A stream raises it instead, when it's read.
  defp transform_iodata_result(content, funs) do
    binary =
      content
      |> transform_iodata(funs)
      |> IO.iodata_to_binary()

    {:ok, binary}
  rescue
    error -> transform_error(error, __STACKTRACE__)
  end

  @doc """
  Collects the content of a `:write` into one binary, for plugins that need all of it at once.

  Iodata is flattened into a binary. A stream is collected into memory, so use this only when a plugin can't work
  chunk by chunk.

      iex> op = %Fil.Op{disk: nil, name: :write, path: "a.txt", content: ["a", ["b"]]}
      iex> Fil.Op.materialize(op).content
      "ab"

  """
  @spec materialize(t()) :: t()
  def materialize(%__MODULE__{name: :write, content: content} = op) do
    %{op | content: reading_content(fn -> Content.to_binary(content) end)}
  end

  def materialize(%__MODULE__{} = op), do: op

  @doc """
  Reads the content of a `:write` as it passes, without changing it. Other operations are returned unchanged.

  `fun` gets each chunk with the accumulator and returns the next one, and `done` gets the last accumulator after the
  last chunk. Content in memory is one chunk, read right away. A stream is read when the adapter reads it, chunk by
  chunk, and each chunk is passed on only after `fun` has seen it. Empty content never reaches `fun`, but always
  `done`.

  The content, its chunks and the `:size` option stay as they are, so S3 still sends a stream of known size in one
  request. To refuse the content, raise `Fil.InvalidContentError` from `fun` or `done`: the write returns it, and
  nothing is written, even when `done` raises after the last chunk. Any other exception propagates.

  This one refuses content over 1 MB as it arrives:

      Fil.Op.scan_content(op, 0, fn chunk, size ->
        size = size + byte_size(chunk)
        if size > 1_000_000, do: raise(%Fil.InvalidContentError{reason: :too_large}), else: size
      end)

  See [Inspecting content](plugins.md#inspecting-content).
  """
  @spec scan_content(t(), acc, (binary(), acc -> acc), (acc -> term())) :: t() when acc: term()
  def scan_content(op, acc, fun, done \\ &scanned/1)

  def scan_content(%__MODULE__{name: :write, content: content} = op, acc, fun, done)
      when is_function(fun, 2) and is_function(done, 1) do
    if Content.iodata?(content) do
      reading_content(fn -> scan_iodata(content, acc, fun, done) end)
      op
    else
      %{op | content: scan_stream(content, acc, fun, done)}
    end
  end

  def scan_content(%__MODULE__{} = op, _acc, fun, done) when is_function(fun, 2) and is_function(done, 1), do: op

  @doc """
  Reads the content returned by a successful `:read` as it passes, without changing it. Other operations and errors
  are returned unchanged.

  Takes the same functions as `scan_content/4`. Content in memory is read right away, and one of `Fil`'s errors raised
  from `fun` or `done`, such as `Fil.InvalidContentError`, turns the read into that error. The result of
  `Fil.stream/3` is read when the caller reads it, and the error is raised to the caller then, with the operation, the
  path and the disk filled in. `done` runs only when the caller reads to the end: `Enum.take/2` stops before it. On a
  read with `offset:` or `length:`, the scan reads the part the caller gets, not the whole file, unless another plugin
  transforms the result with `update_result/2`. A scan attached before that plugin reads the file from its start, and
  on `Fil.stream/3` its `done` doesn't run. A scan attached after it doesn't run on a ranged `Fil.stream/3`, and on a
  ranged `Fil.read/3` it reads the part. See [Ranges](plugins.md#ranges).
  """
  @spec scan_result(t(), acc, (binary(), acc -> acc), (acc -> term())) :: t() when acc: term()
  def scan_result(op, acc, fun, done \\ &scanned/1)

  def scan_result(%__MODULE__{name: :read, result: {:ok, content}} = op, acc, fun, done)
      when is_function(fun, 2) and is_function(done, 1) do
    if Content.iodata?(content) do
      %{op | result: scan_iodata_result(content, acc, fun, done)}
    else
      %{op | result: {:ok, scan_stream(content, acc, fun, done)}}
    end
  end

  def scan_result(%__MODULE__{} = op, _acc, fun, done) when is_function(fun, 2) and is_function(done, 1), do: op

  defp scanned(_acc), do: :ok

  defp scan_iodata(content, acc, fun, done) do
    acc =
      case IO.iodata_to_binary(content) do
        "" -> acc
        binary -> fun.(binary, acc)
      end

    done.(acc)
  end

  defp scan_iodata_result(content, acc, fun, done) do
    _ = scan_iodata(content, acc, fun, done)
    {:ok, content}
  rescue
    error -> transform_error(error, __STACKTRACE__)
  end

  # A stream whose size is known keeps it (`Fil.Support.Sized`), because the bytes don't change.
  defp scan_stream(%Sized{stream: stream} = sized, acc, fun, done),
    do: %{sized | stream: scan_stream(stream, acc, fun, done)}

  defp scan_stream(stream, acc, fun, done) do
    stream
    |> Content.chunks()
    |> Stream.transform(
      fn -> acc end,
      fn chunk, acc -> {[chunk], fun.(chunk, acc)} end,
      fn acc ->
        _ = done.(acc)
        {[], acc}
      end,
      fn _acc -> :ok end
    )
  end

  defp transform_iodata(content, funs) do
    binary = IO.iodata_to_binary(content)

    case funs do
      %{iodata: fun} ->
        fun.(binary)

      %{stream: fun} ->
        binary
        |> Content.chunks()
        |> fun.()
        |> Enum.to_list()
    end
  end

  defp transform_stream(stream, funs) do
    chunks = Content.chunks(stream)

    case funs do
      %{stream: fun} ->
        fun.(chunks)

      %{iodata: fun} ->
        chunks
        |> Enum.into(<<>>)
        |> fun.()
    end
  end

  # A read stream stays lazy, so a transform that needs all of the content collects it when the caller reads.
  defp transform_result_stream(stream, funs) do
    case funs do
      %{stream: _fun} -> transform_stream(stream, funs)
      %{iodata: fun} -> Stream.flat_map([stream], &[collect(&1, fun)])
    end
  end

  defp collect(stream, fun) do
    stream
    |> Content.to_binary()
    |> fun.()
    |> IO.iodata_to_binary()
  end

  # Reads a write's content (collecting it, or transforming content in memory), turning `Fil`'s errors into the write's
  # result (see `run_chain/2`).
  defp reading_content(fun) do
    fun.()
  rescue
    error -> content_error(error, __STACKTRACE__)
  end

  # The content as the adapter reads it, with the same treatment of `Fil`'s errors.
  defp read_content(stream) do
    fn acc, fun -> reduce_content(&Enumerable.reduce(stream, &1, fun), acc) end
  end

  defp reduce_content(continuation, acc) do
    case continuation.(acc) do
      {:suspended, acc, continuation} -> {:suspended, acc, &reduce_content(continuation, &1)}
      result -> result
    end
  rescue
    error -> content_error(error, __STACKTRACE__)
  end

  defp content_error(%{op: _, path: _, disk: _} = error, _stacktrace), do: throw({@content_error, error})
  defp content_error(error, stacktrace), do: reraise(error, stacktrace)

  # `Fil`'s errors are the exceptions with an operation, a path and a disk. Anything else is a bug in the transform.
  defp transform_error(%{op: _, path: _, disk: _} = error, _stacktrace), do: {:error, error}
  defp transform_error(error, stacktrace), do: reraise(error, stacktrace)

  defp drop_size(%__MODULE__{options: options} = op), do: %{op | options: Keyword.delete(options, :size)}

  defp validate_transform!(funs) when is_list(funs) do
    case Keyword.split(funs, [:iodata, :stream]) do
      {[_ | _] = valid, []} ->
        Enum.each(valid, fn
          {_key, fun} when is_function(fun, 1) ->
            :ok

          {key, other} ->
            raise ArgumentError, "expected #{inspect(key)} to be a 1-arity function, got: #{inspect(other)}"
        end)

        Map.new(valid)

      {[], []} ->
        raise ArgumentError, "expected at least one of :iodata or :stream"

      {_valid, unknown} ->
        raise ArgumentError,
              "unknown transforms #{inspect(Keyword.keys(unknown))}, expected :iodata or :stream"
    end
  end

  ## ------------------------------------------------------------------
  ## Running
  ## ------------------------------------------------------------------

  @doc false
  # Runs the disk's plugins around the adapter call. The first plugin attached is the outermost layer.
  #
  # Errors get their context from `caller`, the op as the caller made it, not from the op a plugin may have rewritten:
  # `error.path` is the path the caller passed, so `Fil.ref(error.disk, error.path)` is a ref to the same file.
  #
  # Every run is an `[:fil, :op]` span (`Fil.Telemetry`), plugins included. `size` is the size of a write's content, if
  # `Fil.write/4` knows it.
  @spec run(t(), non_neg_integer() | nil) :: {:ok, term()} | {:error, Exception.t()}
  def run(%__MODULE__{} = caller, size \\ nil), do: Telemetry.span(caller, [size: size], &run_plugins/2)

  @doc false
  # For an operation made of others (a copy across disks, whose read, write and delete run their own plugins) or one
  # refused before the plugins. An error reports the call the caller made, not the step that failed.
  @spec span(t(), map(), (-> {:ok, term()} | {:error, Exception.t()})) :: {:ok, term()} | {:error, Exception.t()}
  def span(%__MODULE__{name: name} = op, metadata \\ %{}, fun) do
    Telemetry.span(op, [metadata: metadata], fn _op, _metadata ->
      case fun.() do
        {:error, %{op: _} = error} -> {:error, %{error | op: name}}
        result -> result
      end
    end)
  end

  @doc false
  # A path that leaves the disk root never reaches the plugins, but it's still an operation that failed, as `caller`.
  @spec resolve(Ref.t(), t(), map()) :: {:ok, Ref.t()} | {:error, Exception.t()}
  def resolve(%Ref{} = ref, %__MODULE__{} = caller, metadata \\ %{}) do
    case Ref.normalize(ref) do
      {:ok, ref} -> {:ok, ref}
      {:error, error} -> span(caller, metadata, fn -> {:error, error} end)
    end
  end

  defp run_plugins(%__MODULE__{disk: %Disk{plugins: plugins}} = caller, telemetry) do
    chain =
      plugins
      |> Enum.reverse()
      |> Enum.reduce(&adapter(&1, caller), fn {name, callback, opts}, next ->
        fn op ->
          callback
          |> call_plugin(op, next, opts)
          |> plugin_return!(name, caller)
        end
      end)

    caller
    |> run_chain(chain)
    |> put_stream_context(caller, telemetry)
  end

  # A `Fil` error raised while a write's content is read (by a stream from `Fil.stream/3`, or by a plugin's transform)
  # is the write's result. It's thrown past the plugins and the adapter from where the content is read
  # (`reading_content/1` and `read_content/1`), so an error a plugin raises in its callback propagates, the same as on
  # a read. An error from a source stream keeps the source's context, one without context gets the write's.
  defp run_chain(%__MODULE__{name: :write} = caller, chain) do
    chain.(caller).result
  catch
    :throw, {@content_error, error} -> {:error, put_context(error, caller)}
  end

  defp run_chain(%__MODULE__{name: :read} = caller, chain) do
    caller
    |> chain.()
    |> slice_result(ByteRange.from_options(caller.options))
  end

  defp run_chain(caller, chain), do: chain.(caller).result

  # A ranged read returns the range of the content as the caller gets it. The adapter read only the range, unless a
  # plugin transformed the content or answered without calling `next`, which is the whole file and gets sliced here. A
  # result the adapter's range came back in keeps its private key, whatever a plugin set after `next`.
  defp slice_result(%__MODULE__{result: result}, nil), do: result
  defp slice_result(%__MODULE__{private: %{@ranged => _read}, result: result}, _range), do: result

  defp slice_result(%__MODULE__{result: {:ok, content}}, range) do
    sliced = if Content.iodata?(content), do: ByteRange.slice(content, range), else: slice_stream(content, range)
    {:ok, sliced}
  end

  defp slice_result(%__MODULE__{result: result}, _range), do: result

  defp slice_stream(content, range) do
    content
    |> Content.chunks()
    |> ByteRange.slice(range)
  end

  # Errors a plugin's transform raises while the caller reads a stream get the caller's context too, the same as the
  # adapter's (see `to_result/3`), and reading the stream emits the stream events. Iodata a plugin answered with becomes
  # a stream first, so every stream emits them, whoever answered.
  defp put_stream_context({:ok, content}, %__MODULE__{name: :read, streaming: true} = caller, telemetry) do
    content = if Content.iodata?(content), do: Content.chunks(content), else: content
    {:ok, Content.put_context(content, context(caller), telemetry)}
  end

  defp put_stream_context(result, _caller, _telemetry), do: result

  defp context(%__MODULE__{name: name, path: path, disk: disk}), do: [op: name, path: path, disk: disk]

  defp call_plugin({module, function}, op, next, opts), do: apply(module, function, [op, next, opts])
  defp call_plugin(fun, op, next, opts), do: fun.(op, next, opts)

  # A plugin's result goes up the chain with its context filled in, so the plugins above see what the caller will see.
  defp plugin_return!(%__MODULE__{result: {:ok, _value}} = returned, _name, _caller), do: returned

  defp plugin_return!(%__MODULE__{result: {:error, %{__exception__: true} = error}} = returned, _name, caller) do
    %{returned | result: {:error, put_context(error, caller)}}
  end

  defp plugin_return!(%__MODULE__{result: {:error, reason}}, name, _caller) do
    raise ArgumentError,
          "the plugin #{inspect(name)} returned {:error, #{inspect(reason)}}, but an error must be an exception, " <>
            "such as %Fil.NotFoundError{}"
  end

  defp plugin_return!(%__MODULE__{result: other}, name, _caller) do
    raise ArgumentError, "the plugin #{inspect(name)} returned an op without a result, got: #{inspect(other)}"
  end

  defp plugin_return!(other, name, _caller) do
    raise ArgumentError, "the plugin #{inspect(name)} must return a %Fil.Op{}, got: #{inspect(other)}"
  end

  # The end of the chain. The paths are normalized again, so a plugin that rewrites one can't escape the disk root.
  defp adapter(%__MODULE__{} = op, caller) do
    with {:ok, path} <- Fil.Support.Path.normalize(op.path),
         {:ok, dest} <- normalize_dest(op.dest),
         :ok <- check_not_root(op.name, path, dest) do
      op = found_size(%{op | path: path, dest: dest}, caller)

      result =
        op
        |> call_adapter()
        |> to_result(op, caller)

      ranged_read(%{op | result: result}, caller)
    else
      {:error, :ebadpath} ->
        %{op | result: {:error, put_context(%Fil.InvalidPathError{reason: :ebadpath}, caller)}}

      {:error, :eisdir} ->
        %{op | result: {:error, put_context(%Fil.InvalidPathError{reason: :eisdir, path: "."}, caller)}}
    end
  end

  # The root is a directory on every disk. On an object store its name is the bucket's or the prefix's own, so a delete
  # of it would be a DeleteBucket, a copy onto it a CreateBucket, and a read or a signed URL the bucket's listing.
  defp check_not_root(name, _path, _dest) when name in @directory_ops, do: :ok
  defp check_not_root(_name, path, dest), do: if("." in [path, dest], do: {:error, :eisdir}, else: :ok)

  # `Fil.write/4` found the size of the caller's stream (a `Fil.Support.Sized`) and checks the stream against it
  # itself. A plugin that replaced the stream and left that size as it was doesn't know the size of its own stream, so
  # the adapter gets none, instead of a check against a size nobody declared. A scan (`scan_content/4`) keeps the
  # bytes, and the stream stays a `Fil.Support.Sized`. After `update_content/2`, which drops the size itself, a `:size`
  # is a declared one, also when it equals the found size.
  defp found_size(%__MODULE__{name: :write, private: %{@content_updated => true}} = op, _caller), do: op

  defp found_size(%__MODULE__{name: :write, content: content} = op, %__MODULE__{content: %Sized{size: size}})
       when is_integer(size) and not is_struct(content, Sized) do
    if op.options[:size] == size, do: drop_size(op), else: op
  end

  defp found_size(op, _caller), do: op

  # A read with a range keeps how to read the whole file, for a plugin on the way back that transforms the content
  # (`read_whole/1`): a slice of stored bytes can't be decompressed or decrypted. A stream is read only when it's
  # enumerated, so the range costs nothing more then, but content in memory is read a second time.
  defp ranged_read(%__MODULE__{name: :read, result: {:ok, _content}, options: options} = op, caller) do
    if ByteRange.from_options(options) do
      whole = %{op | options: ByteRange.drop(options)}

      put_private(op, @ranged, fn ->
        whole
        |> call_adapter()
        |> to_result(whole, caller)
      end)
    else
      op
    end
  end

  defp ranged_read(op, _caller), do: op

  defp normalize_dest(nil), do: {:ok, nil}
  defp normalize_dest(dest), do: Fil.Support.Path.normalize(dest)

  defp call_adapter(%__MODULE__{disk: %Disk{adapter: {module, state}}} = op), do: call_adapter(op, module, state)

  # A stream reaches the adapter as non-empty binaries, checked against its `:size`, if it has one, or as `""` when its
  # `:size` is 0.
  defp call_adapter(%__MODULE__{name: :write, content: content} = op, module, state) do
    module.write(state, op.path, adapter_content(content, op.options[:size]), op.options)
  end

  # `stream/3` is optional. Without it, the adapter reads the whole file and the stream is that one chunk.
  defp call_adapter(%__MODULE__{name: :read, streaming: true} = op, module, state) do
    if Code.ensure_loaded?(module) and function_exported?(module, :stream, 3) do
      module.stream(state, op.path, op.options)
    else
      with {:ok, content} <- module.read(state, op.path, op.options),
           do: {:ok, [content], %Stat{size: byte_size(content)}}
    end
  end

  # A copy or a move onto its own path leaves the file where it is (see `Fil.cp/2`), so adapters only ever get two
  # different paths. A read-only disk refuses it like any other copy or move.
  defp call_adapter(%__MODULE__{name: name, path: path, dest: path} = op, module, state) when name in [:cp, :rename] do
    if Disk.read_only?(op.disk) do
      {:error, %Fil.AccessDeniedError{reason: :read_only}}
    else
      state
      |> module.stat(path, [])
      |> onto_itself(op.options[:if_exists])
    end
  end

  defp call_adapter(%__MODULE__{name: name} = op, module, state) when name in [:cp, :rename] do
    apply(module, name, [state, op.path, op.dest, op.options])
  end

  # URLs and uploads are optional callbacks. An adapter without one leaves it to a plugin.
  defp call_adapter(%__MODULE__{name: name} = op, module, state) when name in [:url, :signed_url, :signed_upload] do
    if Code.ensure_loaded?(module) and function_exported?(module, name, 3) do
      apply(module, name, [state, op.path, op.options])
    else
      {:error, %Fil.UnsupportedError{reason: :no_callback}}
    end
  end

  # read, stat, ls, rm and rm_rf all take (state, path, opts).
  defp call_adapter(%__MODULE__{name: name} = op, module, state), do: apply(module, name, [state, op.path, op.options])

  defp onto_itself({:ok, %Stat{type: :regular}}, :error), do: {:error, %Fil.AlreadyExistsError{reason: :eexist}}
  defp onto_itself({:ok, %Stat{type: :regular}}, _if_exists), do: :ok
  defp onto_itself({:ok, %Stat{}}, _if_exists), do: {:error, %Fil.NotFoundError{reason: :eisdir}}
  defp onto_itself(error, _if_exists), do: error

  defp adapter_content(content, size) do
    cond do
      Content.iodata?(content) ->
        content

      # `Content.sized/2` holds back the last chunk until the scans have ended, and an empty stream has none. A request
      # with `content-length: 0` is complete once its headers are sent, so the storage would store it before a scan
      # refuses it. The stream is read to its end here instead.
      size == 0 ->
        content
        |> Content.sized(0)
        |> read_content()
        |> Stream.run()

        ""

      true ->
        content
        |> Content.sized(size)
        |> read_content()
    end
  end

  # Adapters return a bare `:ok` for mutations. The result is the ref the operation acted on.
  defp to_result(:ok, %__MODULE__{name: name, dest: dest} = op, _caller) when name in [:cp, :rename] do
    {:ok, %Ref{disk: op.disk, path: dest}}
  end

  defp to_result(:ok, op, _caller), do: {:ok, %Ref{disk: op.disk, path: op.path}}

  # Names that other tools stored, such as one with a newline, can be paths `Fil` refuses. A ref to one would fail on
  # every use, so the listing leaves it out. A name that normalizes to another path (`dir//x`, `/lead`) is left out too,
  # because a ref to it would act on the other key.
  defp to_result({:ok, listed}, %__MODULE__{name: :ls, disk: disk}, _caller) when is_list(listed) do
    refs = for {path, stat} <- listed, normalized_path?(path), do: %Ref{disk: disk, path: path, stat: stat}
    {:ok, refs}
  end

  # Errors raised while the caller reads the stream get the same context as returned ones. The size and the content
  # type the adapter found stay with its stream (`Fil.Support.Sized`).
  defp to_result(
         {:ok, stream, %Stat{size: nil, content_type: nil}},
         %__MODULE__{name: :read, streaming: true} = op,
         caller
       ) do
    to_result({:ok, stream}, op, caller)
  end

  defp to_result({:ok, stream, %Stat{} = stat}, %__MODULE__{name: :read, streaming: true} = op, caller) do
    to_result({:ok, %Sized{stream: stream, size: stat.size, content_type: stat.content_type}}, op, caller)
  end

  defp to_result({:ok, stream}, %__MODULE__{name: :read, streaming: true}, caller) do
    {:ok, Content.put_context(stream, context(caller))}
  end

  defp to_result({:ok, value}, _op, _caller), do: {:ok, value}

  # An adapter that failed on the destination of a copy says so with `path: dest`, in its own (possibly rewritten)
  # terms, so that's translated back to the caller's destination.
  defp to_result({:error, %{__exception__: true} = error}, %__MODULE__{dest: dest}, caller) when dest != nil do
    error = if Map.get(error, :path) == dest, do: %{error | path: caller.dest}, else: error
    {:error, put_context(error, caller)}
  end

  defp to_result({:error, %{__exception__: true} = error}, _op, caller), do: {:error, put_context(error, caller)}

  defp to_result(other, op, _caller) do
    raise ArgumentError,
          "#{inspect(Disk.adapter(op.disk))}.#{op.name} must return :ok, {:ok, value} or {:error, exception}, " <>
            "got: #{inspect(other)}"
  end

  defp normalized_path?(path), do: Fil.Support.Path.normalize(path) == {:ok, path}

  defp put_context(error, %__MODULE__{disk: disk, name: name, path: path}) do
    Fil.Support.Error.put_context(error, op: name, path: path, disk: disk)
  end
end
