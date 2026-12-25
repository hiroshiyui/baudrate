defmodule BaudrateWeb.LayoutsTest do
  use BaudrateWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Baudrate.Repo
  alias Baudrate.Setup.Setting

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    user = setup_user("user")
    conn = log_in_user(conn, user)
    {:ok, conn: conn, user: user}
  end

  describe "font size controls" do
    test "renders font size decrease button in navbar", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      assert html =~ "Decrease font size"
      assert html =~ "hero-minus-micro"
    end

    test "renders font size increase button in navbar", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      assert html =~ "Increase font size"
      assert html =~ "hero-plus-micro"
    end

    test "decrease button dispatches phx:font-size-decrease event", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      assert html =~ "phx:font-size-decrease"
    end

    test "increase button dispatches phx:font-size-increase event", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      assert html =~ "phx:font-size-increase"
    end

    test "font size controls have role=group with aria-label", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      assert html =~ ~s(role="group")
      assert html =~ "Font size"
    end
  end

  describe "theme toggle" do
    test "renders theme toggle in navbar", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      assert html =~ "System theme"
      assert html =~ "Light theme"
      assert html =~ "Dark theme"
    end

    test "theme toggle has role=group with aria-label", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      assert html =~ "Theme"
    end

    test "theme option buttons expose data-phx-theme and initial aria-pressed", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")

      for theme <- ~w(system light dark) do
        assert html =~
                 ~r/class="theme-option[^"]*"[^>]*data-phx-theme="#{theme}"[^>]*aria-pressed="false"/
      end
    end

    test "indicator keys on data-theme-pref, not the resolved data-theme", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      # `&` is HTML-escaped in the rendered class attribute.
      assert html =~ ~r/\[\[data-theme-pref=light\]_(&|&amp;)\]:left-1\/3/
      assert html =~ ~r/\[\[data-theme-pref=dark\]_(&|&amp;)\]:left-2\/3/
      refute html =~ ~r/\[\[data-theme=light\]_(&|&amp;)\]/
    end
  end

  describe "desktop nav" do
    test "marks the current page link with aria-current", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/search")
      [search_tag] = Regex.run(~r/<a[^>]*id="nav-search"[^>]*>/, html)
      [feed_tag] = Regex.run(~r/<a[^>]*id="nav-timeline"[^>]*>/, html)
      assert search_tag =~ ~s(aria-current="page")
      refute feed_tag =~ ~s(aria-current="page")
    end

    test "links the member's own profile as their avatar, named for screen readers",
         %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, "/search")

      assert has_element?(lv, "#nav-me[href='/users/#{user.username}'] .core-avatar")
      assert has_element?(lv, "#nav-me .sr-only", "My public profile")
      refute has_element?(lv, "#nav-me[aria-current]")

      {:ok, lv, _html} = live(conn, "/users/#{user.username}")
      assert has_element?(lv, "#nav-me[aria-current='page']")

      other = setup_user("user")
      {:ok, lv, _html} = live(conn, "/users/#{other.username}")
      refute has_element?(lv, "#nav-me[aria-current]")
    end

    test "user avatar beside the visible username is decorative", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      refute html =~ ~r/id="nav-user-menu-button"[^>]*>\s*<div[^>]*role="img"/
    end
  end

  describe "status line" do
    test "shows the page, the account and the clock, and no counts when all is read",
         %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, "/search")

      assert has_element?(lv, "aside#status-line[aria-label='Status line']")
      assert has_element?(lv, "#status-line-page", "Search")
      assert has_element?(lv, "#status-line-user", "#{user.username} (user)")
      assert has_element?(lv, "#status-line-time-zone", "UTC+00:00")
      refute has_element?(lv, ".status-line-unread")
    end

    test "links to unread notifications", %{conn: conn, user: user} do
      {:ok, _} =
        Baudrate.Notification.create_notification(%{
          type: "new_follower",
          user_id: user.id,
          actor_user_id: setup_user("user").id
        })

      {:ok, lv, _html} = live(conn, "/search")

      assert has_element?(
               lv,
               "#status-line-notifications[href='/notifications']",
               "1 unread notification"
             )
    end

    test "says guest to a visitor" do
      {:ok, lv, _html} = live(build_conn(), "/search")
      assert has_element?(lv, "#status-line-user", "guest")
    end
  end

  describe "staff links" do
    test "a moderator's menus list only the pages they may open" do
      conn = log_in_user(build_conn(), setup_user("moderator"))
      {:ok, lv, html} = live(conn, "/search")

      for menu <- ["#nav-mobile-admin", "#nav-admin"] do
        assert has_element?(lv, "#{menu} .nav-admin-link[href='/admin/moderation']")
        refute has_element?(lv, "#{menu} .nav-admin-link[href='/admin/settings']")
      end

      assert length(Regex.scan(~r/class="nav-admin-link"/, html)) == 6
    end

    test "a member has none", %{conn: conn} do
      {:ok, lv, _html} = live(conn, "/search")
      refute has_element?(lv, ".nav-admin-link")
    end
  end

  describe "flash group" do
    test "does not add a live region on top of role=alert flashes", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      assert html =~ ~s(id="flash-group")
      refute html =~ ~r/id="flash-group"[^>]*aria-live/
    end
  end

  describe "share button" do
    test "renders share button with WebShareHook in navbar", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      assert html =~ ~s(id="web-share-button")
      assert html =~ ~s(phx-hook="WebShareHook")
      assert html =~ "hero-share"
    end

    test "share button is hidden by default (revealed by JS hook on supported platforms)",
         %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      # Both the HTML5 `hidden` attribute and the Tailwind `hidden` class are
      # present so the button is invisible until the hook removes them.
      assert html =~ ~r/id="web-share-button"[^>]*\shidden=""/
      assert html =~ ~r/id="web-share-button"[^>]*class="[^"]*\bhidden\b/
    end

    test "share button has accessible label", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      assert html =~ ~s(aria-label="Share this page")
      assert html =~ ~s(title="Share this page")
    end

    test "share button is also rendered for guests", %{conn: _conn} do
      conn = Phoenix.ConnTest.build_conn()
      {:ok, _lv, html} = live(conn, "/")
      assert html =~ ~s(id="web-share-button")
      assert html =~ ~s(phx-hook="WebShareHook")
    end

    # On a desktop browser `navigator.share` does not exist and the button
    # copies the link instead, relabelling itself to say so. The hook never
    # invents English, so if these attributes stop being rendered the button
    # silently keeps the wrong label and the copy announces nothing — a
    # degradation with no visible symptom, which is why it is asserted here
    # rather than left to the browser crawl.
    test "carries the labels the copy fallback needs", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")

      assert html =~ ~s(data-copy-label="Copy a link to this page")
      assert html =~ ~s(data-copied-label="Link copied")
    end

    # `canonical_url` is what the page says it is (ADR 0057), so a share
    # carries the article's own address rather than whatever tracking
    # parameters the reader happened to arrive with.
    test "shares the page's canonical URL where there is one", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/")

      assert html =~ ~r/id="web-share-button"[^>]*data-share-url="https?:[^"]+"/
    end

    # A noindex page has no canonical by design, and the hook then falls back
    # to `location.href` — the attribute must be absent rather than empty.
    test "omits the share URL on a page that names no canonical", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/search")

      refute html =~ ~r/id="web-share-button"[^>]*data-share-url=""/
    end
  end

  describe "mobile bottom nav (authenticated)" do
    test "renders bottom nav with all 6 items", %{conn: conn, user: user} do
      {:ok, lv, html} = live(conn, "/profile")
      assert html =~ ~s(id="mobile-bottom-nav")
      assert html =~ "hero-home"
      assert html =~ "hero-rss"
      assert html =~ "hero-magnifying-glass"
      assert html =~ "hero-chat-bubble-left-right"
      assert html =~ "hero-bell"

      assert has_element?(
               lv,
               "#dock-me[href='/users/#{user.username}'][aria-label='My public profile'] .core-avatar"
             )
    end

    test "marks the own-profile dock item active only on the member's profile",
         %{conn: conn, user: user} do
      {:ok, lv, _html} = live(conn, "/users/#{user.username}")
      assert has_element?(lv, "#dock-me.dock-active[aria-current='page']")

      {:ok, lv, _html} = live(conn, "/search")
      refute has_element?(lv, "#dock-me.dock-active")
    end

    test "has lg:hidden class and aria-label", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      assert html =~ ~s(aria-label="Mobile navigation")
      assert html =~ "lg:hidden"
    end

    test "applies dock-active class and aria-current for current page", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/search")
      # The search link in the bottom nav should have dock-active and aria-current="page"
      assert html =~ ~r/href="\/search"[^>]*class="[^"]*\bdock-active\b/
      assert html =~ ~r/href="\/search"[^>]*aria-current="page"/
    end

    test "does not show guest-only items", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")
      refute html =~ "hero-arrow-right-on-rectangle"
      refute html =~ "hero-user-plus"
    end
  end

  describe "mobile bottom nav (guest)" do
    setup %{conn: _conn} do
      # Use a fresh, unauthenticated connection
      {:ok, conn: Phoenix.ConnTest.build_conn()}
    end

    test "renders bottom nav with 4 guest items", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/")
      assert html =~ ~s(id="mobile-bottom-nav")
      assert html =~ "hero-home"
      assert html =~ "hero-magnifying-glass"
      assert html =~ "hero-arrow-right-on-rectangle"
      assert html =~ "hero-user-plus"
    end

    test "does not show authenticated-only items", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/")
      refute html =~ "hero-rss"
      refute html =~ "hero-chat-bubble-left-right"
      refute html =~ "hero-bell"
    end

    test "has lg:hidden class and aria-label", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/")
      assert html =~ ~s(aria-label="Mobile navigation")
      assert html =~ "lg:hidden"
    end
  end

  describe "language switcher" do
    test "a guest is offered every language the site has" do
      {:ok, _lv, html} = live(build_conn(), "/")

      assert html =~ ~s(id="locale-switcher")

      for {code, name} <- BaudrateWeb.Locale.available_locales() do
        assert html =~ ~s(id="locale-option-#{code}")
        assert html =~ name
      end
    end

    test "a member is offered it too, not just guests", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")

      assert html =~ ~s(id="locale-switcher")
    end

    test "offers a way back to the browser's own answer", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/")

      assert html =~ ~s(id="locale-option-auto")

      assert html =~ ~s(value="#{BaudrateWeb.Locale.auto()}"),
             "without this the switcher is a one-way door: a reader who tries " <>
               "a language cannot get back to the one their browser asked for."
    end

    test "opens without JavaScript — a <details>, not a hook", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/")

      [_, tag | _] = String.split(html, ~s(id="locale-switcher"))
      tag = tag |> String.split(">") |> List.first()

      assert html =~ ~r/<details[^>]*id="locale-switcher"/,
             "the disclosure became something other than <details>, so opening " <>
               "the menu now depends on scripting having loaded"

      assert tag =~ "dropdown-top",
             "a footer menu that opens downward is clipped by the viewport, " <>
               "and on mobile it opens underneath the dock"
    end

    test "submits without JavaScript — a form, not a LiveView event", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/")

      switcher = isolate(html, ~s(id="locale-switcher-form"), "</form>")

      assert switcher =~ ~s(name="_csrf_token")
      assert switcher =~ ~s(name="locale")

      refute switcher =~ "phx-click",
             "the switcher became a LiveView control. It posts a form on " <>
               "purpose, so it keeps working when scripting has gone wrong."
    end

    test "marks the language being read, for a screen reader as well as an eye" do
      {:ok, _lv, html} =
        build_conn()
        |> Plug.Test.put_req_cookie(BaudrateWeb.Locale.cookie_name(), "ja_JP")
        |> live("/")

      current = isolate(html, ~s(id="locale-option-ja_JP"), "</button>")

      assert current =~ ~s(aria-current="true")
      assert current =~ "locale-option-current"

      refute isolate(html, ~s(id="locale-option-en"), "</button>") =~ "aria-current",
             "more than one language is marked current"
    end

    test "names the current language on the closed control", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/")

      summary = isolate(html, ~s(id="locale-switcher-summary"), "</summary>")

      assert summary =~ "English",
             "a reader who cannot read the current language needs to see which " <>
               "one it is before opening the menu"
    end

    test "returns the reader to the page they were on", %{conn: conn} do
      {:ok, _lv, html} = live(conn, "/profile")

      assert html =~ ~s(name="return_to" value="/profile")
    end

    defp isolate(html, marker, closing) do
      [_, rest] = String.split(html, marker, parts: 2)
      rest |> String.split(closing, parts: 2) |> List.first()
    end
  end
end
