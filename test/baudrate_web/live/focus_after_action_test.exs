defmodule BaudrateWeb.FocusAfterActionTest do
  @moduledoc """
  An action that removes the pressed button moves focus to what takes its place.
  Otherwise the browser drops focus to the top of the page, and a keyboard or
  screen-reader user has to find their way back (WCAG 2.4.3).
  """

  use BaudrateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Baudrate.Content
  alias Baudrate.Content.Board
  alias Baudrate.Repo
  alias Baudrate.Setup.Setting

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    user = setup_user("user")
    {:ok, conn: log_in_user(conn, user), user: user}
  end

  defp assert_focus(lv, id) do
    assert_push_event(lv, "focus", %{id: ^id})
    assert has_element?(lv, "[id='#{id}']")
  end

  defp create_article(user) do
    n = System.unique_integer([:positive])
    board = Repo.insert!(Board.changeset(%Board{}, %{name: "Focus", slug: "focus-#{n}"}))

    {:ok, %{article: article}} =
      Content.create_article(
        %{title: "Focus", body: "Body", slug: "focus-#{n}", user_id: user.id},
        [board.id]
      )

    article
  end

  test "following from search names the member and keeps focus on the button", %{conn: conn} do
    other = setup_user("user")
    name = other.username
    {:ok, lv, _html} = live(conn, "/search?q=#{name}&tab=users")

    assert has_element?(lv, "#search-user-follow-#{name}[aria-label='Follow #{name}']")
    lv |> element("#search-user-follow-#{name}") |> render_click()
    assert_focus(lv, "search-user-unfollow-#{name}")

    assert has_element?(lv, "#search-user-unfollow-#{name}[aria-label='Unfollow #{name}']")
    lv |> element("#search-user-unfollow-#{name}") |> render_click()
    assert_focus(lv, "search-user-follow-#{name}")
  end

  test "following from a profile keeps focus on the button", %{conn: conn} do
    other = setup_user("user")
    {:ok, lv, _html} = live(conn, "/users/#{other.username}")

    lv |> element("#user-profile-follow") |> render_click()
    assert_focus(lv, "user-profile-unfollow")

    lv |> element("#user-profile-unfollow") |> render_click()
    assert_focus(lv, "user-profile-follow")
  end

  for {path, prefix} <- [{"/articles/new", "article-new"}, {"/timeline", "timeline"}] do
    test "#{path}: a new or removed poll option leaves focus in the options", %{conn: conn} do
      {:ok, lv, _html} = live(conn, unquote(path))

      render_click(lv, "toggle_poll")
      render_click(lv, "add_poll_option")
      assert_focus(lv, "#{unquote(prefix)}-poll-option-2")

      render_click(lv, "remove_poll_option", %{"index" => "2"})
      assert_focus(lv, "#{unquote(prefix)}-poll-option-1")
    end
  end

  test "removing an image moves focus to the file field", %{conn: conn, user: user} do
    article = create_article(user)

    {:ok, image} =
      Content.create_article_image(%{
        filename: "focus.webp",
        storage_path: "/nonexistent/focus.webp",
        width: 10,
        height: 10,
        user_id: user.id,
        article_id: article.id
      })

    {:ok, lv, _html} = live(conn, "/articles/#{article.slug}/edit")
    lv |> element("button[phx-click=remove_image][phx-value-id='#{image.id}']") |> render_click()

    assert_push_event(lv, "focus", %{id: ref})
    assert has_element?(lv, "input[type=file][id='#{ref}']")
  end

  test "opening and closing the forward search keeps focus on it", %{conn: conn, user: user} do
    article = create_article(user)
    {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

    render_click(lv, "toggle_forward_search")
    assert_focus(lv, "article-forward-input")

    render_click(lv, "toggle_forward_search")
    assert_focus(lv, "article-menu-trigger")
  end

  test "muting from a profile keeps focus on the button", %{conn: conn} do
    {:ok, lv, _html} = live(conn, "/users/#{setup_user("user").username}")

    render_click(lv, "mute_user")
    assert_focus(lv, "user-profile-unmute")

    render_click(lv, "unmute_user")
    assert_focus(lv, "user-profile-mute")
  end

  test "a post's headings sit below the page's own", %{conn: conn, user: user} do
    article = create_article(user)

    article
    |> Ecto.Changeset.change(body: "# Big\n\n###### Small\n\nText with <h1")
    |> Repo.update!()

    {:ok, lv, _html} = live(conn, "/articles/#{article.slug}")

    assert has_element?(lv, "h1", article.title)
    refute has_element?(lv, "h1", "Big")
    assert has_element?(lv, "h2", "Big")
    assert has_element?(lv, "h6", "Small")
  end

  test "the Aqua fields keep an outline for forced-colors mode" do
    for file <- ["aquaosx.css", "aquaosx-dark.css"] do
      css = File.read!("assets/css/themes/#{file}")
      refute css =~ ~r/outline:\s*(none|0)\b/, file
      assert css =~ "outline: 2px solid transparent;", file
    end
  end
end
