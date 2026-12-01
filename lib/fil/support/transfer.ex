defmodule Fil.Support.Transfer do
  @moduledoc false

  alias Fil.Disk
  alias Fil.Op
  alias Fil.Ref

  @type name :: :cp | :rename

  @typedoc """
  How a copy or a move runs:

    * `:native`: the adapter's own copy or move, on one disk
    * `:own_path`: a copy or move onto its own path from another disk of the same storage, or onto the same
      `c:Fil.Adapter.location/2`, which leaves the file where it is (`Fil.Op` checks that it's there)
    * `:stream`: a read from the source and a write to the destination
    * `:stream_and_rm`: the same, then a delete of the source
    * `{:error, exception}`: refused before anything is copied
  """
  @type plan :: :native | :own_path | :stream | :stream_and_rm | {:error, Exception.t()}

  @spec run(name(), Ref.t(), Ref.t(), keyword()) :: Fil.result(Ref.t())
  def run(name, %Ref{} = src, %Ref{} = dest, opts) do
    caller = %Op{disk: src.disk, name: name, path: src.path, dest: dest.path, options: opts}
    metadata = %{dest_disk: dest.disk}

    with {:ok, src} <- Op.resolve(src, caller, metadata),
         {:ok, dest} <- Op.resolve(dest, caller, metadata) do
      op = %{caller | path: src.path, dest: dest.path}

      name
      |> plan(src, dest)
      |> execute(op, src, dest)
    end
  end

  # Only equal disks use the adapter's copy. Disks of the same storage may differ in plugins, which transform the
  # content on the way in or out, and in credentials, which may only read on one side or only write on the other.
  @spec plan(name(), Ref.t(), Ref.t()) :: plan()
  def plan(_name, %Ref{disk: disk}, %Ref{disk: disk}), do: :native

  def plan(name, src, dest) do
    cond do
      same_file?(src, dest) -> :own_path
      name == :cp -> :stream
      # The delete of a read-only source would fail after the copy and leave the copy behind.
      Disk.read_only?(src.disk) -> {:error, %Fil.AccessDeniedError{path: src.path, disk: src.disk, reason: :read_only}}
      true -> :stream_and_rm
    end
  end

  # Disks whose roots overlap name one file with two paths, which only the adapter's `c:Fil.Adapter.location/2` sees.
  defp same_file?(src, dest) do
    (src.path == dest.path and Disk.same_storage?(src.disk, dest.disk)) or same_location?(src, dest)
  end

  defp same_location?(
         %Ref{disk: %Disk{adapter: {module, src_state}}} = src,
         %Ref{disk: %Disk{adapter: {module, dest_state}}} = dest
       ) do
    Code.ensure_loaded?(module) and function_exported?(module, :location, 2) and
      module.location(src_state, src.path) == module.location(dest_state, dest.path)
  end

  defp same_location?(_src, _dest), do: false

  defp execute(:native, op, _src, _dest), do: Op.run(op)

  defp execute(:own_path, op, src, dest) do
    with {:ok, _ref} <- Op.run(%{op | dest: src.path}), do: {:ok, dest}
  end

  # The write sends the stream with the size the source's adapter found, if it did. An error the source raises while
  # it's streamed, or a source that changes size meanwhile, comes back from the write with the source's context.
  defp execute(:stream, op, src, dest) do
    Op.span(op, %{dest_disk: dest.disk}, fn ->
      with {:ok, content} <- Fil.stream(src), do: Fil.write(dest, content, op.options)
    end)
  end

  defp execute(:stream_and_rm, op, src, dest) do
    Op.span(op, %{dest_disk: dest.disk}, fn ->
      with {:ok, content} <- Fil.stream(src),
           {:ok, dest} <- Fil.write(dest, content, op.options),
           {:ok, _src} <- Fil.rm(src) do
        {:ok, dest}
      end
    end)
  end

  defp execute({:error, _error} = refused, op, _src, dest), do: Op.span(op, %{dest_disk: dest.disk}, fn -> refused end)
end
