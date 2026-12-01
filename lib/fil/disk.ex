defmodule Fil.Disk do
  @schema NimbleOptions.new!(
            adapter: [
              type: :atom,
              required: true,
              doc: """
              The adapter module. Every option other than `:adapter`, `:plugins`, `:signed_url` and `:signed_upload` is
              passed to the adapter, which validates it against its own schema.
              """
            ],
            plugins: [
              type: {:list, {:tuple, [:atom, :atom, :keyword_list]}},
              default: [],
              doc: """
              Plugins to attach, in order, so the first one is the outermost. Each is a plugin callback as
              `{module, function, opts}`, attached under the name `module` (see `Fil.attach/4`). They're plain data, so
              the plugins can come from config along with the adapter options:
              `plugins: [{Fil.Plugin.ContentType, :call, default: "text/plain"}]`.
              """
            ],
            signed_url: [
              type: :keyword_list,
              default: [],
              keys: [
                expires_in: [
                  type: {:in, 1..(7 * 24 * 60 * 60)},
                  doc: "How long the URL stays valid, in seconds. At most 7 days (`604800`), the cap of S3."
                ],
                disposition: [
                  type: {:in, [:inline, :attachment]},
                  doc: "The `content-disposition` of downloads."
                ],
                window: [
                  type: :pos_integer,
                  doc: """
                  The window in seconds in which signed URLs are the same (see `Fil.signed_url/3`). A call with
                  `:signed_at` replaces it.
                  """
                ]
              ],
              doc: """
              Default options of `Fil.signed_url/3` on this disk. The options of a call replace them one by one, so
              `signed_url: [expires_in: 86_400, disposition: :attachment]` gives every signed URL a day and the
              `:attachment` disposition, and `Fil.signed_url(disk, path, disposition: :inline)` still shows a file
              inline. `Fil.Plug` shows a type a browser runs, such as HTML, inline only in a sandbox (see
              [Security](Fil.Plug.html#module-security)).
              """
            ],
            signed_upload: [
              type: :keyword_list,
              default: [],
              keys: [
                expires_in: [
                  type: {:in, 1..(7 * 24 * 60 * 60)},
                  doc: "How long the upload URL stays valid, in seconds. At most 7 days (`604800`), the cap of S3."
                ],
                if_exists: [
                  type: {:in, [:error, :overwrite]},
                  doc: "What an upload does if a file is already at the path."
                ]
              ],
              doc: """
              Default options of `Fil.signed_upload/3` on this disk, replaced one by one by the options of a call.
              `Fil.LiveView.external/2` passes its own `:expires_in` and `:if_exists`, so these defaults don't apply
              to its uploads.
              """
            ]
          )

  @moduledoc """
  A disk is a plain value that describes where files are stored.

  Build one with `Fil.disk/1` (short for `new/1`) and pass it around. There's no global configuration, no registry and
  no process behind it:

      disk = Fil.disk(adapter: Fil.Adapter.Local, root: "priv/storage")

  The struct holds the adapter module together with the state its `c:Fil.Adapter.init/1` returned, and the plugins
  attached with `Fil.attach/4` or the `:plugins` option of `new/1`. The adapter state may contain
  credentials, so `%Fil.Disk{}` has a custom `Inspect` implementation that prints only the adapter label:

      iex> inspect(Fil.disk(adapter: Fil.Adapter.Local, root: "/tmp/fil"))
      "#Fil.Disk<local>"

  Refs and errors contain the disk too. Logging them is safe, because logs use `inspect`, but anything that stores the
  raw term (`:erlang.term_to_binary/1`, a crash dump) stores the credentials with it.

  """

  @enforce_keys [:adapter]
  defstruct [:adapter, plugins: [], signed_url: [], signed_upload: []]

  @type t :: %__MODULE__{
          adapter: {module(), term()},
          plugins: [{atom(), Fil.plugin_callback(), keyword()}],
          signed_url: keyword(),
          signed_upload: keyword()
        }

  @typedoc """
  A disk, or a 0-arity function or `{module, function, args}` that returns one. See `resolve/1`.
  """
  @type source :: t() | (-> t()) | {module(), atom(), [term()]}

  @doc """
  Builds a disk. `Fil.disk/1` is the same function.

      iex> Fil.Disk.new(adapter: Fil.Adapter.Local, root: "/tmp/fil")
      #Fil.Disk<local>

  The adapter validates its options here, once. Invalid options raise `ArgumentError` when the disk is built instead of
  failing on first use.

  ## Options

  #{NimbleOptions.docs(@schema)}
  """
  @spec new(keyword()) :: t()
  def new(opts) when is_list(opts) do
    # Only the options of the schema are validated here. The adapter validates the rest in its init/1.
    {own_opts, adapter_opts} = Keyword.split(opts, [:adapter, :plugins, :signed_url, :signed_upload])
    validated = validate!(own_opts)
    module = adapter_module!(validated[:adapter])

    disk = %__MODULE__{
      adapter: {module, init!(module, adapter_opts)},
      signed_url: validated[:signed_url],
      signed_upload: validated[:signed_upload]
    }

    Enum.reduce(validated[:plugins], disk, fn
      {plugin, function, plugin_opts}, disk -> Fil.attach(disk, plugin, {plugin, function}, plugin_opts)
    end)
  end

  defp validate!(opts) do
    case NimbleOptions.validate(opts, @schema) do
      {:ok, validated} -> validated
      {:error, error} -> raise ArgumentError, Exception.message(error)
    end
  end

  defp init!(module, opts) do
    case module.init(opts) do
      {:ok, state} -> state
      {:error, reason} -> raise ArgumentError, "invalid options for #{inspect(module)}: " <> invalid_options(reason)
    end
  end

  defp invalid_options(%{__exception__: true} = exception), do: Exception.message(exception)
  defp invalid_options(reason), do: inspect(reason)

  defp adapter_module!(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :init, 1) do
      module
    else
      raise ArgumentError, "#{inspect(module)} is not a Fil adapter"
    end
  end

  @doc """
  Returns the disk for a `t:source/0`: the disk itself, the result of a 0-arity function, or the result of
  `{module, function, args}`.

  Integrations such as `Fil.Plug` take their disk in these forms and call this each time they need it. A function or an
  MFA can build the disk from runtime config, where a disk in the options would be fixed at compile time. Where the
  options are compiled, as a plug's are, the function has to be a capture with the module name, such as
  `&MyApp.Storage.uploads/0`:

      iex> disk = Fil.disk(adapter: Fil.Adapter.Memory)
      iex> Fil.Disk.resolve(disk) == disk
      true
      iex> Fil.Disk.resolve(fn -> disk end) == disk
      true
      iex> Fil.Disk.resolve({Fil, :disk, [[adapter: Fil.Adapter.Memory]]})
      #Fil.Disk<memory>

  Raises `ArgumentError` when the function returns something other than a disk, or `source` is none of the three.
  """
  @spec resolve(source()) :: t()
  def resolve(%__MODULE__{} = disk), do: disk
  def resolve(fun) when is_function(fun, 0), do: check_resolved!(fun.(), fun)

  def resolve({module, function, args} = mfa) when is_atom(module) and is_atom(function) and is_list(args) do
    module
    |> apply(function, args)
    |> check_resolved!(mfa)
  end

  def resolve(source) do
    raise ArgumentError,
          "expected a Fil.Disk, or a 0-arity function or {module, function, args} that returns one, got: " <>
            inspect(source)
  end

  defp check_resolved!(%__MODULE__{} = disk, _source), do: disk

  defp check_resolved!(other, source) do
    raise ArgumentError, "expected #{inspect(source)} to return a Fil.Disk, got: #{inspect(other)}"
  end

  @doc """
  Returns whether two disks are the same storage, so a path names the same file on both.

  They are when they have the same adapter and the same address (`c:Fil.Adapter.address/1`): the same root on a local
  disk, the same bucket, region, endpoint and prefix on S3. Plugins don't count, and neither do credentials or other
  options that only change how the storage is reached:

      iex> uploads = Fil.disk(adapter: Fil.Adapter.S3, bucket: "uploads", region: "eu-central-1")
      iex> rotated = Fil.disk(adapter: Fil.Adapter.S3, bucket: "uploads", region: "eu-central-1", session_token: "new")
      iex> Fil.Disk.same_storage?(uploads, rotated)
      true
      iex> Fil.Disk.same_storage?(uploads, Fil.disk(adapter: Fil.Adapter.S3, bucket: "backups", region: "eu-central-1"))
      false

  `Fil.Ecto.Ref` uses it to check that a ref fits a field.
  """
  @spec same_storage?(t(), t()) :: boolean()
  def same_storage?(%__MODULE__{} = disk, %__MODULE__{} = other), do: address(disk) == address(other)

  @doc false
  # What `same_storage?/2` compares: the adapter and its address, or its whole state without `c:Fil.Adapter.address/1`.
  # `Fil.Adapter.Zip` builds its own address from it.
  @spec address(t()) :: {module(), term()}
  def address(%__MODULE__{adapter: {module, state}}) do
    if function_exported?(module, :address, 1), do: {module, module.address(state)}, else: {module, state}
  end

  @doc """
  Returns the adapter module backing `disk`.

      iex> Fil.Disk.adapter(Fil.disk(adapter: Fil.Adapter.Local, root: "/tmp/fil"))
      Fil.Adapter.Local

  """
  @spec adapter(t()) :: module()
  def adapter(%__MODULE__{adapter: {module, _state}}), do: module

  @doc false
  # Who makes an upload from `Fil.signed_upload/3` store only the size and content type it was signed with. With a
  # secret, `Fil.Plugin.URL` signs the uploads itself and `Fil.Plug` checks them, whatever the storage could do.
  @spec upload_binding(t()) :: :fil_plug | :storage | :none
  def upload_binding(%__MODULE__{adapter: {module, state}} = disk) do
    cond do
      Fil.Plugin.URL.secret(disk) != nil ->
        :fil_plug

      Code.ensure_loaded?(module) and function_exported?(module, :binds_uploads?, 1) and module.binds_uploads?(state) ->
        :storage

      true ->
        :none
    end
  end

  @doc false
  @spec read_only?(t()) :: boolean()
  def read_only?(%__MODULE__{adapter: {module, state}} = disk) do
    plugin_opts(disk, Fil.Plugin.ReadOnly) != nil or
      (Code.ensure_loaded?(module) and function_exported?(module, :read_only?, 1) and module.read_only?(state))
  end

  @doc false
  # `Fil.attach/4` takes any name, so a shipped plugin is found by its callback. Of several, the first wins: it's the
  # outermost, the one that answers the operation.
  @spec plugin_opts(t(), module()) :: keyword() | nil
  def plugin_opts(%__MODULE__{plugins: plugins}, module) do
    Enum.find_value(plugins, fn
      {_name, {^module, :call}, opts} -> opts
      _other -> nil
    end)
  end

  @doc """
  A short, human readable label for the disk's adapter.

  Used by the `Inspect` implementations of `Fil.Disk` and `Fil.Ref`.

      iex> Fil.Disk.label(Fil.disk(adapter: Fil.Adapter.Local, root: "/tmp/fil"))
      "local"

  """
  @spec label(t()) :: String.t()
  def label(%__MODULE__{adapter: {module, _state}}), do: label(module)

  @spec label(module()) :: String.t()
  def label(module) when is_atom(module) do
    module
    |> Module.split()
    |> List.last()
    |> Macro.underscore()
  rescue
    # Erlang modules and other non-Elixir atoms
    ArgumentError -> inspect(module)
  end

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(disk, _opts) do
      concat(["#Fil.Disk<", Fil.Disk.label(disk), ">"])
    end
  end
end
