defmodule Baudrate.Content.StaleStructTest do
  @moduledoc """
  A page holds the article or comment as it was when it was opened. Every write
  starts from the locked row instead: two tabs must not lose a version, delete
  twice, or publish what is gone.
  """
  use Baudrate.DataCase, async: false

  import BaudrateWeb.ConnCase, only: [setup_user: 1]

  alias Baudrate.{Auth, Bots, Content, Repo}
  alias Baudrate.Content.{Board, Poll, PollOption}

  setup do
    author = setup_user("user")
    board = board!()
    {:ok, %{article: article}} = article(author, board)
    %{author: author, board: board, article: article}
  end

  defp board!(attrs \\ %{}) do
    n = System.unique_integer([:positive])
    Repo.insert!(struct(%Board{name: "B#{n}", slug: "stale-#{n}"}, attrs))
  end

  defp article(author, board) do
    n = System.unique_integer([:positive])

    Content.create_article(
      %{"title" => "One", "body" => "first", "slug" => "stale-a-#{n}", "user_id" => author.id},
      [board.id]
    )
  end

  test "an edit from an old page keeps the version saved in between", ctx do
    {:ok, _} = Content.update_article(ctx.article, %{"body" => "second"}, ctx.author)
    # The same, older struct again.
    {:ok, updated} = Content.update_article(ctx.article, %{"title" => "Two"}, ctx.author)

    assert {updated.title, updated.body} == {"Two", "second"}
    bodies = ctx.article.id |> Content.list_article_revisions() |> Enum.map(& &1.body)
    assert Enum.sort(bodies) == ["first", "second"]
  end

  test "a second deletion is refused and leaves the first one's record", ctx do
    admin = setup_user("admin")
    {:ok, first} = Content.soft_delete_article(ctx.article, deleted_by: ctx.author.id)

    assert {:error, :not_found} =
             Content.soft_delete_article(ctx.article, deleted_by: admin.id)

    assert Repo.reload!(ctx.article).deleted_at == first.deleted_at
  end

  test "a comment is edited from its current row and deleted once", ctx do
    {:ok, comment} =
      Content.create_comment(%{
        "body" => "first",
        "article_id" => ctx.article.id,
        "user_id" => ctx.author.id
      })

    {:ok, _} = Content.update_comment(comment, %{"body" => "second"}, ctx.author)
    {:ok, updated} = Content.update_comment(comment, %{"body" => "third"}, ctx.author)
    assert updated.body == "third"

    {:ok, %{body: "[deleted]"}} =
      Content.soft_delete_comment(comment, deleted_by: ctx.author.id)

    assert {:error, :not_found} =
             Content.soft_delete_comment(comment, deleted_by: ctx.author.id)

    assert {:error, :not_found} = Content.update_comment(comment, %{"body" => "4"}, ctx.author)
  end

  describe "votes" do
    setup ctx do
      poll =
        Repo.insert!(%Poll{
          article_id: ctx.article.id,
          mode: "single",
          options: [%PollOption{text: "A", position: 0}, %PollOption{text: "B", position: 1}]
        })

      %{poll: poll, option: hd(poll.options)}
    end

    test "a member across a block may not vote", ctx do
      voter = setup_user("user")
      {:ok, _} = Auth.block_user(ctx.author, voter)

      assert {:error, :unauthorized} = Content.cast_vote(ctx.poll, voter, [ctx.option.id])
      assert Repo.reload!(ctx.option).votes_count == 0
    end

    test "nor on a deleted article, nor where they may not read", ctx do
      voter = setup_user("user")
      Repo.update_all(Board, set: [min_role_to_view: "admin"])
      assert {:error, :unauthorized} = Content.cast_vote(ctx.poll, voter, [ctx.option.id])

      Repo.update_all(Board, set: [min_role_to_view: "guest"])
      {:ok, _} = Content.soft_delete_article(ctx.article, deleted_by: ctx.author.id)
      assert {:error, :unauthorized} = Content.cast_vote(ctx.poll, voter, [ctx.option.id])
    end
  end

  test "deleting a board takes it out of its bots, and stops one left with none", ctx do
    other = board!()

    [both, only] =
      for ids <- [[ctx.board.id, other.id], [other.id]] do
        {:ok, bot} =
          Bots.create_bot(%{
            "username" => "boardbot_#{System.unique_integer([:positive])}",
            "feed_url" => "https://example.com/feed.xml",
            "board_ids" => ids
          })

        bot
      end

    {:ok, _} = Content.delete_board(other)

    assert %{board_ids: [id], active: true} = Repo.reload!(both)
    assert id == ctx.board.id
    assert %{board_ids: [], active: false} = Repo.reload!(only)
  end
end
