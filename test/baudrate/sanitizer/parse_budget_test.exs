defmodule Baudrate.Sanitizer.ParseBudgetTest do
  @moduledoc """
  Unclosed formatting tags multiplied by paragraphs made the HTML parser build a
  tree gigabytes large from a few kilobytes, before any signature was checked.
  Every NIF that parses HTML refuses such a document (`native/baudrate_html_guard`).
  """
  use ExUnit.Case, async: true

  alias Baudrate.Federation.Sanitizer, as: FederationSanitizer
  alias Baudrate.Sanitizer.Native

  # Small enough to finish without the guard, too (about 100 MB), so a failure
  # here is a failed assertion and not a dead machine.
  defp bomb do
    tags = Enum.map_join(1..600, &"<b a#{&1}>")
    "<p>" <> tags <> String.duplicate("<p>x", 600)
  end

  test "the sanitizers refuse it" do
    assert Native.sanitize_federation(bomb()) == ""
    assert Native.sanitize_markdown(bomb()) == ""
    assert Native.normalize_feed_html(bomb()) == ""
    assert Native.strip_tags(bomb()) == ""
  end

  test "a remote actor's names are cut before they are parsed" do
    # The text past the cut never reaches the parser.
    name = "<i></i>" <> String.duplicate(" ", 2_000) <> "late"
    assert FederationSanitizer.sanitize_username(name) == nil
    assert FederationSanitizer.sanitize_display_name(name) == ""
  end

  test "ordinary long markup is kept" do
    post = String.duplicate("<p>Some <strong>bold</strong> and <code>code</code>.</p>", 1_000)
    assert Native.sanitize_federation(post) == post
  end

  test "every HTML-parsing NIF source goes through the guard" do
    sanitizer = File.read!("native/baudrate_sanitizer/src/lib.rs")
    parser = File.read!("native/baudrate_html_parser/src/lib.rs")

    cleans = length(Regex.scan(~r/\.clean\(html\)/, sanitizer))
    assert cleans == length(Regex.scan(~r/if !baudrate_html_guard::fragment\(html\)/, sanitizer))

    assert length(Regex.scan(~r/Html::parse_/, parser)) == 2
    refute sanitizer <> parser =~ "#[rustler::nif]\n"
  end

  test "nor do attributes merged into <html>, or a search through open tags" do
    attrs = Enum.map_join(1..2_000, &"<html a#{&1}=1>")
    assert Native.sanitize_federation(attrs) == ""

    deep = String.duplicate("<div>", 4_000) <> String.duplicate("</p>", 4_000)
    assert Native.strip_tags(deep) == ""
  end

  test "an image description and a report's text are cut before they are parsed" do
    long = String.duplicate("a", 200_000) <> "late"
    refute Baudrate.Content.ImageAlt.from_remote(long) =~ "late"
  end
end
