defmodule Baudrate.Content do
  @moduledoc """
  The Content context manages boards, articles, comments, and likes.

  Boards are organized hierarchically via `parent_id`. Articles can be
  cross-posted to multiple boards through the `board_articles` join table.
  Comments support threading via `parent_id`. Likes track article and comment
  favorites from both local users and remote actors.

  Content mutations that are federation-relevant (`create_article/2`,
  `soft_delete_article/1`, `forward_article_to_board/3`) automatically
  enqueue delivery of the corresponding ActivityPub activities to remote
  followers via `Federation.Publisher` and `Federation.TaskSupervisor`.

  A member's writing arrives through `submit_article/3` and
  `submit_comment/2`, which may hold it for a moderator instead of publishing
  it (ADR 0065); `create_article/3` and `create_comment/2` never hold, and are
  for bots, forwarding and approval itself.

  This module is a facade — all implementations live in focused sub-modules
  under `Baudrate.Content.*`:

    * `Content.Filters` — shared query helpers (block/mute, role visibility)
    * `Content.Boards` — board CRUD, moderators, SysOp board
    * `Content.Permissions` — board access checks, granular permissions, slug generation
    * `Content.Articles` — article CRUD, cross-posting, revisions, pin/lock
    * `Content.Comments` — comment CRUD, threading, activity timestamps
    * `Content.Likes` — article and comment likes
    * `Content.Boosts` — article and comment boosts
    * `Content.Bookmarks` — article and comment bookmarks
    * `Content.Images` — article image management
    * `Content.Tags` — hashtag extraction, syncing, and querying
    * `Content.Search` — full-text search across articles, comments, and boards
    * `Content.Feed` — recent-content listings (home page, profiles) and per-user content statistics; not RSS (that is `SyndicationFeed*`) and not the personal timeline (that is `Federation.Timeline`)
    * `Content.ReadTracking` — per-user read state for articles and boards
    * `Content.Polls` — poll creation, voting, and counter management
    * `Content.ContentWarning` — the `summary`/`sensitive` rules every schema
      that carries a content warning shares (ADR 0052)
  """

  require Logger

  alias Baudrate.Content.{
    Articles,
    Boards,
    Bookmarks,
    Boosts,
    Comments,
    Drafts,
    Feed,
    Images,
    Likes,
    LinkPreview,
    Permissions,
    Polls,
    ReadTracking,
    Search,
    Sitemap,
    Tags
  }

  alias Baudrate.Repo

  # --- Boards ---

  defdelegate list_top_boards(), to: Boards
  defdelegate list_visible_top_boards(user), to: Boards
  defdelegate list_visible_boards(user), to: Boards
  defdelegate list_sub_boards(board), to: Boards
  defdelegate list_visible_sub_boards(board, user), to: Boards
  defdelegate board_ancestors(board), to: Boards
  defdelegate get_board(id), to: Boards
  defdelegate get_board!(id), to: Boards
  defdelegate list_all_boards(), to: Boards
  defdelegate create_board(attrs), to: Boards
  defdelegate update_board(board, attrs), to: Boards
  defdelegate delete_board(board), to: Boards
  defdelegate move_board(board, direction), to: Boards
  defdelegate toggle_board_federation(board), to: Boards
  defdelegate get_board_by_slug(slug), to: Boards
  defdelegate get_board_by_slug!(slug), to: Boards
  defdelegate list_board_moderators(board), to: Boards
  defdelegate moderated_board_ids(user), to: Boards
  defdelegate add_board_moderator(board_id, user_id), to: Boards
  defdelegate remove_board_moderator(board_id, user_id), to: Boards
  defdelegate seed_sysop_board(user), to: Boards

  def change_board(board \\ %Baudrate.Content.Board{}, attrs \\ %{}),
    do: Boards.change_board(board, attrs)

  # --- Permissions ---

  defdelegate can_view_board?(board, user), to: Permissions
  defdelegate visible_boards(article, user), to: Permissions
  defdelegate article_visible_to_user?(article_id, user_id), to: Baudrate.Content.Interactions
  defdelegate can_post_in_board?(board, user), to: Permissions
  defdelegate authorize_post_in_boards(user, board_ids), to: Permissions
  defdelegate board_moderator?(board, user), to: Permissions
  defdelegate can_moderate_article?(user, article), to: Permissions
  defdelegate can_comment_on_article?(user, article), to: Permissions
  defdelegate member_could_comment?(article), to: Permissions
  defdelegate can_edit_article?(user, article), to: Permissions
  defdelegate can_delete_article?(user, article), to: Permissions
  defdelegate can_remove_from_board?(user, article, board), to: Permissions
  defdelegate may_leave_board?(article, board), to: Permissions
  defdelegate can_pin_article?(user, article), to: Permissions
  defdelegate can_lock_article?(user, article), to: Permissions
  defdelegate can_delete_comment?(user, comment, article), to: Permissions
  defdelegate can_edit_comment?(user, comment), to: Permissions
  defdelegate can_forward_article?(user, article), to: Permissions
  defdelegate can_forward_timeline_item?(user, timeline_item), to: Permissions
  defdelegate can_forward_comment?(user, comment), to: Permissions
  defdelegate generate_slug(title), to: Permissions

  # --- Articles ---

  defdelegate list_articles_for_board(board), to: Articles
  defdelegate get_article_by_slug!(slug), to: Articles
  defdelegate create_article(attrs, board_ids, opts), to: Articles
  # The composers' way in: may hold the post for a moderator (ADR 0065).
  defdelegate submit_article(attrs, board_ids, opts \\ []), to: Articles
  defdelegate add_article_to_board(article, board_id), to: Articles
  defdelegate announce_arrival(article, board_ids), to: Articles
  defdelegate cross_post_article(article, board_ids), to: Articles
  defdelegate forward_article_to_board(article, board, user), to: Articles
  defdelegate widens_audience?(article, board), to: Articles
  defdelegate forward_timeline_item_to_board(timeline_item, board, user), to: Articles
  defdelegate forward_comment_to_board(comment, board, user), to: Articles
  defdelegate remove_article_from_board(article, board, user), to: Articles
  defdelegate move_article_to_board(article, from, to, user), to: Articles
  defdelegate move_board_articles(from, to, user), to: Articles
  defdelegate can_move_article?(user, from, to), to: Permissions
  defdelegate create_remote_article(attrs, board_ids, opts), to: Articles
  defdelegate get_article(id), to: Articles
  defdelegate get_article_by_ap_id(ap_id), to: Articles
  defdelegate soft_delete_article(article, opts \\ []), to: Articles
  defdelegate update_remote_article(article, attrs), to: Articles
  defdelegate create_article_revision(article, editor), to: Articles
  defdelegate list_article_revisions(article_id), to: Articles
  defdelegate article_edited?(article), to: Articles
  defdelegate edited_article_ids(article_ids), to: Articles
  defdelegate get_article_revision!(id), to: Articles
  defdelegate count_article_revisions(article_id), to: Articles
  defdelegate toggle_pin_article(article, actor), to: Articles
  defdelegate toggle_lock_article(article, actor), to: Articles

  defdelegate list_board_arrivals(board, opts), to: Articles

  def paginate_articles_for_board(board, opts \\ []),
    do: Articles.paginate_articles_for_board(board, opts)

  defdelegate board_arrival_cursor(board), to: Articles
  defdelegate count_new_articles_for_board(board, cursor, viewer), to: Articles

  def create_article(attrs, board_ids),
    do: Articles.create_article(attrs, board_ids, [])

  def change_article(article \\ %Baudrate.Content.Article{}, attrs \\ %{}),
    do: Articles.change_article(article, attrs)

  def change_article_for_edit(article, attrs \\ %{}),
    do: Articles.change_article_for_edit(article, attrs)

  def update_article(article, attrs),
    do: Articles.update_article(article, attrs)

  def update_article(article, attrs, editor),
    do: Articles.update_article(article, attrs, editor)

  def create_remote_article(attrs, board_ids),
    do: Articles.create_remote_article(attrs, board_ids, [])

  # --- Comments ---

  # --- Article drafts ---
  #
  # Unfinished articles, kept beside the composer's localStorage autosave
  # rather than instead of it. Every read is scoped to the owner.

  defdelegate list_drafts(user_id), to: Drafts, as: :list
  defdelegate get_draft(user_id, draft_id), to: Drafts, as: :get
  defdelegate latest_draft(user_id), to: Drafts, as: :latest
  defdelegate save_draft(user_id, attrs, draft_id \\ nil), to: Drafts, as: :save
  defdelegate delete_draft(user_id, draft_id), to: Drafts, as: :delete
  defdelegate count_drafts(user_id), to: Drafts, as: :count
  defdelegate draft_quota_remaining(user_id), to: Drafts, as: :quota_remaining
  defdelegate purge_stale_drafts(), to: Drafts, as: :purge_stale
  defdelegate max_drafts(), to: Drafts

  defdelegate create_comment(attrs, opts \\ []), to: Comments
  defdelegate submit_comment(attrs, opts \\ []), to: Comments
  defdelegate create_remote_comment(attrs), to: Comments
  defdelegate get_comment(id), to: Comments
  defdelegate get_comment_by_ap_id(ap_id), to: Comments
  defdelegate soft_delete_comment(comment, opts \\ []), to: Comments
  defdelegate update_comment(comment, attrs, editor), to: Comments
  defdelegate update_remote_comment(comment, attrs), to: Comments
  defdelegate list_comment_revisions(comment_id), to: Comments
  defdelegate get_comment_revision!(id), to: Comments
  defdelegate count_comment_revisions(comment_id), to: Comments
  defdelegate comment_edited?(comment), to: Comments
  defdelegate count_comment_revisions_for(comment_ids), to: Comments
  defdelegate count_comments_for_article(article), to: Comments
  defdelegate count_comments_for_articles(article_ids), to: Comments
  defdelegate list_replies_page(article, opts), to: Comments
  defdelegate search_discussion_remote_actors(article_id, term, opts \\ []), to: Comments

  def change_comment(comment \\ %Baudrate.Content.Comment{}, attrs \\ %{}),
    do: Comments.change_comment(comment, attrs)

  def list_comments_for_article(article, current_user \\ nil),
    do: Comments.list_comments_for_article(article, current_user)

  def paginate_comments_for_article(article, current_user \\ nil, opts \\ []),
    do: Comments.paginate_comments_for_article(article, current_user, opts)

  defdelegate comment_location(comment, viewer), to: Comments
  defdelegate first_comment_since(article, viewer, since), to: Comments

  # --- Watches (ADR 0070) ---

  defdelegate toggle_board_watch(user, board_id), to: Baudrate.Content.Watches
  defdelegate toggle_article_watch(user, article_id), to: Baudrate.Content.Watches
  defdelegate board_watched?(user, board_id), to: Baudrate.Content.Watches
  defdelegate article_watched?(user, article_id), to: Baudrate.Content.Watches
  defdelegate list_watches(user), to: Baudrate.Content.Watches
  defdelegate delete_watch(user, watch_id), to: Baudrate.Content.Watches

  # --- Article Likes ---

  defdelegate create_remote_article_like(attrs), to: Likes
  defdelegate count_article_likes(article), to: Likes
  defdelegate count_article_likes_for(article_ids), to: Likes
  defdelegate article_liked?(user_id, article_id), to: Likes
  defdelegate toggle_article_like(user_id, article_id), to: Likes

  def delete_article_like_by_ap_id(ap_id),
    do: Likes.delete_article_like_by_ap_id(ap_id)

  def delete_article_like_by_ap_id(ap_id, remote_actor_id),
    do: Likes.delete_article_like_by_ap_id(ap_id, remote_actor_id)

  # --- Comment Likes ---

  defdelegate comment_liked?(user_id, comment_id), to: Likes
  defdelegate count_comment_likes(comment), to: Likes
  defdelegate toggle_comment_like(user_id, comment_id), to: Likes
  defdelegate comment_likes_by_user(user_id, comment_ids), to: Likes
  defdelegate comment_like_counts(comment_ids), to: Likes
  defdelegate create_remote_comment_like(attrs), to: Likes
  defdelegate article_likes_by_user(user_id, article_ids), to: Likes
  defdelegate article_like_counts(article_ids), to: Likes

  def delete_comment_like_by_ap_id(ap_id),
    do: Likes.delete_comment_like_by_ap_id(ap_id)

  def delete_comment_like_by_ap_id(ap_id, remote_actor_id),
    do: Likes.delete_comment_like_by_ap_id(ap_id, remote_actor_id)

  # --- Article Boosts ---

  defdelegate create_remote_article_boost(attrs), to: Boosts
  defdelegate count_article_boosts(article), to: Boosts
  defdelegate article_boosted?(user_id, article_id), to: Boosts
  defdelegate toggle_article_boost(user_id, article_id), to: Boosts
  defdelegate article_boosts_by_user(user_id, article_ids), to: Boosts
  defdelegate article_boost_counts(article_ids), to: Boosts

  def delete_article_boost_by_ap_id(ap_id),
    do: Boosts.delete_article_boost_by_ap_id(ap_id)

  def delete_article_boost_by_ap_id(ap_id, remote_actor_id),
    do: Boosts.delete_article_boost_by_ap_id(ap_id, remote_actor_id)

  # --- Comment Boosts ---

  defdelegate create_remote_comment_boost(attrs), to: Boosts
  defdelegate count_comment_boosts(comment), to: Boosts
  defdelegate comment_boosted?(user_id, comment_id), to: Boosts
  defdelegate toggle_comment_boost(user_id, comment_id), to: Boosts
  defdelegate comment_boosts_by_user(user_id, comment_ids), to: Boosts
  defdelegate comment_boost_counts(comment_ids), to: Boosts

  def delete_comment_boost_by_ap_id(ap_id),
    do: Boosts.delete_comment_boost_by_ap_id(ap_id)

  def delete_comment_boost_by_ap_id(ap_id, remote_actor_id),
    do: Boosts.delete_comment_boost_by_ap_id(ap_id, remote_actor_id)

  # --- Bookmarks ---

  defdelegate bookmark_article(user_id, article_id), to: Bookmarks
  defdelegate bookmark_comment(user_id, comment_id), to: Bookmarks
  defdelegate delete_bookmark(user_id, bookmark_id), to: Bookmarks
  defdelegate add_bookmark(user_id, target), to: Bookmarks
  defdelegate article_bookmarked?(user_id, article_id), to: Bookmarks
  defdelegate comment_bookmarked?(user_id, comment_id), to: Bookmarks
  defdelegate toggle_article_bookmark(user_id, article_id), to: Bookmarks
  defdelegate toggle_comment_bookmark(user_id, comment_id), to: Bookmarks
  defdelegate comment_bookmarks_by_user(user_id, comment_ids), to: Bookmarks

  def list_bookmarks(user_id, opts \\ []),
    do: Bookmarks.list_bookmarks(user_id, opts)

  # --- Article Images ---

  defdelegate create_article_image(attrs), to: Images
  defdelegate process_composer_image(user, upload_path), to: Images
  defdelegate authorize_article_image(article, user), to: Images
  defdelegate add_article_image(article, file_info, user), to: Images
  defdelegate list_article_images(article_id), to: Images
  defdelegate list_orphan_article_images(user_id), to: Images
  defdelegate delete_article_image(image), to: Images
  defdelegate associate_article_images(article_id, image_ids, user_id), to: Images
  defdelegate get_article_image!(id), to: Images
  defdelegate get_article_image(id), to: Images
  defdelegate update_article_image_alt(image_id, user_id, alt), to: Images
  defdelegate count_article_images(article_id), to: Images
  defdelegate delete_orphan_article_images(cutoff), to: Images

  # --- Comment Images ---

  defdelegate create_comment_image(attrs), to: Images
  defdelegate list_comment_images(comment_id), to: Images
  defdelegate list_orphan_comment_images(user_id), to: Images
  defdelegate delete_comment_image(image), to: Images
  defdelegate associate_comment_images(comment_id, image_ids, user_id), to: Images
  defdelegate update_comment_image_alt(image_id, user_id, alt), to: Images
  defdelegate get_comment_image!(id), to: Images
  defdelegate count_comment_images(comment_id), to: Images
  defdelegate delete_orphan_comment_images(cutoff), to: Images

  # --- Article Tags ---

  defdelegate extract_tags(text), to: Tags
  defdelegate sync_article_tags(article), to: Tags

  def articles_by_tag(tag, opts \\ []),
    do: Tags.articles_by_tag(tag, opts)

  def search_tags(prefix, opts \\ []),
    do: Tags.search_tags(prefix, opts)

  # --- Search ---

  defdelegate search_boards(query, user), to: Search

  def search_visible_boards(query_string, opts \\ []),
    do: Search.search_visible_boards(query_string, opts)

  def search_articles(query_string, opts \\ []),
    do: Search.search_articles(query_string, opts)

  def search_comments(query_string, opts \\ []),
    do: Search.search_comments(query_string, opts)

  # --- Feed Queries ---

  def list_recent_public_articles(limit \\ 20),
    do: Feed.list_recent_public_articles(limit)

  def list_recent_articles_for_public_board(board, limit \\ 20),
    do: Feed.list_recent_articles_for_public_board(board, limit)

  def list_recent_public_articles_by_user(user_id, limit \\ 20),
    do: Feed.list_recent_public_articles_by_user(user_id, limit)

  def list_recent_public_articles_by_tag(tag, limit \\ 20),
    do: Feed.list_recent_public_articles_by_tag(tag, limit)

  # All user-page listings take `viewer:` (a user or nil) and hide content in
  # boards the viewer cannot open. Pass the current user from every caller.
  def list_recent_articles_by_user(user_id, limit \\ 10, opts \\ []),
    do: Feed.list_recent_articles_by_user(user_id, limit, opts)

  def list_recent_comments_by_user(user_id, limit \\ 10, opts \\ []),
    do: Feed.list_recent_comments_by_user(user_id, limit, opts)

  def list_recent_activity_by_user(user_id, limit \\ 10, opts \\ []),
    do: Feed.list_recent_activity_by_user(user_id, limit, opts)

  def list_recent_boosted_articles_by_user(user_id, limit \\ 10, opts \\ []),
    do: Feed.list_recent_boosted_articles_by_user(user_id, limit, opts)

  def list_recent_boosted_comments_by_user(user_id, limit \\ 10, opts \\ []),
    do: Feed.list_recent_boosted_comments_by_user(user_id, limit, opts)

  def list_recent_boosted_by_user(user_id, limit \\ 10, opts \\ []),
    do: Feed.list_recent_boosted_by_user(user_id, limit, opts)

  defdelegate count_user_content_stats(user_id), to: Feed
  defdelegate count_articles_by_user(user_id, opts \\ []), to: Feed
  defdelegate count_comments_by_user(user_id, opts \\ []), to: Feed

  def paginate_articles_by_user(user_id, opts \\ []),
    do: Feed.paginate_articles_by_user(user_id, opts)

  def paginate_comments_by_user(user_id, opts \\ []),
    do: Feed.paginate_comments_by_user(user_id, opts)

  # --- Read Tracking ---

  defdelegate mark_article_read(user_id, article_id), to: ReadTracking
  defdelegate last_read_at(user, article), to: ReadTracking
  defdelegate mark_board_read(user_id, board_id), to: ReadTracking
  defdelegate unread_article_ids(user, article_ids, board_id), to: ReadTracking
  defdelegate unread_board_ids(user, board_ids), to: ReadTracking
  defdelegate last_activity_by_board(board_ids, viewer \\ nil), to: Boards

  # --- Sitemap inventory (ADR 0057) ---

  defdelegate sitemap_public_boards(), to: Sitemap, as: :public_boards
  defdelegate count_sitemap_public_articles(), to: Sitemap, as: :count_public_articles
  defdelegate sitemap_public_article_slugs(offset, limit), to: Sitemap, as: :public_article_slugs
  defdelegate sitemap_public_tags(), to: Sitemap, as: :public_tags
  defdelegate sitemap_newest_article_date(), to: Sitemap, as: :newest_article_date

  # --- Polls ---

  defdelegate get_poll_for_article(article_id), to: Polls
  defdelegate get_poll_by_ap_id(ap_id), to: Polls
  defdelegate sweep_closed_polls(), to: Polls
  defdelegate preload_poll_options(poll), to: Polls
  defdelegate get_user_poll_votes(poll_id, user_id), to: Polls
  defdelegate cast_vote(poll, user, option_ids), to: Polls
  defdelegate create_remote_poll_vote(attrs), to: Polls
  defdelegate remote_actor_voted?(poll_id, remote_actor_id), to: Polls
  defdelegate update_remote_poll_counts(poll, data), to: Polls
  defdelegate recalc_poll_counts(poll_id), to: Polls

  # --- Link Previews ---

  @doc """
  Refreshes stale link previews (fetched > 7 days ago) in batches of 10.
  """
  def refresh_stale_link_previews do
    import Ecto.Query

    cutoff = DateTime.utc_now() |> DateTime.add(-7, :day)

    previews =
      from(lp in LinkPreview,
        where: lp.status == "fetched" and lp.fetched_at < ^cutoff,
        limit: 10
      )
      |> Repo.all()

    Enum.each(previews, fn preview ->
      refetch_link_preview(preview)
    end)

    length(previews)
  end

  # A page that raises is recorded as failed. Left as it was, it would stay the
  # oldest row: one stopped the batch every hour, and ten would fill it.
  defp refetch_link_preview(preview) do
    Baudrate.Content.LinkPreview.Fetcher.refetch(preview)
  rescue
    e ->
      Logger.warning(
        "link_preview.refetch_error: id=#{preview.id} error=#{inspect(e.__struct__)}"
      )

      preview
      |> LinkPreview.fetched_changeset(%{status: "failed", error: inspect(e.__struct__)})
      |> Repo.update()
  end

  @doc """
  Purges orphan link previews (no associations, older than 30 days).
  Returns the list of deleted image paths for filesystem cleanup.
  """
  def purge_stale_link_previews do
    import Ecto.Query

    cutoff = DateTime.utc_now() |> DateTime.add(-30, :day)

    orphans =
      from(lp in LinkPreview,
        where: lp.fetched_at < ^cutoff,
        where:
          fragment(
            "NOT EXISTS (SELECT 1 FROM articles WHERE link_preview_id = ?) AND NOT EXISTS (SELECT 1 FROM comments WHERE link_preview_id = ?) AND NOT EXISTS (SELECT 1 FROM direct_messages WHERE link_preview_id = ?) AND NOT EXISTS (SELECT 1 FROM timeline_items WHERE link_preview_id = ?) AND NOT EXISTS (SELECT 1 FROM timeline_item_replies WHERE link_preview_id = ?)",
            lp.id,
            lp.id,
            lp.id,
            lp.id,
            lp.id
          )
      )
      |> Repo.all()

    image_paths =
      orphans
      |> Enum.map(& &1.image_path)
      |> Enum.reject(&is_nil/1)

    orphan_ids = Enum.map(orphans, & &1.id)

    if orphan_ids != [] do
      from(lp in LinkPreview, where: lp.id in ^orphan_ids)
      |> Repo.delete_all()
    end

    image_paths
  end
end
