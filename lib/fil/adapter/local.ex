defmodule Fil.Adapter.Local do
  @schema NimbleOptions.new!(
            root: [
              type: :string,
              doc: """
              The directory every path is resolved against. Defaults to `File.cwd!()` when the disk is built, so
              changing the working directory later doesn't move the disk. A relative root is expanded once, when the
              disk is built.
              """
            ]
          )

  @moduledoc """
  The local filesystem, jailed under a root directory.

      disk = Fil.disk(adapter: Fil.Adapter.Local, root: "priv/storage")

  Unlike on an object store, directories exist on their own and can be empty. Every path is checked against the root
  again after expansion. `Fil` has already rejected `../` escapes, so this is defense in depth. The check only looks at
  the path string: a symlink inside the root can still point outside it.

  ## Options

  #{NimbleOptions.docs(@schema)}

  ## Operations

  For each `Fil` function, this section says which `File` or `:file` function it uses and where it departs from the
  [contract](Fil.Adapter.html#module-contract) that every adapter follows. Anything it doesn't mention follows the
  contract.

  ### `Fil.read/3`

    * Uses `File.read/1`, or `:file.pread/3` to read only the part that `offset:` and `length:` ask for.
    * Reading a directory returns a `Fil.InvalidPathError`.
    * A FIFO, a socket or a device file is missing, as for `Fil.stat/3`, because opening a FIFO would wait for a
      writer. The same goes for `Fil.stream/3` and the source of `Fil.cp/4`.
    * Ignores `verify_checksum: true`, because the filesystem stores no checksums.
    * A file that can't seek to its end, such as one in `/proc`, returns an error for a range (`:einval`), because the
      range needs the file's size. Without a range, it's read as usual.

  ### `Fil.stream/3`

    * Opens the file once to check that it can be read, and to get its size. A file that can't seek to its end, such
      as one in `/proc`, returns an error (`:einval`).
    * Each time the stream is read, reads the file in chunks of 64 KiB, from `offset:` on and up to `length:` bytes.

  ### `Fil.write/4`

    * Writes the content (in memory or a stream) to a temporary file in the destination directory, named `.fil-` and a
      unique suffix, then moves it into place with `File.rename/2`. Readers never see a partial file.
    * Writing over a file keeps its permissions, as `File.write/2` does. A new file gets the default ones.
    * A failed write leaves nothing behind and removes the directories it created. So does a writer that's killed,
      within the limits in [Interrupted writes](#module-interrupted-writes).
    * With `if_exists: :error`, hard-links the temporary file to the destination instead, which fails if the destination
      exists. On a filesystem without hard links, it creates the destination with `O_EXCL` first.
    * Ignores `checksum:`.
    * Writing over a directory, or to `report.txt/x` when `report.txt` is a file, returns a `Fil.InvalidPathError`.

  ### `Fil.rm/3`

    * Uses `File.rm/1`. A missing file counts as success.
    * Removing a directory returns a `Fil.InvalidPathError`.

  ### `Fil.stat/3`

    * Uses `File.stat/2`.
    * `:etag` is a `"size-mtime"` tag. It notices most changes, but misses a write in the same second that keeps the
      size. `Fil.Plug` sends it as a strong validator anyway, as nginx does.
    * `:content_type` is `nil`, because the filesystem doesn't store one (`Fil.Plug` guesses it from the extension).
    * `checksum:` reads the whole file to compute the checksum.
    * A FIFO, a socket or a device file returns a `Fil.NotFoundError`, so `Fil.exists?/2` is `false` for it.

  ### `Fil.ls/3`

    * Uses `File.ls/1`, and walks the tree depth-first when recursive.
    * Lists a symlink as the file or directory it points to, and leaves out one that points nowhere. A recursive listing
      doesn't walk into a symlinked directory, so a link to a parent or to a directory outside the root lists only the
      link itself.
    * Lists empty directories too, and leaves out FIFOs, sockets and device files.
    * Skips the temporary `.fil-` files of writes. The disk reserves that prefix, so a file of your own whose name
      starts with `.fil-` is skipped as well.
    * A path that isn't a directory lists nothing, the same as a missing one.
    * A directory the process can't read lists nothing as well, in recursive listings and `Fil.wildcard/3` too.
      Otherwise a disk rooted at a mounted volume couldn't list its root recursively, because only the root user can
      read its `lost+found`. The files in such a directory still return a `Fil.AccessDeniedError` from `Fil.stat/3` or
      `Fil.read/3`.

  ### `Fil.cp/4`

    * Uses `:file.copy/2`.
    * Copies to a temporary `.fil-` file, then moves it into place like a write, so readers never see a partial file.
      The copy gets the source's permissions.
    * A copy that fails removes the directories it created, like a write.
    * Copying a directory to another path returns a `Fil.InvalidPathError`.
    * Between two Local disks whose roots overlap, also through a symlink, two paths name the same file when their full
      paths are equal with the symlinks in their parents followed. A hard link, or a name that differs only in case on
      a case-insensitive filesystem, still names another file.

  ### `Fil.rename/4`

    * Uses `File.rename/2`, which moves directories too, but not onto their own path (see `Fil.cp/2`).
    * A move that fails removes the directories it created, like a write.
    * On one disk, a move onto the file the source already is (the source is a symlink to it or a hard link of it)
      removes only the source, so the destination keeps its content. `File.rename/2` would make a symlink point to
      itself.
    * Between two Local disks whose roots overlap, two paths name the same file as for `Fil.cp/4`. A move onto a hard
      link of the source, or onto its name in another case on a case-insensitive filesystem, copies the file and then
      deletes it.
    * With `if_exists: :error`, hard-links the file to the destination, then removes the source. Where the link fails
      with `:eperm` or `:enotsup` (a filesystem without hard links, or on Linux a file of another user with
      `fs.protected_hardlinks` on), it creates the destination with `O_EXCL` first and then moves the file there, like a
      write. A symlink is moved that way too, so the destination is the link and not its target.
    * With `if_exists: :error`, a write that replaces the source after the link fails the move with a
      `Fil.ConflictError` and leaves the destination as it was. A write in the short moment between that check and the
      removal of the source is lost.
    * With `if_exists: :error`, a directory is still moved with `File.rename/2`, which replaces an empty directory. A
      file or a directory with files in it returns a `Fil.AlreadyExistsError`.

  ### `Fil.rm_rf/3`

    * Uses `File.rm/1` and `File.rmdir/1`, depth-first, and lists directories with `:file.list_dir_all/1`. Counts the
      files it removed.
    * Like `File.rm_rf/1`, goes on past a directory it can't list or an entry it can't remove, and removes what it can.
      It then returns the first error it met, such as a `Fil.AccessDeniedError`.
    * Removes a symlink, not what it points to. The link counts as a file when it points to one.
    * `Fil.rm_rf(disk, ".")` removes what the root holds and keeps the root, also when the root is a symlink.
    * Removes files whose name starts with `.fil-` or isn't valid UTF-8 too, but doesn't count them.

  ### `Fil.url/3` and `Fil.signed_url/3`

    * The filesystem has no URLs. Attach `Fil.Plugin.URL` to build them, and `Fil.Plug` serves them.

  ### `Fil.Disk.same_storage?/2`

    * Compares the expanded `:root`, so `"priv/storage"` and its absolute path are the same storage.

  ## Details

  ### Interrupted writes

  When a writer is killed before it's done (a request process that the server stops when the client disconnects, for
  example), `Fil`'s application removes its `.fil-` file and the directories it created once the process is gone. The
  same goes for a copy. That's best effort: a filesystem that takes more than a second to create the file or a directory
  after the kill (a slow network share) can leave it behind, and so can a crash of the whole node (`kill -9`, a power
  loss). Local writes also work without the `:fil` application running, but then nothing is removed after a kill.
  Stopping the application removes the temporary files of the writes in progress, so those writes fail with a
  `Fil.NotFoundError`.

  ## Errors

  `:reason` is the POSIX atom from `File`, adjusted so it's the same on macOS and Linux (deleting a directory is
  `:eisdir` on both, a parent that's a file `:enotdir`).

  | Situation | `Fil` error | `:reason` |
  | --- | --- | --- |
  | a missing file or directory, or a path through a file (`report.txt/x`) | `Fil.NotFoundError` | `:enoent` |
  | a FIFO, a socket or a device file | `Fil.NotFoundError` | `:enoent` |
  | missing permissions, a read-only filesystem | `Fil.AccessDeniedError` | `:eacces`, `:eperm`, `:erofs` |
  | reading, copying or deleting a directory, or putting a file in its place | `Fil.InvalidPathError` | `:eisdir` |
  | writing, copying or moving under a file, or moving a directory onto one | `Fil.InvalidPathError` | `:enotdir` |
  | moving a directory into itself | `Fil.InvalidPathError` | `:einval` |
  | moving a directory onto a directory with files in it | `Fil.AlreadyExistsError` | `:eexist` |
  | a name that's too long, a symlink loop | `Fil.InvalidPathError` | `:enametoolong`, `:eloop` |
  | a path that resolves outside the root | `Fil.InvalidPathError` | `:ebadpath` |
  | an exclusive create finding the file already there | `Fil.AlreadyExistsError` | `:eexist` |
  | a source that a write replaced during a move with `if_exists: :error` | `Fil.ConflictError` | `:source_changed` |
  | a full disk, a used-up quota | `Fil.StorageFullError` | `:enospc`, `:edquot` |
  | too many open files | `Fil.UnavailableError` | `:emfile`, `:enfile` |
  | a ranged read or a stream of a file that can't seek (`/proc`) | `Fil.UnknownError` | `:einval` |
  | any other POSIX error | `Fil.UnknownError` | the atom |
  """

  @behaviour Fil.Adapter

  alias Fil.Stat
  alias Fil.Support.ByteRange
  alias Fil.Support.Checksum
  alias Fil.Support.Tmp
  alias Fil.Support.Unique

  # The size of the chunks `Fil.stream/3` reads.
  @chunk_size 65_536

  # Writes go to a file with this prefix and a unique suffix, next to the destination. It's short, so a destination
  # name that fits the filesystem's limit still leaves room, and listings skip it.
  @tmp_prefix ".fil-"

  # How many symlinks `location/2` follows before it gives up, as Linux's `MAXSYMLINKS`.
  @max_links 40

  defstruct [:root]

  @type t :: %__MODULE__{root: String.t()}

  @impl Fil.Adapter
  def init(opts) do
    with {:ok, opts} <- NimbleOptions.validate(opts, @schema) do
      root = Keyword.get(opts, :root, File.cwd!())

      {:ok, %__MODULE__{root: Path.expand(root)}}
    end
  end

  @impl Fil.Adapter
  def address(state), do: state.root

  # The name itself isn't followed: a symlink is a file of its own, which a move replaces or removes.
  @impl Fil.Adapter
  def location(state, path) do
    full =
      state.root
      |> Path.join(path)
      |> Path.expand()

    full
    |> Path.dirname()
    |> Path.split()
    |> real_path("/", @max_links)
    |> Path.join(Path.basename(full))
  end

  # Each callback works with the POSIX atoms from `File` and turns an error into a struct at the end (`to_error/1`).

  @impl Fil.Adapter
  def read(state, path, opts), do: to_error(read_file(state, path, ByteRange.from_options(opts)))

  @impl Fil.Adapter
  def stream(state, path, opts), do: to_error(stream_file(state, path, ByteRange.from_options(opts)))

  @impl Fil.Adapter
  def write(state, path, content, opts), do: to_error(write_file(state, path, content, opts))

  @impl Fil.Adapter
  def rm(state, path, _opts), do: to_error(rm_file(state, path))

  @impl Fil.Adapter
  def stat(state, path, opts), do: to_error(stat_file(state, path, opts))

  @impl Fil.Adapter
  def ls(state, prefix, opts), do: to_error(list(state, prefix, opts))

  @impl Fil.Adapter
  def cp(state, src, dest, opts), do: to_error(copy(state, src, dest, opts))

  @impl Fil.Adapter
  def rename(state, src, dest, opts), do: to_error(move(state, src, dest, opts))

  @impl Fil.Adapter
  def rm_rf(state, prefix, _opts), do: to_error(rm_tree(state, prefix))

  defp list(state, prefix, opts) do
    with {:ok, full} <- full_path(state, prefix) do
      if Keyword.get(opts, :recursive, false) do
        {:ok, walk(full, prefix)}
      else
        {:ok, one_level(full, prefix)}
      end
    end
  end

  defp read_file(state, path, nil) do
    with {:ok, full} <- full_path(state, path),
         :ok <- check_openable(full),
         do: missing(File.read(full))
  end

  # Only the range is read, with one `:file.pread/3`.
  defp read_file(state, path, range) do
    with {:ok, full} <- full_path(state, path),
         {:ok, io} <- open_read(full) do
      read_range(io, range)
    end
  end

  defp read_range(io, range) do
    with {:ok, size} <- :file.position(io, :eof) do
      {start, count} = ByteRange.clamp(range, size)

      case :file.pread(io, start, count) do
        {:ok, content} -> {:ok, content}
        :eof -> {:ok, ""}
        {:error, reason} -> {:error, reason}
      end
    end
  after
    :file.close(io)
  end

  # The file is opened once to check it, and again each time the stream is read, by the process that reads it (a raw
  # file belongs to the process that opened it). A range starts the reads at its first byte and stops them at its last.
  defp stream_file(state, path, range) do
    with {:ok, full} <- full_path(state, path),
         {:ok, io} <- open_read(full),
         {:ok, size} <- size_and_close(io) do
      # Without a range, the stream reads to the end, even of a file that grows meanwhile.
      {start, count} = if range, do: ByteRange.clamp(range, size), else: {0, nil}

      stream = Stream.resource(fn -> open_at!(full, start, count) end, &read_chunk/1, &close_read/1)
      {:ok, stream, %Stat{size: count || size}}
    end
  end

  # procfs files can't seek, so they have no size here (`:einval`).
  defp size_and_close(io) do
    :file.position(io, :eof)
  after
    :file.close(io)
  end

  defp open_read(full) do
    with :ok <- check_openable(full), do: missing(:file.open(full, [:read, :raw, :binary]))
  end

  # Opening a FIFO waits for a writer, and `File.read/1` waits in the VM's file server, which holds up every other file
  # call meanwhile. So reads and copies refuse what `stat` doesn't find, and a directory goes on to fail with `:eisdir`.
  defp check_openable(full) do
    with {:ok, stat} <- missing(File.stat(full)), {:ok, _stat} <- file_or_directory(stat), do: :ok
  end

  defp open_read!(full) do
    case open_read(full) do
      {:ok, io} -> io
      {:error, reason} -> raise to_struct(reason)
    end
  end

  # The state is the file and the number of bytes left to read, `nil` for all of it.
  defp open_at!(full, start, count) do
    io = open_read!(full)

    case :file.position(io, start) do
      {:ok, _position} ->
        {io, count}

      {:error, reason} ->
        :file.close(io)
        raise to_struct(reason)
    end
  end

  defp read_chunk({io, 0}), do: {:halt, {io, 0}}

  defp read_chunk({io, left}) do
    case :file.read(io, min(@chunk_size, left || @chunk_size)) do
      {:ok, chunk} -> {[chunk], {io, left && left - byte_size(chunk)}}
      :eof -> {:halt, {io, left}}
      {:error, reason} -> raise to_struct(reason)
    end
  end

  defp close_read({io, _left}), do: :file.close(io)

  # The content goes to a temporary file next to the destination, which then takes its place in one step. Whatever
  # happens in between (an error, or a stream that raises), the temporary file is removed, and so are the directories
  # this write created, so the disk is left as it was. When the writer is killed, `Fil.Support.Tmp` removes them.
  defp write_file(state, path, content, opts) do
    chunks = if is_binary(content) or is_list(content), do: [content], else: content

    put_file(state, path, &write_new(&1, &2, &3, chunks), opts)
  end

  # `File.write/2` writes into the existing file, which keeps its permissions. The temporary file that replaces it
  # would have the default ones, so a file only its owner could read would become readable to others. A write clears
  # the setuid and setgid bits, so they're left out. A filesystem that refuses `chmod` (FAT, some network shares) keeps
  # the default permissions, as before.
  defp write_new(tmp, io, full, chunks) do
    with :ok <- write_chunks(io, chunks) do
      case File.stat(full) do
        {:ok, %File.Stat{type: :regular, mode: mode}} -> keep_mode(tmp, mode)
        _missing_or_other -> :ok
      end
    end
  end

  defp keep_mode(tmp, mode) do
    _ = File.chmod(tmp, Bitwise.band(mode, 0o777))
    :ok
  end

  # `fill` gets the temporary file's path, its open handle and the destination, and writes the content into it.
  defp put_file(state, path, fill, opts) do
    with {:ok, full} <- full_path(state, path) do
      tmp = tmp_path(full)

      case open_tmp(full, tmp, [], :retry) do
        {:ok, io, created} ->
          write_into(full, {tmp, io}, created, fill, opts)

        {:error, reason, created} ->
          discard(tmp, created)
          {:error, reason}
      end
    end
  end

  # Creates the missing parents and opens the temporary file. `Fil.Support.Tmp` gets the file and the directories the
  # write is about to create before the first `mkdir`, and the directories it did create once they exist, so a writer
  # that's killed at any point leaves nothing behind.
  #
  # Another write that created a directory this one found, and then failed, removes it again. If that happens before
  # the temporary file is opened, the directories are created once more, and then belong to this write. The open fails
  # with `:enoent` then, or with `:einval` on macOS when the directory is removed during the open.
  defp open_tmp(full, tmp, created, retry) do
    missing = missing_parents(full)
    # On the retry, the directories this write created and another one removed are missing again. They're taken out of
    # `created`, so they're listed once.
    created = created -- missing
    planned = Enum.reverse(missing, created)
    Tmp.put({:file, tmp}, planned)

    with {:ok, made} <- make_dirs(missing, created) do
      if made != planned, do: Tmp.put({:file, tmp}, made)

      case :file.open(tmp, [:write, :exclusive, :raw, :binary]) do
        {:ok, io} -> {:ok, io, made}
        {:error, reason} when reason in [:enoent, :einval] and retry == :retry -> open_tmp(full, tmp, made, :no_retry)
        {:error, reason} -> {:error, reason, made}
      end
    end
  end

  defp write_into(full, {tmp, io}, created, fill, opts) do
    result =
      try do
        place(tmp, io, full, fill, opts)
      catch
        kind, reason ->
          discard(tmp, created)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    # A placed file keeps its directories. Its temporary file is gone after a rename, but not after the hard link of
    # `if_exists: :error`.
    if result == :ok, do: discard(tmp, []), else: discard(tmp, created)
    result
  end

  defp place(tmp, io, full, fill, opts) do
    with :ok <- write_tmp(tmp, io, full, fill) do
      case Keyword.get(opts, :if_exists, :overwrite) do
        :overwrite ->
          File.rename(tmp, full)

        :error ->
          tmp
          |> create(full)
          |> placed()
      end
    end
  end

  # A write only needs to know that the file is in place, not how it got there.
  defp placed({:ok, _how}), do: :ok
  defp placed(error), do: error

  defp discard(tmp, created) do
    _ = File.rm(tmp)
    Tmp.remove_dirs(created)
    Tmp.delete({:file, tmp})
  end

  defp rm_file(state, path) do
    with {:ok, full} <- full_path(state, path) do
      case File.rm(full) do
        :ok -> :ok
        {:error, reason} when reason in [:enoent, :enotdir] -> :ok
        {:error, :eperm} -> {:error, directory_or(full, :eperm)}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp stat_file(state, path, opts) do
    with {:ok, full} <- full_path(state, path),
         {:ok, stat} <- missing(File.stat(full, time: :posix)),
         {:ok, stat} <- file_or_directory(stat) do
      put_checksum(to_stat(stat), full, Keyword.get(opts, :checksum))
    end
  end

  # `Fil.Stat` knows only files and directories, so `stat` and listings treat a FIFO, a socket or a device as missing.
  defp file_or_directory(%File.Stat{type: type} = stat) when type in [:regular, :directory], do: {:ok, stat}
  defp file_or_directory(_stat), do: {:error, :enoent}

  # A copy is a write with the source's content: it goes to a temporary file, which then takes the destination's place.
  # `File.cp/2` would truncate an existing destination and write into it, so readers would see a partial file.
  defp copy(state, src, dest, opts) do
    with {:ok, from} <- full_path(state, src),
         {:ok, io} <- open_read(from) do
      try do
        state
        |> put_file(dest, fn tmp, tmp_io, _full -> copy_into(tmp, tmp_io, io) end, opts)
        |> at_dest(dest)
      after
        :file.close(io)
      end
    end
  end

  # The copy gets the source's permissions, like `File.cp/2` gives it.
  defp copy_into(tmp, tmp_io, io) do
    with {:ok, info} <- :file.read_file_info(io, [:raw]),
         {:ok, _bytes} <- :file.copy(io, tmp_io) do
      %File.Stat{mode: mode} = File.Stat.from_record(info)
      File.chmod(tmp, Bitwise.band(mode, 0o7777))
    end
  end

  defp move(state, src, dest, opts) do
    fun = if Keyword.get(opts, :if_exists, :overwrite) == :error, do: &move_new/2, else: &move_over/2

    fun
    |> transfer(state, src, dest)
    |> at_dest(dest)
  end

  # `rename(2)` does nothing for a hard link of the destination, and turns a symlink to it into a link to itself.
  defp move_over(from, to) do
    if other_name?(from, to), do: File.rm(from), else: File.rename(from, to)
  end

  # Whether the source is a symlink to the destination or a hard link of it. On a case-insensitive filesystem (macOS),
  # the destination can also be the source's own name in another case, which `rename(2)` renames.
  defp other_name?(from, to) do
    with {:ok, %File.Stat{type: :regular, major_device: device, inode: inode}} <- File.stat(from),
         {:ok, {^device, ^inode}} <- file_id(to) do
      symlink?(from) or other_entry?(from, to)
    else
      _other -> false
    end
  end

  # Two names in one directory are two entries only if the directory lists both as they are.
  defp other_entry?(from, to) do
    dir = Path.dirname(from)
    to_dir = Path.dirname(to)

    if file_id(dir, &File.stat/1) == file_id(to_dir, &File.stat/1) do
      case File.ls(dir) do
        {:ok, names} -> Path.basename(from) in names and Path.basename(to) in names
        {:error, _reason} -> false
      end
    else
      true
    end
  end

  # A hard link claims the destination only if it doesn't exist, and removing the source then completes the move.
  # Without hard links, `create/2` claims the destination with `O_EXCL` and moves the file there, which completes the
  # move by itself. A symlink always takes that way, whatever it points to: on macOS, a hard link to a symlink links
  # its target, so the destination would be the target's file instead of the link. Directories can't be hard-linked,
  # so they're moved with `File.rename/2`.
  defp move_new(from, to) do
    cond do
      symlink?(from) ->
        from
        |> claim(to)
        |> complete_move(from, to)

      File.dir?(from) ->
        move_dir(from, to)

      true ->
        from
        |> create(to)
        |> complete_move(from, to)
    end
  end

  defp symlink?(full), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(full))

  defp complete_move({:ok, :linked}, from, to), do: remove_source(from, to)
  defp complete_move({:ok, :moved}, _from, _to), do: :ok
  defp complete_move(error, _from, _to), do: error

  # `File.rename/2` puts a directory over an empty one, but not over a file (`:enotdir`) or over a directory with
  # something in it (`:enotempty`, or `:eexist` on Linux). For `if_exists: :error`, those are a destination that exists.
  defp move_dir(from, to) do
    case File.rename(from, to) do
      {:error, reason} when reason in [:enotdir, :enotempty] -> {:error, :eexist}
      result -> result
    end
  end

  # Until the source is removed, it's the same file as the link. A write that replaced the source after the link was
  # made put a new file there, which stays: the move removes its link and fails with a conflict. A write between that
  # check and the removal is still lost. Whatever fails, the link is removed only while it's still the file this move
  # linked, so both files stay as they were. A source that something else removed meanwhile leaves the link as the
  # only copy, so the move stands.
  defp remove_source(from, to) do
    with {:ok, linked} <- file_id(to) do
      case file_id(from) do
        {:ok, ^linked} -> unlink_source(from, to, linked)
        {:ok, _other} -> unlink(to, linked, %Fil.ConflictError{reason: :source_changed})
        {:error, :enoent} -> :ok
        {:error, reason} -> unlink(to, linked, reason)
      end
    end
  end

  defp unlink_source(from, to, linked) do
    case File.rm(from) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> unlink(to, linked, reason)
    end
  end

  defp unlink(to, linked, reason) do
    if file_id(to) == {:ok, linked}, do: File.rm(to)
    {:error, reason}
  end

  defp file_id(full, stat \\ &File.lstat/1) do
    with {:ok, %File.Stat{major_device: device, inode: inode}} <- stat.(full), do: {:ok, {device, inode}}
  end

  # A copy or move that fails because the destination exists, is a directory or is under a file has the destination's
  # path. `:einval` is a directory moved into itself, which `File.rename/2` refuses. A directory with files in it is
  # `:eexist` on Linux and `:enotempty` on macOS.
  defp at_dest({:error, reason}, dest) when reason in [:eexist, :eisdir, :enotdir],
    do: {:error, %{to_struct(reason) | path: dest}}

  defp at_dest({:error, :enotempty}, dest), do: at_dest({:error, :eexist}, dest)

  defp at_dest({:error, :einval}, dest), do: {:error, %Fil.InvalidPathError{reason: :einval, path: dest}}

  defp at_dest(result, _dest), do: result

  defp transfer(fun, state, src, dest) do
    with {:ok, from} <- full_path(state, src),
         {:ok, to} <- full_path(state, dest) do
      transfer_to(fun, {from, to, dest}, [], :retry)
    end
  end

  # The destination's missing parents are created first, and removed again when the copy or move fails, like a write's.
  # A destination under a file fails on the destination side, so the error has that path.
  #
  # A write that created a parent this copy or move found removes it again when it fails or is killed. If that happens
  # before the copy or move, which then fails with `:enoent` and no parent, the parents are created once more.
  defp transfer_to(fun, {from, to, dest} = paths, created, retry) do
    missing = missing_parents(to)
    # On the retry, `created` may hold directories that are missing again, so they're listed once.
    created = created -- missing

    case make_dirs(missing, created) do
      {:ok, created} ->
        result = fun.(from, to)

        if retry == :retry and parent_removed?(result, to) do
          transfer_to(fun, paths, created, :no_retry)
        else
          result
          |> missing(from)
          |> undo_parents(created)
        end

      {:error, reason, created} ->
        undo_parents({:error, %{to_struct(reason) | path: dest}}, created)
    end
  end

  defp parent_removed?({:error, :enoent}, to) do
    parent = Path.dirname(to)
    not File.dir?(parent)
  end

  defp parent_removed?(_result, _to), do: false

  defp undo_parents(:ok, _created), do: :ok

  defp undo_parents(error, created) do
    Tmp.remove_dirs(created)
    error
  end

  # The root itself stays: one that's a symlink would be removed as a link, and the next write would make an empty
  # directory in its place, apart from the files.
  #
  # `:file.list_dir_all/1` lists names that aren't valid UTF-8 too (as binaries, the others as charlists), which
  # `File.ls/1` skips. Like the names listings leave out, they're removed without being counted.
  defp rm_tree(%__MODULE__{root: root}, ".") do
    case :file.list_dir_all(root) do
      {:ok, names} -> Enum.reduce_while(names, {:ok, 0}, &rm_child(root, to_string(&1), &2))
      {:error, :enoent} -> {:ok, 0}
      {:error, reason} -> {:error, reason}
    end
  end

  defp rm_tree(state, prefix) do
    with {:ok, full} <- full_path(state, prefix), do: rm_full(full)
  end

  defp rm_child(root, name, {:ok, count}) do
    full = Path.join(root, name)

    case rm_full(full) do
      {:ok, removed} -> {:cont, {:ok, if(counted?(name), do: count + removed, else: count)}}
      error -> {:halt, error}
    end
  end

  defp counted?(name), do: String.valid?(name) and not String.starts_with?(name, @tmp_prefix)

  defp rm_full(full) do
    count = count_files(full)
    with :ok <- remove_tree(full), do: {:ok, count}
  end

  # `File.rm_rf/1` skips what it can't list or remove, then fails on the directory that's left with `:eexist`. This
  # walk removes as much as `File.rm_rf/1` does, but returns the first error it met, which says what went wrong.
  defp remove_tree(full) do
    case File.lstat(full) do
      {:ok, %File.Stat{type: :directory}} ->
        full
        |> remove_dir()
        |> ok_if_missing()

      {:ok, _stat} ->
        full
        |> File.rm()
        |> ok_if_missing()

      {:error, reason} ->
        ok_if_missing({:error, reason})
    end
  end

  # A child that's left keeps the directory from being removed, so its error is the one returned.
  defp remove_dir(full) do
    with {:ok, names} <- :file.list_dir_all(full),
         :ok <- remove_children(full, names),
         do: File.rmdir(full)
  end

  defp remove_children(dir, names) do
    Enum.reduce(names, :ok, fn name, first ->
      child = Path.join(dir, to_string(name))
      result = remove_tree(child)
      if first == :ok, do: result, else: first
    end)
  end

  # Something else removed it meanwhile.
  defp ok_if_missing({:error, :enoent}), do: :ok
  defp ok_if_missing(result), do: result

  ## ------------------------------------------------------------------
  ## Errors
  ## ------------------------------------------------------------------

  defp to_error({:error, reason}) when is_atom(reason), do: {:error, to_struct(reason)}
  defp to_error(result), do: result

  # `Fil.Tmp` maps the errors of creating a temporary directory with it too.
  @doc false
  @spec to_struct(term()) :: Fil.error()
  def to_struct(:enoent), do: %Fil.NotFoundError{reason: :enoent}

  def to_struct(reason) when reason in [:eacces, :eperm, :erofs], do: %Fil.AccessDeniedError{reason: reason}

  def to_struct(reason) when reason in [:eisdir, :enotdir, :enametoolong, :eloop, :ebadpath],
    do: %Fil.InvalidPathError{reason: reason}

  def to_struct(:eexist), do: %Fil.AlreadyExistsError{reason: :eexist}
  def to_struct(reason) when reason in [:enospc, :edquot], do: %Fil.StorageFullError{reason: reason}
  def to_struct(reason) when reason in [:emfile, :enfile], do: %Fil.UnavailableError{reason: reason}
  def to_struct(reason), do: %Fil.UnknownError{reason: reason}

  ## ------------------------------------------------------------------
  ## Paths
  ## ------------------------------------------------------------------

  defp full_path(%__MODULE__{root: root}, ".") do
    {:ok, root}
  end

  defp full_path(%__MODULE__{root: root}, path) do
    full =
      root
      |> Path.join(path)
      |> Path.expand()

    # Trimmed, so the root `/` doesn't become `//`, which no expanded path starts with.
    jail = String.trim_trailing(root, "/") <> "/"

    if full == root or String.starts_with?(full, jail) do
      {:ok, full}
    else
      {:error, :ebadpath}
    end
  end

  # Follows the symlinks in a path, one segment at a time, the way the kernel does: a `..` in a link's target goes up
  # from where the link points, not from the link. A missing segment ends the symlinks, and the rest is joined as it is.
  # After `max_links` links (a loop), the rest is joined as it is too.
  defp real_path([], resolved, _links), do: resolved
  defp real_path(["/" | rest], _resolved, links), do: real_path(rest, "/", links)
  defp real_path(["." | rest], resolved, links), do: real_path(rest, resolved, links)
  defp real_path([".." | rest], resolved, links), do: real_path(rest, Path.dirname(resolved), links)
  defp real_path(rest, resolved, 0), do: Path.join([resolved | rest])

  defp real_path([name | rest], resolved, links) do
    path = Path.join(resolved, name)

    case File.read_link(path) do
      {:ok, target} -> real_path(Path.split(target) ++ rest, resolved, links - 1)
      {:error, _reason} -> real_path(rest, path, links)
    end
  end

  # The parents of a file that don't exist yet, top down.
  defp missing_parents(full) do
    full
    |> Path.dirname()
    |> missing_dirs([])
  end

  # Creates the missing parents one by one, top down, and adds the ones it created to `created`, deepest first, so a
  # failed write can remove them again. A directory another process created meanwhile isn't counted.
  defp make_dirs(missing, created), do: Enum.reduce_while(missing, {:ok, created}, &make_dir/2)

  defp make_dir(dir, {:ok, created}) do
    case File.mkdir(dir) do
      :ok -> {:cont, {:ok, [dir | created]}}
      {:error, :eexist} -> existing_dir(dir, created, :retry)
      {:error, reason} -> {:halt, {:error, reason, created}}
    end
  end

  # A parent that's a file is `:enotdir`. A directory that another write removed between the `mkdir` and this check is
  # created again, once.
  defp existing_dir(dir, created, retry) do
    cond do
      File.dir?(dir) -> {:cont, {:ok, created}}
      File.exists?(dir) or retry == :no_retry -> {:halt, {:error, :enotdir, created}}
      File.mkdir(dir) == :ok -> {:cont, {:ok, [dir | created]}}
      true -> existing_dir(dir, created, :no_retry)
    end
  end

  defp missing_dirs(dir, missing) do
    parent = Path.dirname(dir)

    if File.dir?(dir) or parent == dir, do: missing, else: missing_dirs(parent, [dir | missing])
  end

  # A path through a file (`report.txt/x`) is `:enotdir` to the filesystem, but that file doesn't exist, which
  # is what an object store says too.
  defp missing({:error, :enotdir}), do: {:error, :enoent}
  defp missing(result), do: result

  # `rename/4` calls it after `make_dirs/2`, so a destination under a file has already failed. A source that's a
  # directory exists, so its `:enotdir` is a destination that's a file, and stays `:enotdir`.
  defp missing({:error, :enotdir} = error, from), do: if(File.dir?(from), do: error, else: missing(error))
  defp missing(result, _from), do: result

  # Deleting a directory is `:eperm` on macOS and Linux, and an exclusive create on one is `:eexist`. This runs before
  # `to_struct/1`, so a directory is an invalid path, not denied access.
  defp directory_or(full, reason), do: if(File.dir?(full), do: :eisdir, else: reason)

  ## ------------------------------------------------------------------
  ## Writing
  ## ------------------------------------------------------------------

  defp write_tmp(tmp, io, full, fill) do
    result =
      try do
        fill.(tmp, io, full)
      catch
        kind, reason ->
          _ = :file.close(io)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    closed = :file.close(io)
    if result == :ok, do: closed, else: result
  end

  defp write_chunks(io, chunks) do
    Enum.reduce_while(chunks, :ok, fn chunk, :ok ->
      case :file.write(io, chunk) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # A hard link to the finished temporary file creates the destination only if it doesn't exist yet, in one step, so an
  # exclusive write never shows a partial file either. Filesystems without hard links (some network shares) claim the
  # name with `O_EXCL` instead and then move the content in, so the file is empty until the move. The result says which
  # happened: after `:linked` the file is still at `tmp` too, after `:moved` it's gone from there.
  defp create(tmp, full) do
    case :file.make_link(tmp, full) do
      :ok -> {:ok, :linked}
      {:error, :eexist} -> {:error, directory_or(full, :eexist)}
      {:error, reason} when reason in [:enotsup, :eperm] -> claim(tmp, full)
      {:error, reason} -> {:error, reason}
    end
  end

  defp claim(tmp, full) do
    case :file.open(full, [:write, :exclusive, :raw]) do
      {:ok, io} ->
        :ok = :file.close(io)
        claimed(File.rename(tmp, full), full)

      {:error, :eexist} ->
        {:error, directory_or(full, :eexist)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A move that fails leaves the empty file behind, which is removed again.
  defp claimed(:ok, _full), do: {:ok, :moved}

  defp claimed(error, full) do
    _ = File.rm(full)
    error
  end

  defp tmp_path(full) do
    full
    |> Path.dirname()
    |> Path.join(@tmp_prefix <> Unique.name())
  end

  ## ------------------------------------------------------------------
  ## Listing
  ## ------------------------------------------------------------------

  defp one_level(full, prefix) do
    full
    |> names()
    |> Enum.flat_map(&shallow(full, prefix, &1))
  end

  defp walk(full, prefix) do
    full
    |> names()
    |> Enum.flat_map(&deep(full, prefix, &1))
  end

  # A missing or unreadable directory lists nothing, the same as a prefix nobody wrote to on an object store.
  # Temporary files of writes aren't files of the disk yet, so they're left out of listings and counts.
  defp names(full) do
    case File.ls(full) do
      {:ok, names} ->
        names
        |> Enum.reject(&String.starts_with?(&1, @tmp_prefix))
        |> Enum.sort()

      {:error, _reason} ->
        []
    end
  end

  defp shallow(full, prefix, name) do
    case listing(Path.join(full, name), Fil.Support.Path.join(prefix, name)) do
      {:ok, listed} -> [listed]
      :error -> []
    end
  end

  defp deep(full, prefix, name) do
    child_full = Path.join(full, name)
    child_path = Fil.Support.Path.join(prefix, name)

    case listing(child_full, child_path) do
      {:ok, {_path, %Stat{type: :directory}} = listed} -> [listed | subtree(child_full, child_path)]
      {:ok, listed} -> [listed]
      :error -> []
    end
  end

  # A symlinked directory can point back up the tree (`loop -> .`) or outside the root, so the walk stays out of it.
  defp subtree(full, path), do: if(symlink?(full), do: [], else: walk(full, path))

  defp listing(full, path) do
    with {:ok, stat} <- File.stat(full, time: :posix),
         {:ok, stat} <- file_or_directory(stat) do
      {:ok, {path, to_stat(stat)}}
    else
      _other -> :error
    end
  end

  defp count_files(full) do
    case File.lstat(full) do
      {:ok, %File.Stat{type: :directory}} ->
        full
        |> walk(".")
        |> Enum.count(&match?({_path, %Stat{type: :regular}}, &1))

      _other ->
        if File.regular?(full), do: 1, else: 0
    end
  end

  ## ------------------------------------------------------------------
  ## Stat
  ## ------------------------------------------------------------------

  defp put_checksum(stat, _full, nil), do: {:ok, stat}
  defp put_checksum(%Stat{type: :directory} = stat, _full, _algorithm), do: {:ok, stat}

  defp put_checksum(stat, full, algorithm) do
    with {:ok, checksum} <- Checksum.digest_file(algorithm, full) do
      {:ok, %{stat | checksum: {algorithm, checksum}}}
    end
  end

  defp to_stat(%File.Stat{type: type, size: size, mtime: mtime}) do
    %Stat{
      size: size,
      type: type,
      mtime: DateTime.from_unix!(mtime),
      etag: "#{size}-#{mtime}",
      content_type: nil
    }
  end
end
