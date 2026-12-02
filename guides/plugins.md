# Plugins

Plugins add behaviour to a disk: transform content, rewrite paths, log, cache or handle errors.

A plugin is a callback attached to a disk. It runs on every operation on that disk, before and after the adapter, and
decides for itself which operations it handles. There's no behaviour to implement, so a plugin can be a module or an
anonymous function in a script:

```elixir
disk =
  Fil.disk(adapter: Fil.Adapter.Local, root: "/tmp/fil")
  |> Fil.attach(:shout, fn op, next, _opts ->
    op |> Fil.Op.update_content(iodata: &String.upcase/1) |> next.()
  end)

Fil.write!(disk, "hello.txt", "world")
Fil.read(disk, "hello.txt")
#=> {:ok, "WORLD"}
```

`Fil` ships these plugins:

  * `Fil.Plugin.ContentType`: sets the content type of a write from the file extension
  * `Fil.Plugin.URL`: builds URLs for any disk, served by `Fil.Plug` from your application
  * `Fil.Plugin.Thumbnails`: writes resized copies of images next to them, with the optional Vix dependency
  * `Fil.Plugin.Validation`: refuses writes by size, by content type (from the magic bytes) or by extension
  * `Fil.Plugin.ReadOnly`: refuses every call that would change the disk

## The callback

A plugin callback takes three arguments:

  * `op`: the `Fil.Op` for this operation, with its name, the path, the content of a write and the options
  * `next`: a function that runs the rest of the chain (the plugins attached after this one, then the adapter) and
    returns the op with its `:result` set
  * `opts`: the options the plugin was attached with

Whatever the callback does before `next.(op)` happens on the way in, and whatever it does after happens on the way
back, with the result in `op.result`. The callback returns the op.

Every operation passes through every plugin, so a callback matches on `op.name` (see `t:Fil.Op.name/0` for the
operations) and passes the rest on unchanged:

```elixir
def call(%Fil.Op{name: :write} = op, next, _opts) do
  op |> Fil.Op.update_content(iodata: &stamp/1) |> next.()
end

def call(op, next, _opts), do: next.(op)
```

Options given to a single call are validated by `Fil` and are the same with or without plugins, so a plugin can't add
options of its own to `Fil.write/4` and friends.

## Plugin modules

A plugin you share is a module with a public callback:

```elixir
defmodule MyApp.Log do
  require Logger

  def call(op, next, opts) do
    op = next.(op)
    Logger.log(Keyword.get(opts, :level, :debug), "#{op.name} #{op.path}: #{elem(op.result, 0)}")
    op
  end
end
```

A disk lists it in the `:plugins` option of `Fil.disk/1` as `{module, function, opts}`. That's plain data, so the
plugins can come from config along with the adapter options:

```elixir
disk = Fil.disk(adapter: Fil.Adapter.Local, root: "priv/storage", plugins: [{MyApp.Log, :call, level: :info}])
```

`Fil.disk/1` attaches each entry under the name of its module, the same as
`Fil.attach(disk, MyApp.Log, {MyApp.Log, :call}, level: :info)`. Options from config reach the callback as they are,
so a callback with options of its own validates them itself. Anonymous functions can't go into `:plugins`, only into
`Fil.attach/4`.

An `attach/2` is a nice addition for code that builds the disk itself, as with
[Req's plugins](https://req.hexdocs.pm/Req.Request.html#module-writing-plugins). It can validate the options right
away:

```elixir
def attach(disk, opts \\ []), do: Fil.attach(disk, __MODULE__, {__MODULE__, :call}, opts)
```

```elixir
disk = Fil.disk(adapter: Fil.Adapter.Local, root: "priv/storage") |> MyApp.Log.attach(level: :info)
```

`Fil.Plugin.ContentType` is a complete example of a plugin module. `Fil.Plugin.Thumbnails` is a larger one, which
needs all of the content and writes files of its own (see [Writing other files](#writing-other-files)).

To log or measure the operations of every disk, attach a handler to the events in `Fil.Telemetry` instead of a
plugin to each disk. `Fil.Telemetry.attach_default_logger/1` logs them. A plugin that emits events of its own uses a
prefix of its own, because names under `[:fil, ...]` are kept for `Fil`.

## Order

The first plugin attached is the outermost one. It sees an operation first on the way in and last on the way back:

```elixir
disk
|> MyApp.Compression.attach()
|> MyApp.Encryption.attach()

# write: compress, then encrypt, then the adapter
# read:  the adapter, then decrypt, then decompress
```

Plugins that check the content, such as `Fil.Plugin.Validation`, go before plugins that change it, so they check what
the caller wrote and not the compressed or encrypted bytes:

```elixir
disk
|> Fil.Plugin.Validation.attach(max_size: 10_000_000, content_types: ["image/*"])
|> MyApp.Compression.attach()
```

`Fil.Plugin.Thumbnails` collects an image write into memory and decodes it before it calls `next`, so it goes after
`Fil.Plugin.Validation`, whose `:max_size` and content types then refuse an upload before it's read whole, and before
plugins that change content. Its docs show the order.

Plugins from the `:plugins` option are attached first, in the order they're listed. Attaching a name that's already
attached replaces its callback in the same position. `Fil.detach/2` removes it.

## Answering without the adapter

A callback that doesn't call `next` ends the chain. It sets the result itself with `Fil.Op.put_result/2`, and neither
the adapter nor the plugins after it run. A cache does this on a hit:

```elixir
def call(%Fil.Op{name: :read} = op, next, opts) do
  case MyApp.Cache.get(opts[:cache], op.path) do
    {:ok, content} -> Fil.Op.put_result(op, {:ok, content})
    :miss -> next.(op)
  end
end
```

The answer can be content in memory on a read from `Fil.stream/3` too. The caller then gets it as a stream of one
chunk.

## Errors

Errors come back through the chain like any other result, so a callback matches on `op.result` after `next` and can
change it. They're the same structs the caller gets, with the operation and the path already filled in. This one turns
a missing file into an empty one:

```elixir
def call(%Fil.Op{name: :read} = op, next, _opts) do
  case next.(op) do
    %Fil.Op{result: {:error, %Fil.NotFoundError{}}} = op -> Fil.Op.put_result(op, {:ok, ""})
    op -> op
  end
end
```

A callback that answers with an error puts an exception in the result: one of `Fil`'s errors, such as the
`%Fil.AccessDeniedError{reason: :read_only}` of `Fil.Plugin.ReadOnly`, or its own. `Fil` fills in the operation, the
path and the disk of its own errors. A callback that returns something other than a `Fil.Op`, leaves the result empty
or puts anything else in `{:error, _}` raises `ArgumentError`, because that's a bug in the plugin.

A content transform can fail with one of `Fil`'s errors too, such as `Fil.ChecksumMismatchError` from a check that
finds the content tampered with. On a read of content in memory, a transform passed to `Fil.Op.update_result/2` that
raises one turns the read into `{:error, error}`, with the operation, the path and the disk filled in. On a stream, the
error is raised to whoever reads it (see [Streams](#streams)). On a write, one raised while the content is read (by a
transform, or by a stream from `Fil.stream/3`) is the write's result. Any other exception propagates as it is.

A plugin that refuses content returns or raises `Fil.InvalidContentError`, with a `:reason` it documents. Before the
content is read, it answers with `Fil.Op.put_result/2`. While the content is read, it raises the error from a scan
(see [Inspecting content](#inspecting-content)), and the write returns it.

## Content

Change the content of a write with `Fil.Op.update_content/2` and the content of a read with `Fil.Op.update_result/2`,
instead of setting `op.content` or `op.result` directly. Content is in memory (iodata) or a stream, and these
functions handle both:

```elixir
def call(%Fil.Op{name: :write} = op, next, _opts) do
  op
  |> Fil.Op.update_content(iodata: &String.upcase/1, stream: &Stream.map(&1, fn chunk -> String.upcase(chunk) end))
  |> next.()
end
```

`iodata:` gets content in memory as one binary, and `stream:` gets a stream. Each also covers the other kind when it's
alone:

  * a plugin with only `iodata:` still works on streams: `Fil` collects the stream into memory first (on a read, when
    the caller reads it), which costs memory for large files
  * a plugin with only `stream:` gets content in memory as a stream of one chunk, and `Fil` collects the result again

`Fil.Op.materialize/1` collects a stream too, for plugins that need all of the content for something else, such as a
signature.

A write is a stream when the caller passes one to `Fil.write/4`, and a read is one when it comes from `Fil.stream/3`
(`op.streaming` is `true` then). Both are still `:write` and `:read` operations, so a plugin that transforms content
sees every read and write.

### Streams

A stream is an enumerable of binaries. What a plugin can rely on:

  * chunks come in order, and none is empty
  * its type says nothing: a `File.Stream` the caller passed may arrive wrapped in a `Stream`, so enumerate it and
    don't match on its struct
  * their size depends on where the stream comes from (the caller's stream, an upload, the adapter, the network) and
    says nothing about the content: a chunk isn't a line, a record or a multiple of a block size. A transform that
    needs whole lines or blocks buffers them itself
  * a transform returns iodata of any size, including none, so it may change the chunk boundaries. `Fil` drops empty
    chunks before the adapter or the caller sees them. Return output as it's ready, in pieces, rather than holding it
    back, so memory use doesn't grow with the file
  * the functions run lazily, in the process that reads the stream. On a write that's usually the one that called
    `Fil.write/4`, but an HTTP client may read the content in a process of its own (an S3 disk on HTTP/2, see
    `Fil.Adapter.S3`). On a read it's whichever process enumerates the stream from `Fil.stream/3`, which may not be
    the one that called it. A resource that belongs to a process, such as a `:zlib` port, is opened and closed while
    the stream is read, not in the callback
  * a stream from `Fil.stream/3` can be read more than once, and the functions then run again from the start. State
    for one pass goes into the start function of `Stream.transform/5`, not into the callback
  * errors are `Fil`'s error structs, such as `Fil.ChecksumMismatchError` for content that fails a check. On content
    in memory, a transform that raises one turns the read into `{:error, error}`. On a stream, it's raised to whoever
    reads the stream, with the operation, the path and the disk filled in. A write that raises leaves nothing behind

A transform of each chunk on its own is `Stream.map/2`, as in the example above. A transform that keeps state from one
chunk to the next, or adds something after the last one (compression, encryption), builds a new stream with
`Stream.transform/5`, whose start function runs each time the stream is read:

```elixir
def call(%Fil.Op{name: :write} = op, next, _opts) do
  op
  |> Fil.Op.update_content(iodata: &:zlib.gzip/1, stream: &gzip/1)
  |> next.()
end

def call(%Fil.Op{name: :read} = op, next, _opts) do
  op
  |> next.()
  |> Fil.Op.update_result(iodata: &:zlib.gunzip/1, stream: &gunzip/1)
end

def call(op, next, _opts), do: next.(op)

defp gzip(chunks) do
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
```

`gunzip/1` is the same with `inflateInit/2` and `inflate/2`. Content in memory goes to `stream:` as a stream of one
chunk when there's no `iodata:`, so one function can cover both. A plugin like this one changes the size of reads, so it
reports that in its stats too (see [Ranges](#ranges)).

A transform can change the size of the content, so `Fil.Op.update_content/2` drops the `:size` option of the write.
On S3, a stream without a size is uploaded in parts. A plugin that knows the new size declares it again with
`Fil.Op.put_option(op, :size, size)`, so S3 can send the stream in one request.

### Ranges

`Fil.read/3` and `Fil.stream/3` take `offset:` and `length:` to read part of a file, and `Fil.Plug` uses them for
`Range` requests. A plugin needs to do nothing to read the right part:

  * the adapter reads only the part, and the result comes back through the plugins as usual
  * a plugin that transforms the result with `Fil.Op.update_result/2` gets the whole file instead, because a part of
    compressed or encrypted bytes can't be decompressed or decrypted on its own. `Fil` reads the file again for it and
    cuts the part from what the plugins return. A stream reads nothing until it's enumerated, so only content in
    memory is read twice
  * a plugin that answers with `Fil.Op.put_result/2` instead of calling `next`, such as a cache, answers with the whole
    file too, and `Fil` cuts the part from it. A result set with `Fil.Op.put_result/2` after `next`, such as the stream
    wrapped for a measurement, is still the part

So offsets always count bytes of the content as the caller gets it. The options are in `op.options`: a plugin that
keeps what a read returned, such as a cache, checks for `:offset` and `:length` there and keeps only whole files.

A plugin that transforms the result changes what the scans of other plugins (`Fil.Op.scan_result/4`) see on a ranged
read:

  * a scan attached before the transforming plugin reads the file from its start, not the part the caller gets. On
    `Fil.stream/3`, it reads only up to the end of the part, and its `done` doesn't run, because `Fil` stops reading
    once the part is cut
  * a scan attached after it doesn't run on a ranged `Fil.stream/3`, because the whole file is read again past it, so
    a scan that refuses content doesn't refuse it there. On a ranged `Fil.read/3`, it runs on the part, because
    content in memory is scanned before the transform

A scan that has to run on every read is attached before the transforming plugin and accepts that it sees more than the
part (with no `done` on a ranged stream), or checks `op.options` for `:offset` and `:length`, as a cache does, to
tell which reads it may miss.

`Fil.stat/3` and `Fil.ls/3` describe the content the same way, as `Fil.read/3` and `Fil.stream/3` return it. `Fil.Plug`
resolves a range against the size in the stat and sends it as the total in `content-range`, so a plugin that changes the
size of reads sets `size` in the `:stat` result and in the stats of the `:ls` result to the size it delivers. A plugin
that can't know that size without reading the file, such as one that decompresses, sets it to `nil`. `Fil.Plug` then
answers every range request with the whole file and sends no `accept-ranges`. The etag stays the storage's own, so
conditional requests work either way. For the gzip plugin above, with its read clause moved into the `case`:

```elixir
def call(%Fil.Op{name: :write} = op, next, _opts) do
  op
  |> Fil.Op.update_content(iodata: &:zlib.gzip/1, stream: &gzip/1)
  |> next.()
end

def call(op, next, _opts) do
  case next.(op) do
    %Fil.Op{name: :read} = op ->
      Fil.Op.update_result(op, iodata: &:zlib.gunzip/1, stream: &gunzip/1)

    %Fil.Op{name: :stat, result: {:ok, stat}} = op ->
      Fil.Op.put_result(op, {:ok, %{stat | size: nil}})

    %Fil.Op{name: :ls, result: {:ok, refs}} = op ->
      refs = Enum.map(refs, &put_in(&1.stat.size, nil))
      Fil.Op.put_result(op, {:ok, refs})

    op ->
      op
  end
end
```

A plugin that knows the size it delivers reports that instead of `nil`. One that puts a fixed `@header` before every
read adds its length, and skips stats without a size, such as directories on object stores:

```elixir
defp delivered(%Fil.Stat{size: size} = stat) when is_integer(size), do: %{stat | size: size + byte_size(@header)}
defp delivered(stat), do: stat
```

It applies `delivered/1` to the `:stat` result and to each stat of the `:ls` result, as the gzip plugin sets `nil`.

## Inspecting content

A plugin that only looks at the content, to check it, count it or hash it, reads it with `Fil.Op.scan_content/4` on a
write and `Fil.Op.scan_result/4` on a read. They take an accumulator, a function that gets each chunk with it, and a
function that gets the last accumulator once the content has ended:

```elixir
def call(%Fil.Op{name: :write} = op, next, _opts) do
  op
  |> Fil.Op.scan_content(:header, &check_header/2)
  |> next.()
end

def call(op, next, _opts), do: next.(op)

# The first chunk has to start with the CSV header, the rest isn't looked at.
defp check_header(chunk, :header) do
  if String.starts_with?(chunk, "id,email,"), do: :body, else: raise(%Fil.InvalidContentError{reason: :csv_header})
end

defp check_header(_chunk, :body), do: :body
```

Unlike `Fil.Op.update_content/2`, a scan leaves the content as it is: the same chunks, and the `:size` option of the
write stays, so S3 still sends a stream of known size in one request. Content in memory is scanned right away, as one
chunk. A stream is scanned as the adapter reads it, and each chunk is passed on only after the function has seen it.

A scan refuses the content by raising `Fil.InvalidContentError`, from the function or from the end. The write returns
the error and writes nothing, on every adapter: the end runs before the storage keeps the last chunk. Anything else
raised propagates, as a bug in the plugin.

What a scan finds in a stream exists only once the adapter has read it, after `next` returned, and the stream's
functions can't change the op. A plugin that needs the result on its way back sends it from the end to the process
that called it.

## Paths

A plugin may rewrite `op.path` (to put everything under a tenant prefix, for example). The path is normalized again
before the adapter sees it, so a rewritten path can't escape the disk root either: it fails with a
`Fil.InvalidPathError` whose `:reason` is `:ebadpath`.

## Copies and renames

A `Fil.cp/3` or `Fil.rename/3` within one disk is a single `:cp` or `:rename` operation, with the destination in
`op.dest`. Across two disks, `Fil` streams from the source disk and writes the stream to the destination disk (and
deletes the source after a rename), so each disk's plugins see ordinary reads, writes and deletes. In
`Fil.Telemetry`, those operations are nested in a `:cp` or `:rename` event. A rename off a disk with
`Fil.Plugin.ReadOnly` is refused before the read, so no plugin sees it. A plugin of your own that refuses `:rm` fails
the rename on the delete, after the copy, and the copy stays at the destination, because `Fil` can't tell beforehand
that a plugin of your own refuses deletes. To refuse every change to a disk, attach `Fil.Plugin.ReadOnly`.

## Writing other files

A plugin can call `Fil` itself, to write, delete or copy files of its own along with the one the operation is about.
`Fil.Plugin.Thumbnails` writes resized copies of an image, and deletes, copies and renames them with it.

Those calls go to `op.disk`, so they run through all of the disk's plugins again, including the one that makes them.
The plugin recognises its own files and passes their operations on, or it calls itself forever. This one keeps a
metadata file next to each file under `meta/`, and deletes it with the file:

```elixir
def call(%Fil.Op{path: "meta/" <> _path} = op, next, _opts), do: next.(op)

def call(%Fil.Op{name: :rm, path: path} = op, next, _opts) do
  op = next.(op)

  with {:ok, _ref} <- op.result,
       {:error, error} <- Fil.rm(op.disk, "meta/" <> path) do
    Fil.Op.put_result(op, {:error, error})
  else
    # The metadata file is deleted, or the operation itself failed.
    _other -> op
  end
end

def call(op, next, _opts), do: next.(op)
```

It takes the path from the op before `next`, because a plugin attached after it may rewrite `op.path`, and the op
that `next` returns has the rewritten one. For the same reason, attach such a plugin before plugins that rewrite paths
or change content (compression, encryption), so it sees the paths and the content the caller passed. Its own calls
still go through those plugins.

When the plugin's own call fails after the operation succeeded, it returns that error, with the path of its own file.
In `Fil.Telemetry`, its calls are operations of their own, nested in the caller's.
