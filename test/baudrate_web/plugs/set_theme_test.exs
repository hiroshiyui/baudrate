defmodule BaudrateWeb.Plugs.SetThemeTest do
  use BaudrateWeb.ConnCase

  alias Baudrate.Repo
  alias Baudrate.Setup
  alias Baudrate.Setup.Setting

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    Repo.insert!(%Setting{key: "site_name", value: "Test Site"})
    {:ok, conn: conn}
  end

  test "assigns default themes when no settings exist", %{conn: conn} do
    conn = get(conn, "/")

    assert conn.assigns[:theme_light] == "textmode"
    assert conn.assigns[:theme_dark] == "textmodedark"
    assert conn.assigns[:theme_light] == Setup.default_light_theme()
    assert conn.assigns[:theme_dark] == Setup.default_dark_theme()
  end

  test "assigns custom themes from settings", %{conn: conn} do
    Setup.set_setting("theme_light", "cupcake")
    Setup.set_setting("theme_dark", "dracula")

    conn = get(conn, "/")

    assert conn.assigns[:theme_light] == "cupcake"
    assert conn.assigns[:theme_dark] == "dracula"
  end

  # No route matches, so the plug that assigns the theme never runs.
  test "a page for an unknown address uses the site's themes", %{conn: conn} do
    Setup.set_setting("theme_light", "cupcake")
    Setup.set_setting("theme_dark", "dracula")

    html = conn |> get("/no-such-page") |> html_response(404)

    assert html =~ ~s(data-theme-light="cupcake")
    assert html =~ ~s(data-theme-dark="dracula")
  end
end
