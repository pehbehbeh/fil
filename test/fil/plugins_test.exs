defmodule Fil.PluginsTest do
  alias Fil.Adapter.Local
  alias Fil.Op

  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    {:ok, disk: Fil.disk(adapter: Local, root: Path.join(tmp_dir, "disk"))}
  end

  # Records what a plugin saw on the way in and on the way back.
  defp tracer(test_pid, label) do
    fn op, next, _opts ->
      send(test_pid, {:in, label, op.name})
      op = next.(op)
      send(test_pid, {:out, label, op.name})
      op
    end
  end

  def upcase(op, next, _opts) do
    op
    |> Op.update_content(iodata: &String.upcase/1)
    |> next.()
  end

  describe "Fil.attach/4" do
    test "runs every operation through the plugins, first attached outermost", %{disk: disk} do
      disk =
        disk
        |> Fil.attach(:outer, tracer(self(), :outer))
        |> Fil.attach(:inner, tracer(self(), :inner))

      assert {:ok, _} = Fil.write(disk, "a.txt", "content")

      assert_received {:in, :outer, :write}
      assert_received {:in, :inner, :write}
      assert_received {:out, :inner, :write}
      assert_received {:out, :outer, :write}

      {:messages, messages} = Process.info(self(), :messages)
      assert messages == []
    end

    test "passes the attach options to the callback", %{disk: disk} do
      disk =
        Fil.attach(
          disk,
          :prefix,
          fn op, next, opts -> next.(%{op | path: opts[:prefix] <> "/" <> op.path}) end,
          prefix: "tenant"
        )

      assert {:ok, ref} = Fil.write(disk, "a.txt", "content")
      assert ref.path == "tenant/a.txt"

      assert disk
             |> Fil.detach(:prefix)
             |> Fil.read("tenant/a.txt") == {:ok, "content"}
    end

    test "takes a {module, function} callback", %{disk: disk} do
      disk = Fil.attach(disk, :upcase, {__MODULE__, :upcase}, [])

      assert {:ok, _} = Fil.write(disk, "a.txt", "content")

      assert disk
             |> Fil.detach(:upcase)
             |> Fil.read("a.txt") == {:ok, "CONTENT"}

      assert_raise ArgumentError, ~r/FilTest.nope\/3 is not a function/, fn ->
        Fil.attach(disk, :nope, {FilTest, :nope})
      end

      assert_raise ArgumentError, ~r/expected a function of arity 3/, fn ->
        Fil.attach(disk, :nope, fn op -> op end)
      end
    end

    test "replaces a plugin with the same name in place", %{disk: disk} do
      disk =
        disk
        |> Fil.attach(:first, tracer(self(), :first))
        |> Fil.attach(:second, tracer(self(), :second))
        |> Fil.attach(:first, tracer(self(), :replaced))

      assert [:first, :second] = Enum.map(disk.plugins, &elem(&1, 0))

      assert {:ok, _} =
               disk
               |> Fil.write!("a.txt", "content")
               |> Fil.stat()

      assert_received {:in, :replaced, :write}
      refute_received {:in, :first, _name}
    end

    test "detach/2 removes a plugin", %{disk: disk} do
      disk =
        disk
        |> Fil.attach(:trace, tracer(self(), :trace))
        |> Fil.detach(:trace)

      assert {:ok, _} = Fil.write(disk, "a.txt", "content")
      refute_received {:in, :trace, _name}
      assert Fil.detach(disk, :nope) == disk
    end

    test "per-call options are validated as before", %{disk: disk} do
      disk = Fil.attach(disk, :noop, fn op, next, _opts -> next.(op) end)

      assert_raise ArgumentError, ~r/unknown options \[:tenant\]/, fn ->
        Fil.read(disk, "a.txt", tenant: "acme")
      end
    end
  end

  describe "the chain" do
    test "a plugin can answer without the adapter", %{disk: disk} do
      disk =
        Fil.attach(disk, :cache, fn
          %Op{name: :read} = op, _next, _opts -> Op.put_result(op, {:ok, "cached"})
          op, next, _opts -> next.(op)
        end)

      assert Fil.read(disk, "never-written.txt") == {:ok, "cached"}
      refute Fil.exists?(disk, "never-written.txt")
    end

    test "errors come back through the chain and can be recovered", %{disk: disk} do
      disk =
        Fil.attach(disk, :default, fn op, next, _opts ->
          case next.(op) do
            %Op{name: :read, result: {:error, %Fil.NotFoundError{}}} = op -> Op.put_result(op, {:ok, ""})
            op -> op
          end
        end)

      assert Fil.read(disk, "missing.txt") == {:ok, ""}

      assert {:error, %Fil.NotFoundError{op: :stat, path: "missing.txt", reason: :enoent}} =
               Fil.stat(disk, "missing.txt")
    end

    test "plugins see errors with their context filled in", %{disk: disk} do
      test_pid = self()

      disk =
        Fil.attach(disk, :spy, fn op, next, _opts ->
          op = next.(op)
          send(test_pid, {:result, op.result})
          op
        end)

      assert {:error, error} = Fil.read(disk, "missing.txt")
      assert_received {:result, {:error, ^error}}
      assert %Fil.NotFoundError{op: :read, path: "missing.txt", disk: ^disk} = error
    end

    test "an error a plugin builds gets the context it left out", %{disk: disk} do
      disk =
        Fil.attach(disk, :read_only, fn
          %Op{name: :write} = op, _next, _opts ->
            Op.put_result(op, {:error, %Fil.AccessDeniedError{reason: :read_only}})

          op, next, _opts ->
            next.(op)
        end)

      assert {:error, error} = Fil.write(disk, "a.txt", "content")
      assert error == %Fil.AccessDeniedError{op: :write, path: "a.txt", disk: disk, reason: :read_only}
    end

    test "a plugin may return its own exception", %{disk: disk} do
      disk =
        Fil.attach(disk, :own, fn op, _next, _opts -> Op.put_result(op, {:error, %RuntimeError{message: "no"}}) end)

      assert Fil.read(disk, "a.txt") == {:error, %RuntimeError{message: "no"}}
    end

    test "an error that isn't an exception raises", %{disk: disk} do
      disk = Fil.attach(disk, :bare, fn op, _next, _opts -> Op.put_result(op, {:error, :enoent}) end)

      assert_raise ArgumentError, ~r/the plugin :bare returned \{:error, :enoent\}/, fn -> Fil.read(disk, "a.txt") end
    end

    test "errors name the caller's path, not a rewritten one", %{disk: disk} do
      tenant = fn op, next, _opts ->
        next.(%{op | path: "tenant/" <> op.path, dest: op.dest && "tenant/" <> op.dest})
      end

      disk = Fil.attach(disk, :tenant, tenant)

      assert {:error, %Fil.NotFoundError{path: "a.txt"} = error} = Fil.read(disk, "a.txt")

      assert {:ok, _} = Fil.write(error.disk, error.path, "content")

      assert error.disk
             |> Fil.ref(error.path)
             |> Fil.read() == {:ok, "content"}

      # Local reports a destination under a file with the destination's path, which is translated back too.
      assert {:error, %Fil.InvalidPathError{path: "a.txt/copy.txt", reason: :enotdir}} =
               Fil.cp(disk, "a.txt", "a.txt/copy.txt")
    end

    test "a rewritten path can't escape the disk root", %{disk: disk, tmp_dir: tmp_dir} do
      escape = fn op, next, _opts -> next.(%{op | path: "../" <> op.path, dest: op.dest && "../" <> op.dest}) end
      escaping = Fil.attach(disk, :escape, escape)

      assert {:error, %Fil.InvalidPathError{path: "a.txt", reason: :ebadpath}} =
               Fil.write(escaping, "a.txt", "content")

      refute tmp_dir
             |> Path.join("a.txt")
             |> File.exists?()

      assert {:ok, _} = Fil.write(disk, "a.txt", "content")
      assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Fil.cp(escaping, "a.txt", "b.txt")
    end

    test "a callback that doesn't return an op raises", %{disk: disk} do
      disk = Fil.attach(disk, :broken, fn _op, _next, _opts -> :oops end)

      assert_raise ArgumentError, ~r/the plugin :broken must return a %Fil.Op\{\}, got: :oops/, fn ->
        Fil.read(disk, "a.txt")
      end
    end

    test "a chain that ends without a result raises", %{disk: disk} do
      disk = Fil.attach(disk, :lazy, fn op, _next, _opts -> op end)

      assert_raise ArgumentError, ~r/the plugin :lazy returned an op without a result/, fn ->
        Fil.read(disk, "a.txt")
      end
    end

    test "copies within a disk are one operation with a destination", %{disk: disk} do
      test_pid = self()

      disk =
        Fil.attach(disk, :spy, fn op, next, _opts ->
          send(test_pid, {op.name, op.path, op.dest})
          next.(op)
        end)

      assert {:ok, _} = Fil.write(disk, "a.txt", "content")
      assert {:ok, ref} = Fil.cp(disk, "a.txt", "b.txt")

      assert ref.path == "b.txt"
      assert_received {:cp, "a.txt", "b.txt"}
    end

    test "a copy across disks runs each disk's plugins", %{disk: disk, tmp_dir: tmp_dir} do
      disk = Fil.attach(disk, :source, tracer(self(), :source))

      other =
        [adapter: Local, root: Path.join(tmp_dir, "other")]
        |> Fil.disk()
        |> Fil.attach(:dest, tracer(self(), :dest))

      assert {:ok, _} = Fil.write(disk, "a.txt", "content")

      assert {:ok, _} =
               disk
               |> Fil.ref("a.txt")
               |> Fil.rename(Fil.ref(other, "a.txt"))

      assert_received {:in, :source, :read}
      assert_received {:in, :dest, :write}
      assert_received {:in, :source, :rm}
    end

    test "a move across disks whose delete fails leaves the copy", %{disk: disk, tmp_dir: tmp_dir} do
      disk =
        Fil.attach(disk, :deny, fn
          %Op{name: :rm} = op, _next, _opts -> Op.put_result(op, {:error, %Fil.AccessDeniedError{reason: :eacces}})
          op, next, _opts -> next.(op)
        end)

      other = Fil.disk(adapter: Local, root: Path.join(tmp_dir, "other"))
      assert {:ok, _} = Fil.write(disk, "a.txt", "content")

      assert {:error, error} =
               disk
               |> Fil.ref("a.txt")
               |> Fil.rename(Fil.ref(other, "a.txt"))

      assert error == %Fil.AccessDeniedError{op: :rename, path: "a.txt", disk: disk, reason: :eacces}
      assert Fil.read(disk, "a.txt") == {:ok, "content"}
      assert Fil.read(other, "a.txt") == {:ok, "content"}
    end

    test "a plugin that changes the size of reads reports the same size from stat and ls", %{disk: disk} do
      doubled = Fil.PluginHelper.double_reads(disk, &(&1 * 2))

      {:ok, _} = Fil.write(doubled, "a.txt", "0123456789")

      assert {:ok, "00112233445566778899"} = Fil.read(doubled, "a.txt")
      assert {:ok, %Fil.Stat{size: 20}} = Fil.stat(doubled, "a.txt")
      assert {:ok, [%Fil.Ref{path: "a.txt", stat: %Fil.Stat{size: 20}}]} = Fil.ls(doubled)
    end
  end

  describe "Fil.Op content" do
    test "update_content and update_result transform iodata", %{disk: disk} do
      disk =
        Fil.attach(disk, :rot, fn
          %Op{name: :write} = op, next, _opts ->
            op
            |> Op.update_content(iodata: &:zlib.gzip/1)
            |> next.()

          %Op{name: :read} = op, next, _opts ->
            op
            |> next.()
            |> Op.update_result(iodata: &:zlib.gunzip/1)

          op, next, _opts ->
            next.(op)
        end)

      assert {:ok, _} = Fil.write(disk, "a.txt", ["Hello", [", ", "World"]])
      assert Fil.read(disk, "a.txt") == {:ok, "Hello, World"}

      assert disk
             |> Fil.detach(:rot)
             |> Fil.read("a.txt") == {:ok, :zlib.gzip("Hello, World")}
    end

    test "stream: alone gets content in memory as a stream of one chunk", %{disk: disk} do
      test = self()

      disk =
        Fil.attach(disk, :upcase, fn op, next, _opts ->
          op
          |> Op.update_content(
            stream:
              &Stream.map(&1, fn chunk ->
                send(test, {:chunk, chunk})
                String.upcase(chunk)
              end)
          )
          |> next.()
        end)

      assert {:ok, _} = Fil.write(disk, "a.txt", ["ab", "c"])
      assert_received {:chunk, "abc"}
      assert Fil.read(disk, "a.txt") == {:ok, "ABC"}
    end

    test "update_content transforms a stream lazily and drops its size", %{disk: disk} do
      test = self()

      stream =
        Stream.map(["ab", "", "cd"], fn chunk ->
          send(test, {:pulled, chunk})
          chunk
        end)

      op = %Op{disk: disk, name: :write, path: "a.txt", content: stream, options: [size: 4, content_type: "x"]}

      chunked = Op.update_content(op, stream: &Stream.map(&1, fn chunk -> String.upcase(chunk) end))
      refute_received {:pulled, _chunk}
      assert chunked.options == [content_type: "x"]
      assert Enum.to_list(chunked.content) == ["AB", "CD"]

      streamed = Op.update_content(op, iodata: &String.reverse/1, stream: &Stream.map(&1, fn c -> [c, "."] end))

      assert streamed.content
             |> Enum.to_list()
             |> IO.iodata_to_binary() == "ab.cd."

      collected = Op.update_content(op, iodata: &String.reverse/1)
      assert collected.content == "dcba"
      assert collected.options == [content_type: "x"]

      # The content stays the same, and so does its size.
      materialized = Op.materialize(op)
      assert materialized.content == "abcd"
      assert materialized.options == [size: 4, content_type: "x"]
    end

    test "a stream of another size than :size raises, whatever the plugins do with it", %{disk: disk} do
      stream = Stream.map(["he", "llo"], & &1)

      updates = [materialized: &Op.materialize/1, streamed: &Op.update_content(&1, stream: fn chunks -> chunks end)]

      for {name, update} <- updates do
        plugged =
          Fil.attach(disk, name, fn op, next, _opts ->
            op
            |> update.()
            |> next.()
          end)

        path = "#{name}.txt"

        assert_raise ArgumentError, "the content has 5 bytes, but the :size option is 6", fn ->
          Fil.write(plugged, path, stream, size: 6)
        end

        refute Fil.exists?(plugged, path)
        assert {:ok, _} = Fil.write(plugged, path, stream, size: 5)
      end
    end

    test "a plugin that replaces a stream drops the size Fil found for it", %{disk: disk, tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "a.txt")
      File.write!(path, "content")
      test = self()

      # The plugin sets the content itself and leaves the options alone, so it sees the size of the file.
      replacing =
        Fil.attach(disk, :replace, fn op, next, _opts ->
          send(test, {:size, Op.get_option(op, :size)})
          next.(%{op | content: Stream.map(["replaced"], & &1)})
        end)

      assert {:ok, _} = Fil.write(replacing, "a.txt", File.stream!(path, 2))
      assert_received {:size, 7}
      assert Fil.read(disk, "a.txt") == {:ok, "replaced"}

      # A size the caller declared stays, and the replaced stream is checked against it.
      assert_raise ArgumentError, "the content has more than 7 bytes, but the :size option is 7", fn ->
        Fil.write(replacing, "b.txt", File.stream!(path, 2), size: 7)
      end
    end

    test "a read plugin that transforms the content drops the content type the adapter found" do
      Fil.Adapter.Memory.checkout()
      source = Fil.disk(adapter: Fil.Adapter.Memory, root: "source")
      copies = Fil.disk(adapter: Fil.Adapter.Memory, root: "copies")
      assert {:ok, _} = Fil.write(source, "a.txt", "content", content_type: "text/plain")

      upcasing =
        Fil.attach(source, :upcase, fn op, next, _opts ->
          op
          |> next.()
          |> Op.update_result(stream: &Stream.map(&1, fn chunk -> String.upcase(chunk) end))
        end)

      assert {:ok, copy} = Fil.cp(upcasing, "a.txt", Fil.ref(copies, "a.txt"))
      assert Fil.read(copy) == {:ok, "CONTENT"}
      assert {:ok, %Fil.Stat{content_type: nil}} = Fil.stat(copy)

      # A scan keeps the bytes, so the content type stays.
      scanning =
        Fil.attach(source, :scan, fn op, next, _opts ->
          op
          |> next.()
          |> Op.scan_result(nil, fn _chunk, acc -> acc end, fn _acc -> :ok end)
        end)

      assert {:ok, copy} = Fil.cp(scanning, "a.txt", Fil.ref(copies, "b.txt"))
      assert {:ok, %Fil.Stat{content_type: "text/plain"}} = Fil.stat(copy)
    end

    test "a Fil error a read transform raises is the read's error", %{disk: disk, tmp_dir: tmp_dir} do
      tampered = fn _content -> raise %Fil.ChecksumMismatchError{reason: :tampered} end

      checking =
        Fil.attach(disk, :check, fn
          %Op{name: :read} = op, next, _opts ->
            op
            |> next.()
            |> Op.update_result(iodata: tampered, stream: &Stream.map(&1, tampered))

          op, next, _opts ->
            next.(op)
        end)

      {:ok, _} = Fil.write(checking, "a.txt", "content")

      # Iodata: returned as an error, with the context filled in.
      assert {:error, %Fil.ChecksumMismatchError{op: :read, path: "a.txt", reason: :tampered} = error} =
               Fil.read(checking, "a.txt")

      assert error.disk == checking

      # A stream: raised when it's read, with the context filled in.
      assert {:ok, stream} = Fil.stream(checking, "a.txt")
      error = assert_raise Fil.ChecksumMismatchError, fn -> Enum.to_list(stream) end
      assert {error.op, error.path, error.disk} == {:read, "a.txt", checking}

      # A copy across disks streams, and returns the source's error.
      other = Fil.disk(adapter: Local, root: Path.join(tmp_dir, "other"))

      assert {:error, %Fil.ChecksumMismatchError{op: :cp, path: "a.txt", reason: :tampered}} =
               Fil.cp(checking, "a.txt", Fil.ref(other, "a.txt"))

      refute Fil.exists?(other, "a.txt")
    end

    test "a Fil error a plugin raises in its callback propagates, on a write as on a read", %{disk: disk} do
      denying =
        Fil.attach(disk, :deny, fn _op, _next, _opts -> raise %Fil.AccessDeniedError{reason: :read_only} end)

      assert_raise Fil.AccessDeniedError, fn -> Fil.write(denying, "a.txt", "content") end
      assert_raise Fil.AccessDeniedError, fn -> Fil.write(denying, "a.txt", Stream.map(["content"], & &1)) end
      assert_raise Fil.AccessDeniedError, fn -> Fil.read(denying, "a.txt") end
    end

    test "a Fil error a write transform raises is the write's result", %{disk: disk} do
      rejected = fn _content -> raise %Fil.InvalidContentError{reason: :rejected} end

      rejecting =
        Fil.attach(disk, :reject, fn
          %Op{name: :write} = op, next, _opts ->
            op
            |> Op.update_content(iodata: rejected, stream: rejected)
            |> next.()

          op, next, _opts ->
            next.(op)
        end)

      materializing =
        Fil.attach(disk, :materialize, fn
          %Op{name: :write} = op, next, _opts ->
            op
            |> Op.materialize()
            |> next.()

          op, next, _opts ->
            next.(op)
        end)

      assert {:error, %Fil.InvalidContentError{op: :write, path: "a.txt", reason: :rejected}} =
               Fil.write(rejecting, "a.txt", "content")

      failing = Stream.map([1], fn _chunk -> raise %Fil.UnavailableError{reason: :timeout} end)

      assert {:error, %Fil.UnavailableError{op: :write, path: "a.txt", reason: :timeout}} =
               Fil.write(materializing, "a.txt", failing)

      refute Fil.exists?(disk, "a.txt")
    end

    test "other exceptions in a read transform propagate", %{disk: disk} do
      failing =
        Fil.attach(disk, :fail, fn
          %Op{name: :read} = op, next, _opts ->
            op
            |> next.()
            |> Op.update_result(iodata: fn _content -> raise "a bug" end)

          op, next, _opts ->
            next.(op)
        end)

      {:ok, _} = Fil.write(failing, "a.txt", "content")

      assert_raise RuntimeError, "a bug", fn -> Fil.read(failing, "a.txt") end
    end

    test "update_content passes iodata to a stream transform as one chunk", %{disk: disk} do
      op = %Op{disk: disk, name: :write, path: "a.txt", content: ["ab", "cd"], options: [size: 4]}

      streamed = Op.update_content(op, stream: &Stream.map(&1, fn chunk -> [chunk, "!"] end))
      assert IO.iodata_to_binary(streamed.content) == "abcd!"
      assert streamed.options == []
    end

    test "update_result transforms a streamed read when it's read", %{disk: disk} do
      test = self()

      stream =
        Stream.map(["ab", "cd"], fn chunk ->
          send(test, {:pulled, chunk})
          chunk
        end)

      op = %Op{disk: disk, name: :read, path: "a.txt", streaming: true, result: {:ok, stream}}

      assert {:ok, chunked} = Op.update_result(op, stream: &Stream.map(&1, fn chunk -> String.upcase(chunk) end)).result
      assert {:ok, collected} = Op.update_result(op, iodata: &String.reverse/1).result
      refute_received {:pulled, _chunk}

      assert Enum.to_list(chunked) == ["AB", "CD"]
      assert Enum.to_list(collected) == ["dcba"]
      assert_received {:pulled, "ab"}
    end

    test "stream: gets no chunks for empty content, in memory or a stream", %{disk: disk} do
      marking = &Stream.map(&1, fn chunk -> [chunk, "!"] end)

      for content <- ["", [], Stream.map([""], & &1)] do
        op = %Op{disk: disk, name: :write, path: "a.txt", content: content}
        written = Op.update_content(op, stream: marking)
        assert Fil.Support.Content.to_binary(written.content) == ""

        read = %Op{disk: disk, name: :read, path: "a.txt", streaming: true, result: {:ok, content}}
        assert {:ok, result} = Op.update_result(read, stream: marking).result
        assert Fil.Support.Content.to_binary(result) == ""
      end
    end

    test "binary: and chunk: from 0.1 are unknown transforms", %{disk: disk} do
      op = %Op{disk: disk, name: :write, path: "a.txt", content: "abc"}

      assert_raise ArgumentError, "unknown transforms [:binary], expected :iodata or :stream", fn ->
        Op.update_content(op, binary: &String.upcase/1)
      end

      assert_raise ArgumentError, "unknown transforms [:chunk], expected :iodata or :stream", fn ->
        Op.update_content(op, chunk: &String.upcase/1)
      end
    end

    test "other operations are left alone, but the transforms are still checked", %{disk: disk} do
      op = %Op{disk: disk, name: :stat, path: "a.txt"}

      assert Op.update_content(op, iodata: &String.upcase/1) == op
      assert Op.update_result(op, iodata: &String.upcase/1) == op
      assert Op.materialize(op) == op

      assert_raise ArgumentError, ~r/at least one of :iodata or :stream/, fn -> Op.update_content(op, []) end
      assert_raise ArgumentError, ~r/unknown transforms \[:lines\]/, fn -> Op.update_content(op, lines: & &1) end
      assert_raise ArgumentError, ~r/1-arity function/, fn -> Op.update_result(op, iodata: :nope) end
    end

    test "the transforms are checked before the content", %{disk: disk} do
      op = %Op{disk: disk, name: :read, path: "a.txt", result: {:ok, :not_iodata}}

      assert_raise ArgumentError, ~r/at least one of/, fn -> Op.update_result(op, []) end
    end
  end

  describe "Fil.Op scans" do
    # Collects the chunks it sees and sends them to the test when the content ends.
    defp collecting(test) do
      {fn chunk, seen -> [chunk | seen] end, fn seen -> send(test, {:scanned, Enum.reverse(seen)}) end}
    end

    test "scan_content reads content in memory right away and leaves it as it is", %{disk: disk} do
      {fun, done} = collecting(self())
      op = %Op{disk: disk, name: :write, path: "a.txt", content: ["ab", ["cd"]], options: [size: 4]}

      assert Op.scan_content(op, [], fun, done) == op
      assert_received {:scanned, ["abcd"]}

      # Empty content never reaches the function, but always the end.
      assert Op.scan_content(%{op | content: [], options: []}, [], fun, done).content == []
      assert_received {:scanned, []}
    end

    test "scan_content reads a stream lazily, chunk by chunk, and keeps its size", %{disk: disk} do
      test = self()
      {_fun, done} = collecting(test)

      stream =
        Stream.map(["ab", "", "cd"], fn chunk ->
          send(test, {:pulled, chunk})
          chunk
        end)

      op = %Op{disk: disk, name: :write, path: "a.txt", content: stream, options: [size: 4]}

      fun = fn chunk, seen ->
        send(test, {:seen, chunk})
        [chunk | seen]
      end

      scanned = Op.scan_content(op, [], fun, done)
      refute_received {:pulled, _chunk}
      assert scanned.options == [size: 4]

      # Each chunk is seen before it's passed on, and each reading starts again from the start.
      for _pass <- 1..2 do
        assert Enum.to_list(scanned.content) == ["ab", "cd"]
        assert {:messages, messages} = Process.info(self(), :messages)
        seen = for {:seen, chunk} <- messages, do: chunk
        assert seen == ["ab", "cd"]
        assert_received {:scanned, ["ab", "cd"]}
        flush()
      end
    end

    test "scan_content keeps the size Fil found for a stream", %{disk: disk, tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "a.txt")
      File.write!(path, "content")
      test = self()

      scanning =
        disk
        |> Fil.attach(:scan, fn op, next, _opts ->
          op
          |> Op.scan_content(0, fn chunk, size -> size + byte_size(chunk) end, &send(test, {:scanned, &1}))
          |> next.()
        end)
        |> Fil.attach(:spy, fn op, next, _opts ->
          send(test, {:size, Op.get_option(op, :size)})
          next.(op)
        end)

      assert {:ok, _} = Fil.write(scanning, "a.txt", File.stream!(path, 2))
      assert_received {:size, 7}
      assert_received {:scanned, 7}
      assert Fil.read(disk, "a.txt") == {:ok, "content"}
    end

    test "a Fil error raised from scan_content is the write's result", %{disk: disk} do
      reject = fn _chunk, _acc -> raise %Fil.InvalidContentError{reason: :rejected} end
      reject_at_end = fn _acc -> raise %Fil.InvalidContentError{reason: :at_end} end

      for {fun, done, reason} <- [
            {reject, &Function.identity/1, :rejected},
            {fn _c, acc -> acc end, reject_at_end, :at_end}
          ],
          content <- ["content", Stream.map(["con", "tent"], & &1)] do
        rejecting =
          Fil.attach(disk, :reject, fn op, next, _opts ->
            op
            |> Op.scan_content(nil, fun, done)
            |> next.()
          end)

        assert {:error, %Fil.InvalidContentError{op: :write, path: "a.txt", reason: ^reason} = error} =
                 Fil.write(rejecting, "a.txt", content)

        assert error.disk == rejecting
      end

      refute Fil.exists?(disk, "a.txt")

      # Anything else is a bug and propagates.
      failing =
        Fil.attach(disk, :fail, fn op, next, _opts ->
          op
          |> Op.scan_content(nil, fn _c, _a -> raise "a bug" end)
          |> next.()
        end)

      assert_raise RuntimeError, "a bug", fn -> Fil.write(failing, "a.txt", "content") end
    end

    test "scan_result reads a read's content, and a Fil error it raises is the read's", %{disk: disk} do
      test = self()
      {fun, done} = collecting(test)

      scanning =
        Fil.attach(disk, :scan, fn
          %Op{name: :read} = op, next, _opts ->
            op
            |> next.()
            |> Op.scan_result([], fun, done)

          op, next, _opts ->
            next.(op)
        end)

      {:ok, _} = Fil.write(disk, "a.txt", "content")

      assert Fil.read(scanning, "a.txt") == {:ok, "content"}
      assert_received {:scanned, ["content"]}

      assert {:ok, stream} = Fil.stream(scanning, "a.txt")
      refute_received {:scanned, _seen}
      assert Enum.join(stream) == "content"
      assert_received {:scanned, ["content"]}

      # A missing file stays an error.
      assert {:error, %Fil.NotFoundError{}} = Fil.read(scanning, "nope.txt")

      rejecting =
        Fil.attach(disk, :reject, fn
          %Op{name: :read} = op, next, _opts ->
            op
            |> next.()
            |> Op.scan_result(nil, fn _chunk, _acc -> raise %Fil.InvalidContentError{reason: :pii} end)

          op, next, _opts ->
            next.(op)
        end)

      assert {:error, %Fil.InvalidContentError{op: :read, path: "a.txt", reason: :pii}} = Fil.read(rejecting, "a.txt")

      assert {:ok, stream} = Fil.stream(rejecting, "a.txt")
      error = assert_raise Fil.InvalidContentError, fn -> Enum.to_list(stream) end
      assert {error.op, error.path, error.disk} == {:read, "a.txt", rejecting}
    end

    test "scan_result on a ranged read scans the part the caller gets", %{disk: disk} do
      {fun, done} = collecting(self())

      scanning =
        Fil.attach(disk, :scan, fn
          %Op{name: :read} = op, next, _opts ->
            op
            |> next.()
            |> Op.scan_result([], fun, done)

          op, next, _opts ->
            next.(op)
        end)

      {:ok, _} = Fil.write(disk, "a.txt", "hello world")

      assert Fil.read(scanning, "a.txt", offset: 6, length: 5) == {:ok, "world"}
      assert_received {:scanned, ["world"]}

      assert {:ok, stream} = Fil.stream(scanning, "a.txt", offset: 6)
      assert Enum.join(stream) == "world"
      assert_received {:scanned, ["world"]}
    end

    test "scan_result's end runs only when the stream is read to the end", %{disk: disk} do
      {fun, done} = collecting(self())

      scanning =
        Fil.attach(disk, :scan, fn
          %Op{name: :read} = op, next, _opts ->
            op
            |> next.()
            |> Op.scan_result([], fun, done)

          op, next, _opts ->
            next.(op)
        end)

      {:ok, _} = Fil.write(disk, "a.txt", :binary.copy("a", 200_000))
      assert {:ok, stream} = Fil.stream(scanning, "a.txt")

      assert [_first] = Enum.take(stream, 1)
      refute_received {:scanned, _seen}
    end

    test "other operations are left alone", %{disk: disk} do
      fun = fn _chunk, _acc -> raise "never called" end
      op = %Op{disk: disk, name: :stat, path: "a.txt", result: {:ok, %Fil.Stat{type: :regular}}}

      assert Op.scan_content(op, nil, fun) == op
      assert Op.scan_result(op, nil, fun) == op
    end
  end

  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end

  test "a type: on a stat is checked against a plugin's answer", %{disk: disk} do
    assert {:ok, _} = Fil.write(disk, "top.txt", "x")
    disk = Fil.attach(disk, :directories, fn op, _next, _opts -> %{op | result: {:ok, %Fil.Stat{type: :directory}}} end)

    refute Fil.regular?(disk, "top.txt")

    assert {:error, %Fil.NotFoundError{op: :stat, path: "top.txt", reason: :eisdir}} =
             Fil.stat(disk, "/top.txt", type: :regular)
  end
end
