defmodule Fil.Support.SigningTime do
  @moduledoc false

  # Adapters and plugins get `:signed_at` and `:expires_at` instead of `:expires_in`, so none of them reads the clock,
  # and a window gives the same URL on every call.

  @default_expires_in 900
  @max_expires_in 7 * 24 * 60 * 60

  @spec default_expires_in() :: pos_integer()
  def default_expires_in, do: @default_expires_in

  @spec max_expires_in() :: pos_integer()
  def max_expires_in, do: @max_expires_in

  @doc """
  Replaces `:expires_in`, `:window` and `:signed_at` in `opts` with the `:signed_at` and `:expires_at` of a URL signed
  at `now`. Raises an `ArgumentError` for combinations that can't be signed.
  """
  @spec put(keyword(), DateTime.t()) :: keyword()
  def put(opts, %DateTime{} = now) do
    {timing, rest} = Keyword.split(opts, [:expires_in, :window, :signed_at])
    expires_in = Keyword.get(timing, :expires_in, @default_expires_in)
    now_unix = DateTime.to_unix(now)
    {signed_unix, expires_unix} = signing_time(timing[:window], timing[:signed_at], expires_in, now_unix)
    signed_at = DateTime.from_unix!(signed_unix)
    expires_at = DateTime.from_unix!(expires_unix)

    Keyword.merge(rest, signed_at: signed_at, expires_at: expires_at)
  end

  defp signing_time(nil, nil, expires_in, now), do: {now, now + expires_in}

  defp signing_time(window, nil, expires_in, now) do
    if window + expires_in > @max_expires_in do
      raise ArgumentError,
            "the :window and :expires_in options can be at most #{@max_expires_in} seconds (7 days) together, " <>
              "got: #{window} and #{expires_in}"
    end

    start = now - rem(now, window)
    {start, start + window + expires_in}
  end

  defp signing_time(nil, %DateTime{} = signed_at, expires_in, now) do
    signed_at_unix = DateTime.to_unix(signed_at)

    cond do
      signed_at_unix > now ->
        raise ArgumentError, "the :signed_at option can't be in the future, got: #{inspect(signed_at)}"

      signed_at_unix + expires_in < now ->
        raise ArgumentError,
              "a URL signed at #{inspect(signed_at)} has already expired after #{expires_in} seconds (:expires_in)"

      true ->
        {signed_at_unix, signed_at_unix + expires_in}
    end
  end

  defp signing_time(_window, _signed_at, _expires_in, _now) do
    raise ArgumentError, "the :window and :signed_at options can't be combined"
  end
end
