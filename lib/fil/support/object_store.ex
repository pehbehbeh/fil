defmodule Fil.Support.ObjectStore do
  @moduledoc false

  # What the cloud adapters (`Fil.Adapter.S3`, `Fil.Adapter.AzureBlob`) have in common, because their storages work the
  # same way: files are objects with names in one flat namespace, directories are name prefixes, and requests are HTTP
  # through Req. Signing, error codes, uploads in parts and checksums differ, and stay in the adapters.
  #
  # The name functions take the adapter state, whose `:prefix` is the root as a name prefix: `""` for the bucket or
  # container root, otherwise the root with a trailing slash. Paths are relative to the disk root, names to the bucket.

  alias Fil.Stat
  alias Fil.Support.Content
  alias Fil.Support.Timestamps
  alias Fil.Support.XML

  ## ------------------------------------------------------------------
  ## Options
  ## ------------------------------------------------------------------

  @doc """
  The `:root` option as a name prefix.

      iex> Fil.Support.ObjectStore.parse_root("/uploads/2026/")
      {:ok, "uploads/2026/"}
      iex> Fil.Support.ObjectStore.parse_root(".")
      {:ok, ""}

  """
  @spec parse_root(String.t()) :: {:ok, String.t()} | {:error, {:invalid_option, {:root, String.t()}}}
  def parse_root(root) do
    case Fil.Support.Path.normalize(root) do
      {:ok, "."} -> {:ok, ""}
      {:ok, path} -> {:ok, path <> "/"}
      {:error, :ebadpath} -> {:error, {:invalid_option, {:root, root}}}
    end
  end

  @doc "An endpoint option, an http(s) URL with a host, without its trailing slash. `nil` stays `nil`."
  @spec parse_endpoint(atom(), String.t() | nil) :: {:ok, String.t() | nil} | {:error, {:invalid_option, term()}}
  def parse_endpoint(_name, nil), do: {:ok, nil}

  def parse_endpoint(name, endpoint) do
    case URI.parse(endpoint) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        {:ok, String.trim_trailing(endpoint, "/")}

      _other ->
        {:error, {:invalid_option, {name, endpoint}}}
    end
  end

  ## ------------------------------------------------------------------
  ## Names and prefixes
  ## ------------------------------------------------------------------

  @doc "The name of `path`."
  @spec key(%{prefix: String.t()}, String.t()) :: String.t()
  def key(%{prefix: prefix}, "."), do: prefix
  def key(%{prefix: prefix}, path), do: prefix <> path

  @doc "The prefix that lists the directory `path`: its name and a slash."
  @spec list_prefix(%{prefix: String.t()}, String.t()) :: String.t()
  def list_prefix(%{prefix: prefix}, "."), do: prefix
  def list_prefix(%{prefix: prefix}, path), do: prefix <> path <> "/"

  @doc "The path of a name."
  @spec relative(%{prefix: String.t()}, String.t()) :: String.t()
  def relative(%{prefix: prefix}, name), do: String.replace_prefix(name, prefix, "")

  ## ------------------------------------------------------------------
  ## Listings
  ## ------------------------------------------------------------------

  @typedoc """
  A function that lists one page of names under a prefix: `fetch.(prefix, delimiter, token, max)`, with the token of the
  page (`nil` for the first) and at most `max` results (`nil` for the storage's default). It returns the objects as
  `{name, stat}`, the prefixes the delimiter grouped as names, and the token of the next page (`nil` after the last).
  The adapter lists directory markers (names ending in `/`) and the directories of a hierarchical namespace as
  `%Fil.Stat{type: :directory}`.
  """
  @type fetch ::
          (String.t(), String.t() | nil, String.t() | nil, pos_integer() | nil ->
             {:ok, [{String.t(), Stat.t()}], [String.t()], String.t() | nil} | {:error, term()})

  @doc "`c:Fil.Adapter.ls/3`, with the pages from `fetch`."
  @spec ls(%{prefix: String.t()}, fetch(), String.t(), keyword()) :: {:ok, [{String.t(), Stat.t()}]} | {:error, term()}
  def ls(state, fetch, path, opts) do
    delimiter = if !Keyword.get(opts, :recursive, false), do: "/"
    prefix = list_prefix(state, path)

    with {:ok, objects, prefixes} <- list_all(fetch, prefix, delimiter) do
      objects = for {name, stat} <- objects, !marker?(name, prefix), do: {listed_path(state, name), stat}
      prefixes = for name <- prefixes, do: {listed_path(state, name), %Stat{type: :directory}}

      listed =
        (objects ++ prefixes)
        |> subtree(path, delimiter)
        |> Enum.sort_by(&elem(&1, 0))

      {:ok, listed}
    end
  end

  @doc """
  The stat of the directory `path`, if anything has it as a prefix besides its own marker. One page of two names is
  enough, since the first may be the marker.
  """
  @spec directory_stat(%{prefix: String.t()}, fetch(), String.t()) :: {:ok, Stat.t()} | {:error, term()}
  def directory_stat(state, fetch, path) do
    prefix = list_prefix(state, path)

    with {:ok, objects, prefixes, _token} <- fetch.(prefix, "/", nil, 2) do
      names = for {name, _stat} <- objects, !marker?(name, prefix), do: name

      if names == [] and prefixes == [],
        do: {:error, %Fil.NotFoundError{reason: {:http_status, 404}}},
        else: directory()
    end
  end

  @doc """
  `c:Fil.Adapter.rm_rf/3`: removes the file `path` (if `stat`, the adapter's stat with `type: :regular`, finds one) and
  every object under `path/` with `rm`, one at a time, directory markers included, and each page before it lists the
  next. The directories of a hierarchical namespace stay, since removing one with files in it fails.
  """
  @spec rm_rf(
          %{prefix: String.t()},
          fetch(),
          (String.t() -> {:ok, Stat.t()} | {:error, term()}),
          String.t(),
          (String.t() -> :ok | {:error, term()})
        ) :: {:ok, non_neg_integer()} | {:error, term()}
  def rm_rf(state, fetch, stat, path, rm) do
    with {:ok, count} <- rm_file(stat, path, rm) do
      rm_pages(state, fetch, path, rm, nil, count)
    end
  end

  # `rm` is idempotent and can't say whether it removed anything, so the count needs the stat. A directory of a
  # hierarchical namespace has a stat too, and stays.
  defp rm_file(_stat, ".", _rm), do: {:ok, 0}

  defp rm_file(stat, path, rm) do
    case stat.(path) do
      {:ok, %Stat{type: :regular}} -> delete_each([path], rm)
      {:ok, %Stat{}} -> {:ok, 0}
      {:error, %Fil.NotFoundError{}} -> {:ok, 0}
      {:error, error} -> {:error, error}
    end
  end

  defp rm_pages(state, fetch, path, rm, token, count) do
    prefix = list_prefix(state, path)

    # The marker of the disk root itself stays, as the root does.
    with {:ok, objects, _prefixes, next} <- fetch.(prefix, nil, token, nil),
         {:ok, removed} <- delete_page(state, objects, path, prefix, rm) do
      if next in [nil, ""],
        do: {:ok, count + removed},
        else: rm_pages(state, fetch, path, rm, next, count + removed)
    end
  end

  defp delete_page(state, objects, path, prefix, rm) do
    objects
    |> Enum.reject(fn {name, stat} -> folder?(name, stat) or (path == "." and marker?(name, prefix)) end)
    |> Enum.map(&relative(state, elem(&1, 0)))
    |> delete_each(rm)
  end

  defp directory, do: {:ok, %Stat{type: :directory}}

  # A directory of a hierarchical namespace: listed as a directory, with a name that doesn't end in `/`.
  defp folder?(name, stat), do: stat.type == :directory and not String.ends_with?(name, "/")

  # Collects the pages in reverse and joins them once at the end. Appending each page would copy everything collected so
  # far, and the listing would take time with the square of its size.
  defp list_all(fetch, prefix, delimiter, token \\ nil, objects \\ [], prefixes \\ []) do
    with {:ok, page_objects, page_prefixes, next} <- fetch.(prefix, delimiter, token, nil) do
      objects = [page_objects | objects]
      prefixes = [page_prefixes | prefixes]

      if next in [nil, ""],
        do: {:ok, join_pages(objects), join_pages(prefixes)},
        else: list_all(fetch, prefix, delimiter, next, objects, prefixes)
    end
  end

  defp join_pages(reversed_pages) do
    reversed_pages
    |> Enum.reverse()
    |> Enum.concat()
  end

  # A directory marker is an empty object named like the listed directory, with or without the slash. Without a slash at
  # the end of `prefix`, an object named like it is a file.
  defp marker?(name, prefix) do
    String.ends_with?(prefix, "/") and name in [prefix, String.trim_trailing(prefix, "/")]
  end

  # Only the one `/` of a prefix goes, so the prefix `dir//` stays `dir/`, which `Fil.Op` leaves out, instead of
  # becoming the directory `dir` itself.
  defp listed_path(state, name) do
    state
    |> relative(name)
    |> String.replace_suffix("/", "")
  end

  # The entries of a listing with the directories it implies. With the delimiter `"/"`, the storage lists the
  # directories itself, and an entry listed both as an object and as a prefix with the same type (a directory of a
  # hierarchical namespace) is kept once. A file `x` next to the prefix `x/` stays twice, once per type. Without a
  # delimiter, the storage lists only objects, so a subtree's directories are the parents of the paths. Entries listed
  # as directories are directory markers.
  defp subtree(listed, _prefix, "/"), do: Enum.uniq_by(listed, fn {path, stat} -> {path, stat.type} end)

  defp subtree(listed, prefix, nil) do
    {markers, files} = Enum.split_with(listed, fn {_path, stat} -> stat.type == :directory end)
    marker_paths = Enum.map(markers, &elem(&1, 0))
    file_paths = Enum.map(files, &elem(&1, 0))

    directories =
      (file_paths ++ marker_paths)
      |> Fil.Support.Path.parents(prefix)
      |> Kernel.++(marker_paths)
      |> Enum.uniq()
      |> Enum.map(&{&1, %Stat{type: :directory}})

    files ++ directories
  end

  defp delete_each(paths, rm) do
    Enum.reduce_while(paths, {:ok, 0}, fn path, {:ok, count} ->
      case rm.(path) do
        :ok -> {:cont, {:ok, count + 1}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  ## ------------------------------------------------------------------
  ## Writes
  ## ------------------------------------------------------------------

  @doc """
  How `c:Fil.Adapter.write/4` sends `content`: content in memory up to `max_put` bytes is one request (`:put`), and so
  is a stream of known size up to `max_put` without a checksum, sent as it's read (`:put_stream`). Anything else is
  uploaded in parts, with content in memory as one binary. A size over `max_object` (`nil` for no limit) is refused
  before the stream is read.
  """
  @spec route(iodata() | Enumerable.t(), keyword(), pos_integer(), pos_integer() | nil) ::
          :put | :put_stream | {:parts, Enumerable.t(), non_neg_integer() | nil} | :too_large
  def route(content, opts, max_put, max_object) do
    if Content.iodata?(content) do
      content
      |> IO.iodata_length()
      |> route_iodata(content, max_put, max_object)
    else
      route_stream(content, opts[:size], opts[:checksum], max_put, max_object)
    end
  end

  defp route_iodata(size, _content, _max_put, max_object) when is_integer(max_object) and size > max_object,
    do: :too_large

  defp route_iodata(size, content, max_put, _max_object) when size > max_put,
    do: {:parts, [IO.iodata_to_binary(content)], size}

  defp route_iodata(_size, _content, _max_put, _max_object), do: :put

  defp route_stream(_stream, size, _checksum, _max_put, max_object)
       when is_integer(size) and is_integer(max_object) and size > max_object, do: :too_large

  defp route_stream(_stream, size, nil, max_put, _max_object) when is_integer(size) and size <= max_put, do: :put_stream
  defp route_stream(stream, size, _checksum, _max_put, _max_object), do: {:parts, stream, size}

  @doc "The header `name` for `content_type:`."
  @spec content_type_header(String.t(), keyword()) :: [{String.t(), String.t()}]
  def content_type_header(name, opts) do
    case Keyword.get(opts, :content_type) do
      nil -> []
      content_type -> [{name, content_type}]
    end
  end

  ## ------------------------------------------------------------------
  ## Requests and responses
  ## ------------------------------------------------------------------

  @doc "The header `name` for a `Fil.Support.ByteRange` range."
  @spec range_header(String.t(), {non_neg_integer(), non_neg_integer() | nil}) :: {String.t(), String.t()}
  def range_header(name, {offset, nil}), do: {name, "bytes=#{offset}-"}
  def range_header(name, {offset, length}), do: {name, "bytes=#{offset}-#{offset + length - 1}"}

  @doc "The stat of a file from the headers of a HEAD or a GET, with the `checksum` the adapter found in them."
  @spec file_stat(%{optional(String.t()) => [String.t()]}, {atom(), String.t()} | nil) :: Stat.t()
  def file_stat(headers, checksum) do
    %Stat{
      size:
        headers
        |> header("content-length")
        |> integer(),
      type: :regular,
      mtime:
        headers
        |> header("last-modified")
        |> Timestamps.parse_http_date(),
      etag:
        headers
        |> header("etag")
        |> unquote_etag(),
      content_type: header(headers, "content-type"),
      checksum: checksum
    }
  end

  @doc """
  Sends a request with Req. Every status, 5xx included, comes back as a response, which the adapter maps. Only a failed
  connection or a pool with no free connection (`reason: :pool_timeout`) is an error here.
  """
  @spec request(keyword()) :: {:ok, Req.Response.t()} | {:error, Fil.UnavailableError.t()}
  def request(options) do
    case Req.request(options) do
      {:ok, response} -> {:ok, response}
      {:error, %Req.TransportError{reason: reason}} -> {:error, %Fil.UnavailableError{reason: reason}}
      {:error, exception} -> {:error, %Fil.UnavailableError{reason: exception}}
    end
  rescue
    # `Finch.HTTP1.Pool` raises a plain `RuntimeError` when `:pool_timeout` passes, so the message is all that tells it
    # apart from the exceptions that should still raise, such as bad `:req_options`. If Finch rewords it, the pool
    # timeout raises again, and the adapters' pool timeout tests fail.
    error in RuntimeError ->
      if String.starts_with?(error.message, "Finch was unable to provide a connection") do
        {:error, %Fil.UnavailableError{reason: :pool_timeout}}
      else
        reraise(error, __STACKTRACE__)
      end
  end

  @doc """
  Runs `fun` again after `delay` milliseconds if it fails with a `Fil.UnavailableError` (throttling included), once. For
  the parts of an upload, which nobody sees before the upload completes.
  """
  @spec retry_unavailable((-> result), non_neg_integer()) :: result when result: term()
  def retry_unavailable(fun, delay) do
    case fun.() do
      {:error, %Fil.UnavailableError{}} ->
        Process.sleep(delay)
        fun.()

      result ->
        result
    end
  end

  @doc """
  The step of an upload in parts for each full part (see `Fil.Support.Parts.reduce/4`): runs `upload` unless the part
  would be the last of `max` parts, which only the content's last part may be. A failure halts the stream instead of
  raising, because a raised `Fil` error would count as the source's.
  """
  @spec next_part(non_neg_integer(), pos_integer(), (-> {:ok, acc} | {:error, term()})) ::
          {:cont, acc} | {:halt, {:error, term()}}
        when acc: term()
  def next_part(count, max, upload) do
    result =
      if count + 1 >= max,
        do: {:error, %Fil.InvalidContentError{reason: :too_many_parts}},
        else: upload.()

    case result do
      {:ok, acc} -> {:cont, acc}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  @doc "Adds `if-none-match: *`, which both storages take as \"create only\", for `if_exists: :error`."
  @spec put_if_exists([{String.t(), String.t()}], keyword()) :: [{String.t(), String.t()}]
  def put_if_exists(headers, opts) do
    case Keyword.get(opts, :if_exists, :overwrite) do
      :overwrite -> headers
      :error -> [{"if-none-match", "*"} | headers]
    end
  end

  @doc "A missing file is fine for an idempotent delete, a missing bucket or container isn't."
  @spec missing_is_ok(Exception.t()) :: :ok | {:error, Exception.t()}
  def missing_is_ok(%Fil.NotFoundError{}), do: :ok
  def missing_is_ok(error), do: {:error, error}

  @doc "`If-None-Match` is about the destination of a copy, so a copy that found it already there fails with its path."
  @spec existing_dest(term(), String.t()) :: term()
  def existing_dest({:error, %Fil.AlreadyExistsError{} = error}, dest), do: {:error, %{error | path: dest}}
  def existing_dest(result, _dest), do: result

  @doc "Parses an XML response body, or fails with a `Fil.UnavailableError`."
  @spec parse_xml(term()) :: {:ok, XML.element()} | {:error, Fil.UnavailableError.t()}
  def parse_xml(body) do
    case XML.parse(body) do
      {:ok, element} -> {:ok, element}
      {:error, :invalid_xml} -> {:error, %Fil.UnavailableError{reason: :invalid_xml}}
    end
  end

  @doc "The `<Code>` of an XML error body, or `nil`."
  @spec error_code(term()) :: String.t() | nil
  def error_code(body) do
    case XML.parse(body) do
      {:ok, element} -> XML.text(element, "Code")
      {:error, :invalid_xml} -> nil
    end
  end

  @doc "The first value of a header. Req returns headers as a map of lowercase names to lists of values."
  @spec header(%{optional(String.t()) => [String.t()]}, String.t()) :: String.t() | nil
  def header(headers, name) do
    headers
    |> Map.get(name, [])
    |> List.first()
  end

  @doc "The `content-length` of a response, or `nil`."
  @spec content_length(Req.Response.t()) :: non_neg_integer() | nil
  def content_length(%{headers: headers}) do
    headers
    |> header("content-length")
    |> integer()
  end

  @doc """
  The integer a header or an XML element holds, or `nil`.

      iex> Fil.Support.ObjectStore.integer("42")
      42
      iex> Fil.Support.ObjectStore.integer(nil)
      nil

  """
  @spec integer(String.t() | nil) :: integer() | nil
  def integer(nil), do: nil

  def integer(value) do
    case Integer.parse(value) do
      {integer, _rest} -> integer
      :error -> nil
    end
  end

  @doc ~S'An ETag without its quotes: `"\"abc\""` becomes `"abc"`.'
  @spec unquote_etag(String.t() | nil) :: String.t() | nil
  def unquote_etag(nil), do: nil
  def unquote_etag(etag), do: String.trim(etag, "\"")
end
