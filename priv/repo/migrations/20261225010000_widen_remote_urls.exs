defmodule Baudrate.Repo.Migrations.WidenRemoteUrls do
  use Ecto.Migration

  # `:string` is varchar(255); a longer link, common once CJK is
  # percent-encoded, made the insert raise. Raising a varchar limit changes
  # only the catalogue: no table rewrite.
  def up do
    alter table(:articles), do: modify(:url, :string, size: 2048)
    alter table(:comments), do: modify(:url, :string, size: 2048)

    alter table(:remote_actors) do
      modify :url, :string, size: 2048
      modify :moved_to_ap_id, :string, size: 2048
    end

    # `alsoKnownAs` entries are the same kind of address, in an array.
    execute "ALTER TABLE remote_actors ALTER COLUMN also_known_as TYPE varchar(2048)[]"
    execute "ALTER TABLE users ALTER COLUMN also_known_as TYPE varchar(2048)[]"
  end

  # Not narrowed again: rows may hold values that no longer fit.
  def down, do: :ok
end
