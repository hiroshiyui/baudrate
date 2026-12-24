defmodule Baudrate.Moderation.RecusalTest do
  @moduledoc """
  The acceptance gate for ADR 0097: held posts by, and reports about, someone
  who moderates where the content appears are for admins only. They are in
  nobody else's queue or count, notify nobody else, and refuse anybody else's
  decision.
  """
  use BaudrateWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Baudrate.{Content, Dashboard, Moderation, Repo}
  alias Baudrate.Moderation.{HeldPosts, Recusal}
  alias Baudrate.Notification.Notification
  alias Baudrate.Setup.Setting

  setup %{conn: conn} do
    Repo.insert!(%Setting{key: "setup_completed", value: "true"})
    board = board()

    %{
      conn: conn,
      board: board,
      admin: setup_user("admin"),
      global: setup_user("moderator"),
      moderator: moderator_of(board),
      colleague: moderator_of(board),
      member: setup_user("user")
    }
  end

  defp board do
    {:ok, board} =
      Content.create_board(%{name: "B", slug: "recusal-#{System.unique_integer([:positive])}"})

    board
  end

  defp moderator_of(board) do
    user = setup_user("user")
    {:ok, _} = Content.add_board_moderator(board.id, user.id)
    user
  end

  defp article(author, boards) do
    {:ok, %{article: article}} =
      Content.create_article(
        %{
          title: "T",
          body: "Body",
          slug: "recusal-#{System.unique_integer([:positive])}",
          user_id: author.id
        },
        Enum.map(boards, & &1.id)
      )

    article
  end

  defp comment(author, article) do
    {:ok, comment} =
      Content.create_comment(%{
        "body" => "Comment",
        "article_id" => article.id,
        "user_id" => author.id
      })

    comment
  end

  defp report(target, reporter) do
    {:ok, report} =
      Moderation.create_report(
        Map.merge(%{reason: "Rude", category: "harassment", reporter_id: reporter.id}, target)
      )

    report
  end

  defp hold(author, boards) do
    {:ok, held} =
      HeldPosts.hold_article(
        %{"title" => "Held", "body" => "b", "slug" => "h", "user_id" => author.id},
        Enum.map(boards, & &1.id),
        [],
        "filter",
        nil
      )

    held
  end

  defp hold_comment(author, article) do
    {:ok, held} =
      HeldPosts.hold_comment(
        %{"body" => "b", "article_id" => article.id, "user_id" => author.id},
        [],
        "filter",
        nil
      )

    held
  end

  defp told(type, key, id) do
    from(n in Notification, where: n.type == ^type, select: {n.user_id, n.data})
    |> Repo.all()
    |> Enum.filter(fn {_, data} -> data[key] == id end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.sort()
  end

  defp in_queue?(report, viewer) do
    %{reports: reports} = Moderation.paginate_reports(viewer: viewer)
    report.id in Enum.map(reports, & &1.id)
  end

  describe "held posts" do
    test "a board moderator's own post waits for an admin", ctx do
      held = hold(ctx.moderator, [ctx.board])

      for reviewer <- [ctx.moderator, ctx.colleague, ctx.global] do
        assert HeldPosts.count_pending(reviewer) == 0
        assert %{held_posts: []} = HeldPosts.paginate_for_reviewer(reviewer)
        assert {:error, :not_found} = HeldPosts.approve(held, reviewer)
        assert {:error, :not_found} = HeldPosts.reject(held, reviewer, "no")
      end

      assert told("held_post", "held_post_id", held.id) == [ctx.admin.id]
      assert {:ok, _} = HeldPosts.approve(held, ctx.admin)
    end

    test "so does their comment in a thread of their board, and a global moderator's post",
         ctx do
      thread = article(ctx.member, [ctx.board])

      for held <- [hold_comment(ctx.moderator, thread), hold(ctx.global, [ctx.board])] do
        for reviewer <- [ctx.moderator, ctx.colleague, ctx.global] do
          assert {:error, :not_found} = HeldPosts.approve(held, reviewer)
        end

        assert {:ok, _} = HeldPosts.reject(held, ctx.admin, nil)
      end
    end

    test "one board they moderate among several is enough", ctx do
      held = hold(ctx.moderator, [ctx.board, board()])
      assert HeldPosts.get_pending_for_reviewer(held.id, ctx.global) == nil
      assert HeldPosts.get_pending_for_reviewer(held.id, ctx.admin)
    end

    test "a member's post, and a moderator's in someone else's board, are reviewed as before",
         ctx do
      theirs = hold(ctx.member, [ctx.board])

      assert ctx.colleague.id in told("held_post", "held_post_id", theirs.id)
      assert {:ok, _} = HeldPosts.approve(theirs, ctx.moderator)

      other = board()
      elsewhere = hold(ctx.moderator, [other])
      assert HeldPosts.get_pending_for_reviewer(elsewhere.id, moderator_of(other))
      assert HeldPosts.get_pending_for_reviewer(elsewhere.id, ctx.global)
    end

    test "an admin decides on their own, or an instance with one admin could not", ctx do
      assert {:ok, _} = HeldPosts.approve(hold(ctx.admin, [ctx.board]), ctx.admin)
    end
  end

  describe "reports" do
    test "about a board moderator's article or comment are for admins", ctx do
      own = article(ctx.moderator, [ctx.board])
      reply = comment(ctx.moderator, article(ctx.member, [ctx.board]))

      for target <- [%{article_id: own.id}, %{comment_id: reply.id}] do
        report = report(target, ctx.member)

        for reviewer <- [ctx.moderator, ctx.colleague, ctx.global] do
          refute in_queue?(report, reviewer)
          assert Moderation.open_report_count(reviewer) == 0
          assert Dashboard.moderation(reviewer).open_reports == 0
          assert {:error, :reserved} = Moderation.resolve_report(report, reviewer.id)
          assert {:error, :reserved} = Moderation.dismiss_report(report, reviewer.id)
        end

        assert told("moderation_report", "report_id", report.id) == [ctx.admin.id]
        assert in_queue?(report, ctx.admin)
        assert {:ok, _} = Moderation.resolve_report(report, ctx.admin.id)
      end
    end

    test "about a global moderator's account or posts anywhere are for admins", ctx do
      for target <- [
            %{reported_user_id: ctx.global.id},
            %{article_id: article(ctx.global, []).id}
          ] do
        report = report(target, ctx.member)
        refute in_queue?(report, ctx.global)
        assert {:error, :reserved} = Moderation.dismiss_report(report, ctx.global.id)
        assert in_queue?(report, ctx.admin)
      end

      assert Moderation.list_reports_about_user(ctx.global.id, ctx.global) == []
      assert [_] = Moderation.list_reports_about_user(ctx.global.id, ctx.admin)
      assert Moderation.list_reports_by_user(ctx.member.id, ctx.global) == []
    end

    test "about anyone else are handled as before", ctx do
      report = report(%{article_id: article(ctx.member, [ctx.board]).id}, ctx.global)

      assert in_queue?(report, ctx.moderator)
      assert ctx.colleague.id in told("moderation_report", "report_id", report.id)
      assert {:ok, _} = Moderation.dismiss_report(report, ctx.moderator.id)

      account = report(%{reported_user_id: ctx.member.id}, ctx.global)
      assert {:ok, _} = Moderation.dismiss_report(account, ctx.global.id)
    end

    test "a demoted admin's old session decides nothing", ctx do
      report = report(%{article_id: article(ctx.moderator, [ctx.board]).id}, ctx.member)
      stale = ctx.admin

      Repo.update_all(from(u in Baudrate.Setup.User, where: u.id == ^stale.id),
        set: [role_id: ctx.member.role_id]
      )

      refute Recusal.may_decide?(report, stale)
    end
  end

  describe "the pages" do
    test "a board moderator does not see the report on them, and cannot close it by id", ctx do
      report = report(%{article_id: article(ctx.moderator, [ctx.board]).id}, ctx.member)
      {:ok, lv, _} = live(log_in_user(ctx.conn, ctx.moderator), "/moderation")

      refute has_element?(lv, "#moderation-report-#{report.id}")
      assert render_hook(lv, "dismiss", %{"id" => to_string(report.id)}) =~ "Report not found."
      render_hook(lv, "resolve", %{"report_id" => to_string(report.id), "note" => ""})
      assert Moderation.get_report(report.id).status == "open"
    end

    test "nor does a global moderator, one at a time or in bulk", ctx do
      report = report(%{reported_user_id: ctx.global.id}, ctx.member)
      conn = log_in_admin(ctx.conn, ctx.global)
      {:ok, lv, _} = live(conn, "/admin/moderation")

      row = "#admin-moderation-report-#{report.id}"
      refute has_element?(lv, row)

      {:ok, admin_lv, _} = live(log_in_admin(ctx.conn, ctx.admin), "/admin/moderation")
      assert has_element?(admin_lv, row)

      id = to_string(report.id)
      render_hook(lv, "dismiss", %{"id" => id})
      render_hook(lv, "resolve", %{"report_id" => id, "note" => ""})
      render_hook(lv, "toggle_select_report", %{"id" => id})
      render_hook(lv, "bulk_dismiss", %{})
      render_hook(lv, "toggle_select_report", %{"id" => id})
      render_hook(lv, "confirm_bulk_resolve", %{})

      assert Moderation.get_report(report.id).status == "open"
    end
  end
end
