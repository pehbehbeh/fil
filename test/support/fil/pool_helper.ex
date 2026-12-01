defmodule Fil.PoolHelper do
  @moduledoc false

  # A Finch pool with no free connection, for the cloud adapters' pool timeout. The only connection is held by a request
  # to a local socket that accepts and never answers, so the next request through the pool waits out `:pool_timeout`.
  # Everything is started under the test's supervisor, so it stops with the test.

  import ExUnit.Callbacks, only: [start_supervised!: 1, start_supervised!: 2]

  @doc """
  Exhausts a pool named `finch`, and returns the endpoint it reaches and the `:req_options` that send requests through
  it. The name has to be unique among the tests that run at the same time.
  """
  @spec exhaust(atom()) :: %{endpoint: String.t(), req_options: keyword()}
  def exhaust(finch) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    endpoint = "http://127.0.0.1:#{port}"
    test = self()

    start_supervised!({Finch, name: finch, pools: %{default: [size: 1, count: 1]}})
    start_supervised!({Task, fn -> accept(listener, test) end}, id: :listener)
    start_supervised!({Task, fn -> Req.request(url: endpoint, finch: finch, retry: false) end}, id: :stalled)

    receive do
      :accepted -> :ok
    after
      1_000 -> raise "the stalled request didn't connect"
    end

    %{endpoint: endpoint, req_options: [finch: finch, pool_timeout: 50]}
  end

  defp accept(listener, test) do
    {:ok, _socket} = :gen_tcp.accept(listener)
    send(test, :accepted)
    Process.sleep(:infinity)
  end
end
