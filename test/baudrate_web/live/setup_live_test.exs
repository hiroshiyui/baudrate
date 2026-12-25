defmodule BaudrateWeb.SetupLiveTest do
  use BaudrateWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  describe "setup wizard" do
    test "mounts on step 1 (database)", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/setup")
      assert html =~ "Initial Setup"
      assert html =~ "Database Connection"
      assert html =~ "Connected"
      assert has_element?(view, "button", "Next")
    end

    test "can navigate from database to site name step", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")

      html = view |> element("button", "Next") |> render_click()
      assert html =~ "Site Name"
      assert html =~ "Choose a name for your application"
    end

    test "can navigate back from site name to database", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")

      view |> element("button", "Next") |> render_click()
      html = view |> element("button", "Back") |> render_click()
      assert html =~ "Database Connection"
    end

    test "validates site name is required", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")

      view |> element("button", "Next") |> render_click()

      html =
        view
        |> form("form", site: %{site_name: ""})
        |> render_submit()

      assert html =~ "can&#39;t be blank"
    end

    test "can save site name and proceed to admin step", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")

      view |> element("button", "Next") |> render_click()

      html =
        view
        |> form("form", site: %{site_name: "My App"})
        |> render_submit()

      assert html =~ "Admin Account"
      assert html =~ "Create the administrator account"
    end

    test "shows password strength indicators", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")

      # Navigate to admin step
      view |> element("button", "Next") |> render_click()
      view |> form("form", site: %{site_name: "My App"}) |> render_submit()

      # Type a password with some criteria met
      html =
        view
        |> form("form",
          admin: %{username: "admin", password: "Test1!", password_confirmation: ""}
        )
        |> render_change()

      assert html =~ "Password requirements:"
      assert html =~ "At least 12 characters"
      assert html =~ "Contains a lowercase letter"
      assert html =~ "Contains an uppercase letter"
      assert html =~ "Contains a digit"
      assert html =~ "Contains a special character"
    end

    test "validates admin form errors", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")

      # Navigate to admin step
      view |> element("button", "Next") |> render_click()
      view |> form("form", site: %{site_name: "My App"}) |> render_submit()

      # Submit with invalid data
      html =
        view
        |> form("form", admin: %{username: "", password: "short", password_confirmation: "short"})
        |> render_submit()

      assert html =~ "can&#39;t be blank"
    end

    test "completes setup and shows recovery codes", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")

      # Step 1 -> Step 2
      view |> element("button", "Next") |> render_click()

      # Step 2 -> Step 3
      view |> form("form", site: %{site_name: "My App"}) |> render_submit()

      # Complete setup -> shows recovery codes
      html =
        view
        |> form("form",
          admin: %{
            username: "admin_user",
            password: "SecurePass1!xyz",
            password_confirmation: "SecurePass1!xyz"
          }
        )
        |> render_submit()

      assert html =~ "Recovery Codes"
      assert html =~ "Save these recovery codes"

      # Acknowledge codes -> redirect to /
      view |> render_click("ack_codes")
      flash = assert_redirect(view, "/")
      assert flash["info"] =~ "Setup completed successfully"
    end

    test "can navigate back from admin to site name", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")

      view |> element("button", "Next") |> render_click()
      view |> form("form", site: %{site_name: "My App"}) |> render_submit()

      html = view |> element("button", "Back") |> render_click()
      assert html =~ "Site Name"
    end

    test "retry button re-checks database", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/setup")

      html = view |> element("button", "Retry") |> render_click()
      assert html =~ "Connected"
    end
  end

  describe "installation key" do
    setup do
      on_exit(fn -> Application.delete_env(:baudrate, :installation_key) end)
    end

    test "wizard starts at :database when key is not configured", %{conn: conn} do
      Application.delete_env(:baudrate, :installation_key)

      {:ok, _view, html} = live(conn, ~p"/setup")
      assert html =~ "Database Connection"
      refute html =~ "Installation Key"
    end

    test "wizard starts at :verify_key when key is configured", %{conn: conn} do
      Application.put_env(:baudrate, :installation_key, "test-secret-key-123")

      {:ok, _view, html} = live(conn, ~p"/setup")
      assert html =~ "Installation Key"
      assert html =~ "Enter the installation key to proceed with setup."
      refute html =~ "Database Connection"
    end

    test "shows Verification step in steps indicator when key is required", %{conn: conn} do
      Application.put_env(:baudrate, :installation_key, "test-secret-key-123")

      {:ok, _view, html} = live(conn, ~p"/setup")
      assert html =~ "Verification"
    end

    test "does not show Verification step when key is not required", %{conn: conn} do
      Application.delete_env(:baudrate, :installation_key)

      {:ok, _view, html} = live(conn, ~p"/setup")
      refute html =~ "Verification"
    end

    test "correct key advances to :database step", %{conn: conn} do
      Application.put_env(:baudrate, :installation_key, "correct-key-abc")

      {:ok, view, _html} = live(conn, ~p"/setup")

      html =
        view
        |> form("form", key: %{installation_key: "correct-key-abc"})
        |> render_submit()

      assert html =~ "Database Connection"
      refute html =~ "Invalid installation key"
    end

    test "wrong key shows error and stays on :verify_key", %{conn: conn} do
      Application.put_env(:baudrate, :installation_key, "correct-key-abc")

      {:ok, view, _html} = live(conn, ~p"/setup")

      html =
        view
        |> form("form", key: %{installation_key: "wrong-key"})
        |> render_submit()

      assert html =~ "Invalid installation key."
      assert html =~ "Installation Key"
      refute html =~ "Database Connection"
    end

    test "lockout after 3 failed attempts", %{conn: conn} do
      Application.put_env(:baudrate, :installation_key, "correct-key-abc")

      {:ok, view, _html} = live(conn, ~p"/setup")

      # Attempt 1
      view
      |> form("form", key: %{installation_key: "wrong1"})
      |> render_submit()

      # Attempt 2
      view
      |> form("form", key: %{installation_key: "wrong2"})
      |> render_submit()

      # Attempt 3 — triggers lockout
      html =
        view
        |> form("form", key: %{installation_key: "wrong3"})
        |> render_submit()

      assert html =~ "Invalid installation key."

      # Attempt 4 — should show lockout message
      html =
        view
        |> form("form", key: %{installation_key: "correct-key-abc"})
        |> render_submit()

      assert html =~ "Too many attempts. Please wait before trying again."
      refute html =~ "Database Connection"
    end

    test "cannot skip the key gate by pushing complete_setup directly", %{conn: conn} do
      # A LiveView client can push any event regardless of the rendered step,
      # so the gate must live in the handler. Without it, any visitor to a
      # freshly deployed instance could claim the admin account without ever
      # knowing INSTALLATION_KEY.
      Application.put_env(:baudrate, :installation_key, "correct-key-abc")

      {:ok, view, _html} = live(conn, ~p"/setup")

      html =
        render_click(view, "complete_setup", %{
          "admin" => %{
            "username" => "sneakyadmin",
            "password" => "Password123!x",
            "password_confirmation" => "Password123!x"
          }
        })

      assert html =~ "Invalid installation key."
      refute Baudrate.Setup.setup_completed?()
      refute Baudrate.Repo.get_by(Baudrate.Setup.User, username: "sneakyadmin")
    end

    test "until the key is given, no other step answers", %{conn: conn} do
      Application.put_env(:baudrate, :installation_key, "correct-key-abc")
      {:ok, view, _html} = live(conn, ~p"/setup")

      for event <- ~w(check_database next_from_database back_to_site_name ack_codes),
          do: assert(render_hook(view, event, %{}) =~ "Installation Key")

      render_hook(view, "save_site_name", %{"site" => %{"site_name" => "Mine"}})
      assert has_element?(view, "#setup-verify-key-title")
    end

    test "the button comes back when the wait is over", %{conn: conn} do
      Application.put_env(:baudrate, :installation_key, "correct-key-abc")
      {:ok, view, _html} = live(conn, ~p"/setup")

      for _ <- 1..3, do: view |> form("form", key: %{installation_key: "no"}) |> render_submit()
      assert has_element?(view, "button[type=submit][disabled]")

      send(view.pid, :unlock_key)
      refute has_element?(view, "button[type=submit][disabled]")
      html = view |> form("form", key: %{installation_key: "correct-key-abc"}) |> render_submit()
      assert html =~ "Database Connection"
    end

    test "verify_key does not crash when no key is configured", %{conn: conn} do
      # `Plug.Crypto.secure_compare/2` is guarded on two binaries, so comparing
      # against a nil configured key used to raise a FunctionClauseError —
      # reachable by pushing the event directly over the socket.
      Application.delete_env(:baudrate, :installation_key)

      {:ok, view, _html} = live(conn, ~p"/setup")

      render_click(view, "verify_key", %{"key" => %{"installation_key" => "anything"}})
      assert render(view) =~ "Database Connection"
    end

    test "verify_key ignores a malformed payload", %{conn: conn} do
      Application.put_env(:baudrate, :installation_key, "correct-key-abc")

      {:ok, view, _html} = live(conn, ~p"/setup")

      render_click(view, "verify_key", %{})
      assert render(view) =~ "Installation Key"
    end
  end

  describe "setup lock (enforced key missing)" do
    setup do
      on_exit(fn ->
        Application.delete_env(:baudrate, :installation_key)
        Application.delete_env(:baudrate, :installation_key_enforced?)
      end)

      :ok
    end

    test "browser routes answer 503 while setup is incomplete and no key is set", %{conn: conn} do
      Application.delete_env(:baudrate, :installation_key)
      Application.put_env(:baudrate, :installation_key_enforced?, true)

      for path <- ["/setup", "/", "/login"] do
        conn = get(Phoenix.ConnTest.build_conn(), path)
        assert conn.status == 503
        assert conn.halted
        assert conn.resp_body =~ "Setup is locked"
      end

      _ = conn
    end

    test "the LiveView refuses to mount independently of the plug" do
      # The plug pipeline does not run for the LiveView websocket, so `mount/3`
      # carries its own gate. Called directly here because the plug halts the
      # dead render before `live/2` can reach the LiveView at all.
      Application.delete_env(:baudrate, :installation_key)
      Application.put_env(:baudrate, :installation_key_enforced?, true)

      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}

      assert {:ok, %Phoenix.LiveView.Socket{redirected: {:redirect, %{to: "/"}}}} =
               BaudrateWeb.SetupLive.mount(%{}, %{}, socket)
    end

    test "a configured key unlocks the wizard", %{conn: conn} do
      Application.put_env(:baudrate, :installation_key, "correct-key-abc")
      Application.put_env(:baudrate, :installation_key_enforced?, true)

      {:ok, _view, html} = live(conn, ~p"/setup")
      assert html =~ "Installation Key"
    end

    test "an install that finished setup is unaffected by a removed key", %{conn: conn} do
      # doc/sysop.md has always told operators to delete the key after setup;
      # the lock must only cover the pre-setup window.
      Application.delete_env(:baudrate, :installation_key)
      Application.put_env(:baudrate, :installation_key_enforced?, true)

      {:ok, _} =
        Baudrate.Setup.complete_setup("Locked Site", %{
          "username" => "lockadmin",
          "password" => "Password123!x",
          "password_confirmation" => "Password123!x"
        })

      conn = get(conn, "/")
      refute conn.status == 503
    end
  end

  describe "complete_setup context guard" do
    test "refuses to run once setup is already completed" do
      assert {:ok, _} =
               Baudrate.Setup.complete_setup("First Site", %{
                 "username" => "firstadmin",
                 "password" => "Password123!x",
                 "password_confirmation" => "Password123!x"
               })

      assert {:error, :setup, :already_completed, _} =
               Baudrate.Setup.complete_setup("Second Site", %{
                 "username" => "secondadmin",
                 "password" => "Password123!x",
                 "password_confirmation" => "Password123!x"
               })

      refute Baudrate.Repo.get_by(Baudrate.Setup.User, username: "secondadmin")
    end
  end

  describe "accessibility" do
    setup do
      on_exit(fn -> Application.delete_env(:baudrate, :installation_key) end)
    end

    test "marks the current step in the steps indicator", %{conn: conn} do
      Application.delete_env(:baudrate, :installation_key)

      {:ok, view, _html} = live(conn, ~p"/setup")

      assert has_element?(view, ~s(#setup-steps[aria-label="Setup progress"]))
      assert has_element?(view, ~s(#setup-step-indicator-database[aria-current="step"]))
      refute has_element?(view, "#setup-step-indicator-site-name[aria-current]")
    end

    test "wrong installation key links the error to the input", %{conn: conn} do
      Application.put_env(:baudrate, :installation_key, "correct-key-abc")

      {:ok, view, _html} = live(conn, ~p"/setup")
      refute has_element?(view, "#setup-installation-key[aria-describedby]")

      view
      |> form("form", key: %{installation_key: "wrong-key"})
      |> render_submit()

      assert has_element?(
               view,
               ~s(#setup-installation-key[aria-invalid="true"][aria-describedby="setup-key-error"])
             )

      assert has_element?(view, ~s(#setup-key-error[role="alert"]))
    end

    test "moves focus to the new step heading on step change", %{conn: conn} do
      Application.delete_env(:baudrate, :installation_key)

      {:ok, view, _html} = live(conn, ~p"/setup")
      view |> element("button", "Next") |> render_click()

      assert_push_event(view, "focus", %{id: "setup-site-name-title"})
    end
  end
end
