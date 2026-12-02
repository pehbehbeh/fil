defmodule Fil.WindowHelper do
  @moduledoc false

  @doc """
  Runs `fun` and returns the start of the `window` it ran in (Unix seconds) with its result. Runs it again when a window
  ended while it ran, so a test can assert on the window without failing on the hour.
  """
  @spec within(pos_integer(), (-> result)) :: {integer(), result} when result: term()
  def within(window, fun) do
    started = window_start(window)
    result = fun.()

    if window_start(window) == started, do: {started, result}, else: within(window, fun)
  end

  defp window_start(window) do
    now = System.os_time(:second)
    now - rem(now, window)
  end
end
