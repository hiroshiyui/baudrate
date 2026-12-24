defmodule Baudrate.Federation.RemoteJSON do
  @moduledoc """
  Decodes JSON written by another server.

  Every remote document goes through `decode/1` rather than `Jason.decode/1`.
  It removes U+0000 from every string, keys included. JSON may carry one as an
  escape and `is_binary/1` and the length bounds accept it, but a PostgreSQL
  text column cannot hold it: the insert **raises** instead of returning a
  changeset error. In the inbound worker a raise is a retry, and an actor's
  later activities wait behind its oldest one, so a stream of such posts
  relayed by a followed community held up everything else it sent.

  Removing it here, before any check runs, means a value is checked and stored
  in the same form.
  """

  @doc "Decodes `body`, removing U+0000 from every string and object key."
  @spec decode(binary()) :: {:ok, term()} | {:error, Jason.DecodeError.t()}
  def decode(body) when is_binary(body) do
    with {:ok, term} <- Jason.decode(body) do
      # A raw 0x00 is invalid JSON, so the escape is the only way in.
      if String.contains?(body, "\\u0000"), do: {:ok, strip(term)}, else: {:ok, term}
    end
  end

  defp strip(string) when is_binary(string), do: String.replace(string, <<0>>, "")
  defp strip(list) when is_list(list), do: Enum.map(list, &strip/1)
  defp strip(map) when is_map(map), do: Map.new(map, fn {k, v} -> {strip(k), strip(v)} end)
  defp strip(other), do: other
end
