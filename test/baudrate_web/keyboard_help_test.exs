defmodule BaudrateWeb.KeyboardHelpTest do
  @moduledoc "The parts of ADR 0105's keyboard rules that need no browser."

  use BaudrateWeb.ConnCase

  setup do
    Baudrate.Repo.insert!(%Baudrate.Setup.Setting{key: "setup_completed", value: "true"})
    :ok
  end

  test "every page has the help, its switch and a button that opens it", %{conn: conn} do
    html = conn |> get("/") |> html_response(200)

    assert html =~ ~s(<dialog id="keyboard-help")
    assert html =~ ~s(id="keyboard-help-enabled")

    for id <- ["status-line-keys", "site-footer-keys"] do
      assert html =~ ~r/<button[^>]*id="#{id}"[^>]*data-keyboard-help/
    end
  end

  test "the keys send the server nothing" do
    source = File.read!("assets/js/keyboard.js")
    refute source =~ "pushEvent"
    refute source =~ "liveSocket"
  end
end
