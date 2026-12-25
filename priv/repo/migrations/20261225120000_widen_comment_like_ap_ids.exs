defmodule Baudrate.Repo.Migrations.WidenCommentLikeApIds do
  use Ecto.Migration

  # An activity id may be 2048 bytes; `:string` is varchar(255), so a comment
  # like with a longer one raised. The other like and boost tables use text.
  def up do
    alter table(:comment_likes), do: modify(:ap_id, :text)
  end

  # Not narrowed again: rows may hold values that no longer fit.
  def down, do: :ok
end
