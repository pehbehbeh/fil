defmodule Fil.Support.SigningTimeTest do
  alias Fil.Support.SigningTime

  use ExUnit.Case, async: true

  @now ~U[2026-10-15 12:34:56Z]

  describe "put/2" do
    test "signs now and expires :expires_in later, 900 seconds by default" do
      assert SigningTime.put([expires_in: 60, query: []], @now) ==
               [query: [], signed_at: @now, expires_at: ~U[2026-10-15 12:35:56Z]]

      assert SigningTime.put([], @now) == [signed_at: @now, expires_at: ~U[2026-10-15 12:49:56Z]]
    end

    test "signs at the start of the window and expires :expires_in after its end" do
      assert SigningTime.put([window: 3600, expires_in: 1800], @now) ==
               [signed_at: ~U[2026-10-15 12:00:00Z], expires_at: ~U[2026-10-15 13:30:00Z]]
    end

    test "signs at :signed_at" do
      signed_at = ~U[2026-10-15 12:30:00Z]

      assert SigningTime.put([signed_at: signed_at, expires_in: 300], @now) ==
               [signed_at: signed_at, expires_at: ~U[2026-10-15 12:35:00Z]]
    end

    test "drops the sub-second part of now" do
      assert [signed_at: ~U[2026-10-15 12:34:56Z], expires_at: _expires_at] =
               SigningTime.put([], ~U[2026-10-15 12:34:56.789123Z])
    end

    test "caps :window and :expires_in at 7 days together" do
      assert [signed_at: _signed_at, expires_at: _expires_at] =
               SigningTime.put([window: 6 * 24 * 60 * 60, expires_in: 24 * 60 * 60], @now)

      assert_raise ArgumentError, ~r/:window and :expires_in options can be at most 604800 seconds/, fn ->
        SigningTime.put([window: 6 * 24 * 60 * 60, expires_in: 24 * 60 * 60 + 1], @now)
      end
    end

    test "refuses a :signed_at in the future or one whose URL has expired" do
      assert_raise ArgumentError, ~r/:signed_at option can't be in the future/, fn ->
        SigningTime.put([signed_at: ~U[2026-10-15 12:34:57Z]], @now)
      end

      assert_raise ArgumentError, ~r/has already expired/, fn ->
        SigningTime.put([signed_at: ~U[2026-10-15 12:33:55Z], expires_in: 60], @now)
      end

      assert [signed_at: _signed_at, expires_at: ~U[2026-10-15 12:34:56Z]] =
               SigningTime.put([signed_at: ~U[2026-10-15 12:33:56Z], expires_in: 60], @now)
    end

    test "can't take :window and :signed_at together" do
      assert_raise ArgumentError, ~r/:window and :signed_at options can't be combined/, fn ->
        SigningTime.put([window: 3600, signed_at: @now], @now)
      end
    end
  end
end
