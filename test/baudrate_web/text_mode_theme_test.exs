defmodule BaudrateWeb.TextModeThemeTest do
  @moduledoc """
  The text mode palettes keep WCAG AA contrast, and the grey panels of the dark
  theme use the light palette unchanged (ADR 0105). Reads the stylesheet, since
  the colours are only ever stated there.
  """

  use ExUnit.Case, async: true

  @css File.read!("assets/css/themes/textmode.css")
  @app_css File.read!("assets/css/app.css")

  @fills ~w(primary secondary accent neutral info success warning error)
  # Colours also used as text on a page (`--color-warning` is a fill only).
  @text_colours ~w(base-content primary secondary accent info success warning-fg error)
  @surfaces ~w(base-100 base-200 base-300)

  for theme <- ["textmode", "textmodedark"] do
    test "#{theme}: each fill carries its own text at 4.5:1" do
      palette = palette(unquote(theme))

      for fill <- @fills do
        assert_contrast(palette["#{fill}-content"], palette[fill], "#{fill}-content on #{fill}")
      end
    end

    test "#{theme}: each text colour reads on every surface at 4.5:1" do
      palette = palette(unquote(theme))

      for colour <- @text_colours, surface <- @surfaces do
        assert_contrast(palette[colour], palette[surface], "#{colour} on #{surface}")
      end
    end

    # `text-base-content/60` is the faintest tint templates use for real text.
    test "#{theme}: muted text reads on every surface at 4.5:1" do
      palette = palette(unquote(theme))

      for surface <- @surfaces do
        muted = blend(palette["base-content"], palette[surface], 0.6)
        assert_contrast(muted, palette[surface], "base-content/60 on #{surface}")
      end
    end
  end

  test "the dark theme's grey panels are the light palette" do
    [_, block] = Regex.run(~r/color-scheme: light;(.*?)\}/s, @css)
    assert colours(block) == palette("textmode")
  end

  test "both themes can be chosen, and `dark:` styles apply to the dark one" do
    assert {"Text Mode", "textmode"} in Baudrate.Setup.light_theme_options()
    assert {"Text Mode Dark", "textmodedark"} in Baudrate.Setup.dark_theme_options()
    assert @app_css =~ "[data-theme=textmodedark] *"
  end

  # `data-theme` is set by a script, so without JavaScript the stylesheet's own
  # default shows. Its tokens also land on :root, where every other theme
  # inherits the ones it does not set: only daisyUI's own may be in there.
  test "the stylesheet's default is the site's default, and leaks no colour" do
    files = ["assets/css/app.css" | Path.wildcard("assets/css/themes/*.css")]
    themes = Enum.map_join(files, "\n", &File.read!/1)
    named = fn flag -> ~r/name: "([a-z]+)";[^}]*?\b#{flag}: true;/s end

    assert Regex.scan(named.("default"), themes, capture: :all_but_first) ==
             [[Baudrate.Setup.default_light_theme()]]

    assert Regex.scan(named.("prefersdark"), themes, capture: :all_but_first) ==
             [[Baudrate.Setup.default_dark_theme()]]

    refute plugin_block(themes, Baudrate.Setup.default_light_theme()) =~ "-fg:"
  end

  defp plugin_block(css, theme) do
    [_, block] = Regex.run(~r/name: "#{theme}";(.*?)\n\}/s, css)
    block
  end

  defp palette(theme) do
    own = Regex.run(~r/^\[data-theme="#{theme}"\] \{(.*?)\n\}/ms, @css)
    palette = colours(plugin_block(@css, theme) <> Enum.at(own, 1))
    assert map_size(palette) == 21
    palette
  end

  defp colours(block) do
    ~r/--color-([a-z0-9-]+): #([0-9a-f]{6});/
    |> Regex.scan(block, capture: :all_but_first)
    |> Map.new(fn [name, hex] ->
      <<r, g, b>> = Base.decode16!(hex, case: :lower)
      {name, {r, g, b}}
    end)
  end

  defp assert_contrast(text, fill, what) do
    [lighter, darker] = Enum.sort([luminance(text), luminance(fill)], :desc)
    ratio = (lighter + 0.05) / (darker + 0.05)
    assert ratio >= 4.5, "#{what} is #{Float.round(ratio, 2)}:1"
  end

  defp blend({r1, g1, b1}, {r2, g2, b2}, alpha) do
    mix = fn a, b -> a * alpha + b * (1 - alpha) end
    {mix.(r1, r2), mix.(g1, g2), mix.(b1, b2)}
  end

  defp luminance({r, g, b}), do: 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)

  defp linear(channel) do
    c = channel / 255
    if c <= 0.04045, do: c / 12.92, else: :math.pow((c + 0.055) / 1.055, 2.4)
  end
end
