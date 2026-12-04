defmodule Baudrate.Text do
  @moduledoc """
  Length and truncation counted in Unicode codepoints.

  PostgreSQL's `varchar(n)` and Ecto's `validate_length/3` (since Ecto 3.15)
  both count codepoints, while `String.length/1` and `String.slice/3` count
  graphemes. A grapheme can hold many codepoints (combining marks, emoji ZWJ
  sequences, flags), so text cut to *n* graphemes can still overflow an
  *n*-character column: the changeset rejects it, or a schemaless write raises.
  Bound every string headed for a column with `truncate/2`, and compare against
  a column's limit with `codepoint_length/1`.
  """

  @doc """
  Number of codepoints in `text`, the unit a column limit counts.

      iex> Baudrate.Text.codepoint_length("e\\u0301")
      2
  """
  @spec codepoint_length(String.t()) :: non_neg_integer()
  def codepoint_length(text) when is_binary(text) do
    # Every codepoint is at least one byte, so a short binary needs no walk.
    if byte_size(text) <= 1, do: byte_size(text), else: count(text, 0)
  end

  defp count(<<_::utf8, rest::binary>>, n), do: count(rest, n + 1)
  # A byte that starts no valid codepoint still occupies one column slot.
  defp count(<<_, rest::binary>>, n), do: count(rest, n + 1)
  defp count(<<>>, n), do: n

  @doc """
  The longest prefix of whole graphemes holding at most `max` codepoints.

  Never splits a grapheme, so a cut never leaves half an emoji or a base letter
  without its accent; a single grapheme longer than `max` is dropped whole.

      iex> Baudrate.Text.truncate("héllo", 3)
      "hél"

      iex> Baudrate.Text.truncate(String.duplicate("e\\u0301", 3), 5)
      "e\\u0301e\\u0301"
  """
  @spec truncate(String.t(), non_neg_integer()) :: String.t()
  def truncate(text, max) when is_binary(text) and is_integer(max) and max >= 0 do
    if byte_size(text) <= max or codepoint_length(text) <= max,
      do: text,
      else: take(text, max, "")
  end

  defp take(text, budget, acc) do
    case String.next_grapheme(text) do
      {grapheme, rest} ->
        size = codepoint_length(grapheme)

        if size <= budget,
          do: take(rest, budget - size, acc <> grapheme),
          else: acc

      nil ->
        acc
    end
  end
end
