defmodule Baudrate.Content.Articles do
  @moduledoc """
  Article CRUD, cross-posting, revisions, and pin/lock operations.

  Manages the full lifecycle of articles including creation (local and
  remote), editing, soft-deletion, cross-posting to boards, revision
  history, and pin/lock moderation actions. A member's article arrives
  through `submit_article/3`, which may hold it for a moderator (ADR 0065).
  """

  import Ecto.Query
  alias Baudrate.Repo
  alias Baudrate.Setup

  alias Baudrate.Content.{
    Article,
    ArticleRevision,
    Board,
    BoardArticle,
    Comment,
    Filters,
    Images,
    Interactions,
    Permissions,
    Polls,
    ReadTracking,
    Tags
  }

  alias Baudrate.Content.LinkPreview.Worker, as: PreviewWorker

  alias Baudrate.Content.PubSub, as: ContentPubSub
  alias Baudrate.Moderation.{ContentFilters, HeldPosts}

  @per_page 20

  # --- Articles ---

  @doc """
  Returns articles in a board, pinned first, then by newest.
  """
  def list_articles_for_board(%Board{id: board_id}) do
    from(a in Article,
      join: ba in BoardArticle,
      on: ba.article_id == a.id,
      where: ba.board_id == ^board_id and is_nil(a.deleted_at),
      order_by: [desc: a.pinned, desc: a.inserted_at, desc: a.id],
      preload: :user
    )
    |> Filters.exclude_unservable_remote()
    |> Repo.all()
  end

  @doc """
  Returns a paginated list of articles for a board.

  ## Options

    * `:page` — page number (default 1)
    * `:per_page` — articles per page (default #{@per_page})
    * `:user` — current user for block/mute filtering (nil for guests)

  Returns `%{articles: [...], total: N, page: N, per_page: N, total_pages: N}`.
  """
  def paginate_articles_for_board(%Board{id: board_id} = board, opts \\ []) do
    page = max(Keyword.get(opts, :page, 1), 1)
    per_page = Keyword.get(opts, :per_page, @per_page)
    offset = (page - 1) * per_page
    current_user = Keyword.get(opts, :user)

    base_query = board_articles_query(board, current_user)

    total = Repo.one(from(q in base_query, select: count(q.id)))

    articles =
      from(q in base_query,
        order_by: [desc: q.pinned, desc: q.last_activity_at, desc: q.id],
        offset: ^offset,
        limit: ^per_page,
        preload: [:user, :remote_actor, :article_images]
      )
      |> Repo.all()

    article_ids = Enum.map(articles, & &1.id)

    comment_counts =
      if article_ids != [] do
        from(c in Comment,
          where: c.article_id in ^article_ids and is_nil(c.deleted_at),
          group_by: c.article_id,
          select: {c.article_id, count(c.id)}
        )
        |> Filters.exclude_unservable_remote()
        |> Repo.all()
        |> Map.new()
      else
        %{}
      end

    total_pages = max(ceil(total / per_page), 1)

    unread_ids = ReadTracking.unread_article_ids(current_user, article_ids, board_id)

    %{
      articles: articles,
      comment_counts: comment_counts,
      unread_article_ids: unread_ids,
      total: total,
      page: page,
      per_page: per_page,
      total_pages: total_pages
    }
  end

  @doc """
  Returns a cursor for what has arrived in `board` so far: the highest
  `board_articles` id, or 0. Pass it to `count_new_articles_for_board/3`.

  An id rather than a time, because `inserted_at` has one-second precision
  and a post placed in the same second as the page loaded would be neither
  on the page nor counted as new.
  """
  def board_arrival_cursor(%Board{id: board_id}) do
    Repo.one(from(ba in BoardArticle, where: ba.board_id == ^board_id, select: max(ba.id))) || 0
  end

  @doc """
  Counts the articles placed in `board` after `cursor` (from
  `board_arrival_cursor/1`) that `viewer` would see in its listing, not
  counting the viewer's own.

  This is what the board page offers as "N new posts" instead of reloading
  the list under the reader. It starts from the same query as
  `paginate_articles_for_board/2`, so it hides exactly what the listing
  hides — blocked and muted authors, non-public remote articles and blocked
  domains — and a count can never announce a post the list would not show.
  An article counts from when it was placed in this board, so a cross-post
  or a forward counts as new here.
  """
  def count_new_articles_for_board(%Board{} = board, cursor, viewer) when is_integer(cursor) do
    query =
      from([a, ba] in board_articles_query(board, viewer),
        where: ba.id > ^cursor,
        select: count(a.id)
      )

    query =
      case viewer do
        %{id: viewer_id} -> from(a in query, where: is_nil(a.user_id) or a.user_id != ^viewer_id)
        nil -> query
      end

    Repo.one(query)
  end

  # Every article a viewer sees in a board's listing, unordered. The page and
  # the "N new posts" count both start here.
  @doc """
  A board's arrivals for its ActivityPub outbox (Phase 8D): the articles a
  guest can read there, newest arrival first, as `{board_article_id, article}`
  pairs with `:boards` and `:user` preloaded. The `board_articles` id is the
  keyset cursor — it grows with every arrival, so `max_id` pages never skip
  or repeat a row the way an offset does when the board changes between two
  requests.

  Options: `:limit` (required), `:max_id` (only arrivals older than it) and
  `:offset` (the legacy `?page=N` form, answered for links peers cached).
  """
  @spec list_board_arrivals(Board.t(), keyword()) :: [{integer(), Article.t()}]
  def list_board_arrivals(%Board{} = board, opts) do
    limit = Keyword.fetch!(opts, :limit)

    query =
      from([a, ba] in board_articles_query(board, nil),
        order_by: [desc: ba.id],
        limit: ^limit,
        offset: ^Keyword.get(opts, :offset, 0),
        select: {ba.id, a}
      )

    query =
      case Keyword.get(opts, :max_id) do
        nil -> query
        max_id -> from([_a, ba] in query, where: ba.id < ^max_id)
      end

    pairs = Repo.all(query)
    articles = pairs |> Enum.map(&elem(&1, 1)) |> Repo.preload([:boards, :user])
    Enum.zip_with(pairs, articles, fn {id, _}, article -> {id, article} end)
  end

  defp board_articles_query(%Board{id: board_id} = board, viewer) do
    from(a in Article,
      join: ba in BoardArticle,
      on: ba.article_id == a.id,
      where: ba.board_id == ^board_id and is_nil(a.deleted_at)
    )
    |> Filters.apply_article_hidden_filters(viewer, board)
    |> Filters.exclude_unservable_remote()
  end

  @doc """
  Fetches an article by slug with boards and user preloaded,
  or raises `Ecto.NoResultsError`.
  """
  @spec get_article_by_slug!(String.t()) :: %Article{}
  def get_article_by_slug!(slug) do
    Article
    |> where([a], is_nil(a.deleted_at))
    |> Repo.get_by!(slug: slug)
    |> Repo.preload([:boards, :user, :remote_actor, :link_preview, poll: :options])
  end

  @doc """
  Creates an article and links it to the given board IDs in a transaction.

  ## Parameters

    * `attrs` — article attributes (title, body, slug, user_id, etc.)
    * `board_ids` — list of board IDs to place the article in

  The author must be allowed to act (ADR 0029), a content filter may refuse
  it (ADR 0065) and a new account is held to its limits (ADR 0064); each
  refusal is `{:error, :account, reason, %{}}`. This never holds a post — a
  `hold` filter flags it instead — so a member's composer calls
  `submit_article/3`.

  ## Options

    * `:image_ids`, `:poll` — uploads to attach, and a poll to create.
    * `:trusted` — for bots, which may set `url` and `published_at`.
    * `:forwarded_comment` — the `%Comment{}` forwarded into a board; not new
      writing, so none of the gates above applies. The article records it as
      `forwarded_from_comment_id`, one article per comment.
    * `:held_post` — the held submission a moderator approved
      (`Baudrate.Moderation.HeldPosts.approve/2`). Only the author's standing
      is checked again, and deleting the held row is the transaction's first
      step, so a second approval rolls back.
  """
  @spec create_article(map(), [term()], keyword()) ::
          {:ok, %{article: %Article{}, board_articles: non_neg_integer()}}
          | {:error, Ecto.Multi.name(), any(), map()}
  def create_article(attrs, board_ids, opts \\ []) when is_list(board_ids) do
    author_id = attrs[:user_id] || attrs["user_id"]

    cond do
      # A comment forwarded into a board by someone else keeps its author and
      # is not new writing by that author.
      match?(%Comment{}, Keyword.get(opts, :forwarded_comment)) ->
        do_create_article(attrs, board_ids, opts)

      # A held post a moderator approved (ADR 0065). It passed the filters and
      # the limits on new accounts when it was submitted, and taking another
      # place in the author's hourly bucket for a moderator's click would be
      # wrong; whether the author may act at all can have changed since.
      Keyword.has_key?(opts, :held_post) ->
        case Baudrate.Auth.ensure_can_interact(author_id) do
          :ok -> do_create_article(attrs, board_ids, opts)
          {:error, reason} -> {:error, :account, reason, %{}}
        end

      true ->
        gate_and_create_article(author_id, attrs, board_ids, opts)
    end
  end

  @doc """
  Creates an article from a composer, or holds it for a moderator
  (ADR 0065).

  The same as `create_article/3`, except that a post that is one of a new
  account's first (`hold_first_posts`), or that a `hold` filter matched, is
  not published but held, and `{:held, %HeldPost{}}` is returned. Every
  LiveView that lets a member write an article calls this, never
  `create_article/3` — `test/baudrate/content/submit_path_test.exs` fails the
  build otherwise, because a composer that forgot would publish what should
  have waited.
  """
  @spec submit_article(map(), [term()], keyword()) ::
          {:ok, %{article: %Article{}}}
          | {:held, Baudrate.Moderation.HeldPost.t()}
          | {:error, Ecto.Multi.name(), any(), map()}
  def submit_article(attrs, board_ids, opts \\ []) when is_list(board_ids) do
    author_id = attrs[:user_id] || attrs["user_id"]

    opts =
      opts
      |> Keyword.drop([:forwarded_comment, :held_post, :trusted])
      |> Keyword.put(:holdable, true)

    gate_and_create_article(author_id, attrs, board_ids, opts)
  end

  # A moved, silenced or suspended account cannot write (ADR 0029); a filter
  # may refuse, hold or flag what it wrote (ADR 0065); and a new account is
  # held to the limits on new accounts (ADR 0064) — in that order, so a post a
  # filter refuses spends no place in the hourly bucket. The error uses the
  # Multi shape every caller already handles.
  defp gate_and_create_article(author_id, attrs, board_ids, opts) do
    holdable = Keyword.get(opts, :holdable, false)

    with :ok <- Baudrate.Auth.ensure_can_interact(author_id),
         verdict =
           screen_article(author_id, attrs, opts, if(holdable, do: :post, else: :publish)),
         :ok <- ContentFilters.refuse_blocked(verdict),
         :ok <- check_new_account_limits(author_id, attrs, opts) do
      ContentFilters.record(verdict)

      case hold_reason(holdable, author_id, verdict) do
        nil ->
          attrs
          |> do_create_article(board_ids, Keyword.delete(opts, :holdable))
          |> tap(fn
            {:ok, %{article: article}} ->
              ContentFilters.flag(verdict, %{article_id: article.id})

            _ ->
              :ok
          end)

        {reason, filter} ->
          case HeldPosts.hold_article(attrs, board_ids, opts, reason, filter) do
            {:ok, held} -> {:held, held}
            {:error, changeset} -> {:error, :held_post, changeset, %{}}
          end
      end
    else
      {:error, reason} -> {:error, :account, reason, %{}}
    end
  end

  # The poll's options and the uploads' descriptions are published with the
  # article, so they are screened with it — left out, they carried text past
  # every filter.
  defp screen_article(author_id, attrs, opts, mode) do
    ContentFilters.screen(
      %{
        title: attrs[:title] || attrs["title"],
        summary: attrs[:summary] || attrs["summary"],
        body: attrs[:body] || attrs["body"],
        extra: fn ->
          poll_texts(Keyword.get(opts, :poll)) ++
            Images.article_image_alts(Keyword.get(opts, :image_ids, []), author_id)
        end
      },
      mode: mode,
      target_type: "article",
      user_id: author_id
    )
  end

  defp poll_texts(%{} = poll) do
    (poll[:options] || poll["options"] || [])
    |> Enum.map(&(&1[:text] || &1["text"]))
    |> Enum.filter(&is_binary/1)
  end

  defp poll_texts(_), do: []

  # Only a composer's submission can be held. A filter's hold comes first, so
  # the queue says which filter it was.
  defp hold_reason(false, _author_id, _verdict), do: nil
  defp hold_reason(true, _author_id, %{outcome: :hold, filter: filter}), do: {"filter", filter}

  # A flag filter that matched a post held for being one of the first is
  # named on the held row, so the moderator reviewing it knows.
  defp hold_reason(true, author_id, verdict) do
    if HeldPosts.first_post?(author_id),
      do: {"first_posts", if(verdict.outcome == :flag, do: verdict.filter)}
  end

  # One link and one image for an account that has not earned trust yet. Bots
  # are exempt inside the check itself, which is why they are not skipped here.
  # The attached count is the ids asked for, deduplicated: association only
  # ever takes the caller's own orphan uploads, so this is an upper bound.
  defp check_new_account_limits(author_id, attrs, opts) do
    image_count = opts |> Keyword.get(:image_ids, []) |> Enum.uniq() |> length()
    Baudrate.Auth.check_post(author_id, attrs[:body] || attrs["body"], image_count)
  end

  defp do_create_article(attrs, board_ids, opts) do
    image_ids = Keyword.get(opts, :image_ids, [])
    poll_attrs = Keyword.get(opts, :poll)

    # Learn any remote actor the body mentions *before* the transaction: the
    # lookup is an HTTP request, and one inside a transaction holds a database
    # connection open for the length of somebody else's timeout (ADR 0034).
    # Best-effort and bounded — see `Federation.Mentions` (ADR 0051).
    maybe_warm_mentions(attrs, board_ids, opts)

    # `trusted: true` is for system callers (bots) that legitimately set
    # `url`/`published_at`; user-facing callers must never pass it.
    changeset =
      if Keyword.get(opts, :trusted, false),
        do: Article.trusted_changeset(%Article{}, attrs),
        else: Article.changeset(%Article{}, attrs)

    changeset =
      case Keyword.get(opts, :forwarded_comment) do
        %Comment{id: comment_id} ->
          Ecto.Changeset.put_change(changeset, :forwarded_from_comment_id, comment_id)

        nil ->
          changeset
      end

    result =
      Ecto.Multi.new()
      |> claim_held_post(Keyword.get(opts, :held_post))
      |> Ecto.Multi.insert(:article, changeset)
      |> Ecto.Multi.update(:article_with_ap_id, &article_ap_id_changeset(&1.article))
      |> Ecto.Multi.run(:board_articles, fn repo, %{article_with_ap_id: article} ->
        now = DateTime.utc_now() |> DateTime.truncate(:second)

        entries =
          Enum.map(board_ids, fn board_id ->
            %{board_id: board_id, article_id: article.id, inserted_at: now, updated_at: now}
          end)

        {count, _} = repo.insert_all(BoardArticle, entries)

        if count == length(board_ids) do
          {:ok, count}
        else
          {:error, :board_articles_insert_mismatch}
        end
      end)
      |> Ecto.Multi.run(:article_images, fn _repo, %{article_with_ap_id: article} ->
        if image_ids != [] do
          user_id = attrs["user_id"] || attrs[:user_id]
          Images.associate_article_images(article.id, image_ids, user_id)
        end

        {:ok, :done}
      end)
      |> Polls.maybe_insert_poll(poll_attrs)
      |> stamp_poll_ap_id_step(poll_attrs)
      # The Create/Announce jobs commit with the article (Phase 2C).
      |> Ecto.Multi.run(:federation, fn _repo, %{article_with_ap_id: article} ->
        if article.user_id do
          article
          |> Repo.preload([:boards, :user])
          |> Baudrate.Federation.Publisher.publish_article_created()
        end

        {:ok, :enqueued}
      end)
      |> Repo.transaction()

    with {:ok, multi_result} <- result do
      # `article_with_ap_id` is the durably-stamped row; surface it as `:article`
      # for callers that destructure on that key.
      article = multi_result.article_with_ap_id
      multi_result = Map.put(multi_result, :article, article)
      multi_result = maybe_promote_stamped_poll(multi_result)

      Tags.sync_article_tags(article)

      announce_arrival(article, board_ids)

      if article.user_id do
        Baudrate.Notification.Hooks.notify_article_created(article)
      end

      body_html = Baudrate.Content.Markdown.to_html(article.body || "")
      PreviewWorker.schedule_preview_fetch(:article, article.id, body_html, article.user_id)

      {:ok, %{multi_result | article: article}}
    end
  end

  # Approving a held post deletes its row in the transaction that publishes
  # it, so a second approval rolls back instead of publishing twice.
  defp claim_held_post(multi, nil), do: multi

  defp claim_held_post(multi, held),
    do: Ecto.Multi.run(multi, :claim_held_post, fn repo, _ -> HeldPosts.claim(repo, held) end)

  @doc """
  Returns an article changeset for form tracking.
  """
  def change_article(article \\ %Article{}, attrs \\ %{}) do
    Article.changeset(article, attrs)
  end

  @doc """
  Returns an article changeset for edit form tracking.
  """
  def change_article_for_edit(%Article{} = article, attrs \\ %{}) do
    Article.update_changeset(article, attrs)
  end

  @doc """
  Updates a local article's title and body.

  Creates a revision snapshot of the pre-edit state when an `editor` is
  provided (3-arity form). The 2-arity form is kept for backward
  compatibility (federation updates with no local editor).

  Publishes an `Update(Article)` activity to federation after success.
  """
  @spec update_article(%Article{}, map(), map() | nil) ::
          {:ok, %Article{}} | {:error, Ecto.Changeset.t() | :account_moved | :not_found}
  def update_article(%Article{} = article, attrs) do
    update_article(article, attrs, nil)
  end

  def update_article(%Article{} = article, attrs, editor) do
    # A restricted account cannot edit (ADR 0029); staff editing its articles
    # are not restricted by it. Nor can a new account edit a link or an image
    # into a post that creation would have refused (ADR 0064) — posting clean
    # and editing dirty is the second way in.
    with :ok <- Baudrate.Auth.ensure_can_interact(editor),
         verdict = screen_edit(article, attrs, editor),
         :ok <- ContentFilters.refuse_blocked(verdict),
         :ok <- check_edit_limits(article, attrs, editor) do
      ContentFilters.record(verdict)

      article
      |> do_update_article(attrs, editor)
      |> tap(fn
        {:ok, updated} -> ContentFilters.flag(verdict, %{article_id: updated.id})
        _ -> :ok
      end)
    end
  end

  # An edit is judged by what it adds (ADR 0065): a filter the stored article
  # already matched does not stop its author fixing a typo. An update from
  # federation has no local editor and is screened in the inbox instead.
  defp screen_edit(_article, _attrs, nil), do: %{outcome: :pass}

  defp screen_edit(article, attrs, editor) do
    ContentFilters.screen(
      %{
        title: attrs[:title] || attrs["title"] || article.title,
        summary: Map.get(attrs, :summary, Map.get(attrs, "summary", article.summary)),
        body: attrs[:body] || attrs["body"] || article.body
      },
      mode: :edit,
      previous: %{title: article.title, summary: article.summary, body: article.body},
      target_type: "article",
      user_id: editor.id
    )
  end

  # An update from federation has no local editor and no limits to apply.
  defp check_edit_limits(_article, _attrs, nil), do: :ok

  defp check_edit_limits(article, attrs, editor) do
    images = Images.count_article_images(article.id)
    body = attrs[:body] || attrs["body"] || article.body

    Baudrate.Auth.check_post(editor, body, images, previous: {article.body, images})
  end

  defp do_update_article(article, attrs, editor) do
    # An edit can add a mention nobody here has seen, so the same
    # before-the-transaction lookup applies (ADR 0051).
    article = Repo.preload(article, :boards)

    if Baudrate.Federation.Delivery.article_boards_federated?(article) do
      Baudrate.Federation.Mentions.warm(attrs[:body] || attrs["body"], article.user_id)
    end

    result =
      Ecto.Multi.new()
      |> Ecto.Multi.run(:live, fn _repo, _changes -> lock_live_article(article) end)
      |> maybe_snapshot_revision(editor)
      |> Ecto.Multi.update(:article, &Article.update_changeset(&1.live, attrs))
      |> Ecto.Multi.run(:federation, fn _repo, %{article: updated} ->
        if updated.user_id do
          Baudrate.Federation.Publisher.publish_article_updated(updated)
        end

        {:ok, :enqueued}
      end)
      |> Repo.transaction()

    with {:ok, %{live: previous, article: updated_article}} <- result do
      Tags.sync_article_tags(updated_article)
      updated_article = Repo.preload(updated_article, :boards)

      for board <- updated_article.boards do
        ContentPubSub.broadcast_to_board(board.id, :article_updated, %{
          article_id: updated_article.id
        })
      end

      ContentPubSub.broadcast_to_article(updated_article.id, :article_updated, %{
        article_id: updated_article.id
      })

      maybe_update_article_preview(previous, updated_article)

      {:ok, updated_article}
    else
      {:error, :live, reason, _} -> {:error, reason}
      {:error, :article, changeset, _} -> {:error, changeset}
      other -> other
    end
  end

  # The caller's struct may be as old as the page it was loaded for. Editing an
  # article deleted since would send an `Update` after its `Delete` and give
  # the withdrawn text back to every peer that honoured it. The row is locked
  # so a deletion cannot land in between, and it is the row that is edited:
  # building the revision and the change from the old struct lost a version
  # saved from another tab, and published its title and body as current.
  defp lock_live_article(%Article{id: id} = article) do
    from(a in Article, where: a.id == ^id and is_nil(a.deleted_at), lock: "FOR UPDATE")
    |> Repo.one()
    |> case do
      nil ->
        {:error, :not_found}

      row ->
        # The caller's preloads stay, except the boards, which are re-read.
        fields = Map.take(row, Article.__schema__(:fields))
        {:ok, article |> Map.merge(fields) |> Repo.preload(:boards, force: true)}
    end
  end

  defp maybe_snapshot_revision(multi, nil), do: multi

  defp maybe_snapshot_revision(multi, editor) do
    Ecto.Multi.insert(multi, :revision, &revision_changeset(&1.live, editor))
  end

  defp revision_changeset(article, editor) do
    ArticleRevision.changeset(%ArticleRevision{}, %{
      title: article.title,
      body: article.body,
      summary: article.summary,
      sensitive: article.sensitive,
      article_id: article.id,
      editor_id: if(editor, do: editor.id)
    })
  end

  # --- Cross-post ---

  @doc """
  Links an existing article to an additional board.
  Used for cross-post deduplication when the same remote article
  arrives via multiple board inboxes.
  """
  def add_article_to_board(%Article{id: article_id}, board_id) do
    %BoardArticle{}
    |> BoardArticle.changeset(%{board_id: board_id, article_id: article_id})
    |> Repo.insert(on_conflict: :nothing)
  end

  # Links an article a member forwarded to `board` and publishes it there, in
  # one transaction (ADR 0034). The row is locked first: an article deleted
  # while the page was open must not be announced after its `Delete`.
  defp link_and_publish(article, board) do
    Baudrate.Federation.federate(
      fn ->
        with {:ok, live} <- lock_live_article(article),
             {:ok, _} <- add_article_to_board(live, board.id) do
          {:ok, Repo.preload(live, :boards, force: true)}
        end
      end,
      &Baudrate.Federation.Publisher.publish_article_forwarded(&1, board)
    )
  end

  @doc """
  Links an existing article into `board_ids` and announces it in each board
  it was not already in (`announce_arrival/2`). The inbox's cross-post: the
  same remote article reaching another board that follows its author.

  An article that is only in boards guests cannot read is left there: staff
  took it to a private board to discuss, and linking it into a public one
  would publish their whole thread. A deleted article is not linked either.
  """
  def cross_post_article(%Article{} = article, board_ids) when is_list(board_ids) do
    boards = Permissions.ensure_boards_loaded(article).boards

    if is_nil(article.deleted_at) and (boards == [] or Enum.any?(boards, &Board.public?/1)),
      do: link_and_announce(article, board_ids),
      else: :ok
  end

  defp link_and_announce(article, board_ids) do
    added =
      for board_id <- board_ids,
          {:ok, %BoardArticle{id: id}} <- [add_article_to_board(article, board_id)],
          not is_nil(id),
          do: board_id

    if added != [], do: announce_arrival(article, added)
    :ok
  end

  @doc """
  Announces that `article` has arrived in `board_ids`: the board pages'
  "N new posts" offer, and the members watching those boards
  (`watched_board_post`, ADR 0070).

  **Every way an article is placed in a board ends here** — written here,
  arriving from another server, forwarded, or cross-posted into a further
  board by the inbox. An arrival that skips it is a post the board page never
  offers and its watchers never hear about. Call it after the commit.
  """
  def announce_arrival(%Article{} = article, board_ids) when is_list(board_ids) do
    for board_id <- board_ids do
      ContentPubSub.broadcast_to_board(board_id, :article_created, %{article_id: article.id})
    end

    Baudrate.Notification.Hooks.notify_board_watchers(article, board_ids)
    :ok
  end

  @doc """
  Forwards an article to a board.

  Admins and authors can forward any article. Other authenticated users can
  forward articles with `forwardable: true` and `public` or `unlisted`
  visibility. **Nobody** can forward one into a board open to more people than
  the article already is (`widens_audience?/2`, ADR 0098): its comments go with
  it. Moving it is how staff do that on purpose.

  Returns `{:ok, article}` (silently) if the article is already in the target board,
  `{:error, :not_found}` if the article is soft-deleted,
  `{:error, :unauthorized}` if the user cannot forward the article,
  and `{:error, :cannot_post}` if the user cannot post in the target board.
  """
  def forward_article_to_board(%Article{} = article, %Board{} = board, user) do
    # The boards it is in now, not when the page was opened.
    article = Repo.preload(article, :boards, force: true)

    cond do
      # A soft-deleted article must not be resurrected into another board.
      not is_nil(article.deleted_at) ->
        {:error, :not_found}

      # Already in target board -> silently succeed
      Enum.any?(article.boards, &(&1.id == board.id)) ->
        {:ok, article}

      # Source-board view gate: the acting user must be able to see the board
      # the article lives in before they can republish it elsewhere. Mirrors
      # `forward_comment_to_board/3` — `article.visibility` alone does not
      # capture board-level restrictions (local articles default to "public"
      # regardless of the board's `min_role_to_view`).
      not Interactions.article_visible_to_user?(article.id, user.id) ->
        {:error, :unauthorized}

      # The thread would be published with it, by its author or anyone else.
      widens_audience?(article, board) ->
        {:error, :unauthorized}

      # Permission check (covers forwardable flag + visibility)
      not Permissions.can_forward_article?(user, article) ->
        {:error, :unauthorized}

      # Forwarding is an interaction: refused across a block.
      Baudrate.Auth.blocked_with_author?(user.id, article) ->
        {:error, :unauthorized}

      # Must be able to post in target board
      not Permissions.can_post_in_board?(board, user) ->
        {:error, :cannot_post}

      true ->
        case link_and_publish(article, board) do
          {:ok, article} ->
            announce_arrival(article, [board.id])
            Baudrate.Notification.Hooks.notify_article_forwarded(article, user.id)
            {:ok, article}

          {:error, _} = err ->
            err
        end
    end
  end

  @doc """
  Forwards a timeline item to a board by materializing it as a remote article.

  If an article with the same `ap_id` already exists, links it to the
  target board instead of creating a duplicate. Requires the user to
  have posting permission in the target board and the timeline item to have
  `public` or `unlisted` visibility (or user is admin).

  Returns `{:ok, article}` on success, `{:error, :not_found}` if the timeline
  item is soft-deleted, or `{:error, reason}`.
  """
  def forward_timeline_item_to_board(
        %Baudrate.Federation.TimelineItem{} = timeline_item,
        %Board{} = board,
        user
      ) do
    alias Baudrate.Content.TitleDeriver

    cond do
      # A soft-deleted timeline item (e.g. withdrawn by its remote author via
      # `Delete`) must not be resurrected as a board article.
      not is_nil(timeline_item.deleted_at) ->
        {:error, :not_found}

      not Permissions.can_forward_timeline_item?(user, timeline_item) ->
        {:error, :unauthorized}

      Baudrate.Auth.blocked_with_author?(user.id, timeline_item) ->
        {:error, :unauthorized}

      not Permissions.can_post_in_board?(board, user) ->
        {:error, :cannot_post}

      true ->
        # The post's own id, not the boost's: this row will stand for the post.
        object_uri = Baudrate.Federation.TimelineItem.object_uri(timeline_item)
        existing = Repo.get_by(Article, ap_id: object_uri)

        if existing do
          link_existing(existing, board, user)
        else
          title = TitleDeriver.derive_title_from_body(timeline_item.body)
          slug = Baudrate.Content.generate_slug(title)

          attrs = %{
            title: title,
            body: timeline_item.body || "",
            slug: slug,
            ap_id: object_uri,
            url: timeline_item.source_url,
            remote_actor_id: timeline_item.remote_actor_id,
            visibility: timeline_item.visibility || "public"
          }

          case create_remote_article(attrs, [board.id],
                 image_attachments: timeline_item.attachments,
                 publish: &Baudrate.Federation.Publisher.publish_article_forwarded(&1, board)
               ) do
            {:ok, %{article: article}} ->
              {:ok, article}

            {:error, :article, %Ecto.Changeset{} = changeset, _} ->
              {:error, changeset}

            {:error, _, reason, _} ->
              {:error, reason}
          end
        end
    end
  end

  @doc """
  Forwards a comment to a board by materializing it as an article.

  For remote comments, creates a remote article. For local comments,
  creates a regular article attributed to the comment author. The
  comment body becomes the article body and the title is derived from
  the first line.

  Returns `{:ok, article}` on success, `{:error, :not_found}` if the comment
  is soft-deleted, or `{:error, reason}`.
  """
  def forward_comment_to_board(%Comment{} = comment, %Board{} = board, user) do
    alias Baudrate.Content.TitleDeriver

    comment = Repo.preload(comment, [:user, :remote_actor])

    cond do
      # A soft-deleted comment must not be resurrected as a board article.
      # Callers fetch the comment by a client-supplied ID, so the moderation
      # decision has to be enforced here at the context boundary.
      not is_nil(comment.deleted_at) ->
        {:error, :not_found}

      # Source-board view gate: the acting user must be able to see the board the
      # comment lives in before they can materialize it elsewhere. Without this, a
      # user could guess a comment ID in a private board they cannot view and
      # forward its body into a public board — exfiltrating restricted content.
      # `comment.visibility` alone does not capture board-level restrictions
      # (local comments default to "public" regardless of the board's min role).
      not Interactions.comment_visible_to_user?(comment, user.id) ->
        {:error, :unauthorized}

      not Permissions.can_forward_comment?(user, comment) ->
        {:error, :unauthorized}

      not local_comment_forwardable_by?(comment, user) ->
        {:error, :unauthorized}

      Baudrate.Auth.blocked_with_author?(user.id, comment) ->
        {:error, :unauthorized}

      not Permissions.can_post_in_board?(board, user) ->
        {:error, :cannot_post}

      true ->
        case materialized_article(comment) do
          nil ->
            do_materialize_comment(comment, board)

          existing ->
            link_existing(existing, board, user)
        end
    end
  end

  # Links the article a timeline item or a comment already became into another
  # board. The caller has checked the item, not this article, which carries its
  # own thread and may live somewhere narrower: a post staff took to a private
  # board to discuss would otherwise be published, comments and all, by the
  # next member to forward the same post. So the member must be able to see the
  # article, and `board` may not be open to more people than it already is.
  # A deleted one stays deleted: forwarding again must not resurrect it.
  defp link_existing(%Article{deleted_at: %DateTime{}}, _board, _user), do: {:error, :not_found}

  defp link_existing(%Article{} = existing, %Board{} = board, user) do
    existing = Permissions.ensure_boards_loaded(existing)

    cond do
      Enum.any?(existing.boards, &(&1.id == board.id)) ->
        {:ok, existing}

      # Its own `forwardable` flag counts too: the author of a forwarded post
      # may have closed the article to it since.
      not Permissions.can_forward_article?(user, existing) or
        widens_audience?(existing, board) or
          not Interactions.article_visible_to_user?(existing.id, user.id) ->
        {:error, :unauthorized}

      true ->
        with {:ok, existing} <- link_and_publish(existing, board) do
          announce_arrival(existing, [board.id])

          {:ok, existing}
        end
    end
  end

  @doc """
  Whether `board` admits a lower role than the widest board `article` is in, so
  that linking the article there would show it to more people (ADR 0095, 0098).
  An article in no board is public already.
  """
  @spec widens_audience?(%Article{}, %Board{}) :: boolean()
  def widens_audience?(%Article{boards: []}, _board), do: false

  def widens_audience?(%Article{boards: boards}, board) do
    level = &Setup.role_level(&1.min_role_to_view)
    level.(board) < boards |> Enum.map(level) |> Enum.min()
  end

  # The article a comment was already materialized as, if any. A remote
  # comment's article keeps the comment's ap_id; a local comment's gets its
  # own, so it is found by `forwarded_from_comment_id` — without that, every
  # repeat of a forward minted and federated another article in the author's
  # name.
  defp materialized_article(%Comment{remote_actor_id: rid, ap_id: ap_id})
       when not is_nil(rid) and is_binary(ap_id),
       do: Repo.get_by(Article, ap_id: ap_id)

  defp materialized_article(%Comment{remote_actor_id: nil, id: id}),
    do: Repo.get_by(Article, forwarded_from_comment_id: id)

  defp materialized_article(_comment), do: nil

  # A local comment forwarded by someone else becomes an article in its
  # author's name, published to the target board's followers (ADR 0085). That
  # is the author's words reaching an audience they did not choose, so it is
  # allowed only when the thread already federates — the words are already
  # public under their name, and forwarding exposes nothing new — and only
  # while the author may still act (ADR 0029): a silenced, suspended, moved or
  # deleted member is not made to publish. Admins are held to it too. The
  # author forwarding their own comment chooses for themselves.
  defp local_comment_forwardable_by?(%Comment{remote_actor_id: rid}, _user)
       when not is_nil(rid),
       do: true

  defp local_comment_forwardable_by?(%Comment{user_id: author_id}, %{id: author_id}),
    do: true

  defp local_comment_forwardable_by?(%Comment{} = comment, _user) do
    case Repo.get(Article, comment.article_id) do
      nil ->
        false

      article ->
        article
        |> Repo.preload(:boards)
        |> Baudrate.Federation.Delivery.article_boards_federated?() and
          Baudrate.Auth.ensure_can_interact(comment.user_id) == :ok
    end
  end

  defp do_materialize_comment(comment, board) do
    alias Baudrate.Content.TitleDeriver

    title = TitleDeriver.derive_title_from_body(comment.body)
    slug = Baudrate.Content.generate_slug(title)

    if comment.remote_actor_id do
      # Remote comment → remote article
      attrs = %{
        title: title,
        body: comment.body || "",
        slug: slug,
        ap_id: comment.ap_id,
        url: comment.url,
        remote_actor_id: comment.remote_actor_id,
        visibility: comment.visibility || "public"
      }

      case create_remote_article(attrs, [board.id],
             publish: &Baudrate.Federation.Publisher.publish_article_forwarded(&1, board)
           ) do
        {:ok, %{article: article}} ->
          {:ok, article}

        {:error, :article, %Ecto.Changeset{} = changeset, _} ->
          {:error, changeset}

        {:error, _, reason, _} ->
          {:error, reason}
      end
    else
      # Local comment → local article
      attrs = %{
        title: title,
        body: comment.body || "",
        slug: slug,
        user_id: comment.user_id,
        # Local articles accept only public/unlisted (D1). A legacy local
        # comment with narrower addressing, which only an admin may forward,
        # becomes unlisted rather than failing.
        visibility: if(comment.visibility == "public", do: "public", else: "unlisted")
      }

      # `create_article/3` publishes the article's Create and the board's
      # Announce itself. This used to publish them a second time as well,
      # under new activity ids, so the board's followers received both twice.
      case Baudrate.Content.create_article(attrs, [board.id], forwarded_comment: comment) do
        {:ok, %{article: article}} ->
          {:ok, article}

        {:error, :article, %Ecto.Changeset{} = changeset, _} ->
          {:error, changeset}

        {:error, _, reason, _} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Removes an article from a specific board.

  The author, staff, or a moderator of that board may remove it (P1-D5).
  Deletes the `BoardArticle` join record linking the article to the board
  and broadcasts the removal.

  **Leaving no board must not widen the audience.** A board-less article is
  public to everyone (`ArticleHelpers.user_can_view_article?/2`,
  `ActivityPubController.publicly_servable?/1`) and federates to its
  author's followers (ADR 0043), so taking an article out of the only board
  it was in publishes it — unless that board already did both, which is
  `Board.federated?/1`. So the last board may go only when it is federated
  (a personal post forwarded to a public board and taken back out); any
  other is refused with `{:error, :last_board}`, and deleting the article is
  the way to take it down. The check runs with the article row locked, so
  two removals racing each other cannot both see a second board, and it
  reads the board's current row rather than the struct handed in.

  A local article left in no federated board, though still in another, is
  withdrawn from other servers with `Delete`, as a move withdraws it (ADR
  0075), in the same transaction.

  Returns `{:ok, updated_article}` with refreshed boards on success,
  `{:error, :unauthorized}` if the user cannot remove,
  `{:error, :not_in_board}` if the article is not in the target board, and
  `{:error, :last_board}` if it is the article's only board and does not
  federate.
  """
  def remove_article_from_board(%Article{} = article, %Board{} = board, user) do
    article = Permissions.ensure_boards_loaded(article)

    cond do
      # The author, staff, or a moderator of this board (P1-D5): taking the
      # article out of one board is that board's business.
      not Permissions.can_remove_from_board?(user, article, board) ->
        {:error, :unauthorized}

      not Enum.any?(article.boards, &(&1.id == board.id)) ->
        {:error, :not_in_board}

      true ->
        with {:ok, {_before, article}} <-
               Baudrate.Federation.federate(
                 fn -> delete_board_link(article, board) end,
                 &withdraw_if_unfederated/1
               ) do
          ContentPubSub.broadcast_to_board(board.id, :article_deleted, %{
            article_id: article.id
          })

          {:ok, article}
        end
    end
  end

  # Returns `{:ok, {article as it was, article as it is}}`, inside the caller's
  # transaction.
  defp delete_board_link(article, board) do
    Repo.one!(from(a in Article, where: a.id == ^article.id, select: a.id, lock: "FOR UPDATE"))

    before = Repo.preload(article, [:boards, :user], force: true)

    cond do
      not Enum.any?(before.boards, &(&1.id == board.id)) ->
        {:error, :not_in_board}

      not Permissions.may_leave_board?(before, Enum.find(before.boards, &(&1.id == board.id))) ->
        {:error, :last_board}

      true ->
        {:ok, {before, unlink(before, board)}}
    end
  end

  defp unlink(article, board) do
    Repo.delete_all(
      from(ba in BoardArticle, where: ba.article_id == ^article.id and ba.board_id == ^board.id)
    )

    Repo.preload(article, [:boards, :user], force: true)
  end

  # A local article that has left the last federated board it was in is taken
  # back from the servers it was sent to (ADR 0075); staying in a board that
  # does not federate is not a reason for them to keep it.
  defp withdraw_if_unfederated({before, now}) do
    if stops_federating?(before, now),
      do: Baudrate.Federation.Publisher.publish_article_deleted(before),
      else: :ok
  end

  defp stops_federating?(before, now) do
    alias Baudrate.Federation.Delivery

    not is_nil(before.user_id) and is_nil(before.deleted_at) and
      Delivery.article_boards_federated?(before) and
      not Delivery.article_boards_federated?(now)
  end

  @doc """
  Moves `article` from board `from` to board `to` (Phase 7C, ADR 0075).

  Needs `Permissions.can_move_article?/3`. The two board links change in one
  transaction with the article row locked, and the activities commit with
  them (ADR 0034):

    * **Into a federated board**, the article arrives the way a forward
      delivers it there — `Create` to the board's followers for a local
      article, and the board's `Announce` — through
      `Publisher.publish_article_forwarded/2`.
    * **A local article that stops federating** — it passed the outbound gate
      before the move and does not after, because it left the only federated
      board it was in for one that is private or does not federate — is
      withdrawn with `Delete`, addressed to the audience it had before
      (`intent: :withdraw`, never gated; ADR 0043).
    * Otherwise nothing is sent to the old board's followers: the article is
      still public where it now lives, and no peer re-homes a post it already
      holds.
    * **A remote article** is relinked here only; we never `Update` or
      `Delete` an object another server owns. The board's `Announce` still
      goes out.

  Refused with `:unauthorized`, `:not_found` (soft-deleted),
  `:same_board`, `:not_in_board` (not in `from`) or `:already_in_board`
  (already in `to`). Returns `{:ok, article}` with its boards reloaded.
  """
  def move_article_to_board(%Article{} = article, %Board{} = from, %Board{} = to, user) do
    cond do
      not Permissions.can_move_article?(user, from, to) -> {:error, :unauthorized}
      from.id == to.id -> {:error, :same_board}
      not is_nil(article.deleted_at) -> {:error, :not_found}
      true -> do_move(article, from, to)
    end
  end

  defp do_move(article, from, to) do
    Baudrate.Federation.federate(
      fn -> swap_board_link(article, from, to) end,
      fn {before, moved} -> publish_move(before, moved, to) end
    )
    |> case do
      {:ok, {_before, moved}} ->
        ContentPubSub.broadcast_to_board(from.id, :article_deleted, %{article_id: moved.id})
        # Pages open on the article re-check whether their reader may stay.
        ContentPubSub.broadcast_to_article(moved.id, :article_updated, %{article_id: moved.id})
        announce_arrival(moved, [to.id])
        {:ok, moved}

      {:error, _} = error ->
        error
    end
  end

  # Returns {:ok, {article as it was, article as it is}} so the publisher can
  # address a withdrawal to the audience the article had.
  defp swap_board_link(article, from, to) do
    with {:ok, live} <- lock_live_article(article) do
      before = Repo.preload(live, :user, force: true)
      in_board? = fn board -> Enum.any?(before.boards, &(&1.id == board.id)) end

      cond do
        not in_board?.(from) ->
          {:error, :not_in_board}

        in_board?.(to) ->
          {:error, :already_in_board}

        true ->
          unlink(before, from)

          with {:ok, _} <- add_article_to_board(before, to.id) do
            {:ok, {before, Repo.preload(before, [:boards, :user], force: true)}}
          end
      end
    end
  end

  defp publish_move(before, moved, to) do
    alias Baudrate.Federation.Publisher

    if stops_federating?(before, moved) do
      Publisher.publish_article_deleted(before)
    else
      Publisher.publish_article_forwarded(moved, to)
    end
  end

  @doc """
  Moves every article in board `from` to board `to`, so `from` can be
  deleted (Phase 7C). Each article goes through `move_article_to_board/4`,
  with its checks and its activities; an article already in `to` just leaves
  `from` (it is still in a board). Soft-deleted articles are moved too —
  their link is what keeps the board from being deleted, and moving one
  publishes nothing because a withdrawn article no longer federates.

  Returns `{:ok, moved_count}` or `{:error, :unauthorized | :same_board}`.
  """
  def move_board_articles(%Board{} = from, %Board{} = to, user) do
    cond do
      not Permissions.can_move_article?(user, from, to) ->
        {:error, :unauthorized}

      from.id == to.id ->
        {:error, :same_board}

      true ->
        article_ids =
          Repo.all(
            from(ba in BoardArticle,
              where: ba.board_id == ^from.id,
              order_by: [asc: ba.article_id],
              select: ba.article_id
            )
          )

        moved =
          Enum.count(article_ids, fn id ->
            article = Repo.get!(Article, id) |> Repo.preload(:boards)
            move_one(article, from, to) == :ok
          end)

        {:ok, moved}
    end
  end

  defp move_one(%Article{deleted_at: nil} = article, from, to) do
    case do_move(article, from, to) do
      {:ok, _} -> :ok
      {:error, :already_in_board} -> leave_board(article, from)
      {:error, _} -> :error
    end
  end

  # A withdrawn article is not published anywhere, so relinking it needs no
  # activity; it only has to stop holding the board.
  defp move_one(article, from, to) do
    Repo.transaction(fn ->
      Repo.delete_all(
        from(ba in BoardArticle, where: ba.article_id == ^article.id and ba.board_id == ^from.id)
      )

      unless Enum.any?(article.boards, &(&1.id == to.id)),
        do: add_article_to_board(article, to.id)
    end)

    :ok
  end

  defp leave_board(article, from) do
    with {:ok, _} <-
           Baudrate.Federation.federate(
             fn -> delete_board_link(article, from) end,
             &withdraw_if_unfederated/1
           ) do
      ContentPubSub.broadcast_to_board(from.id, :article_deleted, %{article_id: article.id})
      :ok
    else
      {:error, _} -> :error
    end
  end

  # --- Remote Articles ---

  @doc """
  Creates a remote article and links it to the given board IDs in a transaction.

  ## Options

    * `:poll` — attributes of an attached poll
    * `:image_attachments` — remote images to fetch after the insert
    * `:publish` — a function called with the article inside the transaction,
      for a local action that federates it (a member forwarding the item into
      a board). Its delivery jobs commit with the article. Inbound activities
      never pass one, which is what keeps boosts loop-safe.
  """
  def create_remote_article(attrs, board_ids, opts \\ []) when is_list(board_ids) do
    poll_attrs = Keyword.get(opts, :poll)
    image_attachments = Keyword.get(opts, :image_attachments, [])
    publish = Keyword.get(opts, :publish)

    result =
      Ecto.Multi.new()
      |> Ecto.Multi.insert(:article, Article.remote_changeset(%Article{}, attrs))
      |> Ecto.Multi.run(:board_articles, fn repo, %{article: article} ->
        now = DateTime.utc_now() |> DateTime.truncate(:second)

        entries =
          Enum.map(board_ids, fn board_id ->
            %{board_id: board_id, article_id: article.id, inserted_at: now, updated_at: now}
          end)

        {count, _} = repo.insert_all(BoardArticle, entries)

        if count == length(board_ids) do
          {:ok, count}
        else
          {:error, :board_articles_insert_mismatch}
        end
      end)
      |> Polls.maybe_insert_poll(poll_attrs)
      |> maybe_publish_step(publish)
      |> Repo.transaction()

    with {:ok, %{article: article}} <- result do
      announce_arrival(article, board_ids)

      # Fetch remote image attachments asynchronously (best-effort)
      if image_attachments != [] do
        Baudrate.Federation.schedule_federation_task(fn ->
          Images.fetch_and_store_remote_images(article.id, image_attachments)
        end)
      end

      body_html = Baudrate.Content.Markdown.to_html(article.body || "")
      PreviewWorker.schedule_preview_fetch(:article, article.id, body_html)

      result
    end
  end

  @doc """
  Returns an article by ID, or nil if not found.
  """
  @spec get_article(term()) :: %Article{} | nil
  def get_article(id) do
    Repo.get(Article, id)
  end

  @doc """
  Fetches an article by its ActivityPub ID.
  """
  def get_article_by_ap_id(ap_id) when is_binary(ap_id) do
    Repo.get_by(Article, ap_id: ap_id)
  end

  @doc """
  Soft-deletes an article by setting `deleted_at`.

  The row is removed for good 90 days later, with its revisions, images and
  the image files on disk (`Baudrate.Retention`, ADR 0040) — unless a report
  points at it.

  ## Options

    * `:deleted_by` — id of the local user performing the deletion (the author
      or a moderator). Stored as `deleted_by_id`. Omit for remote deletions.
  """
  @spec soft_delete_article(%Article{}, keyword()) ::
          {:ok, %Article{}} | {:error, Ecto.Changeset.t()}
  def soft_delete_article(%Article{} = article, opts \\ []) do
    with :ok <- authorize_delete(article, opts) do
      do_soft_delete_article(article, opts)
    end
  end

  # A local deletion names its actor and is re-checked here; a remote one is
  # authorized by the inbox (the signer owns the object) and says so with
  # `remote: true`, so neither path can reach the delete without having been
  # authorized somewhere explicit (ADR 0016).
  defp authorize_delete(article, opts) do
    if Keyword.get(opts, :remote, false) do
      :ok
    else
      Permissions.authorize_delete_article(Keyword.get(opts, :deleted_by), article)
    end
  end

  defp do_soft_delete_article(%Article{} = article, opts) do
    result =
      Baudrate.Federation.federate(
        fn ->
          # Deleting twice would replace who deleted it, restart the 90 days
          # of retention and publish a second `Delete`.
          with {:ok, live} <- lock_live_article(article) do
            live
            |> Article.soft_delete_changeset(Keyword.get(opts, :deleted_by))
            |> Repo.update()
          end
        end,
        fn deleted ->
          # Only local articles (those with a user_id) publish their deletion.
          if deleted.user_id do
            Baudrate.Federation.Publisher.publish_article_deleted(deleted)
          end
        end
      )

    with {:ok, deleted_article} <- result do
      deleted_article = Repo.preload(deleted_article, :boards)

      for board <- deleted_article.boards do
        ContentPubSub.broadcast_to_board(board.id, :article_deleted, %{
          article_id: deleted_article.id
        })
      end

      ContentPubSub.broadcast_to_article(deleted_article.id, :article_deleted, %{
        article_id: deleted_article.id
      })

      result
    end
  end

  @doc """
  Updates a remote article's content.
  """
  def update_remote_article(%Article{} = article, attrs) do
    with {:ok, updated} <- article |> Article.update_remote_changeset(attrs) |> Repo.update() do
      updated = Repo.preload(updated, :boards)

      for board <- updated.boards do
        ContentPubSub.broadcast_to_board(board.id, :article_updated, %{article_id: updated.id})
      end

      ContentPubSub.broadcast_to_article(updated.id, :article_updated, %{article_id: updated.id})
      maybe_update_article_preview(article, updated)
      {:ok, updated}
    end
  end

  # --- Article Revisions ---

  @doc """
  Creates a revision snapshot of the article's current title and body.
  """
  def create_article_revision(%Article{} = article, editor),
    do: article |> revision_changeset(editor) |> Repo.insert()

  @doc """
  Whether an article has ever been edited.

  The article-side twin of `Comments.comment_edited?/1`, and it exists for the
  same reason: `updated_at` records when the row last changed, which a
  backfill or any other housekeeping write also moves. A revision is written
  only by an actual edit.
  """
  @spec article_edited?(%Article{} | integer()) :: boolean()
  def article_edited?(%Article{id: id}), do: article_edited?(id)

  def article_edited?(article_id) when is_integer(article_id) do
    Repo.exists?(from(r in ArticleRevision, where: r.article_id == ^article_id))
  end

  def article_edited?(_), do: false

  @doc """
  The ids among `article_ids` that have ever been edited: `article_edited?/1`
  for a page of articles in one query (Phase 8D).
  """
  @spec edited_article_ids([integer()]) :: [integer()]
  def edited_article_ids([]), do: []

  def edited_article_ids(article_ids) when is_list(article_ids) do
    from(r in ArticleRevision,
      where: r.article_id in ^article_ids,
      distinct: true,
      select: r.article_id
    )
    |> Repo.all()
  end

  @doc """
  Lists all revisions for an article, newest first, with editor preloaded.
  """
  def list_article_revisions(article_id) do
    from(r in ArticleRevision,
      where: r.article_id == ^article_id,
      order_by: [desc: r.inserted_at, desc: r.id],
      preload: :editor
    )
    |> Repo.all()
  end

  @doc """
  Fetches a single revision by ID with editor preloaded, or raises.
  """
  def get_article_revision!(id) do
    ArticleRevision
    |> Repo.get!(id)
    |> Repo.preload(:editor)
  end

  @doc """
  Returns the count of revisions for an article.
  """
  def count_article_revisions(article_id) do
    Repo.one(
      from(r in ArticleRevision,
        where: r.article_id == ^article_id,
        select: count(r.id)
      )
    ) || 0
  end

  # --- Pin / Lock ---

  @doc """
  Toggles the pinned status of an article.
  """
  def toggle_pin_article(%Article{} = article, actor) do
    with :ok <- Permissions.authorize_pin(actor, article) do
      do_toggle_pin(article)
    end
  end

  defp do_toggle_pin(%Article{} = article) do
    result =
      article
      |> Ecto.Changeset.change(pinned: !article.pinned)
      |> Repo.update()

    with {:ok, updated} <- result do
      updated = Repo.preload(updated, :boards)
      event = if updated.pinned, do: :article_pinned, else: :article_unpinned

      for board <- updated.boards do
        ContentPubSub.broadcast_to_board(board.id, event, %{article_id: updated.id})
      end

      result
    end
  end

  @doc """
  Toggles the locked status of an article.
  """
  def toggle_lock_article(%Article{} = article, actor) do
    with :ok <- Permissions.authorize_lock(actor, article) do
      do_toggle_lock(article)
    end
  end

  defp do_toggle_lock(%Article{} = article) do
    result =
      article
      |> Ecto.Changeset.change(locked: !article.locked)
      |> Repo.update()

    with {:ok, updated} <- result do
      updated = Repo.preload(updated, :boards)
      event = if updated.locked, do: :article_locked, else: :article_unlocked

      for board <- updated.boards do
        ContentPubSub.broadcast_to_board(board.id, event, %{article_id: updated.id})
      end

      # Open article pages listen here; theirs has a comment form to take away.
      ContentPubSub.broadcast_to_article(updated.id, :article_updated, %{article_id: updated.id})

      result
    end
  end

  defp maybe_update_article_preview(old_article, updated_article) do
    alias Baudrate.Content.LinkPreview.UrlExtractor

    old_html = Baudrate.Content.Markdown.to_html(old_article.body || "")
    new_html = Baudrate.Content.Markdown.to_html(updated_article.body || "")

    old_url =
      case UrlExtractor.extract_first_url(old_html) do
        {:ok, url} -> url
        :none -> nil
      end

    new_url =
      case UrlExtractor.extract_first_url(new_html) do
        {:ok, url} -> url
        :none -> nil
      end

    if old_url != new_url do
      # Clear old preview association
      if old_article.link_preview_id do
        from(a in Article, where: a.id == ^updated_article.id)
        |> Repo.update_all(set: [link_preview_id: nil])
      end

      # Schedule new fetch if there's a new URL
      if new_url do
        PreviewWorker.schedule_preview_fetch(
          :article,
          updated_article.id,
          new_html,
          updated_article.user_id
        )
      end
    end
  end

  # A mention is resolved only for content that can actually leave (ADR 0051,
  # decision 3). Resolving one is itself an outbound request, so doing it for
  # an article in a private board would tell that server a member here typed
  # the handle — a smaller leak than delivering the article, and the same
  # decision governs both.
  #
  # Bots are skipped: a feed body is not the bot's writing, and an RSS item
  # that happens to contain an address would make this instance fetch from
  # whatever domain it named, on a schedule.
  defp maybe_warm_mentions(attrs, board_ids, opts) do
    author_id = attrs[:user_id] || attrs["user_id"]
    body = attrs[:body] || attrs["body"]

    if not Keyword.get(opts, :trusted, false) and boards_federated?(board_ids) do
      Baudrate.Federation.Mentions.warm(body, author_id)
    end

    :ok
  end

  defp boards_federated?([]), do: true

  defp boards_federated?(board_ids) do
    from(b in Board, where: b.id in ^board_ids)
    |> Repo.all()
    |> Enum.any?(&Board.federated?/1)
  end

  # Builds a changeset that stamps the article's canonical AP ID inside the
  # creation transaction. Idempotent: returns an unchanged changeset when the
  # article already has an `ap_id` (e.g. mirrored via `create_remote_article`
  # or backfilled by a prior run), so this step is safe to chain unconditionally.
  defp article_ap_id_changeset(%Article{ap_id: nil, slug: slug} = article)
       when is_binary(slug) do
    Ecto.Changeset.change(article, ap_id: Baudrate.Federation.actor_uri(:article, slug))
  end

  defp article_ap_id_changeset(%Article{} = article), do: Ecto.Changeset.change(article)

  # Adds a Multi step that stamps the just-inserted poll with `/ap/polls/:id`.
  # No-op when no poll was inserted, so callers can chain unconditionally.
  # Not `<article-ap-id>#poll`: a fragment never reaches the server, so the old
  # form dereferenced to the Article and a remote voter had nothing to address
  # (ADR 0050).
  defp stamp_poll_ap_id_step(multi, nil), do: multi

  defp stamp_poll_ap_id_step(multi, _poll_attrs) do
    Ecto.Multi.update(multi, :poll_with_ap_id, fn changes ->
      poll = changes.poll

      cond do
        is_nil(poll) ->
          # `maybe_insert_poll` is unconditional once `poll_attrs` is non-nil,
          # but defensively handle a nil result rather than crashing the tx.
          Ecto.Changeset.change(%Baudrate.Content.Poll{})

        is_binary(poll.ap_id) and poll.ap_id != "" ->
          Ecto.Changeset.change(poll)

        true ->
          Ecto.Changeset.change(poll, ap_id: Baudrate.Federation.actor_uri(:poll, poll.id))
      end
    end)
  end

  # When the poll-stamping step ran, surface the stamped poll under the
  # `:poll` key callers expect.
  defp maybe_promote_stamped_poll(%{poll_with_ap_id: poll} = multi_result)
       when not is_nil(poll) do
    Map.put(multi_result, :poll, poll)
  end

  defp maybe_promote_stamped_poll(multi_result), do: multi_result

  defp maybe_publish_step(multi, nil), do: multi

  defp maybe_publish_step(multi, publish) when is_function(publish, 1) do
    Ecto.Multi.run(multi, :federation, fn _repo, %{article: article} ->
      publish.(article)
      {:ok, :enqueued}
    end)
  end
end
