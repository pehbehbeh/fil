defmodule FilTest do
  alias Fil.Adapter.Local

  use ExUnit.Case, async: true

  describe "disk/1" do
    test "passes every other option to the adapter" do
      disk = Fil.disk(adapter: Local, root: "/tmp/fil")

      assert Fil.Disk.adapter(disk) == Local
      assert {Local, %Local{root: "/tmp/fil"}} = disk.adapter
    end

    test "requires an adapter" do
      assert_raise ArgumentError, ~r/required :adapter option not found/, fn ->
        Fil.disk(root: "/tmp")
      end

      assert_raise ArgumentError, ~r/is not a Fil adapter/, fn ->
        Fil.disk(adapter: String)
      end

      assert_raise ArgumentError, ~r/invalid value for :adapter option/, fn ->
        Fil.disk(adapter: "Fil.Adapter.Local")
      end
    end

    test "attaches plugins in order, under the name of their module" do
      disk =
        Fil.disk(
          adapter: Local,
          root: "/tmp/fil",
          plugins: [
            {Fil.Plugin.ContentType, :call, []},
            {Fil.Plugin.URL, :call, base_url: "http://localhost/files"}
          ]
        )

      assert [
               {Fil.Plugin.ContentType, {Fil.Plugin.ContentType, :call}, []},
               {Fil.Plugin.URL, {Fil.Plugin.URL, :call}, [base_url: "http://localhost/files"]}
             ] = disk.plugins

      assert Fil.url(disk, "a.txt") == {:ok, "http://localhost/files/a.txt"}
    end

    test "rejects plugins that aren't a public function of arity 3" do
      assert_raise ArgumentError, ~r/String.call\/3 is not a function/, fn ->
        Fil.disk(adapter: Local, root: "/tmp/fil", plugins: [{String, :call, []}])
      end

      assert_raise ArgumentError, ~r/invalid list in :plugins option/, fn ->
        Fil.disk(adapter: Local, root: "/tmp/fil", plugins: [Fil.Plugin.ContentType])
      end
    end

    test "plugins from config validate their options when they run" do
      disk = Fil.disk(adapter: Local, root: "/tmp/fil", plugins: [{Fil.Plugin.URL, :call, base: "http://localhost"}])

      assert_raise NimbleOptions.ValidationError, ~r/unknown options \[:base\]/, fn -> Fil.url(disk, "a.txt") end
    end
  end

  describe "signed_url/3" do
    setup do
      disk =
        [adapter: Fil.Adapter.Memory]
        |> Fil.disk()
        |> Fil.Plugin.URL.attach(base_url: "http://localhost/storage", secret: "test-secret-of-at-least-32-bytes")

      {:ok, disk: disk}
    end

    test "can't take window: and signed_at: together", %{disk: disk} do
      now = DateTime.utc_now()

      assert_raise ArgumentError, ~r/:window and :signed_at options can't be combined/, fn ->
        Fil.signed_url(disk, "a.txt", window: 3600, signed_at: now)
      end
    end

    test "caps window: and expires_in: at 7 days together", %{disk: disk} do
      assert {:ok, _url} = Fil.signed_url(disk, "a.txt", window: 6 * 24 * 60 * 60, expires_in: 24 * 60 * 60)

      assert_raise ArgumentError, ~r/:window and :expires_in options can be at most 604800 seconds/, fn ->
        Fil.signed_url(disk, "a.txt", window: 6 * 24 * 60 * 60, expires_in: 24 * 60 * 60 + 1)
      end
    end

    test "refuses a signed_at: in the future or one whose URL has expired", %{disk: disk} do
      now = DateTime.utc_now(:second)
      in_a_minute = DateTime.add(now, 60)
      two_minutes_ago = DateTime.add(now, -120)
      assert {:ok, _url} = Fil.signed_url(disk, "a.txt", signed_at: now)

      assert_raise ArgumentError, ~r/:signed_at option can't be in the future/, fn ->
        Fil.signed_url(disk, "a.txt", signed_at: in_a_minute)
      end

      assert_raise ArgumentError, ~r/has already expired/, fn ->
        Fil.signed_url(disk, "a.txt", signed_at: two_minutes_ago, expires_in: 60)
      end
    end
  end

  describe "argument handling" do
    setup do
      {:ok, disk: Fil.disk(adapter: Local, root: "/tmp/fil")}
    end

    test "rejects something that is not a ref", %{disk: disk} do
      assert_raise ArgumentError, ~r/expected a %Fil.Ref{}/, fn ->
        Fil.read(:uploads)
      end

      assert_raise ArgumentError, ~r/expected a %Fil.Ref{}/, fn ->
        Fil.read({disk, :not_a_path})
      end
    end

    test "a bare disk lists its root", %{disk: disk} do
      assert Fil.ls(disk) == Fil.ls(disk, ".")
    end

    test "if_exists: takes :overwrite or :error", %{disk: disk} do
      assert_raise ArgumentError, ~r/invalid value for :if_exists option/, fn ->
        Fil.write(disk, "a.txt", "content", if_exists: :skip)
      end
    end

    test "content is iodata, an enumerable or {:file, path}", %{disk: disk} do
      for content <- [:nope, {:file, :nope}] do
        message =
          "expected the content to be iodata, an enumerable of iodata or {:file, path}, got: #{inspect(content)}"

        assert_raise ArgumentError, message, fn -> Fil.write(disk, "a.txt", content) end
      end
    end

    test "size: of iodata is checked before anything is written", %{disk: disk} do
      assert_raise ArgumentError, "the content has 5 bytes, but the :size option is 6", fn ->
        Fil.write(disk, "a.txt", ["he", "llo"], size: 6)
      end
    end

    test "size: is only an option of writes", %{disk: disk} do
      assert_raise ArgumentError, ~r/unknown options \[:size\]/, fn -> Fil.cp(disk, "a.txt", "b.txt", size: 1) end
    end

    test "verify_checksum: true can't check a part of a file", %{disk: disk} do
      for opts <- [[offset: 1], [length: 1], [offset: 0, length: 1]] do
        assert_raise ArgumentError, ~r/can't be combined with :offset or :length/, fn ->
          Fil.read(disk, "a.txt", [verify_checksum: true] ++ opts)
        end

        assert_raise ArgumentError, ~r/can't be combined/, fn ->
          Fil.stream(disk, "a.txt", [verify_checksum: true] ++ opts)
        end
      end

      assert {:error, %Fil.NotFoundError{}} = Fil.read(disk, "a.txt", verify_checksum: true, offset: 0)
    end

    test "offset: and length: take a non-negative and a positive integer", %{disk: disk} do
      assert_raise ArgumentError, ~r/invalid value for :offset option/, fn -> Fil.read(disk, "a.txt", offset: -1) end
      assert_raise ArgumentError, ~r/invalid value for :length option/, fn -> Fil.read(disk, "a.txt", length: 0) end
    end
  end

  describe "write/3 with {:file, path}" do
    @describetag :tmp_dir

    setup do
      Fil.Adapter.Memory.checkout()
      {:ok, disk: Fil.disk(adapter: Fil.Adapter.Memory)}
    end

    test "writes the local file with its size", %{disk: disk, tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "source.bin")
      File.write!(path, "Hello, World")
      test = self()

      sizes =
        Fil.attach(disk, :size, fn op, next, _opts ->
          send(test, {:size, op.options[:size]})
          next.(op)
        end)

      assert {:ok, _} = Fil.write(sizes, "file.bin", {:file, path})
      assert_received {:size, 12}
      assert Fil.read(disk, "file.bin") == {:ok, "Hello, World"}
    end

    test "a missing file or a directory raises before anything runs", %{disk: disk, tmp_dir: tmp_dir} do
      test = self()

      watched =
        Fil.attach(disk, :watch, fn op, next, _opts ->
          send(test, :ran)
          next.(op)
        end)

      for {source, reason} <- [{Path.join(tmp_dir, "missing.bin"), "no such file"}, {tmp_dir, "illegal operation"}] do
        assert_raise File.Error, ~r/#{reason}/, fn -> Fil.write(watched, "file.bin", {:file, source}) end
      end

      refute_received :ran
      refute Fil.exists?(disk, "file.bin")
    end
  end

  describe "stream/2" do
    setup do
      Fil.Adapter.Memory.checkout()
      {:ok, disk: Fil.disk(adapter: Fil.Adapter.Memory)}
    end

    test "streams the whole file as one chunk on an adapter without stream/3" do
      disk = Fil.disk(adapter: __MODULE__.WholeAdapter)
      {:ok, _} = Fil.write(disk, "a.txt", "content")

      assert {:ok, stream} = Fil.stream(disk, "a.txt")
      assert Enum.to_list(stream) == ["content"]
      assert {:error, %Fil.NotFoundError{op: :read, path: "nope.txt"}} = Fil.stream(disk, "nope.txt")
    end

    test "a plugin that answers with iodata still gives a stream", %{disk: disk} do
      cached =
        Fil.attach(disk, :cache, fn
          %Fil.Op{name: :read} = op, _next, _opts -> Fil.Op.put_result(op, {:ok, ["cac", "hed"]})
          op, next, _opts -> next.(op)
        end)

      assert {:ok, stream} = Fil.stream(cached, "a.txt")
      assert Enum.to_list(stream) == ["cached"]
      assert Fil.read(cached, "a.txt") == {:ok, ["cac", "hed"]}
    end

    test "an error of the destination isn't reported as one of the source", %{disk: disk} do
      other = Fil.disk(adapter: Fil.Adapter.Memory, root: "other")
      {:ok, _} = Fil.write(disk, "a.txt", "content")

      rejecting =
        Fil.attach(other, :reject, fn op, next, _opts ->
          op
          |> Fil.Op.update_content(
            stream: &Stream.map(&1, fn _chunk -> raise %Fil.InvalidContentError{reason: :rejected} end)
          )
          |> next.()
        end)

      source = Fil.stream!(disk, "a.txt")

      assert {:error, %Fil.InvalidContentError{op: :write, path: "b.txt", reason: :rejected} = error} =
               Fil.write(rejecting, "b.txt", source)

      assert error.disk == rejecting

      # The same as any other error of the destination of a copy: the operation is the copy, the path the destination.
      assert {:error, %Fil.InvalidContentError{op: :cp, path: "b.txt", reason: :rejected} = error} =
               Fil.cp(disk, "a.txt", Fil.ref(rejecting, "b.txt"))

      assert error.disk == rejecting
      refute Fil.exists?(other, "b.txt")
    end

    test "a write returns an error its source stream raises", %{disk: disk} do
      {:ok, _} = Fil.write(disk, "a.txt", "content")
      source = Fil.stream!(disk, "a.txt")
      {:ok, _} = Fil.rm(disk, "a.txt")

      assert {:error, %Fil.NotFoundError{op: :read, path: "a.txt"} = error} = Fil.write(disk, "b.txt", source)
      assert error.disk == disk
      refute Fil.exists?(disk, "b.txt")
    end

    test "a source that changes size while it's copied fails the copy with a conflict", %{disk: disk} do
      other = Fil.disk(adapter: Fil.Adapter.Memory, root: "other")
      {:ok, _} = Fil.write(disk, "a.txt", "content")

      # The file grows after the check, before the copy reads it.
      growing =
        Fil.attach(disk, :grow, fn op, next, _opts ->
          op = next.(op)
          if op.streaming, do: Fil.write!(op.disk, op.path, "more content")
          op
        end)

      assert {:error, %Fil.ConflictError{op: :cp, path: "a.txt", reason: :size_changed} = error} =
               Fil.cp(growing, "a.txt", Fil.ref(other, "a.txt"))

      assert error.disk == growing
      refute Fil.exists?(other, "a.txt")
    end

    test "a stream from Fil.stream/3 that changes size while it's written is a conflict of the source", %{disk: disk} do
      other = Fil.disk(adapter: Fil.Adapter.Memory, root: "other")
      {:ok, _} = Fil.write(disk, "a.txt", "content")

      # The file shrinks after the check, before the write reads it.
      source = Fil.stream!(disk, "a.txt")
      {:ok, _} = Fil.write(disk, "a.txt", "short")

      assert {:error, %Fil.ConflictError{op: :read, path: "a.txt", reason: :size_changed} = error} =
               Fil.write(other, "b.txt", source)

      assert error.disk == disk
      refute Fil.exists?(other, "b.txt")
    end

    test "a copy across disks returns an error the source raises while it's streamed", %{disk: disk} do
      other = Fil.disk(adapter: Fil.Adapter.Memory, root: "other")
      {:ok, _} = Fil.write(disk, "a.txt", "content")

      # The file goes away after the check, before the copy reads it.
      vanishing =
        Fil.attach(disk, :vanish, fn op, next, _opts ->
          op = next.(op)
          if op.streaming, do: Fil.rm!(op.disk, op.path)
          op
        end)

      assert {:error, %Fil.NotFoundError{op: :cp, path: "a.txt"} = error} =
               Fil.cp(vanishing, "a.txt", Fil.ref(other, "a.txt"))

      assert error.disk == vanishing
      refute Fil.exists?(other, "a.txt")
    end
  end

  describe "dispatch" do
    test "raises on an unexpected adapter return value" do
      disk = Fil.disk(adapter: __MODULE__.BrokenAdapter)

      assert_raise ArgumentError, ~r/BrokenAdapter.read must return .* got: :surprise/, fn ->
        Fil.read(disk, "a.txt")
      end
    end
  end

  # The Memory adapter without `stream/3`.
  defmodule WholeAdapter do
    @moduledoc false
    @behaviour Fil.Adapter

    alias Fil.Adapter.Memory

    @impl Fil.Adapter
    defdelegate init(opts), to: Memory
    @impl Fil.Adapter
    defdelegate read(state, path, opts), to: Memory
    @impl Fil.Adapter
    defdelegate write(state, path, content, opts), to: Memory
    @impl Fil.Adapter
    defdelegate rm(state, path, opts), to: Memory
    @impl Fil.Adapter
    defdelegate stat(state, path, opts), to: Memory
    @impl Fil.Adapter
    defdelegate ls(state, path, opts), to: Memory
    @impl Fil.Adapter
    defdelegate cp(state, src, dest, opts), to: Memory
    @impl Fil.Adapter
    defdelegate rename(state, src, dest, opts), to: Memory
    @impl Fil.Adapter
    defdelegate rm_rf(state, prefix, opts), to: Memory
  end

  defmodule BrokenAdapter do
    @moduledoc false
    @behaviour Fil.Adapter

    @impl Fil.Adapter
    def init(_opts), do: {:ok, %{}}

    @impl Fil.Adapter
    def read(_state, _path, _opts), do: :surprise

    @impl Fil.Adapter
    def write(_state, _path, _content, _opts), do: :ok

    @impl Fil.Adapter
    def rm(_state, _path, _opts), do: :ok

    @impl Fil.Adapter
    def stat(_state, _path, _opts), do: {:ok, %Fil.Stat{}}

    @impl Fil.Adapter
    def ls(_state, _path, _opts), do: {:ok, []}

    @impl Fil.Adapter
    def cp(_state, _src, _dest, _opts), do: :ok

    @impl Fil.Adapter
    def rename(_state, _src, _dest, _opts), do: :ok

    @impl Fil.Adapter
    def rm_rf(_state, _prefix, _opts), do: {:ok, 0}
  end
end
