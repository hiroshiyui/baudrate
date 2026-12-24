defmodule Baudrate.Content.ReadTracking do
  @moduledoc """
  Read tracking for articles and boards.

  Tracks per-user read state for articles and boards, supporting
  unread indicators in the UI.
  """

  import Ecto.Query
  alias Baudrate.Repo

  alias Baudrate.Content.{
    Article,
    ArticleRead,
    Board,
    BoardArticle,
    BoardRead,
    Boards,
    Filters
  }

  # UTC epoch used as default when no read record exists
  @epoch ~U[1970-01-01 00:00:00Z]

  @doc """
  Records that a user has read an article at the current time.

  Upserts the `article_reads` row so repeated visits update `read_at`.
  """
  def mark_article_read(user_id, article_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    %ArticleRead{}
    |> ArticleRead.changeset(%{user_id: user_id, article_id: article_id, read_at: now})
    |> Repo.insert(
      on_conflict: [set: [read_at: now]],
      conflict_target: [:user_id, :article_id]
    )
  end

  @doc """
  Returns the moment up to which `user` has read `article`: the latest of
  their last visit, a "mark all as read" in any board the article is in, and
  their registration.

  It is the same floor `unread_article_ids/3` compares `last_activity_at`
  against, so a comment inserted after it is one the board list counted
  as unread. Read it *before* `mark_article_read/2` overwrites the visit.
  Returns `nil` for a guest.
  """
  def last_read_at(nil, _article), do: nil

  def last_read_at(%{id: user_id, inserted_at: user_registered_at}, %Article{id: article_id}) do
    article_read =
      Repo.one(
        from(ar in ArticleRead,
          where: ar.user_id == ^user_id and ar.article_id == ^article_id,
          select: ar.read_at
        )
      )

    board_floor =
      Repo.one(
        from(br in BoardRead,
          join: ba in BoardArticle,
          on: ba.board_id == br.board_id,
          where: br.user_id == ^user_id and ba.article_id == ^article_id,
          select: max(br.read_at)
        )
      )

    [article_read, board_floor]
    |> Enum.reduce(user_registered_at, &latest_datetime(&1, &2))
  end

  @doc """
  Records that a user has marked all articles in a board as read.

  Sets the board-level floor timestamp so any article with
  `last_activity_at <= read_at` is considered read.
  """
  def mark_board_read(user_id, board_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    %BoardRead{}
    |> BoardRead.changeset(%{user_id: user_id, board_id: board_id, read_at: now})
    |> Repo.insert(
      on_conflict: [set: [read_at: now]],
      conflict_target: [:user_id, :board_id]
    )
  end

  @doc """
  Returns a `MapSet` of article IDs (from the given list) that are unread
  for the user.

  An article is unread when its `last_activity_at` is strictly greater than
  `GREATEST(article_read.read_at, board_read.read_at, user.inserted_at)`.

  Returns `MapSet.new()` when the user is `nil` (guest).
  """
  def unread_article_ids(nil, _article_ids, _board_id), do: MapSet.new()
  def unread_article_ids(_user, [], _board_id), do: MapSet.new()

  def unread_article_ids(%{id: user_id, inserted_at: user_registered_at}, article_ids, board_id) do
    # Get the board-level floor (mark-all-as-read timestamp)
    board_floor =
      from(br in BoardRead,
        where: br.user_id == ^user_id and br.board_id == ^board_id,
        select: br.read_at
      )
      |> Repo.one()

    # The baseline is the latest of board_floor and user registration time
    baseline = latest_datetime(board_floor, user_registered_at)

    from(a in Article,
      left_join: ar in ArticleRead,
      on: ar.article_id == a.id and ar.user_id == ^user_id,
      where: a.id in ^article_ids,
      where:
        a.last_activity_at >
          fragment(
            "GREATEST(?, ?)",
            coalesce(ar.read_at, ^@epoch),
            ^baseline
          ),
      select: a.id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  Returns a `MapSet` of board IDs (from the given list) that contain at
  least one unread article for the user.

  Returns `MapSet.new()` when the user is `nil` (guest).
  """
  def unread_board_ids(nil, _board_ids), do: MapSet.new()
  def unread_board_ids(_user, []), do: MapSet.new()

  def unread_board_ids(%{id: user_id, inserted_at: user_registered_at} = user, board_ids) do
    roles = user |> Repo.preload(:role) |> Filters.allowed_view_roles()

    # Build map of each input board -> all descendant board IDs (including itself)
    descendants = Boards.descendant_board_ids_map(board_ids)
    all_desc_ids = descendants |> Map.values() |> List.flatten() |> Enum.uniq()

    # Single batch query: find all descendant board IDs that have >=1 unread article.
    # Joins BoardRead inline so each board's floor is computed per-row, replacing
    # the previous N×M individual queries with a single query.
    unread_desc_ids =
      from(a in Article,
        join: ba in BoardArticle,
        on: ba.article_id == a.id,
        left_join: ar in ArticleRead,
        on: ar.article_id == a.id and ar.user_id == ^user_id,
        left_join: br in BoardRead,
        on: br.board_id == ba.board_id and br.user_id == ^user_id,
        join: b in Board,
        on: b.id == ba.board_id,
        where: ba.board_id in ^all_desc_ids and is_nil(a.deleted_at),
        # A sub-board the member cannot open must not mark its parent.
        where: ba.board_id in ^board_ids or b.min_role_to_view in ^roles,
        # An article nobody can open must not light up a board's unread badge:
        # it discloses that something arrived, and the badge could never clear.
        where: is_nil(a.remote_actor_id) or a.visibility in ["public", "unlisted"],
        where:
          is_nil(a.remote_actor_id) or
            a.remote_actor_id not in subquery(Filters.hidden_actor_ids()),
        where:
          a.last_activity_at >
            fragment(
              "GREATEST(?, ?, ?)",
              coalesce(ar.read_at, ^@epoch),
              coalesce(br.read_at, ^@epoch),
              ^user_registered_at
            ),
        distinct: true,
        select: ba.board_id
      )
      |> Repo.all()
      |> MapSet.new()

    # Map back: a root board is unread if any of its descendants is in the unread set
    board_ids
    |> Enum.filter(fn board_id ->
      desc_ids = Map.get(descendants, board_id, [board_id])
      Enum.any?(desc_ids, fn desc_id -> MapSet.member?(unread_desc_ids, desc_id) end)
    end)
    |> MapSet.new()
  end

  defp latest_datetime(nil, b), do: b
  defp latest_datetime(a, nil), do: a
  defp latest_datetime(a, b), do: if(DateTime.compare(a, b) == :gt, do: a, else: b)
end
