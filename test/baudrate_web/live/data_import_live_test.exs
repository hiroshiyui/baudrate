defmodule BaudrateWeb.DataImportLiveTest do
  use BaudrateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Baudrate.{Auth, Repo}
  alias Baudrate.DataPortability.Import
  alias Baudrate.DataPortability.Import.{DataImport, Row}
  alias Baudrate.Setup.Setting
  alias BaudrateWeb.DataImportLive

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    user = setup_user("user")
    %{conn: log_in_user(conn, user), user: user}
  end

  defp check(lv, name, content, kind \\ "") do
    lv
    |> file_input("#data-import-form", :list, [
      %{name: name, content: content, type: "text/csv"}
    ])
    |> render_upload(name)

    lv |> form("#data-import-form", import: %{kind: kind}) |> render_submit()
  end

  test "requires signing in, and the account page links to it", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/login" <> _}}} = live(build_conn(), "/profile/import")
    {:ok, lv, _} = live(conn, "/profile/account")
    assert has_element?(lv, "#profile-data-import-link[href='/profile/import']")
  end

  test "a file is checked, started, worked through and shown", %{conn: conn, user: user} do
    {:ok, lv, _} = live(conn, "/profile/import")
    check(lv, "blocked_domains.csv", "a.example\nb.example\nnot a server\n")

    assert has_element?(lv, "#data-import-summary-mute_domain", "2")
    assert has_element?(lv, "#data-import-invalid", "1 line")
    # Nothing before the member says so.
    assert Repo.aggregate(DataImport, :count) == 0

    lv |> element("#data-import-start") |> render_click()
    assert has_element?(lv, "#data-import-status", "Running")
    refute has_element?(lv, "#data-import-form")

    Import.run()
    send(lv.pid, :refresh)
    assert has_element?(lv, "#data-import-status", "Finished")
    assert has_element?(lv, "#data-import-live-status", "The import has ended.")
    assert has_element?(lv, "#data-import-count-done", "2")
    assert has_element?(lv, ".data-import-row-target", "a.example")
    assert has_element?(lv, "#data-import-form")
    assert Auth.muted_domains(user) == ["a.example", "b.example"]
  end

  test "an undecided list asks, and the answer is used", %{conn: conn} do
    {:ok, lv, _} = live(conn, "/profile/import")
    check(lv, "list.csv", "x@a.example\n")
    assert has_element?(lv, "#data-import-error", "does not say what they are")

    check(lv, "list.csv", "x@a.example\n", "mute")
    assert has_element?(lv, "#data-import-summary-mute", "1")
    lv |> element("#data-import-discard") |> render_click()
    assert has_element?(lv, "#data-import-form")
  end

  test "submitting without a file, or with a changed kind, does not crash", %{conn: conn} do
    {:ok, lv, _} = live(conn, "/profile/import")
    render_submit(lv, "check", %{})
    assert has_element?(lv, "#data-import-error", "Choose a file first.")
    render_change(lv, "validate", %{"import" => %{"kind" => %{"a" => "b"}}})
    render_change(lv, "validate", %{"import" => "x"})
    render_click(lv, "start", %{})
    assert has_element?(lv, "#data-import-form")
  end

  test "reading files is rate limited", %{conn: conn} do
    {:ok, lv, _} = live(conn, "/profile/import")

    BaudrateWeb.RateLimiter.Sandbox.set_global_response({:deny, 1})
    on_exit(fn -> BaudrateWeb.RateLimiter.Sandbox.set_global_response({:allow, 1}) end)
    check(lv, "blocked_domains.csv", "a.example\n")
    assert has_element?(lv, "#data-import-error", "Too many actions")
  end

  test "a running import can be cancelled", %{conn: conn, user: user} do
    {:ok, import} =
      Import.start(user, %{source: "mastodon", entries: [{"mute_domain", "a.example"}]})

    {:ok, lv, _} = live(conn, "/profile/import?page=1")
    lv |> element("#data-import-cancel") |> render_click()
    assert has_element?(lv, "#data-import-status", "Cancelled")
    assert Repo.reload!(import).status == "cancelled"
  end

  test "another member's import is never shown", %{conn: conn} do
    {:ok, _} =
      Import.start(setup_user("user"), %{
        source: "x",
        entries: [{"mute_domain", "theirs.example"}]
      })

    {:ok, lv, html} = live(conn, "/profile/import")
    refute html =~ "theirs.example"
    refute has_element?(lv, "#data-import-progress")
  end

  test "every kind, state and reason has a label" do
    for kind <- Import.Parser.kinds(), do: assert(DataImportLive.kind_label(kind))
    for reason <- Row.reasons(), do: assert(DataImportLive.reason_label(reason))

    for status <- ~w(running completed cancelled stopped),
        do: assert(DataImportLive.import_status_label(status))

    for status <- ~w(pending waiting done skipped failed),
        do: assert(DataImportLive.row_status_label(status))
  end
end
