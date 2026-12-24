defmodule Baudrate.Moderation.Recusal do
  @moduledoc """
  Nobody moderates their own content, or a fellow moderator's (ADR 0097).

  A held post, or a report about an article or comment, is **reserved for
  admins** when its author moderates where it appears: any of its boards for a
  board moderator, everywhere for a global moderator or an admin. A report
  about a staff account, or a direct message from one, is reserved as well.

  Reserved items are left out of a moderator's queues and counts, notify
  admins only, and refuse a moderator's decision. The report itself says who
  complained and why, so its subject must not read it either.

  Admins decide on everything, their own content included: an instance may
  have only one.
  """

  import Ecto.Query

  alias Baudrate.Content.{Article, BoardArticle, BoardModerator, Comment}
  alias Baudrate.Moderation.{HeldPost, Report}
  alias Baudrate.Repo
  alias Baudrate.Setup
  alias Baudrate.Setup.User

  @staff_roles ~w(admin moderator)

  @doc """
  Narrows a `HeldPost` or `Report` query, whose root is named `:item`, to what
  `reviewer` (a user or a user id) may decide on.
  """
  @spec scope(Ecto.Query.t(), HeldPost | Report, map() | integer()) :: Ecto.Query.t()
  def scope(query, schema, reviewer) do
    if admin?(reviewer), do: query, else: where(query, ^dynamic(not (^reserved(schema))))
  end

  @doc "Whether `reviewer` (a user or a user id) may decide on `item`."
  @spec may_decide?(HeldPost.t() | Report.t(), map() | integer()) :: boolean()
  def may_decide?(item, reviewer), do: admin?(reviewer) or not reserved?(item)

  @doc "Whether only an admin may decide on `item`."
  @spec reserved?(HeldPost.t() | Report.t()) :: boolean()
  def reserved?(%schema{id: id}) when schema in [HeldPost, Report] do
    from(i in schema, as: :item, where: i.id == ^id)
    |> where(^reserved(schema))
    |> Repo.exists?()
  end

  @doc "Of the reviewers `user_ids`, those to tell about `item`."
  @spec reviewers(HeldPost.t() | Report.t(), [integer()]) :: [integer()]
  def reviewers(item, user_ids) do
    if reserved?(item) do
      admins = Setup.admin_user_ids()
      Enum.filter(user_ids, &(&1 in admins))
    else
      user_ids
    end
  end

  # The role is read from the database: the caller's struct may be older than
  # a demotion.
  defp admin?(%{id: id}), do: admin?(id)

  defp admin?(id) when is_integer(id) do
    Repo.exists?(
      from(u in User, join: r in assoc(u, :role), where: u.id == ^id and r.name == "admin")
    )
  end

  defp reserved(HeldPost) do
    staff = staff_ids()

    in_named_board =
      from(bm in BoardModerator,
        where: bm.user_id == parent_as(:item).user_id,
        where: fragment("? = ANY(?)", bm.board_id, parent_as(:item).board_ids)
      )

    in_thread =
      from(bm in BoardModerator,
        join: ba in BoardArticle,
        on: ba.board_id == bm.board_id,
        where: bm.user_id == parent_as(:item).user_id,
        where: ba.article_id == parent_as(:item).article_id
      )

    dynamic(
      [item: h],
      h.user_id in subquery(staff) or exists(in_named_board) or exists(in_thread)
    )
  end

  defp reserved(Report) do
    article =
      from(a in Article,
        left_join: ba in BoardArticle,
        on: ba.article_id == a.id,
        left_join: bm in BoardModerator,
        on: bm.board_id == ba.board_id and bm.user_id == a.user_id,
        where: a.id == parent_as(:item).article_id,
        where: not is_nil(bm.id) or a.user_id in subquery(staff_ids())
      )

    comment =
      from(c in Comment,
        left_join: ba in BoardArticle,
        on: ba.article_id == c.article_id,
        left_join: bm in BoardModerator,
        on: bm.board_id == ba.board_id and bm.user_id == c.user_id,
        where: c.id == parent_as(:item).comment_id,
        where: not is_nil(bm.id) or c.user_id in subquery(staff_ids())
      )

    account =
      from(u in User,
        where: u.id == parent_as(:item).reported_user_id,
        where: u.id in subquery(staff_ids())
      )

    dynamic(exists(article) or exists(comment) or exists(account))
  end

  defp staff_ids do
    from(u in User, join: r in assoc(u, :role), where: r.name in @staff_roles, select: u.id)
  end
end
