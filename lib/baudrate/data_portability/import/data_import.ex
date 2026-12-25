defmodule Baudrate.DataPortability.Import.DataImport do
  @moduledoc """
  One import of a member's lists (ADR 0102). It records that an import happened,
  never the file.

    * `status` — `running`, `completed`, `cancelled` by the member, or `stopped`
      because the account may no longer interact or the import ran too long
    * `source` — `mastodon`, `lemmy` or `baudrate`
    * `next_fetch_at` — when this member's next request to another server may go out
  """

  use Ecto.Schema

  @type t :: %__MODULE__{}

  schema "data_imports" do
    field :status, :string, default: "running"
    field :source, :string
    field :started_at, :utc_datetime
    field :finished_at, :utc_datetime
    field :next_fetch_at, :utc_datetime

    belongs_to :user, Baudrate.Setup.User
    has_many :rows, Baudrate.DataPortability.Import.Row, foreign_key: :import_id

    timestamps(type: :utc_datetime)
  end
end
