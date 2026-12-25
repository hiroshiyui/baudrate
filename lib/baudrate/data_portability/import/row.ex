defmodule Baudrate.DataPortability.Import.Row do
  @moduledoc """
  One entry of an import (ADR 0102).

    * `status` — `pending` (not looked at), `waiting` (needs another server),
      `done`, `skipped` (nothing to add) or `failed`
    * `reason` — why it was skipped or failed, one of `reasons/0`
    * `host` — the server it concerns, for pacing
  """

  use Ecto.Schema

  @type t :: %__MODULE__{}

  @reasons ~w(already_there yourself following refused not_found blocked domain_blocked moved too_many unreachable error)

  schema "data_import_rows" do
    field :kind, :string
    field :target, :string
    field :host, :string
    field :status, :string, default: "pending"
    field :reason, :string
    field :attempts, :integer, default: 0
    field :next_attempt_at, :utc_datetime

    belongs_to :import, Baudrate.DataPortability.Import.DataImport
  end

  @doc "Every reason a row can carry."
  def reasons, do: @reasons
end
