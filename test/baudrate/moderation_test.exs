defmodule Baudrate.ModerationTest do
  use Baudrate.DataCase, async: true

  alias Baudrate.Moderation
  alias Baudrate.Moderation.Report
  alias Baudrate.Federation.{KeyStore, RemoteActor}

  setup do
    Baudrate.Setup.seed_roles_and_permissions()

    user = create_user()
    remote_actor = create_remote_actor()

    %{user: user, remote_actor: remote_actor}
  end

  defp create_user do
    role = Repo.one!(from(r in Baudrate.Setup.Role, where: r.name == "user"))

    {:ok, user} =
      %Baudrate.Setup.User{}
      |> Baudrate.Setup.User.registration_changeset(%{
        "username" => "mod_user_#{System.unique_integer([:positive])}",
        "password" => "Password123!x",
        "password_confirmation" => "Password123!x",
        "role_id" => role.id
      })
      |> Repo.insert()

    user
  end

  defp create_remote_actor do
    uid = System.unique_integer([:positive])

    {:ok, actor} =
      %RemoteActor{}
      |> RemoteActor.changeset(%{
        ap_id: "https://remote.example/users/actor-#{uid}",
        username: "actor_#{uid}",
        domain: "remote.example",
        public_key_pem: elem(KeyStore.generate_keypair(), 0),
        inbox: "https://remote.example/users/actor-#{uid}/inbox",
        actor_type: "Person",
        fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })
      |> Repo.insert()

    actor
  end

  describe "create_report/1" do
    test "creates a report targeting a remote actor", %{remote_actor: actor} do
      assert {:ok, %Report{} = report} =
               Moderation.create_report(%{
                 reason: "Spam content",
                 remote_actor_id: actor.id
               })

      assert report.reason == "Spam content"
      assert report.status == "open"
      assert report.remote_actor_id == actor.id
    end

    test "fails without a reason", %{remote_actor: actor} do
      assert {:error, changeset} =
               Moderation.create_report(%{remote_actor_id: actor.id})

      assert errors_on(changeset).reason
    end

    test "fails without any target" do
      assert {:error, changeset} =
               Moderation.create_report(%{reason: "No target"})

      assert errors_on(changeset).base
    end

    test "validates reason length", %{remote_actor: actor} do
      assert {:error, changeset} =
               Moderation.create_report(%{
                 reason: String.duplicate("x", 2001),
                 remote_actor_id: actor.id
               })

      assert errors_on(changeset).reason
    end
  end

  describe "report categories (P1-D9)" do
    test "a report made on this site needs a valid category", %{
      user: user,
      remote_actor: actor
    } do
      base = %{reason: "Spam", reporter_id: user.id, remote_actor_id: actor.id}

      assert {:error, changeset} = Moderation.create_report(base)
      assert errors_on(changeset).category

      assert {:error, changeset} = Moderation.create_report(Map.put(base, :category, "vibes"))
      assert errors_on(changeset).category

      assert {:ok, report} = Moderation.create_report(Map.put(base, :category, "harassment"))
      assert report.category == "harassment"
    end

    test "a report that arrived as a federated Flag keeps no category", %{
      user: user,
      remote_actor: actor
    } do
      assert {:ok, report} =
               %Report{}
               |> Report.remote_flag_changeset(%{
                 reason: "Spam",
                 reporter_remote_actor_id: actor.id,
                 reported_user_id: user.id
               })
               |> Repo.insert()

      assert is_nil(report.category)
    end
  end

  describe "paginate_reports/1" do
    test "returns one page at a time, newest first", %{user: user, remote_actor: actor} do
      for n <- 1..3 do
        {:ok, _} =
          Moderation.create_report(%{
            reason: "Report #{n}",
            category: "spam",
            reporter_id: user.id,
            remote_actor_id: actor.id
          })
      end

      assert %{reports: [newest, _], page: 1, total: 3, total_pages: 2} =
               Moderation.paginate_reports(per_page: 2)

      assert newest.reason == "Report 3"
      assert %{reports: [oldest], page: 2} = Moderation.paginate_reports(per_page: 2, page: 2)
      assert oldest.reason == "Report 1"
    end

    test "filters by status", %{user: user, remote_actor: actor} do
      {:ok, report} =
        Moderation.create_report(%{
          reason: "Spam",
          category: "spam",
          reporter_id: user.id,
          remote_actor_id: actor.id
        })

      {:ok, _} = Moderation.dismiss_report(report, user.id)

      assert %{reports: [], total: 0} = Moderation.paginate_reports(status: "open")
      assert %{reports: [_], total: 1} = Moderation.paginate_reports(status: "dismissed")
    end
  end

  describe "paginate_reports/1 scoped to boards (1B)" do
    setup %{user: user} do
      uid = System.unique_integer([:positive])
      {:ok, mine} = Baudrate.Content.create_board(%{name: "Mine", slug: "scope-mine-#{uid}"})

      {:ok, theirs} =
        Baudrate.Content.create_board(%{name: "Theirs", slug: "scope-theirs-#{uid}"})

      article = fn board, n ->
        {:ok, %{article: article}} =
          Baudrate.Content.create_article(
            %{title: "A#{n}", body: "Body", slug: "scope-#{uid}-#{n}", user_id: user.id},
            [board.id]
          )

        article
      end

      %{mine: mine, theirs: theirs, article: article}
    end

    test "shows a board's own reports and nothing else", %{
      user: user,
      remote_actor: actor,
      mine: mine,
      theirs: theirs,
      article: article
    } do
      ours = article.(mine, 1)
      not_ours = article.(theirs, 2)

      {:ok, comment} =
        Baudrate.Content.create_comment(%{
          "body" => "Comment",
          "article_id" => ours.id,
          "user_id" => user.id
        })

      report = fn attrs ->
        {:ok, report} =
          Moderation.create_report(
            Map.merge(%{reason: "Spam", category: "spam", reporter_id: user.id}, attrs)
          )

        report
      end

      ours_report = report.(%{article_id: ours.id})
      comment_report = report.(%{comment_id: comment.id})
      other_board_report = report.(%{article_id: not_ours.id})
      account_report = report.(%{reported_user_id: user.id})
      actor_report = report.(%{remote_actor_id: actor.id})

      %{reports: reports, total: total} = Moderation.paginate_reports(boards: [mine.id])
      ids = Enum.map(reports, & &1.id)

      assert total == 2
      assert ours_report.id in ids
      assert comment_report.id in ids
      refute other_board_report.id in ids
      refute account_report.id in ids
      refute actor_report.id in ids

      # Moderating nothing shows nothing, whatever is reported.
      assert %{reports: [], total: 0} = Moderation.paginate_reports(boards: [])
    end

    test "report_in_boards?/2 answers for the same set", %{
      user: user,
      mine: mine,
      theirs: theirs,
      article: article
    } do
      {:ok, ours} =
        Moderation.create_report(%{
          reason: "Spam",
          category: "spam",
          reporter_id: user.id,
          article_id: article.(mine, 3).id
        })

      {:ok, theirs_report} =
        Moderation.create_report(%{
          reason: "Spam",
          category: "spam",
          reporter_id: user.id,
          article_id: article.(theirs, 4).id
        })

      {:ok, account_report} =
        Moderation.create_report(%{
          reason: "Rude",
          category: "harassment",
          reporter_id: user.id,
          reported_user_id: user.id
        })

      assert Moderation.report_in_boards?(ours, [mine.id])
      refute Moderation.report_in_boards?(theirs_report, [mine.id])
      refute Moderation.report_in_boards?(account_report, [mine.id])
      refute Moderation.report_in_boards?(ours, [])
    end
  end

  describe "other_open_report_counts/1" do
    test "counts other open reports about the same target", %{remote_actor: actor} do
      other_actor = create_remote_actor()

      reports =
        for {reporter, target} <- [
              {create_user(), actor},
              {create_user(), actor},
              {create_user(), other_actor}
            ] do
          {:ok, report} =
            Moderation.create_report(%{
              reason: "Spam",
              category: "spam",
              reporter_id: reporter.id,
              remote_actor_id: target.id
            })

          report
        end

      [first, second, alone] = reports
      counts = Moderation.other_open_report_counts(reports)

      assert counts[first.id] == 1
      assert counts[second.id] == 1
      assert Map.get(counts, alone.id, 0) == 0

      {:ok, _} = Moderation.resolve_report(second, create_user().id, "handled")
      counts = Moderation.other_open_report_counts(reports)
      assert Map.get(counts, first.id, 0) == 0
    end
  end

  describe "list_reports/1" do
    test "returns open reports by default", %{remote_actor: actor} do
      {:ok, _} = Moderation.create_report(%{reason: "Open report", remote_actor_id: actor.id})

      reports = Moderation.list_reports()
      assert length(reports) == 1
      assert hd(reports).reason == "Open report"
    end

    test "filters by status", %{user: user, remote_actor: actor} do
      {:ok, report} =
        Moderation.create_report(%{reason: "To resolve", remote_actor_id: actor.id})

      {:ok, _} = Moderation.resolve_report(report, user.id, "Done")

      assert Moderation.list_reports(status: "open") == []
      assert length(Moderation.list_reports(status: "resolved")) == 1
    end
  end

  describe "get_report!/1" do
    test "returns report with preloads", %{remote_actor: actor} do
      {:ok, report} =
        Moderation.create_report(%{reason: "Test", remote_actor_id: actor.id})

      fetched = Moderation.get_report!(report.id)
      assert fetched.id == report.id
      assert fetched.remote_actor.id == actor.id
    end

    test "raises for nonexistent ID" do
      assert_raise Ecto.NoResultsError, fn ->
        Moderation.get_report!(0)
      end
    end
  end

  describe "resolve_report/3" do
    test "resolves with note", %{user: user, remote_actor: actor} do
      {:ok, report} =
        Moderation.create_report(%{reason: "Issue", remote_actor_id: actor.id})

      assert {:ok, resolved} = Moderation.resolve_report(report, user.id, "Addressed")
      assert resolved.status == "resolved"
      assert resolved.resolved_by_id == user.id
      assert resolved.resolution_note == "Addressed"
      assert resolved.resolved_at
    end

    test "resolves without note", %{user: user, remote_actor: actor} do
      {:ok, report} =
        Moderation.create_report(%{reason: "Issue", remote_actor_id: actor.id})

      assert {:ok, resolved} = Moderation.resolve_report(report, user.id)
      assert resolved.status == "resolved"
      assert is_nil(resolved.resolution_note)
    end
  end

  describe "dismiss_report/2" do
    test "dismisses a report", %{user: user, remote_actor: actor} do
      {:ok, report} =
        Moderation.create_report(%{reason: "False alarm", remote_actor_id: actor.id})

      assert {:ok, dismissed} = Moderation.dismiss_report(report, user.id)
      assert dismissed.status == "dismissed"
      assert dismissed.resolved_by_id == user.id
      assert dismissed.resolved_at
    end
  end

  describe "closing a report that is already closed" do
    test "is refused, and keeps who closed it and when", %{user: user, remote_actor: actor} do
      other = create_user()
      {:ok, report} = Moderation.create_report(%{reason: "Spam", remote_actor_id: actor.id})
      {:ok, dismissed} = Moderation.dismiss_report(report, user.id)

      assert {:error, :not_open} = Moderation.resolve_report(dismissed, other.id, "late")
      assert {:error, :not_open} = Moderation.dismiss_report(report, other.id)

      stored = Repo.get!(Report, report.id)
      assert stored.status == "dismissed"
      assert stored.resolved_by_id == user.id
      assert stored.resolved_at == dismissed.resolved_at
    end
  end

  describe "create_report/1 with reported_user_id" do
    test "creates a report targeting a local user", %{user: user} do
      target = create_user()

      assert {:ok, %Report{} = report} =
               Moderation.create_report(%{
                 category: "spam",
                 reason: "Abusive behavior",
                 reporter_id: user.id,
                 reported_user_id: target.id
               })

      assert report.reported_user_id == target.id
      assert report.status == "open"
    end
  end

  describe "has_open_report?/2" do
    test "returns false when no open report exists", %{user: user, remote_actor: actor} do
      refute Moderation.has_open_report?(user.id, %{remote_actor_id: actor.id})
    end

    test "returns true when an open report exists for same target", %{
      user: user,
      remote_actor: actor
    } do
      {:ok, _} =
        Moderation.create_report(%{
          category: "spam",
          reason: "Spam",
          reporter_id: user.id,
          remote_actor_id: actor.id
        })

      assert Moderation.has_open_report?(user.id, %{remote_actor_id: actor.id})
    end

    test "returns false after report is resolved", %{user: user, remote_actor: actor} do
      {:ok, report} =
        Moderation.create_report(%{
          category: "spam",
          reason: "Spam",
          reporter_id: user.id,
          remote_actor_id: actor.id
        })

      {:ok, _} = Moderation.resolve_report(report, user.id, "Done")

      refute Moderation.has_open_report?(user.id, %{remote_actor_id: actor.id})
    end

    test "returns true for reported_user_id target", %{user: user} do
      target = create_user()

      {:ok, _} =
        Moderation.create_report(%{
          category: "spam",
          reason: "Harassment",
          reporter_id: user.id,
          reported_user_id: target.id
        })

      assert Moderation.has_open_report?(user.id, %{reported_user_id: target.id})
    end
  end

  describe "open_report_count/0" do
    test "returns zero when no reports" do
      assert Moderation.open_report_count() == 0
    end

    test "counts only open reports", %{user: user, remote_actor: actor} do
      {:ok, r1} = Moderation.create_report(%{reason: "One", remote_actor_id: actor.id})
      {:ok, _r2} = Moderation.create_report(%{reason: "Two", remote_actor_id: actor.id})
      {:ok, _} = Moderation.resolve_report(r1, user.id)

      assert Moderation.open_report_count() == 1
    end
  end

  test "a report another server sent without a reason can be closed", ctx do
    report =
      %Report{}
      |> Report.remote_flag_changeset(%{
        reporter_remote_actor_id: ctx.remote_actor.id,
        reported_user_id: ctx.user.id
      })
      |> Ecto.Changeset.apply_changes()
      |> Map.put(:reason, nil)

    # Whatever the column accepts must be closable.
    changeset =
      Report.close_changeset(report, %{
        status: "resolved",
        resolved_by_id: ctx.user.id,
        resolved_at: DateTime.utc_now(:second)
      })

    assert changeset.valid?
    refute Report.close_changeset(report, %{status: "open"}).valid?
  end
end
