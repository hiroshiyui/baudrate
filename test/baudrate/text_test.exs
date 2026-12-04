defmodule Baudrate.TextTest do
  use ExUnit.Case, async: true

  alias Baudrate.Text

  doctest Baudrate.Text

  # 1 grapheme, 2 codepoints
  @accented "e\u0301"
  # 1 grapheme, 7 codepoints (family emoji, ZWJ sequence)
  @family "👨\u200D👩\u200D👧\u200D👦"

  describe "codepoint_length/1" do
    test "counts codepoints, not graphemes" do
      assert Text.codepoint_length("") == 0
      assert Text.codepoint_length("abc") == 3
      assert Text.codepoint_length("台灣漢語") == 4
      assert Text.codepoint_length(@accented) == 2
      assert Text.codepoint_length(@family) == 7
    end

    test "counts a stray invalid byte as one" do
      assert Text.codepoint_length(<<"a", 0xFF, "b">>) == 3
    end
  end

  describe "truncate/2" do
    test "returns text within the bound unchanged" do
      assert Text.truncate("hello", 5) == "hello"
      assert Text.truncate("", 0) == ""
    end

    test "bounds the result in codepoints, as validate_length and varchar count" do
      text = String.duplicate(@accented, 300)
      out = Text.truncate(text, 255)

      assert Text.codepoint_length(out) <= 255
      assert out == String.duplicate(@accented, 127)

      changeset =
        {%{}, %{title: :string}}
        |> Ecto.Changeset.change(%{title: out})
        |> Ecto.Changeset.validate_length(:title, max: 255)

      assert changeset.valid?
    end

    test "never splits a grapheme" do
      assert Text.truncate("a" <> @family, 5) == "a"
      assert Text.truncate("a" <> @family <> "b", 8) == "a" <> @family
    end

    test "keeps CJK whole up to the bound" do
      assert Text.truncate("台灣漢語", 2) == "台灣"
    end
  end
end
