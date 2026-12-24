defmodule Baudrate.Content.SourceUrl do
  @moduledoc """
  Bounds the `url` another server gives for its own page ("View original").

  The column has a limit, and a longer value makes the insert **raise** rather
  than fail the changeset. In the inbound worker a raise is a retry with the
  sender's later activities waiting behind it; in a feed bot it ended the
  fetch. The link is a convenience, so an over-long one is dropped and the post
  is kept.
  """

  import Ecto.Changeset

  @max_bytes 2048

  @doc "Drops a `url` change longer than #{@max_bytes} bytes."
  @spec bound(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def bound(changeset) do
    case get_change(changeset, :url) do
      url when is_binary(url) and byte_size(url) > @max_bytes -> delete_change(changeset, :url)
      _ -> changeset
    end
  end
end
