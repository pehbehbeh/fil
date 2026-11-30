defmodule Fil.Support.PathTest do
  alias Fil.Support.Path

  use ExUnit.Case, async: true

  test "parents/2 collects the directories of paths that share a deep prefix once each, sorted" do
    deep = Enum.map_join(1..200, "/", &"d#{&1}")
    paths = ["#{deep}/z.txt", "#{deep}/x/y.txt", "d1/d2/a.txt", "#{deep}/x/w.txt", "top.txt"]

    expected =
      1..200
      |> Enum.map(&Enum.map_join(1..&1, "/", fn n -> "d#{n}" end))
      |> Enum.concat(["#{deep}/x"])
      |> Enum.sort()

    assert Path.parents(paths, ".") == expected
    assert Path.parents(paths, "d1") == List.delete(expected, "d1")
  end
end
