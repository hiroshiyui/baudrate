defmodule Baudrate.Setup.RolePermissionTest do
  use Baudrate.DataCase, async: true

  alias Baudrate.Setup.{Permission, Role, RolePermission}

  # The seeded roles are committed before the suite (test_helper.exs), so the
  # fixture uses names of its own.
  setup do
    role =
      Repo.insert!(%Role{
        name: "role_#{System.unique_integer([:positive])}",
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second),
        updated_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    permission =
      Repo.insert!(%Permission{
        name: "test.permission_#{System.unique_integer([:positive])}",
        inserted_at: DateTime.utc_now() |> DateTime.truncate(:second),
        updated_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })

    %{role: role, permission: permission}
  end

  describe "changeset/2" do
    test "valid changeset with role_id and permission_id", %{role: role, permission: permission} do
      changeset =
        RolePermission.changeset(%RolePermission{}, %{
          role_id: role.id,
          permission_id: permission.id
        })

      assert changeset.valid?
    end

    test "requires role_id" do
      changeset = RolePermission.changeset(%RolePermission{}, %{permission_id: 1})
      assert %{role_id: ["can't be blank"]} = errors_on(changeset)
    end

    test "requires permission_id" do
      changeset = RolePermission.changeset(%RolePermission{}, %{role_id: 1})
      assert %{permission_id: ["can't be blank"]} = errors_on(changeset)
    end

    test "enforces unique role_id + permission_id constraint", %{
      role: role,
      permission: permission
    } do
      {:ok, _} =
        Repo.insert(
          RolePermission.changeset(%RolePermission{}, %{
            role_id: role.id,
            permission_id: permission.id
          })
        )

      {:error, changeset} =
        Repo.insert(
          RolePermission.changeset(%RolePermission{}, %{
            role_id: role.id,
            permission_id: permission.id
          })
        )

      assert %{role_id: ["has already been taken"]} = errors_on(changeset)
    end

    # Each test breaks exactly one foreign key: with both missing, PostgreSQL
    # reports whichever constraint it checks first, in no guaranteed order.
    test "enforces role foreign key constraint", %{permission: permission} do
      {:error, changeset} =
        Repo.insert(
          RolePermission.changeset(%RolePermission{}, %{
            role_id: 0,
            permission_id: permission.id
          })
        )

      assert %{role: ["does not exist"]} = errors_on(changeset)
    end

    test "enforces permission foreign key constraint", %{role: role} do
      {:error, changeset} =
        Repo.insert(
          RolePermission.changeset(%RolePermission{}, %{role_id: role.id, permission_id: 0})
        )

      assert %{permission: ["does not exist"]} = errors_on(changeset)
    end
  end
end
