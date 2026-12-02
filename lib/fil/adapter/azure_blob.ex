defmodule Fil.Adapter.AzureBlob do
  @schema NimbleOptions.new!(
            account: [
              type: :string,
              required: true,
              doc: "The storage account name."
            ],
            container: [
              type: :string,
              required: true,
              doc: "The container all paths are stored in."
            ],
            root: [
              type: :string,
              default: ".",
              doc: """
              The blob name prefix every path is resolved against, e.g. `"uploads"`. Paths on the disk stay relative to
              it, and listings strip it again. Defaults to the container root.
              """
            ],
            account_key: [
              type: :string,
              doc: """
              The account key, base64 encoded as the Azure portal shows it. It signs every request (Shared Key) and the
              URLs of `Fil.signed_url/3` and `Fil.signed_upload/3`. `Fil` doesn't look up credentials itself, so where
              they come from is up to the application. Leave out `:account_key` and `:sas_token` to read a public
              container without signing.
              """
            ],
            sas_token: [
              type: :string,
              doc: """
              A SAS token, such as one for the container, sent with every request instead of a signature. It can't
              sign URLs, so `Fil.signed_url/3` and `Fil.signed_upload/3` return a `Fil.UnsupportedError`. Can't be
              combined with `:account_key`.
              """
            ],
            endpoint: [
              type: :string,
              doc: """
              The blob service URL, `"https://<account>.blob.core.windows.net"` by default. Set it for
              [Azurite](https://github.com/Azure/Azurite) (`"http://127.0.0.1:10000/devstoreaccount1"`), a sovereign
              cloud or a custom domain. The container goes into the path after it.
              """
            ],
            public_endpoint: [
              type: :string,
              doc: """
              The blob service URL clients reach the storage at, when it isn't `:endpoint`, e.g. for an Azurite
              container the application reaches by another host name. `Fil.url/2`, `Fil.signed_url/3` and
              `Fil.signed_upload/3` build their URLs with it, and the requests the disk makes itself still go to
              `:endpoint`.
              """
            ],
            block_size: [
              type: {:in, 1_048_576..4_194_304_000},
              default: 8_388_608,
              doc: """
              The size in bytes of the blocks an upload in blocks uses (a stream without a size or with `checksum:`,
              and content over 5000 MiB), 8 MiB by default. An upload keeps one block in memory at a time. Azure allows
              50,000 blocks, so a stream without a size can be at most 390 GiB at the default. Pass `size:` or raise
              `:block_size` for larger ones: with `size:`, the blocks grow to fit. See
              [Uploads in blocks](#module-uploads-in-blocks).
              """
            ],
            stream_idle_timeout: [
              type: {:or, [:pos_integer, {:in, [:infinity]}]},
              default: 60_000,
              doc: """
              How long in milliseconds a download from `Fil.stream/3` waits for the reader to ask for the next chunk,
              or `:infinity`. A reader that waits longer, such as a slow client behind `Fil.Plug`, ends the download,
              which frees its connection, and its next read raises `Fil.UnavailableError` with `reason: :idle_timeout`.
              The deadline is between two chunks, so a download that keeps being read is never cut off.
              """
            ],
            req_options: [
              type: :keyword_list,
              default: [],
              doc: """
              Options for every [Req](https://req.hexdocs.pm) request the disk makes, such as `:receive_timeout`,
              `:connect_options` or a shared `:finch` pool. The adapter always sets `:method`, `:url`, `:headers` and
              `:body`, plus `retry: false` (retrying is up to the caller) and `raw: true` (no decompression and no body
              decoding, so a file reads back exactly as it was written). A stream sent with its size needs HTTP/1, as
              on `Fil.Adapter.S3`.
              """
            ]
          )

  @moduledoc """
  Azure Blob Storage, and [Azurite](https://github.com/Azure/Azurite), its emulator.

      disk =
        Fil.disk(
          adapter: Fil.Adapter.AzureBlob,
          account: "invoices",
          container: "documents",
          account_key: System.fetch_env!("AZURE_STORAGE_KEY")
        )

  Requests are sent with [Req](https://req.hexdocs.pm), configured with `:req_options`, and signed with the account key
  (Shared Key). Listings are parsed with OTP's `:xmerl_sax_parser`. Microsoft Entra ID (OAuth) isn't supported: it needs
  a token from a sign-in request, and a disk is a plain value without a process that could renew one. A SAS token
  (`:sas_token`) or a public container works without the key.

  Blob Storage stores block blobs, the kind every Azure tool writes by default. Append and page blobs are listed, read
  and removed like any other file, and a write replaces them with a block blob.

  ## Options

  #{NimbleOptions.docs(@schema)}

  ## Operations

  For each `Fil` function, this section says which Blob Storage requests it sends and where it departs from the
  [contract](Fil.Adapter.html#module-contract) that every adapter follows. Anything it doesn't mention follows the
  contract. Directories exist only as name prefixes, so there are no empty directories (see
  [Hierarchical namespace](#module-hierarchical-namespace) for accounts with real ones).

  ### `Fil.read/3`

    * Uses Get Blob.
    * Reading a directory returns a `Fil.NotFoundError`.
    * `offset:` and `length:` send an `x-ms-range` header. Azure answers a range that starts at the end of the blob with
      a `416`, which is read as empty content.
    * `verify_checksum: true` compares the content with the checksum stored with the blob (see
      [Checksums](#module-checksums)). Blobs stored with another algorithm, or with none, are read without a check.

  ### `Fil.stream/3`

    * Uses Get Blob Properties first, then Get Blob each time the stream is read.
    * The download runs in a process of its own and goes only as fast as the stream is read.
    * A reader that doesn't ask for the next chunk within `:stream_idle_timeout` ends the download, and its next read
      raises `Fil.UnavailableError` with `reason: :idle_timeout`.
    * `offset:` and `length:` are clamped to the size from Get Blob Properties. An empty range downloads nothing.
    * `verify_checksum: true` computes the checksum while streaming.
    * The content type a copy across disks keeps is the one from Get Blob Properties, so a blob written without
      `content_type:` is copied as `application/octet-stream`.

  ### `Fil.write/4`

    * Uses Put Blob for content in memory and for a stream of known size (`size:`, a `File.Stream`, a stream from
      `Fil.stream/3`), which is sent as it's read.
    * Uploads in blocks instead for a stream without a size (or with `size: :unknown`), a stream with `checksum:`, and
      anything over 5000 MiB (see [Uploads in blocks](#module-uploads-in-blocks)).
    * With `if_exists: :error`, sends `If-None-Match: *`.
    * `checksum:` stores the checksum of the content as blob metadata (see [Checksums](#module-checksums)).

  ### `Fil.rm/3`

    * Uses Delete Blob. A `404` for a missing blob is `:ok`, one for a missing container an error.
    * Removing a directory succeeds and removes nothing.

  ### `Fil.stat/3`

    * Uses Get Blob Properties. If there's no blob, it checks for blobs with the path as their prefix (List Blobs with
      `maxresults=2`), so `Fil.dir?/1` works.
    * `type: :regular` sends only Get Blob Properties, and `type: :directory` (`Fil.dir?/1`) the prefix check first,
      then Get Blob Properties if the prefix is empty, for an empty directory of a
      [hierarchical namespace](#module-hierarchical-namespace).
    * `:etag` and `:content_type` are the ones Azure returns. A blob written without `content_type:` has
      `application/octet-stream`.
    * `checksum:` returns the checksum `Fil` stored if the write used the same algorithm, and `nil` otherwise.

  ### `Fil.ls/3`

    * Uses List Blobs, with `delimiter=/` unless recursive, and fetches every page.
    * Decodes the names Azure percent-encodes because XML can't hold them (`<Name Encoded="true">`).
    * A name that's a file and a directory at once (the blobs `x` and `x/y`, written by another tool) is listed twice,
      once per type. A directory of a hierarchical namespace, which Azure lists as a blob and as a prefix, is listed
      once.

  ### `Fil.cp/4`

    * Uses Copy Blob from the same account. Azure copies within an account right away. A copy it reports as pending is
      checked with Get Blob Properties every 100 ms until it's done, for a minute at most. After that the call returns a
      `Fil.UnavailableError` with `reason: :copy_pending`, and Azure finishes the copy on its own.
    * With `if_exists: :error`, sends `If-None-Match: *`.
    * Copying a directory returns a `Fil.NotFoundError`.
    * The copy keeps the content type and the metadata, so a stored checksum too.

  ### `Fil.rename/4`

    * Uses Copy Blob, then Delete Blob, so it's not atomic, as on S3: a write that replaces the source between the two
      requests is lost.

  ### `Fil.rm_rf/3`

    * Uses Get Blob Properties, to find a blob named `path`, then List Blobs under `path/` and one Delete Blob per blob,
      page by page.

  ### `Fil.url/3`

    * Returns the blob URL, without a signature, so it works for blobs in a public container only.

  ### `Fil.signed_url/3`

    * Returns a service SAS URL with read permission (`sp=r`).
    * `disposition:` becomes `rscd`, which Azure sends as the `content-disposition` of the download.
    * Azure takes `Range` headers with a start (`bytes=0-1023`, `bytes=1024-`), not a range from the end
      (`bytes=-1024`), on which Azurite 3.37.0 sends a broken response.
    * A SAS can't sign other query parameters, so `query:` returns a `Fil.UnsupportedError` with
      `reason: :unsigned_query`.

  ### `Fil.signed_upload/3`

    * Returns a service SAS URL for Put Blob with create and write permission (`sp=cw`). With `if_exists: :error`,
      only create (`sp=c`), so an upload that finds a blob at the path is refused (Azurite answers `403`).
    * The headers are `x-ms-blob-type: BlockBlob`, which Put Blob needs, `content-type` for `content_type:`, and
      `if-none-match: *` for `if_exists: :error`.
    * A SAS can't bind headers, so Azure takes an upload with another `content-type` or size than `content_type:` and
      `size:` (`Fil.LiveView` checks both after the upload). `query:` returns a `Fil.UnsupportedError`, as for
      `Fil.signed_url/3`.

  ### `Fil.Disk.same_storage?/2`

    * Compares the endpoint, `:container` and the prefix from `:root`. Disks that differ only in credentials,
      `:public_endpoint` or `:req_options` are the same storage.

  ## Details

  ### Uploads in blocks

  A stream without a size (or with `size: :unknown`), a stream with `checksum:`, and content over 5000 MiB (the largest
  Put Blob) are read one block at a time, `:block_size` bytes each, so an upload keeps about one block and one chunk in
  memory. Content that ends within the first block goes out as one Put Blob once it has ended. Anything longer is sent
  with Put Block, one block after the other, and committed with Put Block List after the stream has ended, so nothing
  is written unless it ends. `if_exists: :error` sends `If-None-Match: *` with the commit, so a write that finds the
  file already there fails only at the end. A block that fails with `Fil.UnavailableError` is sent once more, a second
  later.

  Azure allows 50,000 blocks. A stream without a size that would need more fails with `Fil.InvalidContentError`,
  `reason: :too_many_parts`, before its last block goes out. With `size:`, the blocks are as large as the size needs,
  rounded up to a whole MiB.

  Blocks that are never committed, because the write failed or was killed, have nothing to abort: Azure deletes them
  after 7 days. Each upload gives its blocks IDs of its own, so two uploads to the same path don't mix. A write to the
  same path that finishes first can discard the blocks of an upload that hasn't committed yet (a Put Blob always does),
  and its commit then fails with `InvalidBlockList`, a `Fil.ConflictError`. Azure sends that code for any block list it
  can't commit, but Fil lists only the blocks it has just sent, so a write that raced it is the usual cause.

  ### Checksums

  Azure stores a blob's MD5 only, and `Fil`'s algorithms are SHA-256, SHA-1 and CRC32. So a write with `checksum:`
  computes the checksum while uploading and stores it as blob metadata (`fil_sha256`, `fil_sha1` or `fil_crc32`), and
  reads compare the content with it. Uploads in blocks store the checksum of the whole file too, because the metadata is
  set when the blocks are committed. Azure doesn't check the metadata against what it received, so the checksum guards
  against content that changed after it was written, not against a broken upload.

  ### Hierarchical namespace

  Storage accounts with a hierarchical namespace (Data Lake Storage Gen2) have directories of their own, and the Blob
  API works on them. Such a directory is listed as a directory, and a file written to `a/b.txt` creates `a` too. Unlike
  on a flat account, the directories stay after the files in them are removed, `Fil.rm/3` of a directory with files
  in it fails, and `Fil.rm_rf/3` removes the files and leaves the directories. So an empty directory counts for
  `Fil.dir?/1` there, where on a flat account a directory needs a blob under it.

  ### Files a browser runs

  Azure sends a file with the content type it was stored with and without a `content-disposition` (unless the file was
  uploaded outside `Fil` with one), so the browser shows it inline. An HTML, SVG, XML or JavaScript file opened from
  `Fil.url/3` or `Fil.signed_url/3` then runs its scripts, without the attachment or the sandbox that `Fil.Plug` gives
  these types (see [Security](Fil.Plug.html#module-security)). An upload through `Fil.Plug` without `content_type:`, or
  through `Fil.signed_upload/3` (a SAS can't bind the type), stores the type the client sends. `Fil.LiveView` stores the
  type of the path's extension, and checks no extension with a wildcard-only `accept:`. So unless uploads are
  restricted, any file can end up stored as one of these types.

  The scripts run on the origin of the storage account, not on your application's, unless `:public_endpoint` (or a
  custom domain in front of the storage) puts it on your application's domain. On a subdomain of it, they also get the
  cookies the domain shares. A disposition covers only the URL it's signed into, and `Fil.url/3` takes none. For files
  you don't trust:

    * sign their URLs with `disposition: :attachment` (`rscd`), or give every signed URL of the disk that default with
      `signed_url: [disposition: :attachment]` in `Fil.disk/1`, which turns images and PDFs into downloads too
    * allow only types and extensions that browsers don't run, with `:content_types` and `:extensions` of
      `Fil.Plugin.Validation` (see [Upload URLs](Fil.Plugin.Validation.html#module-upload-urls) for direct uploads)
    * give `:public_endpoint` a domain of its own, not your application's or a subdomain of it

  ### Creating the container

  A fresh Azurite has no containers, and every request to a missing one fails with `Fil.ConfigurationError`
  (`reason: "ContainerNotFound"`). `create_container/2` creates the disk's container with Create Container, for a seed
  or a test setup. It isn't a `Fil` operation, so plugins don't see it and it emits no telemetry, and its errors carry
  only `:reason`. A disk with a SAS token needs an account SAS that may create containers, or gets Azure's refusal back.
  In production, containers usually come from infrastructure tools such as Terraform or Bicep.

  ## Errors

  `:reason` is the error code from the `x-ms-error-code` header (`"BlobNotFound"`), or `{:http_status, status}` when
  there's none. Failures before a response keep Req's reason (`:timeout`, an exception).

  | Azure response | `Fil` error |
  | --- | --- |
  | `BlobNotFound`, `CannotVerifyCopySource`, or `404` | `Fil.NotFoundError` |
  | `ContainerNotFound`, `AccountIsDisabled`, `InvalidResourceName` | `Fil.ConfigurationError` |
  | `AuthenticationFailed`, `AuthorizationFailure`, or `403` | `Fil.AccessDeniedError` |
  | `AuthorizationPermissionMismatch`, `InsufficientAccountPermissions` | `Fil.AccessDeniedError` |
  | `BlobAlreadyExists`, `ConditionNotMet`, `412` | `Fil.AlreadyExistsError` |
  | `LeaseIdMissing`, `LeaseIdMismatchWithBlobOperation`, `LeaseIdMismatchWithLeaseOperation` | `Fil.ConflictError` |
  | `InvalidBlockList` | `Fil.ConflictError` |
  | `RequestBodyTooLarge`, `InvalidBlobOrBlock` | `Fil.InvalidContentError` |
  | a stream without a size that needs more than 50,000 blocks | `Fil.InvalidContentError`, `reason: :too_many_parts` |
  | `Md5Mismatch`, `Crc64Mismatch` | `Fil.ChecksumMismatchError` |
  | a body that doesn't match its stored checksum | `Fil.ChecksumMismatchError`, `reason: :checksum_mismatch` |
  | `AccountLimitExceeded`, `ContainerQuotaExceeded` | `Fil.StorageFullError` |
  | a signed URL or upload without `:account_key` | `Fil.UnsupportedError`, `reason: :missing_credentials` |
  | a signed URL or upload with `query:` | `Fil.UnsupportedError`, `reason: :unsigned_query` |
  | `ServerBusy`, `OperationTimedOut`, `InternalError`, `ContainerBeingDeleted` | `Fil.UnavailableError` |
  | `429`, `5xx` | `Fil.UnavailableError` |
  | timeouts, failed connections, an unreadable listing | `Fil.UnavailableError` |
  | no free connection in the pool within Req's `:pool_timeout` | `Fil.UnavailableError`, `reason: :pool_timeout` |
  | a stream from `Fil.stream/3` not read for `:stream_idle_timeout` | `Fil.UnavailableError`, `reason: :idle_timeout` |
  | a copy that Azure reports as failed or aborted | `Fil.UnknownError`, `reason: {:copy_status, status}` |
  | a copy still pending after a minute | `Fil.UnavailableError`, `reason: :copy_pending` |
  | anything else | `Fil.UnknownError` |
  """

  @behaviour Fil.Adapter

  alias Fil.Adapter.AzureBlob.BlockUpload
  alias Fil.Adapter.AzureBlob.Client
  alias Fil.Stat
  alias Fil.Support.ByteRange
  alias Fil.Support.Checksum
  alias Fil.Support.Download
  alias Fil.Support.ObjectStore
  alias Fil.Support.Timestamps
  alias Fil.Support.XML

  # Azure's limits: the largest Put Blob, and the most blocks of a blob.
  @max_put 5000 * 1024 ** 2
  @max_blocks 50_000

  # How long a failed block waits before it's sent again, and how often a pending copy is checked.
  @retry_delay to_timeout(second: 1)
  @copy_poll 100
  @copy_timeout to_timeout(minute: 1)

  @derive {Inspect, only: [:account, :container, :prefix, :endpoint, :public_endpoint]}
  defstruct [
    :account,
    :container,
    :prefix,
    :endpoint,
    :public_endpoint,
    :account_key,
    :sas_token,
    :block_size,
    :stream_idle_timeout,
    :req_options,
    max_blocks: @max_blocks,
    retry_delay: @retry_delay,
    copy_poll: @copy_poll,
    copy_timeout: @copy_timeout
  ]

  @type t :: %__MODULE__{}

  @create_container_schema NimbleOptions.new!(
                             public_access: [
                               type: {:in, [:blob, :container]},
                               doc: """
                               Lets anyone read the container without a signature, sent as `x-ms-blob-public-access`:
                               `:blob` allows reading blobs, `:container` listing them too. Without it, the container is
                               private.
                               """
                             ]
                           )

  @doc """
  Creates the container of `disk`, with its endpoint, credentials and `:req_options`.

  Returns `{:ok, disk}`, also when the container already exists, so a seed or a test setup can run again. The options
  apply only to a new container: an existing one is left as it is. See
  [Creating the container](#module-creating-the-container).

      disk =
        Fil.disk(
          adapter: Fil.Adapter.AzureBlob,
          account: "devstoreaccount1",
          container: "uploads",
          endpoint: "http://127.0.0.1:10000/devstoreaccount1",
          account_key: System.fetch_env!("AZURITE_ACCOUNT_KEY")
        )

      {:ok, disk} = Fil.Adapter.AzureBlob.create_container(disk, public_access: :blob)

  ## Options

  #{NimbleOptions.docs(@create_container_schema)}
  """
  @spec create_container(Fil.Disk.t(), keyword()) :: {:ok, Fil.Disk.t()} | {:error, Fil.error()}
  def create_container(disk, opts \\ []) do
    state = state!(disk)
    opts = NimbleOptions.validate!(opts, @create_container_schema)
    headers = [{"content-length", "0"} | public_access_header(opts[:public_access])]

    case Client.request(state, :put, "", params: [{"restype", "container"}], headers: headers) do
      {:ok, %{status: 201}} -> {:ok, disk}
      {:ok, response} -> existing(disk, Client.error(response))
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Like `create_container/2`, but returns the disk and raises the error, so it can be piped:

      disk = Fil.disk(...) |> Fil.Adapter.AzureBlob.create_container!()

  """
  @spec create_container!(Fil.Disk.t(), keyword()) :: Fil.Disk.t()
  def create_container!(disk, opts \\ []) do
    case create_container(disk, opts) do
      {:ok, disk} -> disk
      {:error, error} -> raise error
    end
  end

  defp state!(%Fil.Disk{adapter: {__MODULE__, state}}), do: state
  defp state!(disk), do: raise(ArgumentError, "expected a disk with #{inspect(__MODULE__)}, got: #{inspect(disk)}")

  defp public_access_header(nil), do: []
  defp public_access_header(level), do: [{"x-ms-blob-public-access", Atom.to_string(level)}]

  defp existing(disk, %{reason: "ContainerAlreadyExists"}), do: {:ok, disk}
  defp existing(_disk, error), do: {:error, error}

  @impl Fil.Adapter
  def init(opts) do
    with {:ok, opts} <- NimbleOptions.validate(opts, @schema),
         :ok <- check_credentials(opts),
         {:ok, key} <- parse_key(opts[:account_key]),
         {:ok, prefix} <- ObjectStore.parse_root(opts[:root]),
         {:ok, endpoint} <- ObjectStore.parse_endpoint(:endpoint, opts[:endpoint] || default_endpoint(opts[:account])),
         {:ok, public_endpoint} <- ObjectStore.parse_endpoint(:public_endpoint, opts[:public_endpoint]) do
      parsed = [account_key: key, prefix: prefix, endpoint: endpoint, public_endpoint: public_endpoint]
      {:ok, build(opts, parsed)}
    end
  end

  defp build(opts, parsed) do
    %__MODULE__{
      account: opts[:account],
      container: opts[:container],
      prefix: parsed[:prefix],
      endpoint: parsed[:endpoint],
      public_endpoint: parsed[:public_endpoint],
      account_key: parsed[:account_key],
      sas_token: parse_sas_token(opts[:sas_token]),
      block_size: opts[:block_size],
      stream_idle_timeout: opts[:stream_idle_timeout],
      req_options: opts[:req_options]
    }
  end

  # Credentials, `:public_endpoint` and the rest only change how the storage is reached.
  @impl Fil.Adapter
  def address(state), do: {state.endpoint, state.container, state.prefix}

  @impl Fil.Adapter
  def location(state, path), do: {state.endpoint, state.container, ObjectStore.key(state, path)}

  @impl Fil.Adapter
  def read(state, path, opts) do
    case ByteRange.from_options(opts) do
      nil -> read_blob(state, path, opts)
      range -> read_range(state, path, range)
    end
  end

  defp read_blob(state, path, opts) do
    case Client.request(state, :get, ObjectStore.key(state, path)) do
      {:ok, %{status: 200, body: body} = response} ->
        with :ok <- check_file(response), do: verify(body, response.headers, opts)

      {:ok, response} ->
        {:error, Client.error(response)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A directory of a hierarchical namespace is an empty blob with `hdi_isfolder` metadata, and isn't read as a file.
  defp check_file(%{headers: headers}) do
    if folder?(ObjectStore.header(headers, "x-ms-meta-hdi_isfolder")),
      do: {:error, %Fil.NotFoundError{reason: :eisdir}},
      else: :ok
  end

  # Azure answers a range that starts at or after the end, and any range of an empty blob, with `416 InvalidRange`: the
  # range is empty then.
  defp read_range(state, path, range) do
    headers = [ObjectStore.range_header("x-ms-range", range)]

    with {:ok, response} <- Client.request(state, :get, ObjectStore.key(state, path), headers: headers),
         :ok <- check_file(response) do
      case response.status do
        206 -> {:ok, response.body}
        416 -> {:ok, ""}
        _other -> {:error, Client.error(response)}
      end
    end
  end

  # Content without a stored checksum is read without a check, like on S3.
  defp verify(body, headers, opts) do
    stored = if Keyword.get(opts, :verify_checksum, false), do: Client.find_checksum(headers)

    case stored do
      nil -> {:ok, body}
      {algorithm, checksum} -> if Checksum.digest(algorithm, body) == checksum, do: {:ok, body}, else: mismatch()
    end
  end

  defp mismatch, do: {:error, %Fil.ChecksumMismatchError{reason: :checksum_mismatch}}

  @impl Fil.Adapter
  def write(state, path, content, opts) do
    key = ObjectStore.key(state, path)

    case ObjectStore.route(content, opts, @max_put, nil) do
      :put ->
        put_blob(state, key, content, opts)

      :put_stream ->
        put_stream(state, key, content, opts)

      {:parts, content, size} ->
        state
        |> BlockUpload.upload(key, content, size, opts)
        |> single(state, key, opts)
    end
  end

  # Content that fit in one block after all goes out in one request.
  defp single({:single, content}, state, key, opts), do: put_blob(state, key, content, opts)
  defp single(result, _state, _key, _opts), do: result

  defp put_blob(state, key, content, opts) do
    headers =
      [{"x-ms-blob-type", "BlockBlob"}, Client.length_header(content)]
      |> Kernel.++(ObjectStore.content_type_header("content-type", opts))
      |> Kernel.++(metadata_headers(opts[:checksum], content))
      |> ObjectStore.put_if_exists(opts)

    Client.put(state, key, headers, content)
  end

  defp put_stream(state, key, content, opts) do
    headers =
      [{"x-ms-blob-type", "BlockBlob"}, {"content-length", Integer.to_string(opts[:size])}]
      |> Kernel.++(ObjectStore.content_type_header("content-type", opts))
      |> ObjectStore.put_if_exists(opts)

    Client.put(state, key, headers, content)
  end

  defp metadata_headers(nil, _content), do: []

  defp metadata_headers(algorithm, content),
    do: [{Client.metadata_header(algorithm), Checksum.digest(algorithm, content)}]

  # Checks the blob with Get Blob Properties, and downloads it when the stream is read, in a process of its own that
  # sends the chunks one at a time (`Fil.Support.Download`), so it goes no faster than the stream is read.
  @impl Fil.Adapter
  def stream(state, path, opts) do
    key = ObjectStore.key(state, path)

    case Client.request(state, :head, key) do
      {:ok, %{status: 200} = response} -> with :ok <- check_file(response), do: download(state, key, response, opts)
      {:ok, response} -> {:error, Client.error(response)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp download(state, key, response, opts) do
    check = if Keyword.get(opts, :verify_checksum, false), do: download_check(response.headers)
    stat = ObjectStore.file_stat(response.headers, nil)
    range = ByteRange.from_options(opts)

    case Download.range(stat.size, range) do
      :empty ->
        {:ok, [], %{stat | size: 0}}

      {range, size} ->
        get = &get_into(state, key, range, &1)
        # The label shows in `:observer` and crash reports. The key names the file, and nothing else goes in.
        stream = Download.stream({__MODULE__, :stream, key}, get, check, &verify_download!/2, state.stream_idle_timeout)
        {:ok, stream, %{stat | size: size}}
    end
  end

  defp download_check(headers) do
    with {algorithm, _stored} <- Client.find_checksum(headers),
         do: %{algorithm: algorithm, checksum: Checksum.init(algorithm)}
  end

  defp get_into(state, key, range, relay) do
    headers = if range, do: [ObjectStore.range_header("x-ms-range", range)], else: []

    case Client.request(state, :get, key, headers: headers, into: Download.into(relay, range)) do
      {:ok, %{status: 206, headers: _headers}} when range == nil ->
        {:error, %Fil.UnknownError{reason: {:http_status, 206}}}

      {:ok, %{status: status, headers: headers}} when status in [200, 206] ->
        {:ok, headers}

      {:ok, response} ->
        {:error, Client.error(response)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Compared with the checksum the Get Blob returned, which belongs to the content that was downloaded. A blob replaced
  # since Get Blob Properties may have none for this algorithm, and is then read without a check, like `read/3`.
  defp verify_download!(%{algorithm: algorithm, checksum: checksum}, headers) do
    case Client.find_checksum(headers) do
      {^algorithm, stored} ->
        if Checksum.final(checksum) != stored, do: raise(%Fil.ChecksumMismatchError{reason: :checksum_mismatch})

      _other ->
        :ok
    end
  end

  @impl Fil.Adapter
  def rm(state, path, _opts) do
    case Client.request(state, :delete, ObjectStore.key(state, path)) do
      {:ok, %{status: 202}} ->
        :ok

      {:ok, %{status: 404} = response} ->
        response
        |> Client.error()
        |> ObjectStore.missing_is_ok()

      {:ok, response} ->
        {:error, Client.error(response)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl Fil.Adapter
  def stat(_state, ".", _opts), do: {:ok, %Stat{type: :directory}}

  # `type:` skips the request for the other type: a directory with blobs in it needs no Get Blob Properties, and a
  # missing file no listing. An empty directory of a hierarchical namespace is only a blob, so it needs both.
  def stat(state, path, opts) do
    case Keyword.get(opts, :type) do
      :directory ->
        with {:error, %Fil.NotFoundError{}} <- directory_stat(state, path), do: blob_stat(state, path, :regular, nil)

      type ->
        blob_stat(state, path, type, Keyword.get(opts, :checksum))
    end
  end

  # A directory of an account with a hierarchical namespace is a blob with `hdi_isfolder` metadata. `Fil` turns it into
  # an error when the call asked for `type: :regular`.
  defp blob_stat(state, path, type, algorithm) do
    case Client.request(state, :head, ObjectStore.key(state, path)) do
      {:ok, %{status: 200} = response} -> {:ok, blob_stat(response, algorithm)}
      {:ok, %{status: 404} = response} -> missing_blob(state, path, type, Client.error(response))
      {:ok, response} -> {:error, Client.error(response)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp missing_blob(state, path, type, %Fil.NotFoundError{}) when type != :regular, do: directory_stat(state, path)
  defp missing_blob(_state, _path, _type, error), do: {:error, error}

  defp blob_stat(%{headers: headers}, algorithm) do
    if folder?(ObjectStore.header(headers, "x-ms-meta-hdi_isfolder")) do
      %Stat{type: :directory}
    else
      ObjectStore.file_stat(headers, algorithm && Client.stored_checksum(headers, algorithm))
    end
  end

  defp directory_stat(state, path), do: ObjectStore.directory_stat(state, &list_page(state, &1, &2, &3, &4), path)

  @impl Fil.Adapter
  def ls(state, path, opts), do: ObjectStore.ls(state, &list_page(state, &1, &2, &3, &4), path, opts)

  @impl Fil.Adapter
  def cp(state, src, dest, opts) do
    headers =
      ObjectStore.put_if_exists([{"x-ms-copy-source", Client.copy_source(state, src)}, {"content-length", "0"}], opts)

    result =
      case Client.request(state, :put, ObjectStore.key(state, dest), headers: headers) do
        {:ok, %{status: 202, headers: headers}} -> copied(state, dest, ObjectStore.header(headers, "x-ms-copy-status"))
        {:ok, response} -> {:error, Client.error(response)}
        {:error, reason} -> {:error, reason}
      end

    ObjectStore.existing_dest(result, dest)
  end

  # A copy within the account is done when Copy Blob answers. One Azure still runs is checked until it's done.
  defp copied(state, dest, status), do: copied(state, dest, status, state.copy_timeout)

  defp copied(_state, _dest, status, _left) when status in [nil, "success"], do: :ok

  # A copy still pending after `copy_timeout` milliseconds is left to Azure, and the call gives up.
  defp copied(_state, _dest, "pending", left) when left <= 0, do: {:error, %Fil.UnavailableError{reason: :copy_pending}}

  defp copied(state, dest, "pending", left) do
    Process.sleep(state.copy_poll)

    case Client.request(state, :head, ObjectStore.key(state, dest)) do
      {:ok, %{status: 200, headers: headers}} ->
        copied(state, dest, ObjectStore.header(headers, "x-ms-copy-status"), left - max(state.copy_poll, 1))

      {:ok, response} ->
        {:error, Client.error(response)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp copied(_state, _dest, status, _left), do: {:error, %Fil.UnknownError{reason: {:copy_status, status}}}

  @impl Fil.Adapter
  def rename(state, src, dest, opts) do
    with :ok <- cp(state, src, dest, opts), do: rm(state, src, opts)
  end

  # One Delete Blob per blob. Blob Batch would delete 256 at a time, but needs a multipart body of its own, so that's
  # left for later.
  @impl Fil.Adapter
  def rm_rf(state, path, opts) do
    ObjectStore.rm_rf(
      state,
      &list_page(state, &1, &2, &3, &4),
      &stat(state, &1, type: :regular),
      path,
      &rm(state, &1, opts)
    )
  end

  @impl Fil.Adapter
  def url(state, path, _opts) do
    base_url = Client.public_base_url(state)
    {:ok, Client.blob_url(base_url, ObjectStore.key(state, path), [])}
  end

  # `Fil` has computed `:expires_at` and built `:disposition`. Without `st`, the URL works from the moment it's signed
  # (Microsoft advises against a start time because of clock skew), and `:signed_at` isn't needed.
  @impl Fil.Adapter
  def signed_url(state, path, opts) do
    with :ok <- Client.check_signing(state, opts) do
      fields = %{
        permissions: "r",
        expires: Keyword.fetch!(opts, :expires_at),
        disposition: Keyword.get(opts, :disposition)
      }

      {:ok, Client.sas_url(state, path, fields)}
    end
  end

  # A SAS can't require headers. Create permission alone (`c`) refuses to replace a blob, which covers
  # `if_exists: :error`, and the headers are what Put Blob needs.
  @impl Fil.Adapter
  def signed_upload(state, path, opts) do
    with :ok <- Client.check_signing(state, opts) do
      if_exists = Keyword.get(opts, :if_exists, :overwrite)
      permissions = if if_exists == :error, do: "c", else: "cw"

      headers =
        [{"x-ms-blob-type", "BlockBlob"}]
        |> Kernel.++(ObjectStore.content_type_header("content-type", opts))
        |> ObjectStore.put_if_exists(opts)
        |> Map.new()

      signed_at = Keyword.fetch!(opts, :signed_at)
      expires_at = Keyword.fetch!(opts, :expires_at)
      url = Client.sas_url(state, path, %{permissions: permissions, expires: expires_at})

      {:ok, %{method: :put, url: url, headers: headers, fields: [], signed_at: signed_at, expires_at: expires_at}}
    end
  end

  ## ------------------------------------------------------------------
  ## Options
  ## ------------------------------------------------------------------

  defp check_credentials(opts) do
    if opts[:account_key] && opts[:sas_token],
      do: {:error, {:invalid_option, {:sas_token, "can't be combined with :account_key"}}},
      else: :ok
  end

  defp parse_key(nil), do: {:ok, nil}

  defp parse_key(key) do
    case Base.decode64(key) do
      {:ok, key} -> {:ok, key}
      :error -> {:error, {:invalid_option, {:account_key, "isn't base64"}}}
    end
  end

  # The token as query parameters, with or without the `?` the portal shows in front of it.
  defp parse_sas_token(nil), do: nil

  defp parse_sas_token(token) do
    token
    |> String.trim_leading("?")
    |> URI.query_decoder()
    |> Enum.to_list()
  end

  defp default_endpoint(account), do: "https://#{account}.blob.core.windows.net"

  ## ------------------------------------------------------------------
  ## Listing
  ## ------------------------------------------------------------------

  # Metadata comes with the listing so the directories of a hierarchical namespace (`hdi_isfolder`) are recognised.
  defp list_page(state, prefix, delimiter, marker, max_results) do
    params =
      Enum.reject(
        [
          {"restype", "container"},
          {"comp", "list"},
          {"include", "metadata"},
          {"prefix", prefix},
          {"delimiter", delimiter},
          {"marker", marker},
          {"maxresults", max_results && Integer.to_string(max_results)}
        ],
        fn {_name, value} -> value in [nil, ""] end
      )

    with {:ok, result} <- list_request(state, params) do
      listed = XML.children(result, "Blobs")
      blobs = for blobs <- listed, blob <- XML.children(blobs, "Blob"), do: blob_listing(blob)
      prefixes = for blobs <- listed, prefix <- XML.children(blobs, "BlobPrefix"), do: listed_name(prefix)

      {:ok, blobs, prefixes, XML.text(result, "NextMarker")}
    end
  end

  defp list_request(state, params) do
    case Client.request(state, :get, "", params: params) do
      {:ok, %{status: 200, body: body}} -> ObjectStore.parse_xml(body)
      {:ok, response} -> {:error, Client.error(response)}
      {:error, reason} -> {:error, reason}
    end
  end

  # Azure percent-encodes a name with characters XML can't hold, and marks it with `Encoded="true"`.
  defp listed_name(element) do
    case XML.children(element, "Name") do
      [{_tag, [{"Encoded", "true"}], _children} = name] ->
        name
        |> XML.text()
        |> URI.decode()

      [name] ->
        XML.text(name)
    end
  end

  # A directory of a hierarchical namespace, and a blob whose name ends in `/` (an empty "folder" made by a tool), are
  # listed as directories.
  defp blob_listing(blob) do
    name = listed_name(blob)

    if folder?(metadata(blob, "hdi_isfolder")) or String.ends_with?(name, "/") do
      {name, %Stat{type: :directory}}
    else
      properties = child(blob, "Properties")

      stat = %Stat{
        size:
          properties
          |> XML.text("Content-Length")
          |> ObjectStore.integer(),
        type: :regular,
        mtime:
          properties
          |> XML.text("Last-Modified")
          |> Timestamps.parse_http_date(),
        etag:
          properties
          |> XML.text("Etag")
          |> ObjectStore.unquote_etag(),
        content_type: XML.text(properties, "Content-Type")
      }

      {name, stat}
    end
  end

  defp metadata(blob, name) do
    blob
    |> child("Metadata")
    |> XML.text(name)
  end

  # The first child named `name`, or an empty one.
  defp child(element, name) do
    case XML.children(element, name) do
      [child | _rest] -> child
      [] -> {name, [], []}
    end
  end

  defp folder?(value), do: is_binary(value) and String.downcase(value) == "true"
end
