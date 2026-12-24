defmodule BaudrateWeb.Admin.InvitesLiveTest do
  use BaudrateWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Baudrate.Auth
  alias Baudrate.Repo
  alias Baudrate.Setup.Setting

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    Repo.insert!(%Setting{key: "site_name", value: "Test Site"})
    {:ok, conn: conn}
  end

  test "admin can view invites page", %{conn: conn} do
    admin = setup_user("admin")
    conn = log_in_admin(conn, admin)

    {:ok, _lv, html} = live(conn, "/admin/invites")
    assert html =~ "Invite Codes"
  end

  test "non-admin is redirected away", %{conn: conn} do
    user = setup_user("user")
    conn = log_in_user(conn, user)

    assert {:error, {:redirect, %{to: "/"}}} = live(conn, "/admin/invites")
  end

  test "admin can generate an invite code", %{conn: conn} do
    admin = setup_user("admin")
    conn = log_in_admin(conn, admin)

    {:ok, lv, _html} = live(conn, "/admin/invites")

    html = lv |> element("button[phx-click=\"generate\"]") |> render_click()
    assert html =~ "Invite code generated"
  end

  test "admin can revoke an invite code", %{conn: conn} do
    admin = setup_user("admin")
    conn = log_in_admin(conn, admin)

    {:ok, invite} = Auth.generate_invite_code(admin)

    {:ok, lv, _html} = live(conn, "/admin/invites")

    html =
      lv
      |> element("button[phx-click=\"revoke\"][phx-value-id=\"#{invite.id}\"]")
      |> render_click()

    assert html =~ "Invite code revoked"
    assert_push_event(lv, "focus", %{id: "admin-invites-heading"})
  end

  test "invite table has no live region and revoke names its code", %{conn: conn} do
    admin = setup_user("admin")
    conn = log_in_admin(conn, admin)

    {:ok, invite} = Auth.generate_invite_code(admin)

    {:ok, lv, _html} = live(conn, "/admin/invites")

    refute has_element?(lv, "#admin-invite-codes-table tbody[aria-live]")
    assert has_element?(lv, "#invite-#{invite.id} th[scope=\"rowgroup\"]", invite.code)

    assert has_element?(
             lv,
             "#invite-#{invite.id} + #admin-invites-actions-#{invite.id} #admin-invites-revoke-#{invite.id}"
           )

    assert has_element?(
             lv,
             "#admin-invites-revoke-#{invite.id}[aria-label=\"Revoke invite code #{invite.code}\"]"
           )
  end

  test "a revoked code has no actions row", %{conn: conn} do
    admin = setup_user("admin")
    {:ok, invite} = Baudrate.Auth.generate_invite_code(admin)
    {:ok, _} = Baudrate.Auth.revoke_invite_code(invite)

    {:ok, lv, _html} = conn |> log_in_admin(admin) |> live("/admin/invites")

    assert has_element?(lv, "#invite-#{invite.id} th:not([rowspan])", invite.code)
    refute has_element?(lv, "#admin-invites-actions-#{invite.id}")
  end

  test "active codes show copy and QR buttons", %{conn: conn} do
    admin = setup_user("admin")
    {:ok, invite} = Auth.generate_invite_code(admin)

    conn = log_in_admin(conn, admin)
    {:ok, lv, html} = live(conn, "/admin/invites")

    assert html =~ "CopyToClipboardHook"
    assert html =~ "data-copy-text"
    assert html =~ "/register?invite="
    assert html =~ "hero-qr-code"

    # Click QR button opens modal with QR image
    html =
      lv
      |> element("button[phx-click=\"show_qr_code\"][phx-value-code=\"#{invite.code}\"]")
      |> render_click()

    assert html =~ "data:image/svg+xml;base64,"
    assert html =~ "modal modal-open"

    # Close modal
    html = lv |> element("button[phx-click=\"close_qr_modal\"]") |> render_click()
    refute html =~ "modal modal-open"
  end

  test "admin can generate invite code for another user", %{conn: conn} do
    admin = setup_user("admin")
    user = setup_user("user")
    conn = log_in_admin(conn, admin)

    {:ok, lv, _html} = live(conn, "/admin/invites")

    # Search for the user
    lv
    |> element("form[phx-change=\"search_users\"]")
    |> render_change(%{search: %{query: user.username}})

    # Generate code for user
    html =
      lv
      |> element("form[phx-submit=\"generate_for_user\"]")
      |> render_submit(%{user_id: user.id})

    assert html =~ "Invite code generated for"
    assert html =~ user.username
  end

  test "invite codes are paginated at 30 per page", %{conn: conn} do
    admin = setup_user("admin")
    conn = log_in_admin(conn, admin)

    # Generate 31 invite codes
    for _ <- 1..31 do
      {:ok, _} = Auth.generate_invite_code(admin)
    end

    {:ok, _lv, html} = live(conn, "/admin/invites")

    # Page 1 should show 30 codes
    row_count = length(Regex.scan(~r/id="invite-\d+"/, html))
    assert row_count == 30

    # Pagination should show page 2
    assert html =~ ~s(href="/admin/invites?page=2")

    # Page 2 should show 1 code
    {:ok, _lv, html} = live(conn, "/admin/invites?page=2")
    row_count = length(Regex.scan(~r/id="invite-\d+"/, html))
    assert row_count == 1
  end

  test "generated-for-user code shows target user as Created By", %{conn: conn} do
    admin = setup_user("admin")
    user = setup_user("user")
    conn = log_in_admin(conn, admin)

    {:ok, lv, _html} = live(conn, "/admin/invites")

    # Search and generate
    lv
    |> element("form[phx-change=\"search_users\"]")
    |> render_change(%{search: %{query: user.username}})

    html =
      lv
      |> element("form[phx-submit=\"generate_for_user\"]")
      |> render_submit(%{user_id: user.id})

    # The table should show the target user's name in the Created By column
    assert html =~ user.username
  end

  test "issuing and revoking a code are logged, without the code", %{conn: conn} do
    admin = setup_user("admin")
    member = setup_user("user")
    {:ok, lv, _html} = live(log_in_admin(conn, admin), "/admin/invites")

    render_click(lv, "generate", %{})
    render_click(lv, "generate_for_user", %{"user_id" => to_string(member.id)})
    invite = Repo.all(Baudrate.Auth.InviteCode) |> hd()
    render_click(lv, "revoke", %{"id" => to_string(invite.id)})

    logs = Repo.all(Baudrate.Moderation.Log)
    assert Enum.count(logs, &(&1.action == "generate_invite")) == 2
    assert [%{details: %{"invite_id" => id}}] = Enum.filter(logs, &(&1.action == "revoke_invite"))
    assert id == invite.id
    assert Enum.any?(logs, &(&1.details["username"] == member.username))

    for log <- logs,
        code <- Repo.all(Baudrate.Auth.InviteCode),
        do: refute(inspect(log.details) =~ code.code)
  end
end
