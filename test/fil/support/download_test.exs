defmodule Fil.Support.DownloadTest do
  alias Fil.Support.Download

  use ExUnit.Case, async: true

  import Plug.Conn

  setup {Req.Test, :verify_on_exit!}

  test "the body of an error is collected only up to a cap" do
    chunk = String.duplicate("x", 64 * 1024)

    Req.Test.expect(__MODULE__, fn conn ->
      conn = send_chunked(conn, 500)

      Enum.reduce(1..64, conn, fn _n, conn ->
        {:ok, conn} = chunk(conn, chunk)
        conn
      end)
    end)

    relay = %Download{to: self(), ref: make_ref(), monitor: make_ref(), idle_timeout: :infinity}

    assert {:ok, %{status: 500, body: body}} =
             Req.get("http://storage.test/a.txt",
               plug: {Req.Test, __MODULE__},
               retry: false,
               into: Download.into(relay, nil)
             )

    assert byte_size(body) == 256 * 1024
  end
end
