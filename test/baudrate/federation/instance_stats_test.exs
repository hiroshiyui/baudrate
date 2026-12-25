defmodule Baudrate.Federation.InstanceStatsTest do
  use Baudrate.DataCase, async: true

  alias Baudrate.Federation.{InstanceStats, KeyStore, RemoteActor, RemoteActors}

  defp create_remote_actor(attrs) do
    uid = System.unique_integer([:positive])

    default = %{
      ap_id: "https://remote.example/users/actor-#{uid}",
      username: "actor_#{uid}",
      domain: "remote.example",
      public_key_pem: elem(KeyStore.generate_keypair(), 0),
      inbox: "https://remote.example/users/actor-#{uid}/inbox",
      actor_type: "Person",
      fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
    }

    {:ok, actor} =
      %RemoteActor{}
      |> RemoteActor.changeset(Map.merge(default, attrs))
      |> Repo.insert()

    actor
  end

  describe "paginate_instances/1" do
    test "returns empty list when no remote actors" do
      assert InstanceStats.paginate_instances().instances == []
    end

    test "returns per-domain stats" do
      create_remote_actor(%{domain: "alpha.example"})
      create_remote_actor(%{domain: "alpha.example"})
      create_remote_actor(%{domain: "beta.example"})

      %{instances: instances} = InstanceStats.paginate_instances()
      assert length(instances) == 2

      alpha = Enum.find(instances, &(&1.domain == "alpha.example"))
      beta = Enum.find(instances, &(&1.domain == "beta.example"))

      assert alpha.actor_count == 2
      assert beta.actor_count == 1
    end

    test "includes follower counts" do
      actor = create_remote_actor(%{domain: "gamma.example"})

      # Create a follower record
      Baudrate.Federation.create_follower(
        "https://local.example/ap/users/alice",
        actor,
        "https://gamma.example/activities/follow-#{System.unique_integer([:positive])}"
      )

      %{instances: instances} = InstanceStats.paginate_instances()
      gamma = Enum.find(instances, &(&1.domain == "gamma.example"))
      assert gamma.follower_count == 1
    end
  end

  test "pages the instances, most known actors first" do
    for n <- 1..51, do: create_remote_actor(%{domain: "d#{n}.example"})
    create_remote_actor(%{domain: "d51.example"})

    first = InstanceStats.paginate_instances()
    assert length(first.instances) == 50
    assert hd(first.instances).domain == "d51.example"
    assert first.total == 51
    assert [_one] = InstanceStats.paginate_instances(page: 2).instances
  end

  test "pages the accounts of one instance" do
    for _ <- 1..51, do: create_remote_actor(%{domain: "target.example"})
    create_remote_actor(%{domain: "other.example"})

    page = RemoteActors.paginate_actors_for_domain("target.example")
    assert %{total: 51, total_pages: 2} = page
    assert length(page.actors) == 50
    assert [last] = RemoteActors.paginate_actors_for_domain("target.example", page: 2).actors
    assert last.domain == "target.example"
  end
end
