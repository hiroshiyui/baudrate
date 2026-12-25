defmodule Baudrate.Federation.TimelineItem do
  @moduledoc """
  Schema for storing incoming posts from followed remote actors.

  Timeline items capture `Create` and `Announce` activities that don't land in a
  local board, article comment thread, or DM conversation. They are keyed by
  `ap_id` (one row per activity) and timeline membership is determined at query
  time by JOINing with `user_follows`. The `visibility` field records the
  ActivityPub visibility derived from `to`/`cc` addressing (`public`,
  `unlisted`, `followers_only`, or `direct`).

  For `Announce` (boost) activities, `remote_actor_id` is the original content
  author and `boosted_by_actor_id` is the actor who boosted it (and whom a
  local user follows). `ap_id` is then the `Announce`'s id, and
  `object_ap_id` the post's: anything said about the post — a like, a reply, a
  forward — names it with `object_uri/1`.

  Soft-delete uses `deleted_at` timestamp, consistent with articles and comments.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Baudrate.Content.LinkPreview
  alias Baudrate.Federation.RemoteActor

  @max_body_length 65_536

  # Matches `Baudrate.Content.Article`'s title cap. The title arrives verbatim
  # as the remote object's `name`, which — unlike `content` — never passes
  # through `Validator.validate_content_size/1`, so this is the only bound on
  # it. Callers truncate first (see `Content.TitleDeriver.truncate_title/2`);
  # this is the boundary backstop.
  @max_title_length 255

  schema "timeline_items" do
    belongs_to :remote_actor, RemoteActor
    belongs_to :boosted_by_actor, RemoteActor
    belongs_to :link_preview, LinkPreview

    field :activity_type, :string, default: "Create"
    field :object_type, :string, default: "Note"
    field :ap_id, :string
    field :object_ap_id, :string
    field :title, :string
    field :body, :string
    field :body_html, :string
    field :source_url, :string
    field :attachments, {:array, :map}, default: []
    field :visibility, :string, default: "public"
    # Content warning (ADR 0052) — see `Baudrate.Content.ContentWarning`.
    field :summary, :string
    field :sensitive, :boolean, default: false
    field :published_at, :utc_datetime
    field :deleted_at, :utc_datetime

    timestamps(type: :utc_datetime)
  end

  @required_fields ~w(remote_actor_id activity_type object_type ap_id published_at)a
  @optional_fields ~w(title body body_html source_url attachments visibility object_ap_id deleted_at boosted_by_actor_id summary sensitive)a

  @doc """
  Builds a changeset for a timeline item.
  """
  def changeset(timeline_item, attrs) do
    timeline_item
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_inclusion(:activity_type, ~w(Create Announce))
    |> validate_inclusion(:object_type, ~w(Note Article Page Question))
    |> validate_inclusion(:visibility, ~w(public unlisted followers_only direct))
    |> Baudrate.Content.ContentWarning.validate()
    |> validate_length(:title, max: @max_title_length)
    |> validate_length(:body, max: @max_body_length)
    # `source_url` is rendered as an href; only https may reach the column.
    |> validate_format(:source_url, ~r{\Ahttps://}, message: "must be an https URL")
    # The timeline orders on `published_at`, and a peer chooses it. The
    # handler clamps it; this is the backstop, so no other writer can pin a
    # row to the top of every follower's timeline with a future date.
    |> validate_not_future(:published_at)
    |> foreign_key_constraint(:remote_actor_id)
    # In bytes: an index refuses a longer key by raising.
    |> validate_length(:ap_id, max: 2048, count: :bytes)
    |> validate_length(:object_ap_id, max: 2048, count: :bytes)
    |> unique_constraint(:ap_id)
  end

  @doc """
  The id of the post itself. A boost stored before `object_ap_id` existed has
  only the `Announce`'s id.
  """
  @spec object_uri(%__MODULE__{}) :: String.t()
  def object_uri(%__MODULE__{object_ap_id: nil, ap_id: ap_id}), do: ap_id
  def object_uri(%__MODULE__{object_ap_id: object_ap_id}), do: object_ap_id

  # A minute of slack absorbs ordinary clock skew between instances; the
  # hazard is a date years out, not seconds.
  defp validate_not_future(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      if DateTime.compare(value, DateTime.add(DateTime.utc_now(), 60, :second)) == :gt do
        [{field, "must not be in the future"}]
      else
        []
      end
    end)
  end
end
