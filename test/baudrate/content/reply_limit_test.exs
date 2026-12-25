defmodule Baudrate.Content.ReplyLimitTest do
  @moduledoc """
  A thread's size is not ours to choose: anyone may reply, other servers
  included. A page of comments loads a bounded number of them (ADR 0100).
  """
  use Baudrate.DataCase, async: true

  alias Baudrate.Content
  alias Baudrate.Content.{Article, Comment}
  alias Baudrate.Setup

  setup do
    Setup.seed_roles_and_permissions()
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%Setup.User{
        username: "replier#{n}",
        hashed_password: "x",
        role_id: Repo.get_by!(Setup.Role, name: "user").id
      })

    article =
      Repo.insert!(%Article{title: "T", body: "B", slug: "reply-limit-#{n}", user_id: user.id})

    %{user: user, article: article}
  end

  defp reply(ctx, parent) do
    Repo.insert!(%Comment{
      body: "b",
      article_id: ctx.article.id,
      user_id: ctx.user.id,
      parent_id: parent && parent.id
    })
  end

  defp replies(ctx, parent, count) do
    now = DateTime.utc_now(:second)

    row = %{
      body: "b",
      article_id: ctx.article.id,
      user_id: ctx.user.id,
      parent_id: parent.id,
      inserted_at: now,
      updated_at: now
    }

    Repo.insert_all(Comment, List.duplicate(row, count))
  end

  defp page(ctx, opts \\ []), do: Content.paginate_comments_for_article(ctx.article, nil, opts)

  defp under(page, parent), do: Enum.count(page.comments, &(&1.parent_id == parent.id))

  test "a flood under one comment leaves the others their replies", ctx do
    flooded = reply(ctx, nil)
    quiet = reply(ctx, nil)
    replies(ctx, flooded, 450)
    replies(ctx, quiet, 2)

    page = page(ctx)
    assert under(page, flooded) == 100
    assert under(page, quiet) == 2
    assert page.replies_hidden? and page.more_replies?

    assert under(page(ctx, reply_steps: 2), flooded) == 200
  end

  test "the page as a whole is bounded, and says so at the end", ctx do
    for _ <- 1..15, do: replies(ctx, reply(ctx, nil), 90)

    assert %{more_replies?: true} = first = page(ctx)
    assert length(first.comments) == 15 + 300

    # A client may ask for any number.
    assert %{replies_hidden?: true, more_replies?: false, reply_steps: 4} =
             last = page(ctx, reply_steps: 1_000)

    assert length(last.comments) == 15 + 1_200
  end

  test "an ordinary thread hides nothing", ctx do
    root = reply(ctx, nil)
    replies(ctx, root, 100)
    assert %{replies_hidden?: false, more_replies?: false} = page(ctx)
  end

  test "a chain deeper than the Reply button allows is still shown", ctx do
    last = Enum.reduce(1..12, reply(ctx, nil), fn _, parent -> reply(ctx, parent) end)
    assert last.id in Enum.map(page(ctx).comments, & &1.id)
    assert {1, _anchor} = Content.comment_location(last, nil)
  end
end
