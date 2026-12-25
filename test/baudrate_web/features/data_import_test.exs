defmodule BaudrateWeb.Features.DataImportTest do
  use BaudrateWeb.FeatureCase, async: false

  alias Baudrate.Auth
  alias Baudrate.DataPortability.Import

  @moduletag :feature

  feature "a member imports a file from another site", %{session: session} do
    user = setup_user("user")

    path =
      Path.join(System.tmp_dir!(), "blocked_domains-#{System.unique_integer([:positive])}.csv")

    File.write!(path, "noise.example\nloud.example\n")
    on_exit(fn -> File.rm(path) end)

    session = session |> log_in_via_browser(user) |> visit("/profile/import")

    # Typed into the input, as `ComposerTest` does and explains.
    session |> find(Query.css(".data-import-file")) |> Wallaby.Element.set_value(path)

    session
    |> click(Query.css("#data-import-check"))
    |> assert_has(Query.css("#data-import-summary-mute_domain", text: "2"))
    |> click(Query.css("#data-import-start"))
    |> assert_has(Query.css("#data-import-status", text: "Running"))

    Import.run()

    session
    |> visit("/profile/import")
    |> assert_has(Query.css("#data-import-status", text: "Finished"))
    |> assert_has(Query.css("#data-import-count-done", text: "2"))

    assert Enum.sort(Auth.muted_domains(user)) == ["loud.example", "noise.example"]
  end
end
