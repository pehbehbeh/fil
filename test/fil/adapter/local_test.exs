defmodule Fil.Adapter.LocalTest do
  alias Fil.Adapter.Local

  use Fil.AdapterCase, async: true

  @as_root System.cmd("id", ["-u"], env: []) == {"0\n", 0}

  def fil_disk(%{tmp_dir: tmp_dir}) do
    [adapter: Local, root: Path.join(tmp_dir, "primary")]
    |> Fil.disk()
    |> Fil.Plugin.URL.attach(base_url: "http://localhost/storage", secret: "test-secret-of-at-least-32-bytes")
  end

  def fil_nested_disk(%{tmp_dir: tmp_dir}), do: Fil.disk(adapter: Local, root: Path.join(tmp_dir, "primary/nested"))

  describe "stream/2" do
    test "reads the file in chunks of 64 KiB, also a part of it", %{disk: disk} do
      content = :crypto.strong_rand_bytes(200_000)
      assert {:ok, _} = Fil.write(disk, "big.bin", content)

      assert disk
             |> Fil.stream!("big.bin")
             |> Enum.map(&byte_size/1) == [65_536, 65_536, 65_536, 3_392]

      part = Fil.stream!(disk, "big.bin", offset: 1_000, length: 140_000)
      assert Enum.map(part, &byte_size/1) == [65_536, 65_536, 8_928]
      assert Enum.join(part) == binary_part(content, 1_000, 140_000)
    end

    @tag skip: if(File.exists?("/proc/self/status"), do: false, else: "needs Linux's /proc")
    test "returns an error for a file that can't seek, also for a range" do
      disk = Fil.disk(adapter: Local, root: "/proc/self")

      assert {:error, %Fil.UnknownError{reason: :einval, op: :read, path: "status", disk: ^disk}} =
               Fil.stream(disk, "status")

      assert {:error, %Fil.UnknownError{reason: :einval, op: :read, path: "status", disk: ^disk}} =
               Fil.read(disk, "status", offset: 1, length: 5)
    end
  end

  describe "same storage" do
    test "compares the expanded root" do
      relative = Fil.disk(adapter: Local, root: "priv/storage")

      assert Fil.Disk.same_storage?(relative, Fil.disk(adapter: Local, root: Path.expand("priv/storage")))
      refute Fil.Disk.same_storage?(relative, Fil.disk(adapter: Local, root: "priv/other"))
    end
  end

  describe "overlapping roots" do
    test "follows a symlinked root, also to a file that doesn't exist yet", %{tmp_dir: tmp_dir} do
      real_root = Path.join(tmp_dir, "real")
      link_root = Path.join(tmp_dir, "link")
      real = Fil.disk(adapter: Local, root: real_root)
      precious = Fil.write!(real, "sub/x.txt", "precious")

      real_root
      |> Path.join("sub")
      |> File.ln_s!(link_root)

      linked = Fil.disk(adapter: Local, root: link_root)
      missing = Fil.ref(real, "sub/new/y.txt")

      for copy_or_move <- [&Fil.cp/3, &Fil.rename/3] do
        linked_precious = Fil.ref(linked, "x.txt")
        assert {:ok, _} = copy_or_move.(linked_precious, precious, [])
        assert Fil.read(precious) == {:ok, "precious"}

        linked_missing = Fil.ref(linked, "new/y.txt")
        assert {:error, %Fil.NotFoundError{}} = copy_or_move.(missing, linked_missing, [])
        refute Fil.exists?(real, "sub/new")
      end
    end

    test "a move of a symlink onto its target on another disk replaces the target with the link", %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "a")
      disk = Fil.disk(adapter: Local, root: root)
      other = Fil.disk(adapter: Local, root: Path.join(tmp_dir, "b"))
      target = Fil.write!(other, "target.txt", "target")
      File.mkdir_p!(root)

      tmp_dir
      |> Path.join("b/target.txt")
      |> File.ln_s!(Path.join(root, "link.txt"))

      link = Fil.ref(disk, "link.txt")

      assert Fil.rename(link, target) == {:ok, target}
      refute Fil.exists?(link)
      assert Fil.read(target) == {:ok, "target"}
    end

    test "follows a relative symlink with `..` from where it points", %{tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "a")
      up = Path.join(root, "up")

      root
      |> Path.join("b")
      |> File.mkdir_p!()

      File.ln_s!("b/..", up)
      disk = Fil.disk(adapter: Local, root: root)
      other = Fil.disk(adapter: Local, root: up)
      precious = Fil.write!(disk, "x.txt", "precious")
      through_link = Fil.ref(other, "x.txt")

      assert {:ok, _} = Fil.rename(through_link, precious)
      assert Fil.read(precious) == {:ok, "precious"}
    end
  end

  describe "init/1" do
    test "defaults the root to the current directory at build time" do
      {:ok, state} = Local.init([])

      assert state.root == File.cwd!()
    end

    test "expands a relative root once" do
      {:ok, state} = Local.init(root: "priv/storage")

      assert state.root == Path.expand("priv/storage")
    end

    test "rejects a root that is not a path" do
      assert {:error, %NimbleOptions.ValidationError{key: :root}} = Local.init(root: :nope)

      assert_raise ArgumentError, ~r/invalid value for :root option: expected string/, fn ->
        Fil.disk(adapter: Local, root: :nope)
      end
    end

    test "rejects an option nobody knows" do
      assert_raise ArgumentError, ~r/unknown options \[:rooot\]/, fn ->
        Fil.disk(adapter: Local, rooot: "/tmp")
      end
    end
  end

  describe "the jail" do
    test "applies when the adapter is called directly", %{tmp_dir: tmp_dir} do
      {:ok, state} = Local.init(root: tmp_dir)

      assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Local.read(state, "../../etc/passwd", [])
      assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Local.write(state, "../escape.txt", "x", [])

      refute tmp_dir
             |> Path.join("../escape.txt")
             |> File.exists?()
    end

    test "does not confuse a sibling directory with the root", %{tmp_dir: tmp_dir} do
      {:ok, state} = Local.init(root: Path.join(tmp_dir, "root"))

      tmp_dir
      |> Path.join("root-sibling")
      |> File.mkdir_p!()

      tmp_dir
      |> Path.join("root-sibling/secret.txt")
      |> File.write!("secret")

      assert {:error, %Fil.InvalidPathError{reason: :ebadpath}} = Local.read(state, "../root-sibling/secret.txt", [])
    end

    test "lets every path through when the root is /", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "a.txt", "content")
      slash_disk = Fil.disk(adapter: Local, root: "/")
      path = String.trim_leading(tmp_dir, "/") <> "/primary/a.txt"

      assert Fil.read(slash_disk, path) == {:ok, "content"}
      assert {:ok, %Fil.Stat{type: :directory}} = Fil.stat(slash_disk, ".")
    end
  end

  describe "names with control characters, stored by other programs," do
    setup %{disk: disk, tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "primary")
      bad_dir = Path.join(root, "bad\ndir")
      File.mkdir_p!(bad_dir)

      root
      |> Path.join("a\nb.txt")
      |> File.write!("newline")

      bad_dir
      |> Path.join("c.txt")
      |> File.write!("below")

      assert {:ok, _} = Fil.write(disk, "ok/c.txt", "fine")
      :ok
    end

    test "are left out of listings", %{disk: disk} do
      assert {:ok, [ok]} = Fil.ls(disk)
      assert ok.path == "ok"
      assert {:ok, [c]} = Fil.ls(disk, ".", recursive: true)
      assert c.path == "ok/c.txt"
    end

    test "are left out of wildcard results, which keep the other matches", %{disk: disk} do
      assert {:ok, [c]} = Fil.wildcard(disk, "*/c.txt")
      assert c.path == "ok/c.txt"
      assert {:ok, [c]} = Fil.wildcard(disk, "**/*.txt")
      assert c.path == "ok/c.txt"
    end
  end

  describe "writes" do
    test "leave no temporary files behind", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "nested/a.txt", "content")

      leftovers =
        Path.join(tmp_dir, "primary/nested")
        |> File.ls!()
        |> Enum.filter(&String.contains?(&1, ".fil-"))

      assert leftovers == []
    end

    test "hide the temporary file of a streamed write from listings", %{disk: disk, tmp_dir: tmp_dir} do
      test = self()

      stream =
        Stream.map([:first, :second], fn
          :first ->
            "first"

          :second ->
            send(test, {:writing, self()})

            receive do
              :go -> "second"
            end
        end)

      task = Task.async(fn -> Fil.write(disk, "inbox/a.txt", stream) end)
      assert_receive {:writing, writer}

      inbox = Path.join(tmp_dir, "primary/inbox")
      assert [".fil-" <> _suffix] = File.ls!(inbox)
      assert Fil.ls(disk, "inbox") == {:ok, []}
      assert Fil.ls(disk, ".", recursive: true) == {:ok, []}

      send(writer, :go)
      assert {:ok, _} = Task.await(task)
      assert {:ok, [written]} = Fil.ls(disk, "inbox")
      assert written.path == "inbox/a.txt"
      assert File.ls!(inbox) == ["a.txt"]
    end

    test "that fail remove the directories they created, and only those", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "kept/x.txt", "x")
      failing = Stream.map([1, 2], fn _chunk -> raise "the upload broke off" end)

      assert_raise RuntimeError, fn -> Fil.write(disk, "kept/new/deeper/a.txt", failing) end
      assert_raise RuntimeError, fn -> Fil.write(disk, "fresh/a.txt", failing, if_exists: :error) end

      root = Path.join(tmp_dir, "primary")
      assert File.ls!(root) == ["kept"]

      assert root
             |> Path.join("kept")
             |> File.ls!() == ["x.txt"]
    end

    test "over a file keep its permissions without setuid and setgid, like File.write/2", %{
      disk: disk,
      tmp_dir: tmp_dir
    } do
      assert {:ok, _} = Fil.write(disk, "run.sh", "old")
      run = Path.join(tmp_dir, "primary/run.sh")

      # No umask gives a new file execute bits, so a write that drops the mode can't pass by chance.
      for {before, kept} <- [{0o700, 0o700}, {0o6750, 0o750}], content <- ["new", Stream.map(["streamed"], & &1)] do
        File.chmod!(run, before)
        assert {:ok, _} = Fil.write(disk, "run.sh", content)
        assert %File.Stat{mode: mode} = File.stat!(run)
        assert Bitwise.band(mode, 0o7777) == kept
      end
    end

    test "copies and moves that fail remove the directories they created", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "kept/x.txt", "x")

      assert {:error, %Fil.NotFoundError{}} = Fil.cp(disk, "nope.txt", "kept/new/a.txt")
      assert {:error, %Fil.NotFoundError{}} = Fil.rename(disk, "nope.txt", "fresh/deeper/a.txt")
      assert {:error, %Fil.NotFoundError{}} = Fil.cp(disk, "nope.txt", "fresh/a.txt", if_exists: :error)
      assert {:error, %Fil.NotFoundError{}} = Fil.rename(disk, "nope.txt", "fresh/a.txt", if_exists: :error)

      root = Path.join(tmp_dir, "primary")

      assert root
             |> File.ls!()
             |> Enum.sort() == ["kept"]

      assert root
             |> Path.join("kept")
             |> File.ls!() == ["x.txt"]
    end

    test "under a file create no directories", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "file.txt", "content")

      assert {:error, %Fil.InvalidPathError{reason: :enotdir}} = Fil.write(disk, "file.txt/deeper/child.txt", "x")

      assert tmp_dir
             |> Path.join("primary")
             |> File.ls!() == ["file.txt"]
    end

    test "are atomic: readers see the old file until the new one is complete", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "atomic.txt", "old")
      test = self()

      stream =
        Stream.map([:first, :second], fn
          :first ->
            "new "

          :second ->
            send(test, {:writing, self()})

            receive do
              :go -> "content"
            end
        end)

      task = Task.async(fn -> Fil.write(disk, "atomic.txt", stream) end)
      assert_receive {:writing, writer}, 1_000

      assert Fil.read(disk, "atomic.txt") == {:ok, "old"}
      assert {:ok, %Fil.Stat{size: 3}} = Fil.stat(disk, "atomic.txt")

      send(writer, :go)
      assert {:ok, _} = Task.await(task)
      assert Fil.read(disk, "atomic.txt") == {:ok, "new content"}
    end

    test "copies over a file replace it instead of writing into it", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "source.txt", "new content")
      assert {:ok, _} = Fil.write(disk, "target.txt", "old content")

      {:ok, reader} =
        tmp_dir
        |> Path.join("primary/target.txt")
        |> :file.open([:read, :raw, :binary])

      try do
        assert {:ok, _} = Fil.cp(disk, "source.txt", "target.txt")

        # A reader that opened the file before the copy keeps the old one, which a copy into the file would truncate.
        assert :file.pread(reader, 0, 100) == {:ok, "old content"}
        assert Fil.read(disk, "target.txt") == {:ok, "new content"}
      after
        :file.close(reader)
      end
    end
  end

  describe "copies and moves with if_exists: :error" do
    test "that fail leave no temporary files behind", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "source.txt", "source")
      assert {:ok, _} = Fil.write(disk, "kept/taken.txt", "taken")

      assert {:error, %Fil.AlreadyExistsError{reason: :eexist}} =
               Fil.cp(disk, "source.txt", "kept/taken.txt", if_exists: :error)

      assert {:error, %Fil.InvalidPathError{reason: :enotdir, path: "source.txt/deeper/copy.txt"}} =
               Fil.cp(disk, "source.txt", "source.txt/deeper/copy.txt", if_exists: :error)

      root = Path.join(tmp_dir, "primary")

      assert root
             |> File.ls!()
             |> Enum.sort() == ["kept", "source.txt"]

      assert root
             |> Path.join("kept")
             |> File.ls!() == ["taken.txt"]
    end

    test "onto a directory or from a directory are :eisdir", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "source.txt", "source")
      assert {:ok, _} = Fil.write(disk, "dir/file.txt", "content")

      assert {:error, %Fil.InvalidPathError{reason: :eisdir, path: "dir"}} =
               Fil.cp(disk, "source.txt", "dir", if_exists: :error)

      assert {:error, %Fil.InvalidPathError{reason: :eisdir, path: "dir"}} =
               Fil.rename(disk, "source.txt", "dir", if_exists: :error)

      assert {:error, %Fil.InvalidPathError{reason: :eisdir, path: "dir"}} =
               Fil.cp(disk, "dir", "copy", if_exists: :error)

      assert Fil.read(disk, "source.txt") == {:ok, "source"}
    end

    test "move a directory onto neither a file nor a directory with files", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "dir/file.txt", "content")
      assert {:ok, _} = Fil.write(disk, "taken.txt", "taken")
      assert {:ok, _} = Fil.write(disk, "full/other.txt", "other")

      assert {:error, %Fil.AlreadyExistsError{op: :rename, path: "taken.txt"}} =
               Fil.rename(disk, "dir", "taken.txt", if_exists: :error)

      assert {:error, %Fil.AlreadyExistsError{op: :rename, path: "full"}} =
               Fil.rename(disk, "dir", "full", if_exists: :error)

      assert Fil.read(disk, "dir/file.txt") == {:ok, "content"}
      assert Fil.read(disk, "taken.txt") == {:ok, "taken"}
      assert Fil.read(disk, "full/other.txt") == {:ok, "other"}
    end

    test "that can't remove the source remove the destination again", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "locked/a.txt", "a")

      locked = Path.join(tmp_dir, "primary/locked")
      File.chmod!(locked, 0o555)
      on_exit(fn -> File.chmod(locked, 0o755) end)

      assert {:error, %Fil.AccessDeniedError{op: :rename, path: "locked/a.txt"}} =
               Fil.rename(disk, "locked/a.txt", "b.txt", if_exists: :error)

      assert Fil.read(disk, "locked/a.txt") == {:ok, "a"}
      refute Fil.exists?(disk, "b.txt")
    end

    test "that run at the same time leave no temporary files behind", %{disk: disk, tmp_dir: tmp_dir} do
      for i <- 1..8, do: assert({:ok, _} = Fil.write(disk, "sources/#{i}.txt", "#{i}"))

      1..8
      |> Task.async_stream(fn i -> Fil.cp(disk, "sources/#{i}.txt", "target/a.txt", if_exists: :error) end)
      |> Stream.run()

      assert tmp_dir
             |> Path.join("primary/target")
             |> File.ls!() == ["a.txt"]
    end

    test "keep the source's permissions, like File.cp/2", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "run.sh", "echo")

      root = Path.join(tmp_dir, "primary")
      source = Path.join(root, "run.sh")
      copy = Path.join(root, "copies/run.sh")
      File.chmod!(source, 0o750)

      assert {:ok, _} = Fil.cp(disk, "run.sh", "copies/run.sh", if_exists: :error)
      assert %File.Stat{mode: mode} = File.stat!(copy)
      assert Bitwise.band(mode, 0o7777) == 0o750
    end

    test "move a symlink, not its target", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "target.txt", "target")

      root = Path.join(tmp_dir, "primary")
      link = Path.join(root, "link")
      moved = Path.join(root, "moved")
      File.ln_s!("target.txt", link)

      assert {:ok, _} = Fil.rename(disk, "link", "moved", if_exists: :error)
      assert File.read_link(moved) == {:ok, "target.txt"}
      assert File.lstat(link) == {:error, :enoent}
      assert Fil.read(disk, "moved") == {:ok, "target"}
      assert Fil.read(disk, "target.txt") == {:ok, "target"}
    end

    test "move a directory as before", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "dir/file.txt", "content")
      assert {:ok, _} = Fil.rename(disk, "dir", "moved/dir", if_exists: :error)
      assert Fil.read(disk, "moved/dir/file.txt") == {:ok, "content"}
      refute Fil.exists?(disk, "dir")
    end

    test "onto the same file find it there", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "a.txt", "a")

      assert {:error, %Fil.AlreadyExistsError{op: :cp, path: "a.txt"}} =
               Fil.cp(disk, "a.txt", "a.txt", if_exists: :error)

      assert {:error, %Fil.AlreadyExistsError{op: :rename, path: "a.txt"}} =
               Fil.rename(disk, "a.txt", "a.txt", if_exists: :error)

      assert Fil.read(disk, "a.txt") == {:ok, "a"}
    end
  end

  describe "stat/1" do
    test "stores no content type", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "a.txt", "hello", content_type: "text/plain")
      assert {:ok, %Fil.Stat{content_type: nil}} = Fil.stat(disk, "a.txt")
    end

    test "computes any checksum from the file, not only the one it was written with", %{disk: disk} do
      content = :crypto.strong_rand_bytes(200_000)
      checksum = Base.encode64(<<:erlang.crc32(content)::32>>)

      assert {:ok, _} = Fil.write(disk, "big.bin", content, checksum: :sha256)
      assert {:ok, %Fil.Stat{checksum: {:crc32, ^checksum}}} = Fil.stat(disk, "big.bin", checksum: :crc32)
    end

    # `/proc/self/mem` opens, but reading it at offset 0 fails with `:eio`.
    @tag skip: if(File.exists?("/proc/self/mem"), do: false, else: "needs Linux's /proc")
    test "returns a read error while computing a checksum" do
      disk = Fil.disk(adapter: Local, root: "/proc/self")

      assert {:error, %Fil.UnknownError{reason: :eio, op: :stat, path: "mem"}} =
               Fil.stat(disk, "mem", checksum: :sha256)
    end

    test "treats a file that is neither regular nor a directory as missing", %{disk: disk, tmp_dir: tmp_dir} do
      root = Path.join(tmp_dir, "primary")
      File.mkdir_p!(root)
      {_output, 0} = System.cmd("mkfifo", [Path.join(root, "pipe")], env: [])

      assert {:error, %Fil.NotFoundError{reason: :enoent}} = Fil.stat(disk, "pipe")
      refute Fil.exists?(disk, "pipe")
      assert Fil.ls(disk, ".") == {:ok, []}

      # Opening a FIFO waits for a writer, and `File.read/1` and `File.cp/2` wait in the VM's file server.
      for call <- [
            fn -> Fil.read(disk, "pipe") end,
            fn -> Fil.read(disk, "pipe", offset: 1, length: 2) end,
            fn -> Fil.stream(disk, "pipe") end,
            fn -> Fil.cp(disk, "pipe", "copy") end,
            fn -> Fil.cp(disk, "pipe", "copy", if_exists: :error) end
          ] do
        assert {:error, %Fil.NotFoundError{reason: :enoent}} = without_waiting(call, Path.join(root, "pipe"))
      end
    end
  end

  describe "errors" do
    test "an existing file is :eexist on an exclusive write", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "once.txt", "original")

      assert {:error, %Fil.AlreadyExistsError{reason: :eexist}} =
               Fil.write(disk, "once.txt", "clobber", if_exists: :error)
    end

    test "a directory is :eisdir", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "dir/file.txt", "content")

      assert {:error, %Fil.InvalidPathError{reason: :eisdir}} = Fil.read(disk, "dir")
      assert {:error, %Fil.InvalidPathError{reason: :eisdir}} = Fil.cp(disk, "dir", "copy.txt")
      assert {:error, %Fil.InvalidPathError{reason: :eisdir}} = Fil.write(disk, "dir", "content")

      assert {:error, %Fil.InvalidPathError{reason: :eisdir}} =
               Fil.write(disk, "dir", "content", if_exists: :error)
    end

    test "a path under a file is :enotdir", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "file.txt", "content")

      assert {:error, %Fil.InvalidPathError{reason: :enotdir}} = Fil.write(disk, "file.txt/child.txt", "child")

      assert {:error, %Fil.InvalidPathError{reason: :enotdir}} =
               Fil.write(disk, "file.txt/deeper/child.txt", "child")

      assert {:error, %Fil.InvalidPathError{reason: :enotdir, path: "file.txt/copy.txt"}} =
               Fil.cp(disk, "file.txt", "file.txt/copy.txt")
    end

    test "a move of a file onto a directory is :eisdir on the destination", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "source.txt", "source")
      assert {:ok, _} = Fil.write(disk, "dir/file.txt", "content")

      assert {:error, %Fil.InvalidPathError{reason: :eisdir, path: "dir"}} = Fil.rename(disk, "source.txt", "dir")

      assert Fil.read(disk, "source.txt") == {:ok, "source"}
      assert Fil.read(disk, "dir/file.txt") == {:ok, "content"}
    end

    test "a move of a directory onto a file is :enotdir on the destination", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "dir/file.txt", "content")
      assert {:ok, _} = Fil.write(disk, "taken.txt", "taken")

      assert {:error, %Fil.InvalidPathError{reason: :enotdir, path: "taken.txt"}} =
               Fil.rename(disk, "dir", "taken.txt")

      assert Fil.read(disk, "dir/file.txt") == {:ok, "content"}
      assert Fil.read(disk, "taken.txt") == {:ok, "taken"}
    end

    test "a move of a directory into itself is :einval on the destination", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "dir/file.txt", "content")

      for if_exists <- [:overwrite, :error] do
        assert {:error, %Fil.InvalidPathError{reason: :einval, path: "dir/new/sub"}} =
                 Fil.rename(disk, "dir", "dir/new/sub", if_exists: if_exists)
      end

      assert tmp_dir
             |> Path.join("primary/dir")
             |> File.ls!() == ["file.txt"]
    end

    test "a move of a directory onto a directory with files is :eexist on the destination", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "dir/file.txt", "content")
      assert {:ok, _} = Fil.write(disk, "full/other.txt", "other")

      assert {:error, %Fil.AlreadyExistsError{reason: :eexist, path: "full"}} = Fil.rename(disk, "dir", "full")

      assert Fil.read(disk, "dir/file.txt") == {:ok, "content"}
      assert Fil.read(disk, "full/other.txt") == {:ok, "other"}
    end
  end

  describe "rename/2" do
    test "between two hard links of one file leaves only the destination", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "c.txt", "content")
      root = Path.join(tmp_dir, "primary")

      root
      |> Path.join("c.txt")
      |> File.ln!(Path.join(root, "d.txt"))

      assert {:ok, %Fil.Ref{path: "d.txt"}} = Fil.rename(disk, "c.txt", "d.txt")
      refute Fil.exists?(disk, "c.txt")
      assert Fil.read(disk, "d.txt") == {:ok, "content"}
    end
  end

  describe "rm_rf/1" do
    @tag skip: @as_root && "permissions don't apply to root"
    test "of a directory it can't read is denied access", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "dir/secret/a.txt", "a")
      secret = Path.join(tmp_dir, "primary/dir/secret")
      File.chmod!(secret, 0o000)
      on_exit(fn -> File.chmod(secret, 0o755) end)

      assert {:error, %Fil.AccessDeniedError{reason: :eacces, op: :rm_rf, path: "dir"}} = Fil.rm_rf(disk, "dir")
    end

    @tag skip: @as_root && "permissions don't apply to root"
    test "of a directory it can't empty is denied access", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "dir/locked/a.txt", "a")
      assert {:ok, _} = Fil.write(disk, "dir/b.txt", "b")
      locked = Path.join(tmp_dir, "primary/dir/locked")
      File.chmod!(locked, 0o555)
      on_exit(fn -> File.chmod(locked, 0o755) end)

      assert {:error, %Fil.AccessDeniedError{op: :rm_rf, path: "dir"}} = Fil.rm_rf(disk, "dir")
      assert Fil.read(disk, "dir/locked/a.txt") == {:ok, "a"}
      refute Fil.exists?(disk, "dir/b.txt")
    end
  end

  describe "rm_rf/1 of the root" do
    test "removes names that aren't UTF-8 without counting them and keeps the root", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "ok.txt", "ok")
      root = Path.join(tmp_dir, "primary")

      root
      |> Path.join(<<"bad", 0xFF, ".txt">>)
      |> File.write!("bad")

      assert Fil.rm_rf(disk, ".") == {:ok, 1}
      assert :file.list_dir_all(root) == {:ok, []}
    end

    test "doesn't count the temporary .fil- files of writes", %{disk: disk, tmp_dir: tmp_dir} do
      assert {:ok, _} = Fil.write(disk, "a.txt", "a")
      root = Path.join(tmp_dir, "primary")

      root
      |> Path.join(".fil-leftover")
      |> File.write!("tmp")

      assert Fil.rm_rf(disk, ".") == {:ok, 1}
      assert File.ls!(root) == []
    end
  end

  describe "rm/1" do
    test "refuses to delete a directory", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "dir/file.txt", "content")
      assert {:error, %Fil.InvalidPathError{reason: :eisdir}} = Fil.rm(disk, "dir")
      assert Fil.read(disk, "dir/file.txt") == {:ok, "content"}
    end
  end

  describe "symlinks" do
    setup %{disk: disk, tmp_dir: tmp_dir} do
      outside = Path.join(tmp_dir, "outside")
      File.mkdir_p!(outside)

      outside
      |> Path.join("secret.txt")
      |> File.write!("secret")

      outside
      |> Path.join("other.txt")
      |> File.write!("other")

      assert {:ok, _} = Fil.write(disk, "dir/a.txt", "a")
      root = Path.join(tmp_dir, "primary")
      File.ln_s!(".", Path.join(root, "loop"))
      File.ln_s!(outside, Path.join(root, "dir/outside"))
      File.ln_s!("a.txt", Path.join(root, "dir/link.txt"))

      %{outside: outside}
    end

    test "are listed as what they point to, without descending into a directory", %{disk: disk} do
      assert {:ok, files} = Fil.ls(disk, ".", recursive: true)
      assert Enum.map(files, & &1.path) == ["dir/a.txt", "dir/link.txt"]

      assert {:ok, dirs} = Fil.ls(disk, ".", recursive: true, type: :directory)
      assert Enum.map(dirs, & &1.path) == ["dir", "dir/outside", "loop"]
    end

    test "moved onto their target leave the target with its content", %{disk: disk} do
      assert {:ok, _} = Fil.rename(disk, "dir/link.txt", "dir/a.txt")
      refute Fil.exists?(disk, "dir/link.txt")
      assert Fil.read(disk, "dir/a.txt") == {:ok, "a"}
    end

    test "moved onto another file replace that file with the link", %{disk: disk} do
      assert {:ok, _} = Fil.write(disk, "dir/b.txt", "b")
      assert {:ok, _} = Fil.rename(disk, "dir/link.txt", "dir/b.txt")
      refute Fil.exists?(disk, "dir/link.txt")
      assert Fil.read(disk, "dir/b.txt") == {:ok, "a"}
    end

    test "are removed by rm_rf, not what they point to", %{disk: disk, outside: outside} do
      assert Fil.rm_rf(disk, "dir/link.txt") == {:ok, 1}
      assert Fil.read(disk, "dir/a.txt") == {:ok, "a"}
      assert Fil.rm_rf(disk, "dir") == {:ok, 1}
      assert Fil.rm_rf(disk, "loop") == {:ok, 0}

      assert outside
             |> File.ls!()
             |> Enum.sort() == ["other.txt", "secret.txt"]
    end

    test "rm_rf of the root removes what it holds and keeps a symlinked root", %{tmp_dir: tmp_dir} do
      target = Path.join(tmp_dir, "release")
      current = Path.join(tmp_dir, "current")
      File.mkdir_p!(target)
      File.ln_s!(target, current)
      disk = Fil.disk(adapter: Local, root: current)
      assert {:ok, _} = Fil.write(disk, "a.txt", "a")
      assert {:ok, _} = Fil.write(disk, "dir/b.txt", "b")

      assert Fil.rm_rf(disk, ".") == {:ok, 2}

      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(current)
      assert File.ls!(target) == []
    end
  end

  # Runs `call` with a timeout. If it waits on the FIFO, a writer opens it, so the call returns and the VM's file server
  # is free again for the other tests.
  defp without_waiting(call, fifo) do
    task = Task.async(call)

    case Task.yield(task, 1_000) do
      {:ok, result} ->
        result

      nil ->
        {:ok, writer} = :file.open(fifo, [:write, :raw])
        :ok = :file.close(writer)
        Task.shutdown(task, :brutal_kill)
        flunk("waited on the FIFO")
    end
  end
end
