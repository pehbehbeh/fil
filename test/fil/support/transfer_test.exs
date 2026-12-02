defmodule Fil.Support.TransferTest do
  alias Fil.Support.Transfer

  use ExUnit.Case, async: true

  setup do
    disk = Fil.disk(adapter: Fil.Adapter.Memory)
    %{disk: disk, attached: Fil.PluginHelper.same_storage(disk)}
  end

  test "equal disks use the adapter's copy or move, also onto the same path", %{disk: disk} do
    for name <- [:cp, :rename], dest <- ["b.txt", "a.txt"] do
      assert Transfer.plan(name, Fil.ref(disk, "a.txt"), Fil.ref(disk, dest)) == :native
    end
  end

  test "the same path on another disk of the same storage stays where it is", %{disk: disk, attached: attached} do
    for name <- [:cp, :rename] do
      assert Transfer.plan(name, Fil.ref(disk, "a.txt"), Fil.ref(attached, "a.txt")) == :own_path
    end
  end

  test "the same file on a disk rooted inside the other stays where it is", %{disk: disk} do
    nested = Fil.disk(adapter: Fil.Adapter.Memory, root: "sub")

    for name <- [:cp, :rename] do
      assert Transfer.plan(name, Fil.ref(disk, "sub/a.txt"), Fil.ref(nested, "a.txt")) == :own_path
      assert Transfer.plan(name, Fil.ref(nested, "a.txt"), Fil.ref(disk, "sub/a.txt")) == :own_path
    end
  end

  test "another path or another storage streams the file, and a move deletes the source",
       %{disk: disk, attached: attached} do
    other = Fil.disk(adapter: Fil.Adapter.Memory, root: "other")

    for dest <- [Fil.ref(other, "a.txt"), Fil.ref(attached, "b.txt")] do
      assert Transfer.plan(:cp, Fil.ref(disk, "a.txt"), dest) == :stream
      assert Transfer.plan(:rename, Fil.ref(disk, "a.txt"), dest) == :stream_and_rm
    end
  end

  test "a move off a read-only disk is refused, a copy isn't", %{disk: disk} do
    read_only = Fil.Plugin.ReadOnly.attach(disk)
    other = Fil.disk(adapter: Fil.Adapter.Memory, root: "other")

    assert Transfer.plan(:cp, Fil.ref(read_only, "a.txt"), Fil.ref(other, "a.txt")) == :stream

    assert {:error, %Fil.AccessDeniedError{path: "a.txt", reason: :read_only}} =
             Transfer.plan(:rename, Fil.ref(read_only, "a.txt"), Fil.ref(other, "a.txt"))
  end
end
