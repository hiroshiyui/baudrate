defmodule Baudrate.Content.Bookmarks do
  @moduledoc """
  Article and comment bookmark operations.

  Manages bookmark creation, deletion, toggling, and paginated listing.

  ## Authorization

  The toggle functions take a client-supplied target ID, so they gate on
  `Interactions.article_visible_to_user?/2` at the context boundary rather than
  trusting the caller (see `doc/adr/0016-authorization-at-the-context-boundary.md`).
  Without it a user could bookmark a guessed article or comment ID in a board
  they cannot view and then read its title and body excerpt on `/bookmarks`.
  Soft-deleted targets are refused for the same reason.
  """

  import Ecto.Query
  alias Baudrate.Repo
  alias Baudrate.Content.{Article, Board, BoardArticle, Bookmark, Comment, Filters, Interactions}

  @bookmarks_per_page 20
  @max_bookmarks_per_page 100

  @doc """
  Bookmarks an article for the user.

  Returns `{:ok, bookmark}` or `{:error, changeset}`.
  """
  def bookmark_article(user_id, article_id) do
    %Bookmark{}
    |> Bookmark.changeset(%{user_id: user_id, article_id: article_id})
    |> Repo.insert()
  end

  @doc """
  Bookmarks a comment for the user.

  Returns `{:ok, bookmark}` or `{:error, changeset}`.
  """
  def bookmark_comment(user_id, comment_id) do
    %Bookmark{}
    |> Bookmark.changeset(%{user_id: user_id, comment_id: comment_id})
    |> Repo.insert()
  end

  @doc """
  Removes a bookmark by its ID, scoped to the given user.

  Returns `{:ok, bookmark}` if found and deleted, or `{:error, :not_found}`.
  """
  def delete_bookmark(user_id, bookmark_id) do
    case Repo.get_by(Bookmark, id: bookmark_id, user_id: user_id) do
      nil -> {:error, :not_found}
      bookmark -> Repo.delete(bookmark)
    end
  end

  @doc """
  Returns true if the user has bookmarked the given article.
  """
  def article_bookmarked?(user_id, article_id) do
    Repo.exists?(
      from(b in Bookmark, where: b.user_id == ^user_id and b.article_id == ^article_id)
    )
  end

  @doc """
  Returns true if the user has bookmarked the given comment.
  """
  def comment_bookmarked?(user_id, comment_id) do
    Repo.exists?(
      from(b in Bookmark, where: b.user_id == ^user_id and b.comment_id == ^comment_id)
    )
  end

  @doc """
  Bookmarks an article or a comment and never removes a bookmark, for an import
  (ADR 0102). The same view gate as the toggles applies.

  Returns `:created`, `:exists` or `{:error, :not_found}`.
  """
  @spec add_bookmark(integer(), {:article | :comment, integer()}) ::
          :created | :exists | {:error, :not_found}
  def add_bookmark(user_id, {kind, id}) do
    {authorized, attrs} =
      case kind do
        :article -> {authorize_article(user_id, id), %{user_id: user_id, article_id: id}}
        :comment -> {authorize_comment(user_id, id), %{user_id: user_id, comment_id: id}}
      end

    with :ok <- authorized do
      case %Bookmark{} |> Bookmark.changeset(attrs) |> Repo.insert() do
        {:ok, _} -> :created
        # The unique index: it is there already.
        {:error, _changeset} -> :exists
      end
    end
  end

  @doc """
  Toggles an article bookmark — creates if not exists, deletes if exists.

  Returns `{:ok, bookmark}` when created, `{:ok, :removed}` when deleted, or
  `{:error, :not_found}` when the article is missing, soft-deleted, or lives in
  a board the user cannot view.
  """
  @spec toggle_article_bookmark(term(), term()) ::
          {:ok, %Bookmark{}} | {:ok, :removed} | {:error, :not_found | Ecto.Changeset.t()}
  def toggle_article_bookmark(user_id, article_id) do
    with :ok <- authorize_article(user_id, article_id) do
      case Repo.get_by(Bookmark, user_id: user_id, article_id: article_id) do
        nil ->
          bookmark_article(user_id, article_id)
          |> handle_bookmark_conflict(user_id, article_id: article_id)

        bookmark ->
          do_delete_bookmark(bookmark)
      end
    end
  end

  @doc """
  Toggles a comment bookmark — creates if not exists, deletes if exists.

  Returns `{:ok, bookmark}` when created, `{:ok, :removed}` when deleted, or
  `{:error, :not_found}` when the comment is missing, soft-deleted, or belongs
  to an article the user cannot view.
  """
  @spec toggle_comment_bookmark(term(), term()) ::
          {:ok, %Bookmark{}} | {:ok, :removed} | {:error, :not_found | Ecto.Changeset.t()}
  def toggle_comment_bookmark(user_id, comment_id) do
    with :ok <- authorize_comment(user_id, comment_id) do
      case Repo.get_by(Bookmark, user_id: user_id, comment_id: comment_id) do
        nil ->
          bookmark_comment(user_id, comment_id)
          |> handle_bookmark_conflict(user_id, comment_id: comment_id)

        bookmark ->
          do_delete_bookmark(bookmark)
      end
    end
  end

  @doc """
  Returns the subset of `comment_ids` the user has bookmarked, as a `MapSet`.

  Mirrors `Content.comment_likes_by_user/2` so a comment thread can render its
  bookmark state in one query rather than one per comment.
  """
  @spec comment_bookmarks_by_user(term(), [term()]) :: MapSet.t()
  def comment_bookmarks_by_user(_user_id, []), do: MapSet.new()

  def comment_bookmarks_by_user(user_id, comment_ids) when is_list(comment_ids) do
    from(b in Bookmark,
      where: b.user_id == ^user_id and b.comment_id in ^comment_ids,
      select: b.comment_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  # An existing bookmark is always removable: a board whose `min_role_to_view`
  # was raised after the fact must not strand the row on the user's list.
  defp authorize_article(user_id, article_id) do
    cond do
      Repo.exists?(
        from(b in Bookmark, where: b.user_id == ^user_id and b.article_id == ^article_id)
      ) ->
        :ok

      not article_readable?(user_id, article_id) ->
        {:error, :not_found}

      true ->
        :ok
    end
  end

  defp authorize_comment(user_id, comment_id) do
    cond do
      Repo.exists?(
        from(b in Bookmark, where: b.user_id == ^user_id and b.comment_id == ^comment_id)
      ) ->
        :ok

      true ->
        case Repo.get(Comment, comment_id) do
          %Comment{deleted_at: nil, article_id: article_id} = comment ->
            if article_readable?(user_id, article_id) and
                 Interactions.comment_visible_to_user?(comment, user_id),
               do: :ok,
               else: {:error, :not_found}

          _ ->
            {:error, :not_found}
        end
    end
  end

  defp article_readable?(user_id, article_id) do
    case Repo.get(Article, article_id) do
      %Article{deleted_at: nil} -> Interactions.article_visible_to_user?(article_id, user_id)
      _ -> false
    end
  end

  defp do_delete_bookmark(bookmark) do
    case Repo.delete(bookmark) do
      {:ok, _} -> {:ok, :removed}
      {:error, cs} -> {:error, cs}
    end
  end

  # Handle unique constraint violation from concurrent toggle — treat as "already exists, so delete"
  defp handle_bookmark_conflict({:ok, bookmark}, _user_id, _opts), do: {:ok, bookmark}

  defp handle_bookmark_conflict({:error, %Ecto.Changeset{} = cs}, user_id, opts) do
    if Baudrate.Content.Interactions.has_unique_constraint_error?(cs) do
      case Repo.get_by(Bookmark, [{:user_id, user_id} | opts]) do
        nil -> {:ok, :removed}
        bookmark -> do_delete_bookmark(bookmark)
      end
    else
      {:error, cs}
    end
  end

  @doc """
  Lists bookmarks for a user with pagination.

  Preloads article (with boards and user) and comment (with article and user).
  Excludes bookmarks whose target has been soft-deleted.
  Orders by `inserted_at` descending.

  ## Options

    * `:page` — page number (default 1)
    * `:per_page` — bookmarks per page (default #{@bookmarks_per_page})

  Returns `%{bookmarks: [...], page: N, total_pages: N}`.
  """
  def list_bookmarks(user_id, opts \\ []) do
    page = max(Keyword.get(opts, :page, 1), 1)
    per_page = opts |> Keyword.get(:per_page, @bookmarks_per_page) |> min(@max_bookmarks_per_page)
    offset = (page - 1) * per_page

    # Resolved once: both the count and the page need the same set.
    hidden_actors = Filters.hidden_actor_ids()
    allowed_roles = user_id |> viewer() |> Filters.allowed_view_roles()
    base_query = listable_bookmarks(user_id, hidden_actors, allowed_roles)

    total = Repo.one(from(b in subquery(base_query), select: count()))

    bookmarks =
      from(b in base_query,
        order_by: [desc: b.inserted_at, desc: b.id],
        offset: ^offset,
        limit: ^per_page,
        preload: [
          article: [:boards, :user, :remote_actor],
          comment: [:article, :user, :remote_actor]
        ]
      )
      |> Repo.all()

    total_pages = max(ceil(total / per_page), 1)

    %{bookmarks: bookmarks, page: page, total_pages: total_pages}
  end

  defp viewer(user_id) do
    case Repo.get(Baudrate.Setup.User, user_id) do
      nil -> nil
      user -> Repo.preload(user, :role)
    end
  end

  # The bookmarks a member may still be shown. A bookmark is a pointer made
  # when its target was visible; what it renders (a title, a comment excerpt)
  # must pass the same gates as the target's own page *now*. It used to check
  # only deletion and remote audience, so a role change, a board's view role
  # raised, or a move into a restricted board (ADR 0075) left the title and
  # the first 200 characters of a comment on this page — and a comment under
  # a soft-deleted article too.
  defp listable_bookmarks(user_id, hidden_actors, allowed_roles) do
    from(b in Bookmark,
      left_join: a in assoc(b, :article),
      as: :article,
      left_join: c in assoc(b, :comment),
      left_join: ca in assoc(c, :article),
      as: :comment_article,
      where: b.user_id == ^user_id,
      where:
        (not is_nil(b.article_id) and is_nil(a.deleted_at)) or
          (not is_nil(b.comment_id) and is_nil(c.deleted_at) and is_nil(ca.deleted_at)),
      # A bookmark made while a remote row was public keeps rendering it, so
      # the visibility gate has to be here and not only at creation time.
      where: is_nil(a.remote_actor_id) or a.visibility in ["public", "unlisted"],
      where: is_nil(c.remote_actor_id) or c.visibility in ["public", "unlisted"],
      where: is_nil(a.remote_actor_id) or a.remote_actor_id not in subquery(hidden_actors),
      where: is_nil(c.remote_actor_id) or c.remote_actor_id not in subquery(hidden_actors),
      # Board gate, as `ArticleHelpers.user_can_view_article?/2`: an article
      # in no board passes; otherwise one of its boards must be viewable.
      where:
        is_nil(b.article_id) or
          not exists(from(ba in BoardArticle, where: ba.article_id == parent_as(:article).id)) or
          exists(
            from(ba in BoardArticle,
              join: bd in Board,
              on: bd.id == ba.board_id,
              where:
                ba.article_id == parent_as(:article).id and
                  bd.min_role_to_view in ^allowed_roles
            )
          ),
      where:
        is_nil(b.comment_id) or
          not exists(
            from(ba in BoardArticle, where: ba.article_id == parent_as(:comment_article).id)
          ) or
          exists(
            from(ba in BoardArticle,
              join: bd in Board,
              on: bd.id == ba.board_id,
              where:
                ba.article_id == parent_as(:comment_article).id and
                  bd.min_role_to_view in ^allowed_roles
            )
          )
    )
  end
end
