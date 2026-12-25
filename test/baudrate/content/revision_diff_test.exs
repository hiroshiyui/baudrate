defmodule Baudrate.Content.RevisionDiffTest do
  use ExUnit.Case, async: true

  alias Baudrate.Content.RevisionDiff

  # Rejoined, a diff gives back both texts, whichever way it was made.
  defp assert_exact(old, new) do
    diff = RevisionDiff.compute(old, new)

    side = fn kind ->
      for {k, text} <- diff, k in [:eq, kind], into: "", do: IO.iodata_to_binary(text)
    end

    assert side.(:del) == old
    assert side.(:ins) == new
    diff
  end

  test "a small edit is shown by character" do
    assert {:ins, "very "} in assert_exact("a good day", "a very good day")
  end

  test "texts that are equal, empty or not Latin" do
    assert_exact("same", "same")
    assert_exact("", "new")
    assert_exact("old", "")
    assert_exact("台灣漢語的文章", "台灣漢語的一篇文章")
    assert_exact("a👩‍👩‍👧b", "a👨‍👩‍👧b")
  end

  test "a long text falls back to lines, and a very long one to the whole of it" do
    lines = for n <- 1..400, do: "line #{n}\n"
    assert_exact(Enum.join(lines), lines |> Enum.reverse() |> Enum.join())

    # Nothing in common but the last line break.
    assert [{:del, _}, {:ins, _}, {:eq, _}] =
             assert_exact(String.duplicate("a\n", 5_000), String.duplicate("b\n", 5_000))
  end

  test "two unlike texts of the longest size cost next to nothing" do
    old = Enum.map_join(1..8_000, " ", &Integer.to_string(&1 * 7919, 36))
    new = Enum.map_join(1..8_000, " ", &Integer.to_string(&1 * 104_729, 36))

    # Reductions, not time: the machine may be busy. It was in the billions.
    {:reductions, before} = Process.info(self(), :reductions)
    assert_exact(old, new)
    {:reductions, now} = Process.info(self(), :reductions)
    assert now - before < 50_000_000
  end
end
