defmodule BaudrateWeb.ContentWarningSurfacesTest do
  @moduledoc """
  A content warning holds wherever the post appears (ADR 0052): a list, a
  search result, a feed, a link preview and the page's own metadata show the
  warning and none of what it covers. **Add a new surface here.**
  """
  use BaudrateWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Baudrate.{Content, Repo}
  alias Baudrate.Content.{ArticleImage, Board}
  alias Baudrate.Setup.Setting

  @covered "coveredword"

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    author = setup_user("user")
    n = System.unique_integer([:positive])

    board =
      Repo.insert!(Board.changeset(%Board{}, %{name: "Warned", slug: "warned-#{n}"}))

    {:ok, %{article: article}} =
      Content.create_article(
        %{
          title: "Warned post",
          body: "The #{@covered} is here",
          slug: "warned-post-#{n}",
          user_id: author.id,
          summary: "Spiders"
        },
        [board.id]
      )

    image =
      Repo.insert!(%ArticleImage{
        filename: "#{n}covered.webp",
        storage_path: "/tmp/#{n}covered.webp",
        width: 10,
        height: 10,
        article_id: article.id,
        user_id: author.id
      })

    {:ok, comment} =
      Content.create_comment(%{
        "body" => "Reply with #{@covered}",
        "summary" => "Spiders",
        "article_id" => article.id,
        "user_id" => author.id
      })

    %{
      conn: conn,
      author: author,
      board: board,
      article: article,
      image: image,
      comment: comment
    }
  end

  defp assert_covered(html, ctx) do
    assert html =~ "Spiders"
    refute html =~ @covered
    refute html =~ ctx.image.filename
  end

  test "lists show the warning in place of the post", ctx do
    for path <- [
          "/boards/#{ctx.board.slug}",
          "/users/#{ctx.author.username}",
          "/users/#{ctx.author.username}/comments",
          "/search?tab=comments&q=#{@covered}"
        ] do
      {:ok, _lv, html} = live(ctx.conn, path)
      # The search box holds the word that was typed.
      html = String.replace(html, ~r/<(input|a|title|meta)[^>]*#{@covered}[^>]*>/, "")
      assert_covered(html, ctx)
    end
  end

  test "so does a member's timeline, for posts and replies", ctx do
    reader = setup_user("user")
    {:ok, _} = Baudrate.Federation.create_local_follow(reader, ctx.author)
    {:ok, _lv, html} = ctx.conn |> log_in_user(reader) |> live("/timeline")
    assert html =~ "Warned post"
    assert_covered(html, ctx)
  end

  test "and a bookmarked comment", ctx do
    reader = setup_user("user")
    {:ok, _} = Content.bookmark_comment(reader.id, ctx.comment.id)
    {:ok, _lv, html} = ctx.conn |> log_in_user(reader) |> live("/bookmarks")
    assert_covered(html, ctx)
    assert html =~ "#comment-#{ctx.comment.id}"
  end

  test "the page's metadata gives a link preview the warning only", ctx do
    head = ctx.conn |> get("/articles/#{ctx.article.slug}") |> html_response(200)
    [head, _body] = String.split(head, "</head>", parts: 2)
    assert_covered(head, ctx)
  end

  test "on its own page the images are behind the warning with the text", ctx do
    {:ok, lv, _html} = live(ctx.conn, "/articles/#{ctx.article.slug}")
    warning = "#article-#{ctx.article.id}-content-warning"
    assert has_element?(lv, "#{warning} #article-image-#{ctx.image.id}")
    assert has_element?(lv, "#{warning} .article-body", @covered)
    assert has_element?(lv, "#comment-#{ctx.comment.id}-content-warning", @covered)
  end

  test "without a warning they are shown as before", ctx do
    Repo.update!(Ecto.Changeset.change(ctx.article, summary: nil, sensitive: false))
    {:ok, _lv, html} = live(ctx.conn, "/boards/#{ctx.board.slug}")
    assert html =~ @covered
    assert html =~ ctx.image.filename
  end
end
