defmodule Baudrate.Content.TitleDeriver do
  @moduledoc """
  Derives article titles from content when no explicit title is available.

  Used when materializing timeline items or comments into articles, and by
  the federation inbox handler when receiving AP objects without a `name`
  field.
  """

  @doc """
  Derives a title from an AP object map and body text.

  Article/Page objects use the `"name"` field. For Notes or objects
  without a name, extracts the first line with text of the body text and truncates
  it to 80 graphemes.

  Returns `"Untitled"` when both the name and body are empty.
  """
  @spec derive_title(map(), String.t() | nil) :: String.t()
  def derive_title(%{"name" => name}, body) when is_binary(name) do
    # A name of spaces would fail the title's `validate_required` and drop the
    # post.
    case String.trim(name) do
      "" -> derive_title(%{}, body)
      name -> truncate_title(name, 255)
    end
  end

  def derive_title(_object, body) when is_binary(body) do
    body
    |> String.split("\n")
    |> Enum.find_value("Untitled", fn line ->
      case String.trim(line) do
        "" -> nil
        line -> truncate_title(line, 80)
      end
    end)
  end

  def derive_title(_object, _body), do: "Untitled"

  @doc """
  Derives a title from a plain body string (no AP object context).

  Extracts the first line and truncates to 80 graphemes.
  """
  @spec derive_title_from_body(String.t() | nil) :: String.t()
  def derive_title_from_body(body), do: derive_title(%{}, body)

  @doc """
  Truncates a title to at most `max_len` graphemes, ellipsis included.

  For CJK text (no spaces), cuts at `max_len - 1` and appends "…".
  For space-separated text, breaks at the last word boundary before
  `max_len` to avoid mid-word cuts.

  `max_len` is a hard ceiling, not an approximation: the result feeds
  `Article.remote_changeset/2` and `Federation.TimelineItem.changeset/2`, both of
  which cap `:title` at 255. Counting the ellipsis on top of `max_len` would
  make a 255-grapheme CJK title fail validation and silently drop the inbound
  article.
  """
  @spec truncate_title(String.t(), pos_integer()) :: String.t()
  def truncate_title(text, max_len) when is_binary(text) do
    if Baudrate.Text.codepoint_length(text) <= max_len do
      text
    else
      chunk = Baudrate.Text.truncate(text, max_len - 1)

      case String.contains?(chunk, " ") do
        true ->
          chunk
          |> String.replace(~r/\s+\S*$/, "")
          |> Kernel.<>("…")

        false ->
          chunk <> "…"
      end
    end
  end
end
