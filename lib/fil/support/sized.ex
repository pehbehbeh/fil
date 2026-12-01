defmodule Fil.Support.Sized do
  @moduledoc false

  # A stream from an adapter with the size and the content type the adapter found when it checked the file. They
  # belong to this stream only: a plugin that transforms the content builds a new stream, which has neither, so they
  # can't go stale. `Fil.write/4` sends it with its size, so storage that needs the size up front (S3) can stream, and
  # with its content type, so a copy across disks keeps it. `:context` is the context of the read
  # (`Fil.Support.Content.put_context/3`), for the error when the file changes size meanwhile.

  @enforce_keys [:stream]
  defstruct [:stream, :size, :content_type, context: []]

  @type t :: %__MODULE__{
          stream: Enumerable.t(),
          size: non_neg_integer() | nil,
          content_type: String.t() | nil,
          context: keyword()
        }

  defimpl Enumerable do
    def reduce(%{stream: stream}, acc, fun), do: Enumerable.reduce(stream, acc, fun)
    def count(_sized), do: {:error, __MODULE__}
    def member?(_sized, _element), do: {:error, __MODULE__}
    def slice(_sized), do: {:error, __MODULE__}
  end
end
