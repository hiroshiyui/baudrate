defmodule Baudrate.Repo.Migrations.PushSubscriptionsBelongToASession do
  use Ecto.Migration

  # ADR 0099. A row from before says nothing about which sign-in made it, so it
  # cannot be told from one planted with a stolen cookie: all of them go, and a
  # member turns push on again.
  def up do
    execute "DELETE FROM push_subscriptions"

    alter table(:push_subscriptions) do
      add :user_session_id, references(:user_sessions, on_delete: :delete_all), null: false
    end

    # A session is one browser, and a browser has one subscription.
    create unique_index(:push_subscriptions, [:user_session_id])
  end

  def down do
    alter table(:push_subscriptions), do: remove(:user_session_id)
  end
end
