defmodule Baudrate.Repo.Migrations.TimelineItemsNameTheirObject do
  @moduledoc """
  `timeline_items.object_ap_id`: the post's own id. `ap_id` is the id of what
  arrived, which for a boost is the `Announce`: liking, answering or forwarding
  a boosted post named the booster's activity, and the author's `Delete` never
  matched it. A boost stored before this keeps a null, because its row never
  recorded which post it was.

  `remote_actors (username, domain)` stops being unique: `ap_id` is an actor's
  identity, and one server may have a user and a community of the same name.
  """
  use Ecto.Migration

  def up do
    alter table(:timeline_items) do
      add :object_ap_id, :text
    end

    execute("UPDATE timeline_items SET object_ap_id = ap_id WHERE activity_type = 'Create'")
    create index(:timeline_items, [:object_ap_id])

    drop unique_index(:remote_actors, [:username, :domain])
    create index(:remote_actors, [:username, :domain])
  end

  # The unique index comes back only while no two actors share a handle.
  def down do
    drop index(:remote_actors, [:username, :domain])
    create unique_index(:remote_actors, [:username, :domain])

    drop index(:timeline_items, [:object_ap_id])

    alter table(:timeline_items) do
      remove :object_ap_id
    end
  end
end
