defmodule Baudrate.Content.Board do
  @moduledoc """
  Schema for forum boards.

  Boards support nesting via `parent_id` for sub-boards.
  Articles are linked through the `board_articles` join table,
  allowing cross-posting to multiple boards.

  ## ActivityPub Fields

    * `ap_public_key` — PEM-encoded RSA public key for ActivityPub federation
    * `ap_private_key_encrypted` — AES-256-GCM encrypted PEM-encoded RSA private key
    * `ap_accept_policy` — `"open"` (accept from anyone) or `"followers_only"`
      (only accept content from actors the board follows); default: `"followers_only"`
  """

  use Ecto.Schema

  @type t :: %__MODULE__{}
  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]

  alias Baudrate.Content.{Article, BoardArticle, BoardModerator}

  schema "boards" do
    field :name, :string
    field :description, :string
    field :slug, :string
    field :position, :integer, default: 0
    field :min_role_to_view, :string, default: "guest"
    field :min_role_to_post, :string, default: "user"
    field :ap_enabled, :boolean, default: true
    field :ap_accept_policy, :string, default: "followers_only"
    field :ap_public_key, :string
    field :ap_private_key_encrypted, :binary, redact: true

    belongs_to :parent, __MODULE__
    has_many :children, __MODULE__, foreign_key: :parent_id
    has_many :board_articles, BoardArticle
    many_to_many :articles, Article, join_through: "board_articles"
    has_many :board_moderators, BoardModerator
    many_to_many :moderators, Baudrate.Setup.User, join_through: "board_moderators"

    timestamps(type: :utc_datetime)
  end

  @doc "Returns true if the board is publicly visible (guests can view)."
  def public?(%__MODULE__{min_role_to_view: "guest"}), do: true
  def public?(%__MODULE__{}), do: false

  @doc "Returns true if the board is federated (public and AP-enabled)."
  def federated?(%__MODULE__{min_role_to_view: "guest", ap_enabled: true}), do: true
  def federated?(%__MODULE__{}), do: false

  @doc "Changeset for updating the board's ActivityPub RSA keypair."
  def ap_key_changeset(board, attrs) do
    board
    |> cast(attrs, [:ap_public_key, :ap_private_key_encrypted])
  end

  @doc "Changeset for creating a board with name, slug, permissions, and optional parent."
  def changeset(board, attrs) do
    board
    |> cast(attrs, [
      :name,
      :description,
      :slug,
      :position,
      :parent_id,
      :min_role_to_view,
      :min_role_to_post,
      :ap_enabled,
      :ap_accept_policy
    ])
    |> validate_required([:name, :slug])
    |> validate_length(:name, max: 100)
    |> validate_length(:description, max: 1000)
    |> validate_inclusion(:min_role_to_view, ~w(guest user moderator admin))
    |> validate_inclusion(:min_role_to_post, ~w(user moderator admin))
    |> validate_inclusion(:ap_accept_policy, ~w(open followers_only))
    |> validate_post_role_not_below_view()
    |> validate_format(:slug, ~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/,
      message: "must be lowercase alphanumeric with hyphens"
    )
    |> assoc_constraint(:parent)
    |> unique_constraint(:slug)
    |> validate_slug_not_username()
  end

  # Prevents a board slug from shadowing (or being shadowed by) a user account in
  # WebFinger resolution, and prevents re-use of handles freed by deletion
  # (anti-fraud). WebFinger resolves users before boards for bare-slug queries,
  # so a board slug that matches an existing username would be undiscoverable via
  # federation.
  defp validate_slug_not_username(changeset) do
    validate_change(changeset, :slug, fn :slug, slug ->
      cond do
        Baudrate.Repo.exists?(from u in "users", where: fragment("lower(?)", u.username) == ^slug) ->
          [slug: "is already used by a user account on this instance"]

        Baudrate.Repo.exists?(from r in "reserved_handles", where: r.handle == ^slug) ->
          [slug: "has been reserved and is no longer available"]

        true ->
          []
      end
    end)
  end

  @doc """
  Changeset for updating an existing board. Excludes `:slug` (immutable after creation).
  """
  def update_changeset(board, attrs) do
    board
    |> cast(attrs, [
      :name,
      :description,
      :position,
      :parent_id,
      :min_role_to_view,
      :min_role_to_post,
      :ap_enabled,
      :ap_accept_policy
    ])
    |> validate_required([:name])
    |> validate_length(:name, max: 100)
    |> validate_length(:description, max: 1000)
    |> validate_inclusion(:min_role_to_view, ~w(guest user moderator admin))
    |> validate_inclusion(:min_role_to_post, ~w(user moderator admin))
    |> validate_inclusion(:ap_accept_policy, ~w(open followers_only))
    |> validate_post_role_not_below_view()
    |> validate_no_parent_cycle(board)
    |> assoc_constraint(:parent)
  end

  # Whoever may post in a board must be able to read it. A board viewed by
  # moderators but posted to by members let a member write into a board they
  # could not see — and the forwarding pickers named it to them. Raising the
  # view role raises the post role with it: a board made staff-only to read
  # is staff-only to write, which is what the admin meant.
  # `Permissions.can_post_in_board?/2` checks the view role too, for rows
  # saved before this.
  defp validate_post_role_not_below_view(changeset) do
    view = get_field(changeset, :min_role_to_view)
    post = get_field(changeset, :min_role_to_post)

    if is_binary(view) and is_binary(post) and view != "guest" and
         Baudrate.Setup.role_level(post) < Baudrate.Setup.role_level(view) do
      put_change(changeset, :min_role_to_post, view)
    else
      changeset
    end
  end

  defp validate_no_parent_cycle(changeset, board) do
    case get_change(changeset, :parent_id) do
      nil ->
        changeset

      parent_id ->
        if creates_cycle?(board.id, parent_id) do
          add_error(changeset, :parent_id, "would create a circular reference")
        else
          changeset
        end
    end
  end

  defp creates_cycle?(board_id, parent_id, max_depth \\ 10)
  defp creates_cycle?(_board_id, _parent_id, 0), do: true
  defp creates_cycle?(board_id, parent_id, _max_depth) when parent_id == board_id, do: true

  defp creates_cycle?(board_id, parent_id, max_depth) do
    case Baudrate.Repo.get(__MODULE__, parent_id) do
      nil -> false
      %{parent_id: nil} -> false
      %{parent_id: next_parent} -> creates_cycle?(board_id, next_parent, max_depth - 1)
    end
  end
end
