defmodule Baudrate.Messaging do
  @moduledoc """
  The Messaging context handles 1-on-1 direct messages between users,
  including federated conversations with remote actors via ActivityPub.

  ## Conversations

  Each conversation is between exactly two participants (local-local or
  local-remote). Local-local conversations use canonical ordering
  (lower user_id = `user_a`) to prevent duplicates.

  ## DM Access Control

  Users can set `dm_access` to control who can message them:

    * `"anyone"` — any authenticated user can send a DM
    * `"followers"` — only accounts that follow them, here or on another
      instance, can send DMs
    * `"nobody"` — DMs are disabled entirely

  Bidirectional blocks (via `Auth.blocked?/2`) are always enforced.

  ## New accounts

  An account that has not yet earned trust (`Baudrate.Auth.Trust`, ADR 0064)
  may message only people who follow it, people who have written to it first,
  and staff — whatever the recipient's `dm_access` says. Unsolicited messages
  are what a spam account sends; a reply to someone who wrote first is not
  one, and a new member who cannot reach a moderator has nowhere to turn.

  ## Federation

  Local DMs to remote actors are published as `Create(Note)` activities
  with restricted addressing (recipient in `to`, no public/followers).
  Incoming DMs are received via the inbox handler and routed here.

  ## Privacy (ADR 0071)

  A direct message stays between the two people in it:

    * a new message makes no notification row; `Baudrate.Messaging.Push`
      sends a web push naming the sender with an empty body
    * images (`Baudrate.Messaging.Images`) are private files served only
      through `/messages/images/:id` after an access check, charged against
      the upload limits before they are processed, and never attached to a
      message to another server (`{:error, :dm_images_local_only}`)
    * search (`Baudrate.Messaging.Search`) reaches only the member's own
      conversations and is never part of `Baudrate.Content.Search`

  ## Real-time Updates

  PubSub notifications are broadcast after mutations. Only IDs are
  broadcast — subscribers re-fetch from the database.
  """

  import Ecto.Query

  alias Baudrate.Auth
  alias Baudrate.Content.Markdown
  alias Baudrate.Federation
  alias Baudrate.Federation.RemoteActor

  alias Baudrate.Messaging.{
    Conversation,
    ConversationReadCursor,
    DirectMessage,
    Images,
    Push,
    PubSub
  }

  alias Baudrate.Repo
  alias Baudrate.Setup.User

  # --- Images (ADR 0071) ---

  defdelegate create_dm_image(user, upload_path), to: Images, as: :create
  defdelegate authorize_dm_image_upload(user), to: Images, as: :authorize_upload
  defdelegate set_dm_image_alt(user, image_id, attrs), to: Images, as: :set_alt
  defdelegate delete_unsent_dm_image(user, image_id), to: Images, as: :delete_unsent
  defdelegate accessible_dm_image(viewer, image_id), to: Images, as: :accessible
  defdelegate delete_orphan_dm_images(hours \\ 24), to: Images, as: :delete_orphans

  # --- Search (ADR 0071) ---

  defdelegate search_messages(user, query, opts \\ []), to: Baudrate.Messaging.Search

  # --- Access Control ---

  @doc """
  Returns `true` if `sender` is allowed to send a DM to `recipient`: the
  boolean form of `dm_permission/2`, for templates that hide a control.
  """
  @spec can_send_dm?(User.t(), User.t()) :: boolean()
  def can_send_dm?(sender, recipient), do: dm_permission(sender, recipient) == :ok

  @doc """
  Whether `sender` may send a DM to local `recipient`, and if not, why.

  Returns `{:error, :not_allowed}` when:
    1. the sender is messaging themselves,
    2. the sender is not active, or is moved, silenced or suspended (ADR 0029),
    3. a block stands between them, either way,
    4. the recipient's `dm_access` does not admit the sender, or the
       recipient is not active.

  Returns `{:error, :new_account_dm}` when all of that passes but the sender
  has not earned trust yet and the recipient neither follows them, nor has
  written to them, nor is staff (ADR 0064). It comes second so a member is
  only ever told about the limit when the limit is the reason.
  """
  @spec dm_permission(User.t(), User.t()) :: :ok | {:error, :not_allowed | :new_account_dm}
  def dm_permission(%User{id: id}, %User{id: id}), do: {:error, :not_allowed}

  def dm_permission(%User{} = sender, %User{} = recipient) do
    cond do
      not permitted?(sender, recipient) -> {:error, :not_allowed}
      not new_account_may_reach?(sender, recipient) -> {:error, :new_account_dm}
      true -> :ok
    end
  end

  def dm_permission(_, _), do: {:error, :not_allowed}

  defp permitted?(sender, recipient) do
    sender.status == "active" &&
      Auth.can_interact?(sender) &&
      recipient.status == "active" &&
      !Auth.blocked?(sender, recipient) &&
      !Auth.blocked?(recipient, sender) &&
      dm_access_allows?(recipient, sender)
  end

  defp dm_access_allows?(%User{dm_access: "anyone"}, _sender), do: true
  defp dm_access_allows?(%User{dm_access: "nobody"}, _sender), do: false

  # A local follow is a `user_follows` row, not a `followers` row — that table
  # holds only *remote* followers of local actors. Asking it about a local
  # sender, as this did until v1.38.0, meant "Followers only" admitted no
  # member of this instance at all, including the ones who followed.
  defp dm_access_allows?(%User{dm_access: "followers"} = recipient, sender),
    do: follows?(sender, recipient)

  defp new_account_may_reach?(sender, recipient) do
    Auth.trusted?(sender) or Baudrate.Auth.Trust.staff?(recipient) or
      follows?(recipient, sender) or wrote_to?(recipient, sender)
  end

  defp follows?(%User{id: follower_id}, %User{id: followed_id}) do
    Repo.exists?(
      from(uf in Federation.UserFollow,
        where:
          uf.user_id == ^follower_id and uf.followed_user_id == ^followed_id and
            uf.state == "accepted"
      )
    )
  end

  # Whether `author` has ever sent `reader` a message. Deleted ones count: the
  # conversation was theirs to start, and deleting a message does not undo
  # having written it.
  defp wrote_to?(%User{id: author_id}, %User{id: reader_id}) do
    Repo.exists?(
      from(dm in DirectMessage,
        join: c in Conversation,
        on: c.id == dm.conversation_id,
        where:
          dm.sender_user_id == ^author_id and
            ((c.user_a_id == ^author_id and c.user_b_id == ^reader_id) or
               (c.user_a_id == ^reader_id and c.user_b_id == ^author_id))
      )
    )
  end

  @doc """
  Returns `true` if a remote actor can send a DM to a local user.

  Checks: dm_access setting, domain block, user block on remote actor's AP ID.
  """
  def can_receive_remote_dm?(%User{} = local_user, remote_actor) do
    local_user.status == "active" &&
      local_user.dm_access != "nobody" &&
      !Federation.Validator.domain_blocked?(remote_actor.domain) &&
      !Auth.blocked?(local_user, remote_actor.ap_id) &&
      remote_dm_access_allows?(local_user, remote_actor)
  end

  defp remote_dm_access_allows?(%User{dm_access: "anyone"}, _remote_actor), do: true

  defp remote_dm_access_allows?(%User{dm_access: "followers"} = user, remote_actor) do
    actor_uri = Federation.actor_uri(:user, user.username)
    Federation.follower_exists?(actor_uri, remote_actor.ap_id)
  end

  defp remote_dm_access_allows?(_, _), do: false

  # --- Conversations ---

  @doc """
  Finds or creates a conversation between two local users.

  Uses canonical ordering (lower user_id = user_a) to prevent duplicate
  conversations. Returns `{:ok, conversation}`.
  """
  @spec find_or_create_conversation(User.t(), User.t()) ::
          {:ok, Conversation.t()} | {:error, Ecto.Changeset.t()}
  def find_or_create_conversation(%User{id: id_a} = _user_a, %User{id: id_b} = _user_b) do
    {a_id, b_id} = if id_a < id_b, do: {id_a, id_b}, else: {id_b, id_a}

    case Repo.one(
           from(c in Conversation,
             where: c.user_a_id == ^a_id and c.user_b_id == ^b_id
           )
         ) do
      %Conversation{} = conv ->
        {:ok, conv}

      nil ->
        ap_context = generate_ap_context()

        %Conversation{}
        |> Conversation.local_changeset(%{
          user_a_id: a_id,
          user_b_id: b_id,
          ap_context: ap_context
        })
        |> Repo.insert()
    end
  end

  @doc """
  Finds or creates a conversation between a local user and a remote actor.

  The local user is always `user_a`, the remote actor is `remote_actor_b`.
  Returns `{:ok, conversation}`.
  """
  def find_or_create_remote_conversation(%User{id: user_id}, remote_actor) do
    case Repo.one(
           from(c in Conversation,
             where: c.user_a_id == ^user_id and c.remote_actor_b_id == ^remote_actor.id
           )
         ) do
      %Conversation{} = conv ->
        {:ok, conv}

      nil ->
        ap_context = generate_ap_context()

        %Conversation{}
        |> Conversation.remote_changeset(%{
          user_a_id: user_id,
          remote_actor_b_id: remote_actor.id,
          ap_context: ap_context
        })
        |> Repo.insert()
    end
  end

  @doc """
  Lists conversations for a user, ordered by most recent message first.

  Preloads the other participant and computes unread status.
  """
  @spec list_conversations(User.t(), keyword()) :: [Conversation.t()]
  def list_conversations(%User{id: user_id}, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)

    from(c in Conversation,
      where: c.user_a_id == ^user_id or c.user_b_id == ^user_id,
      where: not is_nil(c.last_message_at),
      order_by: [desc: c.last_message_at, desc: c.id],
      limit: ^limit,
      preload: [:user_a, :user_b, :remote_actor_a, :remote_actor_b]
    )
    |> Repo.all()
  end

  @doc """
  Returns the total unread message count across all conversations for a user.
  """
  @spec unread_count(User.t()) :: non_neg_integer()
  def unread_count(%User{id: user_id}) do
    # Count messages in all user's conversations that are newer than the read cursor
    from(dm in DirectMessage,
      join: c in Conversation,
      on: dm.conversation_id == c.id,
      where: c.user_a_id == ^user_id or c.user_b_id == ^user_id,
      where: dm.sender_user_id != ^user_id or not is_nil(dm.sender_remote_actor_id),
      where: is_nil(dm.deleted_at),
      left_join: cursor in ConversationReadCursor,
      on: cursor.conversation_id == c.id and cursor.user_id == ^user_id,
      where:
        is_nil(cursor.id) or
          dm.id > cursor.last_read_message_id,
      select: count(dm.id)
    )
    |> Repo.one()
  end

  @doc """
  Returns the unread message count for a specific conversation.
  """
  def unread_count_for_conversation(conversation_id, %User{id: user_id}) do
    from(dm in DirectMessage,
      where: dm.conversation_id == ^conversation_id,
      where: dm.sender_user_id != ^user_id or not is_nil(dm.sender_remote_actor_id),
      where: is_nil(dm.deleted_at),
      left_join: cursor in ConversationReadCursor,
      on: cursor.conversation_id == ^conversation_id and cursor.user_id == ^user_id,
      where:
        is_nil(cursor.id) or
          dm.id > cursor.last_read_message_id,
      select: count(dm.id)
    )
    |> Repo.one()
  end

  @doc """
  Returns a map of `%{conversation_id => unread_count}` for a batch of
  conversation IDs in a single query (instead of N individual queries).
  """
  def unread_counts_for_conversations(conversation_ids, %User{id: user_id})
      when is_list(conversation_ids) do
    if conversation_ids == [] do
      %{}
    else
      from(dm in DirectMessage,
        where: dm.conversation_id in ^conversation_ids,
        where: dm.sender_user_id != ^user_id or not is_nil(dm.sender_remote_actor_id),
        where: is_nil(dm.deleted_at),
        left_join: cursor in ConversationReadCursor,
        on: cursor.conversation_id == dm.conversation_id and cursor.user_id == ^user_id,
        where: is_nil(cursor.id) or dm.id > cursor.last_read_message_id,
        group_by: dm.conversation_id,
        select: {dm.conversation_id, count(dm.id)}
      )
      |> Repo.all()
      |> Map.new()
    end
  end

  # --- Messages ---

  @doc """
  Creates a new message in a conversation from a local user.

  Authorization is enforced here at the context boundary (not only when a
  conversation is first started): the recipient's block / `dm_access` settings
  are re-checked on every send, so a participant who blocks the sender or
  switches `dm_access` to `"nobody"`/`"followers"` after an existing
  conversation began cannot be messaged further. Returns `{:error, :not_allowed}`
  when the send is not permitted.

  Renders markdown to HTML, inserts the message, updates `last_message_at`,
  broadcasts PubSub events, and schedules federation delivery if the other
  participant is a remote actor.
  """
  @spec create_message(Conversation.t(), User.t(), map()) ::
          {:ok, DirectMessage.t()}
          | {:error, :not_allowed | :new_account_dm | :dm_images_local_only | Ecto.Changeset.t()}
  def create_message(%Conversation{} = conversation, %User{} = sender, attrs) do
    image_ids = List.wrap(attrs[:image_ids] || attrs["image_ids"])

    with :ok <- authorize_send(conversation, sender),
         :ok <- images_allowed(conversation, sender, image_ids) do
      do_create_message(conversation, sender, attrs, image_ids)
    end
  end

  # Images travel only between members here (ADR 0071): another server would
  # need a URL it can fetch without signing in, which is a public link.
  defp images_allowed(_conversation, _sender, []), do: :ok

  defp images_allowed(conversation, sender, _image_ids) do
    case other_participant(conversation, sender) do
      %User{} -> :ok
      _ -> {:error, :dm_images_local_only}
    end
  end

  # Re-checks send permission against the *current* recipient state on every
  # message, closing the gap where authorization was only verified when a new
  # conversation was started.
  defp authorize_send(%Conversation{} = conversation, %User{} = sender) do
    case other_participant(conversation, sender) do
      %User{} = other ->
        dm_permission(sender, other)

      %RemoteActor{} = remote ->
        cond do
          not can_send_dm_to_remote?(sender, remote) ->
            {:error, :not_allowed}

          not new_account_may_reach_remote?(sender, remote, conversation) ->
            {:error, :new_account_dm}

          true ->
            :ok
        end

      nil ->
        {:error, :not_allowed}
    end
  end

  defp can_send_dm_to_remote?(%User{} = sender, %RemoteActor{} = remote) do
    sender.status == "active" &&
      Auth.can_interact?(sender) &&
      !Federation.Validator.domain_blocked?(remote.domain) &&
      !Auth.blocked?(sender, remote.ap_id)
  end

  # The same rule as `new_account_may_reach?/2`, across the federation: the
  # remote actor follows the sender, or has written in this conversation.
  defp new_account_may_reach_remote?(sender, remote, conversation) do
    Auth.trusted?(sender) or
      Federation.follower_exists?(Federation.actor_uri(:user, sender.username), remote.ap_id) or
      Repo.exists?(
        from(dm in DirectMessage,
          where:
            dm.conversation_id == ^conversation.id and dm.sender_remote_actor_id == ^remote.id
        )
      )
  end

  defp do_create_message(%Conversation{} = conversation, %User{} = sender, attrs, image_ids) do
    body = attrs[:body] || attrs["body"] || ""
    body_html = Markdown.to_html(body)

    changeset =
      %DirectMessage{}
      |> DirectMessage.changeset(
        %{
          body: body,
          body_html: body_html,
          conversation_id: conversation.id,
          sender_user_id: sender.id
        },
        with_images: image_ids != []
      )

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    multi =
      Ecto.Multi.new()
      |> Ecto.Multi.insert(:message, changeset)
      |> Ecto.Multi.update(
        :conversation,
        Ecto.Changeset.change(conversation, last_message_at: now)
      )
      # Stamp the canonical AP ID so remote instances can reference this DM
      |> Ecto.Multi.run(:stamped, fn _repo, %{message: message} ->
        {:ok, stamp_dm_ap_id(message, sender)}
      end)
      |> Ecto.Multi.run(:images, fn _repo, %{message: message} ->
        {:ok, Images.attach(message.id, image_ids, sender.id)}
      end)
      # A remote participant's delivery job commits with the message (Phase 2C).
      |> Ecto.Multi.run(:federation, fn _repo, %{stamped: message} ->
        maybe_federate_dm(message, conversation, sender)
        {:ok, :enqueued}
      end)

    case Repo.transaction(multi) do
      {:ok, %{stamped: message}} ->
        # Broadcast to both conversation and user topics
        PubSub.broadcast_to_conversation(conversation.id, :dm_message_created, %{
          message_id: message.id
        })

        other_user_id = other_local_user_id(conversation, sender.id)

        if other_user_id do
          PubSub.broadcast_to_user(other_user_id, :dm_received, %{
            conversation_id: conversation.id
          })

          Push.notify(other_user_id, sender, conversation.id)
        end

        Baudrate.Content.LinkPreview.Worker.schedule_preview_fetch(
          :direct_message,
          message.id,
          body_html,
          sender.id
        )

        {:ok, message}

      {:error, :message, changeset, _} ->
        {:error, changeset}
    end
  end

  @doc """
  Receives a DM from a remote actor and stores it locally.

  Called by the inbox handler after validation and sanitization.
  Returns `{:ok, message}` or `{:error, reason}`.
  """
  def receive_remote_dm(%User{} = local_user, remote_actor, attrs) do
    {:ok, conversation} = find_or_create_remote_conversation(local_user, remote_actor)

    changeset =
      %DirectMessage{}
      |> DirectMessage.remote_changeset(%{
        body: attrs[:body] || attrs["body"],
        body_html: attrs[:body_html] || attrs["body_html"],
        conversation_id: conversation.id,
        sender_remote_actor_id: remote_actor.id,
        ap_id: attrs[:ap_id] || attrs["ap_id"],
        ap_in_reply_to: attrs[:ap_in_reply_to] || attrs["ap_in_reply_to"]
      })

    case Repo.insert(changeset) do
      {:ok, message} ->
        now = DateTime.utc_now() |> DateTime.truncate(:second)

        conversation
        |> Ecto.Changeset.change(last_message_at: now)
        |> Repo.update()

        PubSub.broadcast_to_conversation(conversation.id, :dm_message_created, %{
          message_id: message.id
        })

        PubSub.broadcast_to_user(local_user.id, :dm_received, %{
          conversation_id: conversation.id
        })

        Push.notify(local_user.id, remote_actor, conversation.id)

        body_html = attrs[:body_html] || attrs["body_html"]

        if body_html do
          Baudrate.Content.LinkPreview.Worker.schedule_preview_fetch(
            :direct_message,
            message.id,
            body_html
          )
        end

        {:ok, message}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc """
  Lists the **newest** messages in a conversation, returned oldest first.

  Excludes soft-deleted messages. Preloads sender_user, sender_remote_actor,
  link_preview and images.

  ## Options

    * `:limit` — how many messages (default 100)
    * `:before_id` — only messages older than this message id, to page back
      through history
    * `:around_id` — a window that holds this message: `limit` messages up
      to and including it, and every newer one (at most `:max`, default
      1000), so a search result opens on the message it found
  """
  @spec list_messages(Conversation.t(), keyword()) :: [DirectMessage.t()]
  def list_messages(conversation, opts \\ []) do
    case Keyword.get(opts, :around_id) do
      nil -> list_newest(conversation, opts)
      around_id -> list_around(conversation, around_id, opts)
    end
  end

  defp list_around(%Conversation{} = conversation, around_id, opts) do
    limit = Keyword.get(opts, :limit, 50)
    max = Keyword.get(opts, :max, 1_000)

    older = list_newest(conversation, limit: limit, up_to_id: around_id)

    newer =
      from(dm in DirectMessage,
        where: dm.conversation_id == ^conversation.id,
        where: is_nil(dm.deleted_at) and dm.id > ^around_id,
        order_by: [asc: dm.id],
        limit: ^max(max - length(older), 0),
        preload: [:sender_user, :sender_remote_actor, :link_preview, :images]
      )
      |> Repo.all()

    older ++ newer
  end

  defp list_newest(%Conversation{id: conversation_id}, opts) do
    limit = Keyword.get(opts, :limit, 100)
    before_id = Keyword.get(opts, :before_id)

    query =
      from(dm in DirectMessage,
        where: dm.conversation_id == ^conversation_id,
        where: is_nil(dm.deleted_at),
        # Take the newest `limit` rows, then flip them for display. Ordering
        # ascending with a limit returned the oldest rows, so a conversation
        # past the limit never showed its newest messages.
        order_by: [desc: dm.id],
        limit: ^limit,
        preload: [:sender_user, :sender_remote_actor, :link_preview, :images]
      )

    query =
      if before_id do
        from(dm in query, where: dm.id < ^before_id)
      else
        query
      end

    query =
      case Keyword.get(opts, :up_to_id) do
        nil -> query
        id -> from(dm in query, where: dm.id <= ^id)
      end

    query |> Repo.all() |> Enum.reverse()
  end

  @doc """
  Returns true when the conversation has a non-deleted message older than
  `message_id`.
  """
  @spec messages_before?(Conversation.t(), integer()) :: boolean()
  def messages_before?(%Conversation{id: conversation_id}, message_id) do
    Repo.exists?(
      from(dm in DirectMessage,
        where: dm.conversation_id == ^conversation_id,
        where: is_nil(dm.deleted_at) and dm.id < ^message_id
      )
    )
  end

  @doc """
  Soft-deletes a message. Only the sender can delete their own message.

  Schedules a Delete activity for remote participants.
  """
  @spec soft_delete_message(DirectMessage.t(), User.t()) ::
          {:ok, DirectMessage.t()} | {:error, :unauthorized} | {:error, Ecto.Changeset.t()}
  def soft_delete_message(%DirectMessage{} = message, %User{id: user_id}) do
    if message.sender_user_id == user_id do
      result =
        Federation.federate(
          fn -> message |> DirectMessage.soft_delete_changeset() |> Repo.update() end,
          fn deleted_message ->
            conversation = Repo.get!(Conversation, message.conversation_id)
            maybe_federate_dm_delete(deleted_message, conversation, user_id)
          end
        )

      with {:ok, deleted_message} <- result do
        Images.delete_for_message(message.id)

        PubSub.broadcast_to_conversation(message.conversation_id, :dm_message_deleted, %{
          message_id: message.id
        })

        {:ok, deleted_message}
      end
    else
      {:error, :unauthorized}
    end
  end

  @doc """
  Marks a conversation as read up to the given message for the user.

  Upserts the read cursor using ON CONFLICT.
  """
  @spec mark_conversation_read(Conversation.t(), User.t(), DirectMessage.t()) ::
          {:ok, ConversationReadCursor.t()} | {:error, Ecto.Changeset.t()}
  def mark_conversation_read(
        %Conversation{id: conversation_id},
        %User{id: user_id},
        %DirectMessage{} = message
      ) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    result =
      %ConversationReadCursor{}
      |> ConversationReadCursor.changeset(%{
        conversation_id: conversation_id,
        user_id: user_id,
        last_read_message_id: message.id,
        last_read_at: now
      })
      |> Repo.insert(
        on_conflict: [
          set: [last_read_message_id: message.id, last_read_at: now, updated_at: now]
        ],
        conflict_target: [:conversation_id, :user_id]
      )

    with {:ok, cursor} <- result do
      PubSub.broadcast_to_user(user_id, :dm_read, %{conversation_id: conversation_id})
      {:ok, cursor}
    end
  end

  @doc """
  Returns the other participant in a conversation relative to the given user.

  Returns `%User{}` or `%RemoteActor{}` or `nil`.
  """
  def other_participant(%Conversation{} = conv, %User{id: user_id}) do
    conv = Repo.preload(conv, [:user_a, :user_b, :remote_actor_a, :remote_actor_b])

    cond do
      conv.user_a_id == user_id -> conv.user_b || conv.remote_actor_b
      conv.user_b_id == user_id -> conv.user_a || conv.remote_actor_a
      true -> nil
    end
  end

  # There is deliberately no `get_conversation/1`. An unscoped
  # `Repo.get(Conversation, id)` had no callers and sat directly above the
  # scoped function every caller does use, so the shorter, more obvious name
  # returned anybody's conversation to whoever asked. Resolve a conversation
  # only through `get_conversation_for_user/2`.

  @doc """
  Gets a conversation by ID, only if the user is a participant.

  Returns the conversation or nil.
  """
  def get_conversation_for_user(id, %User{id: user_id}) do
    Repo.one(
      from(c in Conversation,
        where: c.id == ^id,
        where: c.user_a_id == ^user_id or c.user_b_id == ^user_id
      )
    )
  end

  @doc """
  Gets a message by ID with preloads.
  """
  def get_message(id) do
    Repo.one(
      from(dm in DirectMessage,
        where: dm.id == ^id,
        preload: [:sender_user, :sender_remote_actor, :link_preview, :images]
      )
    )
  end

  @doc """
  Gets a message by its AP ID, for federation idempotency checks.
  """
  def get_message_by_ap_id(ap_id) when is_binary(ap_id) do
    Repo.one(from(dm in DirectMessage, where: dm.ap_id == ^ap_id))
  end

  def get_message_by_ap_id(_), do: nil

  @doc """
  Returns a changeset for the message form.
  """
  def change_message(attrs \\ %{}) do
    DirectMessage.changeset(%DirectMessage{}, attrs)
  end

  @doc """
  Returns true if the user is a participant in the conversation.
  """
  def participant?(%Conversation{} = conv, %User{id: user_id}) do
    conv.user_a_id == user_id || conv.user_b_id == user_id
  end

  # --- Private Helpers ---

  defp other_local_user_id(%Conversation{user_a_id: a_id, user_b_id: b_id}, sender_id) do
    cond do
      a_id == sender_id -> b_id
      b_id == sender_id -> a_id
      true -> nil
    end
  end

  defp generate_ap_context do
    base = Federation.base_url()
    "#{base}/contexts/dm-#{Ecto.UUID.generate()}"
  end

  defp maybe_federate_dm(message, conversation, sender) do
    conversation = Repo.preload(conversation, [:remote_actor_b])

    if conversation.remote_actor_b do
      Federation.Publisher.publish_dm_created(message, conversation, sender)
    end
  end

  defp maybe_federate_dm_delete(message, conversation, sender_user_id) do
    conversation = Repo.preload(conversation, [:remote_actor_b])

    if conversation.remote_actor_b do
      sender = Auth.get_user(sender_user_id)
      Federation.Publisher.publish_dm_deleted(message, sender, conversation)
    end
  end

  defp stamp_dm_ap_id(%DirectMessage{ap_id: nil} = message, %User{} = sender) do
    ap_id = Federation.actor_uri(:user, sender.username) <> "#dm-#{message.id}"

    message
    |> Ecto.Changeset.change(ap_id: ap_id)
    |> Repo.update!()
  end

  defp stamp_dm_ap_id(message, _sender), do: message
end
