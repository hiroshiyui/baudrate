defmodule BaudrateWeb.CommentComponents do
  @moduledoc """
  Function components for rendering comment threads.

  Extracted from `BaudrateWeb.ArticleLive` to allow focused composition
  and potential reuse across LiveViews that display comment threads.
  """

  use BaudrateWeb, :html

  @doc false
  attr :comment, :map, required: true
  attr :children_map, :map, required: true
  attr :depth, :integer, required: true
  attr :can_comment, :boolean, required: true
  attr :can_delete, :boolean, required: true
  attr :replying_to, :any, required: true
  attr :comment_form, :any, required: true
  attr :current_user, :any, default: nil
  attr :comment_liked_ids, :any, default: nil
  attr :comment_like_counts, :any, default: nil
  attr :comment_boosted_ids, :any, default: nil
  attr :comment_boost_counts, :any, default: nil
  attr :comment_bookmarked_ids, :any, default: nil
  attr :forwarding_comment_id, :any, default: nil
  attr :comment_forward_search_results, :list, default: []
  attr :comment_forward_search_query, :string, default: ""
  attr :uploads, :any, default: nil
  attr :uploaded_comment_images, :list, default: []
  attr :editing, :any, default: nil
  attr :comment_edit_form, :any, default: nil
  attr :revision_counts, :map, default: %{}
  attr :new_comment_ids, :any, default: MapSet.new()
  attr :muted_matchers, :list, default: []

  def comment_node(assigns) do
    %{comment: comment, current_user: current_user} = assigns
    own? = current_user != nil and comment.user_id == current_user.id

    assigns =
      assigns
      |> assign(:children, Map.get(assigns.children_map, comment.id, []))
      |> assign(:deleted?, comment.deleted_at != nil)
      # `can_delete` is the moderation right; authors may delete their own.
      |> assign(:can_delete_this, assigns.can_delete or own?)
      # Editing is the author's alone (ADR 0060) — narrower than deletion on
      # purpose, and the server re-checks it in `Content.update_comment/3`.
      |> assign(:can_edit_this, own? and comment.deleted_at == nil)
      |> assign(:editing_this, assigns.editing == comment.id)
      |> assign(:revision_count, Map.get(assigns.revision_counts, comment.id, 0))
      |> assign(:remote_edited?, remote_edited?(comment))
      |> assign(:new?, MapSet.member?(assigns.new_comment_ids, comment.id))

    ~H"""
    <div
      id={"comment-#{@comment.id}"}
      role="listitem"
      class={
        [
          "comment-item comment",
          # Deeper replies (from other servers; the Reply button stops at five)
          # keep the fifth level's indent, or a long chain leaves no room for text.
          @depth <= 5 && "pl-3",
          if(@new?,
            do: "comment-new border-l-2 border-primary",
            else: "border-l border-base-content/30"
          ),
          @depth in 1..5 && "ml-2"
        ]
      }
    >
      <%!-- A deleted comment stays as a placeholder so its replies stay visible.
           Nothing about it is shown: not the author, body, date or actions. --%>
      <p
        :if={@deleted?}
        id={"comment-deleted-#{@comment.id}"}
        class="comment-deleted py-2 text-sm italic text-base-content/70"
      >
        {gettext("This comment was deleted.")}
      </p>
      <div :if={!@deleted?} class="comment-content py-2" tabindex="-1">
        <div class="comment-meta flex flex-wrap items-center gap-2 text-sm text-base-content/70 mb-1">
          <.author_link
            :if={@comment.user}
            user={@comment.user}
            class="comment-author-link inline-flex items-center gap-1 font-semibold text-base-content link link-hover"
          >
            <.avatar user={@comment.user} size={24} decorative />
            {display_name(@comment.user)}
          </.author_link>
          <a
            :if={@comment.remote_actor}
            href={remote_actor_profile_url(@comment.remote_actor)}
            target="_blank"
            rel="nofollow noopener noreferrer"
            class="comment-remote-author-link font-semibold text-base-content link link-hover"
          >
            {display_name(@comment.remote_actor)}@{@comment.remote_actor.domain}
          </a>
          <span
            :if={@new?}
            id={"comment-new-#{@comment.id}"}
            class="comment-new-badge badge badge-sm badge-primary"
          >
            {gettext("New")}
          </span>
          <span class="comment-meta-separator" aria-hidden="true">&middot;</span>
          <a
            :if={@comment.remote_actor}
            href={@comment.url || @comment.ap_id}
            target="_blank"
            rel="nofollow noopener noreferrer"
            class="comment-remote-permalink link link-hover"
            title={gettext("View original")}
          >
            <time datetime={datetime_attr(@comment.inserted_at)}>
              {format_datetime(@comment.inserted_at)}
            </time>
          </a>
          <a
            :if={!@comment.remote_actor}
            href={"#comment-#{@comment.id}"}
            class="comment-permalink link link-hover"
          >
            <time datetime={datetime_attr(@comment.inserted_at)}>
              {format_datetime(@comment.inserted_at)}
            </time>
          </a>

          <%!--
            An edit rewrites what people have already replied to, so it is
            never silent. A local comment links to the history; a remote one
            has no history here, so it says only that the author changed it.
          --%>
          <.link
            :if={@revision_count > 0}
            id={"comment-edited-#{@comment.id}"}
            navigate={~p"/comments/#{@comment.id}/history"}
            class="comment-edited-link link link-hover italic"
            title={gettext("See what changed")}
          >
            {gettext("edited")}
          </.link>
          <span
            :if={@revision_count == 0 and @remote_edited?}
            id={"comment-edited-#{@comment.id}"}
            class="comment-edited italic"
          >
            {gettext("edited")}
          </span>

          <button
            :if={@can_edit_this}
            phx-click="edit_comment"
            phx-value-id={@comment.id}
            class="comment-edit-button btn btn-sm btn-ghost ml-auto"
            aria-label={gettext("Edit comment by %{author}", author: comment_author(@comment))}
          >
            <.icon name="hero-pencil-square" class="size-3" />
          </button>
          <button
            :if={@can_delete_this}
            phx-click="delete_comment"
            phx-value-id={@comment.id}
            data-confirm={gettext("Are you sure you want to delete this comment?")}
            class={[
              "comment-delete-button btn btn-sm btn-ghost text-error",
              !@can_edit_this && "ml-auto"
            ]}
            aria-label={gettext("Delete comment by %{author}", author: comment_author(@comment))}
          >
            <.icon name="hero-trash" class="size-3" />
          </button>
        </div>

        <%!--
          Inline edit form. It replaces the body rather than sitting under it,
          so there is one copy of the text on the page and no question about
          which one is live.

          Every input renders `value={...}` from the form the change handler
          assigns back: a `phx-change` re-render patches inputs to what the
          server last rendered, and an input that does not render its own value
          is wiped as soon as the member types in a sibling.
        --%>
        <div :if={@editing_this} class="comment-edit-form-wrap">
          <.form
            for={@comment_edit_form}
            phx-change="validate_comment_edit"
            phx-submit="save_comment_edit"
            id={"comment-edit-form-#{@comment.id}"}
            class="comment-edit-form space-y-2"
          >
            <input type="hidden" name="comment_id" value={@comment.id} />
            <.input
              field={@comment_edit_form[:body]}
              value={@comment_edit_form[:body].value}
              type="textarea"
              label={gettext("Edit your comment")}
              label_class="sr-only"
              toolbar
              rows="6"
            />
            <.input
              field={@comment_edit_form[:summary]}
              value={@comment_edit_form[:summary].value}
              type="text"
              label={gettext("Content warning (optional)")}
              maxlength="512"
              class="comment-edit-warning input input-sm"
            />
            <div class="comment-edit-form-controls flex flex-wrap items-center gap-2">
              <button
                type="submit"
                class="comment-edit-save-button btn btn-sm btn-primary"
                phx-disable-with={gettext("Saving...")}
              >
                {gettext("Save changes")}
              </button>
              <button
                type="button"
                phx-click="cancel_comment_edit"
                class="comment-edit-cancel-button btn btn-sm btn-ghost"
              >
                {gettext("Cancel")}
              </button>
              <p class="comment-edit-notice text-xs text-base-content/70">
                {gettext("Edits are kept in a history anyone reading this thread can see.")}
              </p>
            </div>
          </.form>
        </div>

        <.muted_collapse
          :if={!@editing_this}
          id={"comment-#{@comment.id}-muted"}
          matchers={@muted_matchers}
          own={@current_user && @comment.user_id == @current_user.id}
          texts={[
            @comment.summary,
            {:html, @comment.body_html || @comment.body}
          ]}
        >
          <.content_warning
            :if={Baudrate.Content.ContentWarning.warned?(@comment)}
            id={"comment-#{@comment.id}-content-warning"}
            summary={@comment.summary}
          >
            <.comment_content comment={@comment} />
          </.content_warning>
          <.comment_content
            :if={!Baudrate.Content.ContentWarning.warned?(@comment)}
            comment={@comment}
          />
        </.muted_collapse>

        <div
          :if={@comment.user && @comment.user.signature && @comment.user.signature != ""}
          class="comment-signature mt-1"
        >
          <div class="divider text-sm text-base-content/70 my-1"></div>
          <div class="prose prose-sm max-w-none text-base-content/70">
            {BaudrateWeb.SafeHTML.markdown(@comment.user.signature)}
          </div>
        </div>

        <div class="comment-actions flex items-center gap-3 mt-1">
          <button
            :if={@can_comment && @depth < 5 && @replying_to != @comment.id}
            phx-click="reply_to"
            phx-value-id={@comment.id}
            class="comment-reply-button text-sm text-base-content/70 hover:text-base-content cursor-pointer"
            aria-label={gettext("Reply to %{author}", author: comment_author(@comment))}
          >
            {gettext("Reply")}
          </button>
          <%!-- Comment like button --%>
          <.comment_like_button
            comment={@comment}
            current_user={@current_user}
            comment_liked_ids={@comment_liked_ids}
            comment_like_counts={@comment_like_counts}
          />
          <%!-- Comment boost button --%>
          <.comment_boost_button
            comment={@comment}
            current_user={@current_user}
            comment_boosted_ids={@comment_boosted_ids}
            comment_boost_counts={@comment_boost_counts}
          />
          <%!-- Bookmark comment --%>
          <button
            :if={@current_user}
            type="button"
            phx-click="toggle_comment_bookmark"
            phx-value-id={@comment.id}
            class="comment-bookmark-button btn btn-ghost btn-xs"
            aria-pressed={
              to_string(MapSet.member?(@comment_bookmarked_ids || MapSet.new(), @comment.id))
            }
            aria-label={gettext("Bookmark comment by %{author}", author: comment_author(@comment))}
            title={
              if MapSet.member?(@comment_bookmarked_ids || MapSet.new(), @comment.id),
                do: gettext("Remove bookmark"),
                else: gettext("Bookmark")
            }
          >
            <.icon
              name={
                if MapSet.member?(@comment_bookmarked_ids || MapSet.new(), @comment.id),
                  do: "hero-bookmark-solid",
                  else: "hero-bookmark"
              }
              class="size-3"
            />
          </button>
          <%!-- Forward comment to board --%>
          <button
            :if={
              @current_user && !moved_account?(@current_user) &&
                @comment.visibility in ["public", "unlisted"]
            }
            id={"comment-forward-#{@comment.id}"}
            phx-click="toggle_comment_forward"
            phx-value-id={@comment.id}
            aria-expanded={to_string(@forwarding_comment_id == @comment.id)}
            class="comment-forward-button btn btn-ghost btn-xs"
            aria-label={
              gettext("Forward comment by %{author} to a board", author: comment_author(@comment))
            }
            title={gettext("Forward to Board")}
          >
            <.icon name="hero-arrow-uturn-right" class="size-3" />
          </button>
          <%!-- Report comment menu --%>
          <div
            :if={@current_user && @comment.user_id != @current_user.id}
            class="comment-actions-menu dropdown dropdown-end"
          >
            <button
              type="button"
              tabindex="0"
              class="comment-actions-menu-toggle btn btn-ghost btn-xs btn-circle"
              aria-haspopup="true"
              aria-expanded="false"
              aria-label={
                gettext("More actions for the comment by %{author}", author: comment_author(@comment))
              }
            >
              <.icon name="hero-ellipsis-vertical" class="size-4" />
            </button>
            <ul
              tabindex="0"
              class="comment-actions-menu-list dropdown-content menu bg-base-200 rounded-box z-10 w-56 p-2 shadow-sm"
            >
              <li>
                <button
                  phx-click="open_report_modal"
                  phx-value-type="comment"
                  phx-value-id={@comment.id}
                  phx-value-label={String.slice(@comment.body || "", 0..100)}
                  class="comment-report-button"
                >
                  <.icon name="hero-flag" class="size-3" />
                  {gettext("Report")}
                </button>
              </li>
              <BaudrateWeb.SafetyComponents.remote_actor_safety_items
                :if={@comment.remote_actor}
                actor={@comment.remote_actor}
                id_prefix={"comment-#{@comment.id}"}
              />
            </ul>
          </div>
        </div>

        <%!-- Comment forward search panel --%>
        <div
          :if={@forwarding_comment_id == @comment.id}
          id={"comment-forward-search-#{@comment.id}"}
          class="comment-forward-search flex items-center gap-2 text-sm mt-2"
        >
          <div class="w-full max-w-md">
            <.form
              for={%{}}
              id={"comment-forward-search-form-#{@comment.id}"}
              phx-change="search_comment_forward_board"
              class="comment-forward-search-form flex items-center gap-2"
            >
              <input
                id={"comment-forward-input-#{@comment.id}"}
                type="text"
                name="query"
                value={@comment_forward_search_query}
                placeholder={gettext("Search boards...")}
                phx-debounce="300"
                autocomplete="off"
                class="comment-forward-search-input input input-sm input-bordered w-full"
                aria-label={gettext("Search boards")}
                aria-describedby={"comment-forward-results-status-#{@comment.id}"}
              />
              <button
                type="button"
                phx-click="toggle_comment_forward"
                phx-value-id={@comment.id}
                class="comment-forward-cancel-button btn btn-sm btn-ghost"
                aria-label={gettext("Cancel")}
              >
                <.icon name="hero-x-mark" class="size-4" />
              </button>
            </.form>
            <p
              id={"comment-forward-results-status-#{@comment.id}"}
              class="comment-forward-results-status sr-only"
              role="status"
            >
              {if String.length(String.trim(@comment_forward_search_query)) >= 2,
                do:
                  ngettext(
                    "%{count} board found",
                    "%{count} boards found",
                    length(@comment_forward_search_results),
                    count: length(@comment_forward_search_results)
                  ),
                else: ""}
            </p>
            <ul
              :if={@comment_forward_search_results != []}
              id={"comment-forward-results-#{@comment.id}"}
              aria-label={gettext("Matching boards")}
              class="comment-forward-results menu bg-base-200 rounded-box mt-1 shadow-lg max-h-48 overflow-y-auto"
            >
              <li :for={board <- @comment_forward_search_results}>
                <button
                  phx-click="forward_comment_to_board"
                  id={"comment-forward-result-#{@comment.id}-#{board.id}"}
                  phx-value-board-id={board.id}
                  type="button"
                  class="comment-forward-result-button"
                >
                  {board.name}
                </button>
              </li>
            </ul>
          </div>
        </div>

        <%!-- Inline reply form --%>
        <div :if={@replying_to == @comment.id} class="comment-reply-form-wrap mt-2">
          <.form
            for={@comment_form}
            phx-change="validate_comment"
            phx-submit="submit_comment"
            id={"reply-form-#{@comment.id}"}
            phx-hook="DraftSaveHook"
            data-draft-key={"draft:u#{@current_user.id}:comment:#{@comment.article_id}:reply:#{@comment.id}"}
            data-draft-fields="comment[body]"
            class="comment-reply-form space-y-2"
          >
            <.input
              field={@comment_form[:body]}
              type="textarea"
              label={
                gettext("Reply to %{author}",
                  author: display_name(@comment.user || @comment.remote_actor)
                )
              }
              label_class="sr-only"
              placeholder={gettext("Write a reply...")}
              toolbar
              rows="6"
            />
            <%!-- Image upload for reply --%>
            <.comment_image_upload_area
              :if={@uploads}
              uploads={@uploads}
              uploaded_images={@uploaded_comment_images}
            />
            <div class="comment-reply-form-controls flex flex-wrap items-center gap-2 [&>.fieldset]:mb-0 [&>.fieldset]:p-0 [&_.label]:py-0">
              <.input
                field={@comment_form[:visibility]}
                type="select"
                options={[
                  {gettext("Public"), "public"},
                  {gettext("Unlisted"), "unlisted"}
                ]}
                class="comment-reply-visibility select select-sm"
                aria-label={gettext("Visibility")}
              />
              <button
                type="submit"
                class="comment-reply-submit-button btn btn-sm btn-primary"
                phx-disable-with={gettext("Posting...")}
              >
                {gettext("Reply")}
              </button>
              <button
                type="button"
                phx-click="cancel_reply"
                class="comment-reply-cancel-button btn btn-sm btn-ghost"
              >
                {gettext("Cancel")}
              </button>
            </div>
          </.form>
        </div>
      </div>

      <%!-- Recursive children (exposed as a nested list of replies) --%>
      <div
        :if={@children != []}
        id={"comment-replies-#{@comment.id}"}
        class="comment-replies"
        role="list"
        aria-label={
          if @deleted?,
            do: gettext("Replies to a deleted comment"),
            else:
              gettext("Replies to %{author}",
                author: display_name(@comment.user || @comment.remote_actor)
              )
        }
      >
        <%= for child <- @children do %>
          <.comment_node
            comment={child}
            children_map={@children_map}
            depth={@depth + 1}
            can_comment={@can_comment}
            can_delete={@can_delete}
            replying_to={@replying_to}
            comment_form={@comment_form}
            current_user={@current_user}
            muted_matchers={@muted_matchers}
            comment_liked_ids={@comment_liked_ids}
            comment_like_counts={@comment_like_counts}
            comment_boosted_ids={@comment_boosted_ids}
            comment_boost_counts={@comment_boost_counts}
            comment_bookmarked_ids={@comment_bookmarked_ids}
            forwarding_comment_id={@forwarding_comment_id}
            comment_forward_search_results={@comment_forward_search_results}
            comment_forward_search_query={@comment_forward_search_query}
            uploads={@uploads}
            uploaded_comment_images={@uploaded_comment_images}
            editing={@editing}
            comment_edit_form={@comment_edit_form}
            revision_counts={@revision_counts}
            new_comment_ids={@new_comment_ids}
          />
        <% end %>
      </div>
    </div>
    """
  end

  # A remote comment carries no revisions here — its history lives on the
  # instance that minted it — so the only signal is that `updated_at` moved
  # after an inbound `Update(Note)` rewrote it. Five seconds of slack for the
  # post-insert `ap_id` stamping, the same threshold `ObjectBuilder` uses when
  # deciding whether to publish `"updated"` outbound.
  #
  # The peer's own `object["updated"]` is deliberately not read: it is a
  # remote-controlled timestamp, and this only has to say *whether* an edit
  # happened, which our own column already knows.
  defp comment_author(comment), do: display_name(comment.user || comment.remote_actor)

  defp remote_edited?(%{remote_actor_id: id, inserted_at: inserted, updated_at: updated})
       when not is_nil(id) do
    DateTime.diff(updated, inserted) > 5
  end

  defp remote_edited?(_), do: false

  @doc """
  Renders the image upload area for a comment or reply form.

  Shows an add-images button, uploaded image thumbnails with remove buttons,
  upload progress indicators, and error messages.
  """
  attr :uploads, :any, required: true
  attr :uploaded_images, :list, default: []

  def comment_image_upload_area(assigns) do
    ~H"""
    <div class="comment-image-upload">
      <p
        id={"comment-image-status-#{@uploads.comment_images.ref}"}
        class="comment-image-status sr-only"
        role="status"
      >
        <span :if={@uploaded_images != []}>
          {ngettext("%{count} image attached", "%{count} images attached", length(@uploaded_images),
            count: length(@uploaded_images)
          )}
        </span>
      </p>
      <%!-- Add images button (hidden file input + label) --%>
      <div :if={length(@uploaded_images) < 4} class="flex items-center gap-1 mb-2">
        <.live_file_input
          upload={@uploads.comment_images}
          class="comment-image-file-input sr-only peer"
        />
        <label
          for={@uploads.comment_images.ref}
          class="comment-image-add-label btn btn-sm btn-ghost gap-1 cursor-pointer peer-focus-visible:outline peer-focus-visible:outline-2 peer-focus-visible:outline-offset-2 peer-focus-visible:outline-primary"
        >
          <.icon name="hero-photo" class="size-4" />
          {gettext("Add Images")}
        </label>
      </div>

      <%!-- Uploaded thumbnails --%>
      <div
        :if={@uploaded_images != []}
        class="comment-image-thumbnails grid grid-cols-2 sm:grid-cols-4 gap-2 mb-2"
      >
        <div
          :for={img <- @uploaded_images}
          id={"comment-image-thumbnail-#{img.id}"}
          class="comment-image-thumbnail"
        >
          <div class="relative group aspect-square">
            <img
              src={Baudrate.Content.ArticleImageStorage.image_url(img.filename)}
              class="w-full h-full object-cover rounded-lg border border-base-300"
              loading="lazy"
              alt={img.alt || gettext("Uploaded image")}
            />
            <button
              type="button"
              phx-click="remove_comment_image"
              phx-value-id={img.id}
              class="comment-image-remove-button absolute top-1 right-1 btn btn-circle btn-error min-h-[44px] min-w-[44px] opacity-80 sm:opacity-0 sm:group-hover:opacity-100 sm:group-focus-within:opacity-100 sm:focus-visible:opacity-100 transition-opacity"
              aria-label={gettext("Remove image")}
            >
              <.icon name="hero-x-mark" class="size-4" />
            </button>
          </div>
          <.image_alt_input image={img} />
        </div>
      </div>

      <%!-- Upload progress --%>
      <div
        :for={entry <- @uploads.comment_images.entries}
        class="comment-image-progress flex items-center gap-2 text-sm mb-1"
      >
        <span class="truncate max-w-48">{entry.client_name}</span>
        <progress
          value={entry.progress}
          max="100"
          class="progress progress-primary w-24"
          aria-label={gettext("Upload progress: %{percent}%", percent: entry.progress)}
        >
          {entry.progress}%
        </progress>
        <button
          type="button"
          phx-click="cancel_comment_image_upload"
          phx-value-ref={entry.ref}
          class="comment-image-cancel-button btn btn-sm btn-ghost text-error"
          aria-label={gettext("Cancel upload")}
        >
          &times;
        </button>
      </div>

      <%!-- Upload errors --%>
      <div
        :for={err <- upload_errors(@uploads.comment_images)}
        class="comment-image-error text-sm text-error"
        role="alert"
      >
        {upload_error_to_string(err)}
      </div>
      <div
        :for={entry <- @uploads.comment_images.entries}
        :if={upload_errors(@uploads.comment_images, entry) != []}
      >
        <div
          :for={err <- upload_errors(@uploads.comment_images, entry)}
          class="comment-image-error text-sm text-error"
          role="alert"
        >
          {upload_error_to_string(err)}
        </div>
      </div>
    </div>
    """
  end

  @doc """
  Renders the image upload area for a timeline item reply form.

  Identical layout to `comment_image_upload_area/1` but targets the
  `:reply_images` upload channel and `remove_reply_image` / `cancel_reply_image_upload`
  events.
  """
  attr :uploads, :any, required: true
  attr :uploaded_images, :list, default: []

  def reply_image_upload_area(assigns) do
    ~H"""
    <div class="reply-image-upload">
      <p
        id={"reply-image-status-#{@uploads.reply_images.ref}"}
        class="reply-image-status sr-only"
        role="status"
      >
        <span :if={@uploaded_images != []}>
          {ngettext("%{count} image attached", "%{count} images attached", length(@uploaded_images),
            count: length(@uploaded_images)
          )}
        </span>
      </p>
      <div :if={length(@uploaded_images) < 4} class="flex items-center gap-1 mb-2">
        <.live_file_input upload={@uploads.reply_images} class="reply-image-file-input sr-only peer" />
        <label
          for={@uploads.reply_images.ref}
          class="reply-image-add-label btn btn-sm btn-ghost gap-1 cursor-pointer peer-focus-visible:outline peer-focus-visible:outline-2 peer-focus-visible:outline-offset-2 peer-focus-visible:outline-primary"
        >
          <.icon name="hero-photo" class="size-4" />
          {gettext("Add Images")}
        </label>
      </div>

      <div
        :if={@uploaded_images != []}
        class="reply-image-thumbnails grid grid-cols-2 sm:grid-cols-4 gap-2 mb-2"
      >
        <div
          :for={img <- @uploaded_images}
          id={"reply-image-thumbnail-#{img.id}"}
          class="reply-image-thumbnail"
        >
          <div class="relative group aspect-square">
            <img
              src={Baudrate.Content.ArticleImageStorage.image_url(img.filename)}
              class="w-full h-full object-cover rounded-lg border border-base-300"
              loading="lazy"
              alt={img.alt || gettext("Uploaded image")}
            />
            <button
              type="button"
              phx-click="remove_reply_image"
              phx-value-id={img.id}
              class="reply-image-remove-button absolute top-1 right-1 btn btn-circle btn-error min-h-[44px] min-w-[44px] opacity-80 sm:opacity-0 sm:group-hover:opacity-100 sm:group-focus-within:opacity-100 sm:focus-visible:opacity-100 transition-opacity"
              aria-label={gettext("Remove image")}
            >
              <.icon name="hero-x-mark" class="size-4" />
            </button>
          </div>
          <.image_alt_input image={img} event="save_reply_image_alt" />
        </div>
      </div>

      <div
        :for={entry <- @uploads.reply_images.entries}
        class="reply-image-progress flex items-center gap-2 text-sm mb-1"
      >
        <span class="truncate max-w-48">{entry.client_name}</span>
        <progress
          value={entry.progress}
          max="100"
          class="progress progress-primary w-24"
          aria-label={gettext("Upload progress: %{percent}%", percent: entry.progress)}
        >
          {entry.progress}%
        </progress>
        <button
          type="button"
          phx-click="cancel_reply_image_upload"
          phx-value-ref={entry.ref}
          class="reply-image-cancel-button btn btn-sm btn-ghost text-error"
          aria-label={gettext("Cancel upload")}
        >
          &times;
        </button>
      </div>

      <div
        :for={err <- upload_errors(@uploads.reply_images)}
        class="reply-image-error text-sm text-error"
        role="alert"
      >
        {upload_error_to_string(err)}
      </div>
      <div
        :for={entry <- @uploads.reply_images.entries}
        :if={upload_errors(@uploads.reply_images, entry) != []}
      >
        <div
          :for={err <- upload_errors(@uploads.reply_images, entry)}
          class="reply-image-error text-sm text-error"
          role="alert"
        >
          {upload_error_to_string(err)}
        </div>
      </div>
    </div>
    """
  end

  # Everything the author posted: a content warning or a muted word covers the
  # link's preview and the images with the text (ADR 0052).
  attr :comment, :map, required: true

  defp comment_content(assigns) do
    ~H"""
    <div class="comment-body prose prose-sm max-w-none">{comment_body(@comment)}</div>

    <.link_preview
      :if={@comment.link_preview && @comment.link_preview.status in ["fetched", "failed"]}
      id={"comment-#{@comment.id}-link-preview"}
      preview={@comment.link_preview}
    />

    <%!-- Comment image gallery --%>
    <div
      :if={is_list(@comment.images) && @comment.images != []}
      class={[
        "comment-image-gallery grid gap-2 mt-2",
        length(@comment.images) == 1 && "grid-cols-1",
        length(@comment.images) >= 2 && "grid-cols-2"
      ]}
    >
      <a
        :for={img <- @comment.images}
        href={Baudrate.Content.ArticleImageStorage.image_url(img.filename)}
        target="_blank"
        rel="noopener"
        class="comment-image-link block overflow-hidden rounded-lg"
        aria-label={image_link_label(img, @comment.images)}
      >
        <%!-- alt="" — the link carries the description (see `image_link_label/2`). --%>
        <img
          src={Baudrate.Content.ArticleImageStorage.image_url(img.filename)}
          width={img.width}
          height={img.height}
          loading="lazy"
          class="w-full h-auto object-cover rounded-lg border border-base-300 hover:scale-[1.02] transition-transform duration-200"
          alt=""
        />
      </a>
    </div>
    """
  end

  # Stored HTML when there is any, otherwise rendered from markdown. One
  # definition, so the warned and unwarned branches cannot show different
  # things — and both halves go through `SafeHTML`, so the media-proxy rewrite
  # and the accessible-name fallback reach a comment whichever column it is
  # stored in.
  defp comment_body(%{body_html: html}) when is_binary(html) and html != "",
    do: BaudrateWeb.SafeHTML.body_html(html)

  defp comment_body(comment), do: BaudrateWeb.SafeHTML.markdown(comment.body)

  defp upload_error_to_string(err),
    do: BaudrateWeb.Helpers.upload_error_to_string(err, max_size: "8 MB", max_files: 4)

  attr :comment, :map, required: true
  attr :current_user, :any, default: nil
  attr :comment_liked_ids, :any, default: nil
  attr :comment_like_counts, :any, default: nil

  def comment_like_button(assigns) do
    liked_ids = assigns.comment_liked_ids || MapSet.new()
    counts = assigns.comment_like_counts || %{}
    is_liked = MapSet.member?(liked_ids, assigns.comment.id)
    like_count = Map.get(counts, assigns.comment.id, 0)

    assigns =
      assigns
      |> assign(:is_liked, is_liked)
      |> assign(:like_count, like_count)

    ~H"""
    <span class="comment-like inline-flex items-center gap-1 text-sm text-base-content/70">
      <button
        :if={interaction_toggle?(@current_user, @comment.user_id, @is_liked)}
        type="button"
        phx-click="toggle_comment_like"
        phx-value-id={@comment.id}
        class="comment-like-button hover:text-error cursor-pointer"
        aria-pressed={to_string(@is_liked)}
        aria-label={gettext("Like comment by %{author}", author: comment_author(@comment))}
      >
        <.icon
          name={if @is_liked, do: "hero-heart-solid", else: "hero-heart"}
          class={["size-4", @is_liked && "text-error"]}
        />
      </button>
      <.icon
        :if={!interaction_toggle?(@current_user, @comment.user_id, @is_liked)}
        name="hero-heart"
        class="size-4"
      />
      <span :if={@like_count > 0} class="comment-like-count">
        <span aria-hidden="true">{@like_count}</span>
        <span class="comment-like-count-label sr-only">
          {ngettext("%{count} like", "%{count} likes", @like_count, count: @like_count)}
        </span>
      </span>
    </span>
    """
  end

  attr :comment, :map, required: true
  attr :current_user, :any, default: nil
  attr :comment_boosted_ids, :any, default: nil
  attr :comment_boost_counts, :any, default: nil

  def comment_boost_button(assigns) do
    boosted_ids = assigns.comment_boosted_ids || MapSet.new()
    counts = assigns.comment_boost_counts || %{}
    is_boosted = MapSet.member?(boosted_ids, assigns.comment.id)
    boost_count = Map.get(counts, assigns.comment.id, 0)

    assigns =
      assigns
      |> assign(:is_boosted, is_boosted)
      |> assign(:boost_count, boost_count)

    ~H"""
    <span class="comment-boost inline-flex items-center gap-1 text-sm text-base-content/70">
      <button
        :if={interaction_toggle?(@current_user, @comment.user_id, @is_boosted)}
        type="button"
        phx-click="toggle_comment_boost"
        phx-value-id={@comment.id}
        class="comment-boost-button hover:text-success cursor-pointer"
        aria-pressed={to_string(@is_boosted)}
        aria-label={gettext("Boost comment by %{author}", author: comment_author(@comment))}
      >
        <.icon
          name={
            if @is_boosted,
              do: "hero-arrow-path-rounded-square-solid",
              else: "hero-arrow-path-rounded-square"
          }
          class={["size-4", @is_boosted && "text-success"]}
        />
      </button>
      <.icon
        :if={!interaction_toggle?(@current_user, @comment.user_id, @is_boosted)}
        name="hero-arrow-path-rounded-square"
        class="size-4"
      />
      <span :if={@boost_count > 0} class="comment-boost-count">
        <span aria-hidden="true">{@boost_count}</span>
        <span class="comment-boost-count-label sr-only">
          {ngettext("%{count} boost", "%{count} boosts", @boost_count, count: @boost_count)}
        </span>
      </span>
    </span>
    """
  end
end
