defmodule Baudrate.Content.RevisionDiff do
  @moduledoc """
  The difference between two versions of a text, at a bounded cost.

  `String.myers_difference/2` takes time and memory that grow with the square
  of the number of differences: two unrelated texts of 4,000 characters needed
  over a gigabyte, a body may hold 64 KB, and the history pages compute the
  difference for any visitor who asks.

  The common beginning and end are set aside first, so one edit in a long text
  stays exact to the character. What is left is compared:

    * character by character while it is at most 1,000 characters;
    * otherwise line by line, while it is at most 1,000 lines;
    * otherwise not at all: the old text is shown as removed, the new as added.
  """

  # Both versions together. A thousand unrelated items cost about 20 MB.
  @max_items 1_000

  @type edit :: {:eq | :del | :ins, String.t()}

  @doc "Returns `{tag, text}` tuples, `tag` being `:eq`, `:del` or `:ins`."
  @spec compute(String.t() | nil, String.t() | nil) :: [edit()]
  def compute(old, new) do
    {prefix, old, new} = split_common(String.graphemes(old || ""), String.graphemes(new || ""))
    {suffix, old, new} = split_common(Enum.reverse(old), Enum.reverse(new))

    Enum.reject(
      [eq: Enum.join(Enum.reverse(prefix))] ++
        middle(Enum.reverse(old), Enum.reverse(new)) ++ [eq: Enum.join(suffix)],
      fn {_tag, text} -> text == "" end
    )
  end

  # The common head, reversed, and what follows it in each list.
  defp split_common(a, b, acc \\ [])
  defp split_common([x | a], [x | b], acc), do: split_common(a, b, [x | acc])
  defp split_common(a, b, acc), do: {acc, a, b}

  defp middle(old, new) do
    if small?(old, new) do
      difference(old, new)
    else
      {old, new} = {Enum.join(old), Enum.join(new)}
      {old_lines, new_lines} = {lines(old), lines(new)}

      if small?(old_lines, new_lines),
        do: difference(old_lines, new_lines),
        else: [del: old, ins: new]
    end
  end

  defp small?(a, b), do: length(a) + length(b) <= @max_items

  defp difference(a, b) do
    for {tag, items} <- List.myers_difference(a, b), do: {tag, Enum.join(items)}
  end

  # Each line keeps its line break, so joining them gives the text back.
  defp lines(text), do: String.split(text, ~r/(?<=\n)/)
end
