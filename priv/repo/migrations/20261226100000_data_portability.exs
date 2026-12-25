defmodule Baudrate.Repo.Migrations.DataPortability do
  use Ecto.Migration

  def change do
    # Decided when the export is asked for, so nothing that happens during its
    # 24 hours can turn an encrypted export into a plain one (ADR 0103).
    alter table(:export_requests) do
      add :encrypted, :boolean, null: false, default: false
    end

    # An import of follows, blocks, mutes and bookmarks (ADR 0102). The file
    # itself is never stored; the rows go seven days after the import ends.
    create table(:data_imports) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :status, :string, null: false, default: "running"
      add :source, :string, null: false
      add :started_at, :utc_datetime, null: false
      add :finished_at, :utc_datetime
      add :next_fetch_at, :utc_datetime

      timestamps(type: :utc_datetime)
    end

    create constraint(:data_imports, :data_imports_status_check,
             check: "status IN ('running', 'completed', 'cancelled', 'stopped')"
           )

    create index(:data_imports, [:user_id])

    create unique_index(:data_imports, [:user_id],
             where: "status = 'running'",
             name: :data_imports_one_running_per_user_index
           )

    create table(:data_import_rows) do
      add :import_id, references(:data_imports, on_delete: :delete_all), null: false
      add :kind, :string, null: false
      add :target, :text, null: false
      add :host, :string, null: false
      add :status, :string, null: false, default: "pending"
      add :reason, :string
      add :attempts, :integer, null: false, default: 0
      add :next_attempt_at, :utc_datetime
    end

    create constraint(:data_import_rows, :data_import_rows_status_check,
             check: "status IN ('pending', 'waiting', 'done', 'skipped', 'failed')"
           )

    create unique_index(:data_import_rows, [:import_id, :kind, :target])
    create index(:data_import_rows, [:status, :id], where: "status IN ('pending', 'waiting')")
  end
end
