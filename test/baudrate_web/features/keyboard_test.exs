defmodule BaudrateWeb.Features.KeyboardTest do
  @moduledoc """
  The keyboard rules of ADR 0105: keys move focus and follow links, stay out of
  text fields and IME input, and can be turned off.

  The driver cannot send bare keys, so the events are dispatched where the focus
  is, as the browser would.
  """

  use BaudrateWeb.FeatureCase, async: false

  @moduletag :feature

  setup do
    author = setup_user("user")
    board = create_board(%{name: "Keys"})
    for title <- ["First", "Second", "Third"], do: create_article(author, board, %{title: title})
    # Whatever the order on the board, the test reads it from the page.
    %{author: author, board: board}
  end

  feature "a guest moves through a board, opens an article and goes back", %{
    session: session,
    board: board
  } do
    session = visit(session, "/boards/#{board.slug}")
    [first, second, third] = js_value(session, titles())

    assert session |> key("ArrowDown") |> focused() == first
    assert session |> key("j") |> focused() == second
    assert session |> key("ArrowDown") |> focused() == third
    # The end of the list: nothing moves, and the browser scrolls.
    refute js_value(session, press("ArrowDown"))
    assert focused(session) == third
    assert session |> key("k") |> focused() == second

    session |> key("ArrowRight") |> assert_has(Query.css("#article-heading", text: second))
    session |> key("ArrowLeft") |> assert_has(Query.css("#board-heading", text: "Keys"))
    session |> key("ArrowLeft") |> assert_has(Query.css("#boards"))
    session |> key("/") |> assert_has(Query.css("#search-query-input"))
  end

  feature "arrows scroll an article, and j and k step through its comments", %{
    session: session,
    author: author,
    board: board
  } do
    article = create_article(author, board, %{title: "Thread"})

    for body <- ["one", "two"] do
      {:ok, _} =
        Baudrate.Content.create_comment(%{
          body: body,
          article_id: article.id,
          user_id: author.id
        })
    end

    session = visit(session, "/articles/#{article.slug}")
    refute js_value(session, press("ArrowDown"))
    assert session |> key("j") |> focused() =~ "one"
    assert session |> key("j") |> focused() =~ "two"
    assert session |> key("k") |> focused() =~ "one"
  end

  feature "typing, an IME and an open menu keep their keys", %{
    session: session,
    author: author,
    board: board
  } do
    article = create_article(author, board, %{title: "Typing"})
    session = session |> log_in_via_browser(author) |> visit("/articles/#{article.slug}")

    execute_script(session, "document.querySelector('#main-content textarea').focus()")
    for k <- ["j", "/", "?", "ArrowLeft"], do: refute(js_value(session, press(k)))
    refute js_value(session, help_open())

    # Unsent text: leaving the page by accident would lose it.
    fill_in(session, Query.css("#main-content textarea", at: 0, count: :any),
      with: "half a reply"
    )

    execute_script(session, "document.activeElement.blur()")
    refute js_value(session, press("ArrowLeft"))
    refute js_value(session, press("/"))

    # The Markdown preview hides the field; the text in it is still unsent.
    execute_script(
      session,
      "document.querySelector('#main-content textarea').classList.add('hidden')"
    )

    refute js_value(session, press("ArrowLeft"))

    # A one-line field that holds a message or a title says so itself.
    session = visit(session, "/timeline")

    execute_script(session, """
    document.querySelector("#timeline-quick-post-form [data-unsent-text]").value = "A title";
    document.activeElement.blur();
    """)

    refute js_value(session, press("ArrowLeft"))

    session = visit(session, "/boards/#{board.slug}")
    refute js_value(session, press("j", "isComposing: true"))
    refute js_value(session, press("j", "ctrlKey: true"))

    execute_script(session, "document.getElementById('nav-user-menu-button').focus()")
    refute js_value(session, press("ArrowDown"))
  end

  feature "the help opens by key and by button, and turns the keys off", %{
    session: session,
    board: board
  } do
    session = visit(session, "/boards/#{board.slug}")

    session
    |> key("?")
    |> assert_has(Query.css("#keyboard-help[open]"))

    # The page behind the open help stays still.
    refute js_value(session, press("j"))

    session
    |> click(Query.css("#keyboard-help-enabled"))
    |> click(Query.css("#keyboard-help-close"))

    refute js_value(session, help_open())

    session = visit(session, "/boards/#{board.slug}")
    for k <- ["j", "?", "ArrowLeft"], do: refute(js_value(session, press(k)))

    # Off is not a dead end: the buttons still open the help.
    session
    |> click(Query.css("#status-line-keys"))
    |> assert_has(Query.css("#keyboard-help[open]"))
    |> click(Query.css("#keyboard-help-enabled"))
    |> click(Query.css("#keyboard-help-close"))

    assert js_value(session, press("j"))
  end

  defp titles do
    "return [...document.querySelectorAll('.board-article-title')].map((e) => e.textContent.trim())"
  end

  defp help_open, do: "return document.getElementById('keyboard-help').open"

  defp focused(session), do: js_value(session, "return document.activeElement.textContent.trim()")

  defp key(session, key) do
    assert js_value(session, press(key)), "#{key} did nothing"
    session
  end

  # True when the page took the key, false when it left it to the browser.
  defp press(key, extra \\ "") do
    """
    const e = new KeyboardEvent("keydown", {key: "#{key}", bubbles: true, cancelable: true, #{extra}});
    (document.activeElement || document.body).dispatchEvent(e);
    return e.defaultPrevented;
    """
  end
end
