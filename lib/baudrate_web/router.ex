defmodule BaudrateWeb.Router do
  @moduledoc """
  Router defining the request pipeline and route scopes.

  ## Route Structure

  Eight main scopes, each with different auth requirements:

    0. **Health** (`/health`) — API-only scope (no CSRF/session). Returns
       database connectivity status for load balancers and monitoring.

    0b. **Share Target** (`/share`) — CSRF-exempt browser pipeline for PWA
       Web Share Target. The OS sends a POST without a CSRF token when
       sharing text from another app. Authenticates via session cookie and
       redirects to `/articles/new` with pre-filled query params.

    1. **Public** (`/login`, `/setup`) — `live_session :public` with
       `:rate_limit_mount` and `:redirect_if_authenticated` hooks. `/setup`
       is outside any live_session and uses the `:setup` layout.

    2. **TOTP** (`/totp/*`) — `live_session :totp` with `:rate_limit_mount`
       and `:require_password_auth` hooks. For users who passed password auth
       but need TOTP verification/setup.

    3. **Session controller** (`/auth/*`) — POST-only endpoints for session
       mutations. Split into two scopes with separate rate-limit pipelines
       (`:rate_limit_login` for `/auth/session`, `:rate_limit_totp` for TOTP
       and WebAuthn).

    4. **Authenticated** (`/articles/new`, `/profile`, `/admin/verify`) —
       `live_session :authenticated` with `:rate_limit_mount` and
       `:require_auth` hooks. All pages requiring full authentication.
       Defined before public_browsable to ensure literal paths match
       before wildcard `:slug` patterns. `/admin/verify` is in this
       session (not `:admin`) to avoid redirect loops.

    4b. **Admin** (`/admin/*`) — `live_session :admin` with
       `:rate_limit_mount`, `:require_auth`, `:require_admin_or_moderator`,
       and `:require_admin_totp` hooks. Admin pages requiring periodic TOTP
       re-verification (sudo mode). Crossing from `:authenticated` to
       `:admin` forces a full page load, re-reading the cookie session
       for a fresh `admin_totp_verified_at` timestamp. Moderators pass
       through `:require_admin_totp` without re-verification.

    5. **Public browsable** (`/`, `/boards/:slug`, `/articles/:slug`) —
       `live_session :public_browsable` with `:rate_limit_mount` and
       `:optional_auth` hooks. Accessible to both guests and authenticated
       users. Private boards redirect guests to `/login`.

  ## Browser Pipeline

  All browser requests pass through:

      :accepts → :fetch_session → :fetch_live_flash → :put_root_layout →
      :protect_from_forgery → :put_secure_browser_headers (CSP, Permissions-Policy,
      X-Frame-Options) → SetLocale → EnsureSetup → RefreshSession
  """

  use BaudrateWeb, :router

  # The only inline script allowed is the root layout's theme bootstrap, by
  # hash (`BaudrateWeb.ThemeBootstrap`); everything else must come from 'self'.
  # `connect-src` names no `ws:`/`wss:` scheme: CSP3 'self' covers the
  # same-origin LiveView socket, and the bare schemes allowed one to any host.
  @content_security_policy "default-src 'self'; script-src 'self' #{BaudrateWeb.ThemeBootstrap.csp_source()}; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self'; connect-src 'self' blob:; worker-src 'self'; frame-src https://www.youtube-nocookie.com; frame-ancestors 'none'; form-action 'self'; base-uri 'self'; object-src 'none'"

  # Sobelow cannot read the policy from `@content_security_policy`.
  # sobelow_skip ["Config.CSP"]
  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {BaudrateWeb.Layouts, :root}
    plug :protect_from_forgery

    # NOTE: style-src 'unsafe-inline' is required because DaisyUI injects inline
    # styles for theme switching and component functionality. Removing it breaks
    # the UI. This is a known DaisyUI requirement and cannot be avoided without
    # replacing the CSS framework.
    plug :put_secure_browser_headers, %{
      "content-security-policy" => @content_security_policy,
      "permissions-policy" => "geolocation=(), microphone=(), camera=()",
      "referrer-policy" => "strict-origin-when-cross-origin",
      "x-frame-options" => "DENY"
    }

    plug BaudrateWeb.Plugs.SetLocale
    plug BaudrateWeb.Plugs.ClearTimeZone
    plug BaudrateWeb.Plugs.EnsureSetup
    plug BaudrateWeb.Plugs.SetTheme
    plug BaudrateWeb.Plugs.RefreshSession
  end

  pipeline :api do
    plug BaudrateWeb.Plugs.ApiHeaders
    plug :accepts, ["json"]
  end

  # Health check (no auth, no CSRF). Rate limited generously: it runs a
  # `SELECT 1` per request and was the only public route without a bucket, so
  # anyone could consume a pool connection per request. Load-balancer probes
  # come from a fixed address and stay well inside this.
  pipeline :rate_limit_health do
    plug BaudrateWeb.Plugs.RateLimit, action: :health
  end

  scope "/", BaudrateWeb do
    pipe_through [:api, :rate_limit_health]

    get "/health", HealthController, :check
  end

  pipeline :rate_limit_push do
    plug BaudrateWeb.Plugs.RateLimit, action: :push_subscription
  end

  # Push subscription API (requires browser session for CSRF + auth)
  scope "/api", BaudrateWeb do
    pipe_through [:browser, :rate_limit_push]

    post "/push-subscriptions", PushSubscriptionController, :create
    delete "/push-subscriptions", PushSubscriptionController, :delete
  end

  # Share target pipeline — identical to :browser but without CSRF protection.
  # The OS POST from PWA Web Share Target has no CSRF token.
  # Sobelow cannot read the policy from `@content_security_policy`.
  # sobelow_skip ["Config.CSRF", "Config.CSP"]
  pipeline :share_target do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {BaudrateWeb.Layouts, :root}

    plug :put_secure_browser_headers, %{
      "content-security-policy" => @content_security_policy,
      "permissions-policy" => "geolocation=(), microphone=(), camera=()",
      "referrer-policy" => "strict-origin-when-cross-origin",
      "x-frame-options" => "DENY"
    }

    # SetLocale first so a 429 from the rate limiter is rendered in the
    # visitor's language.
    plug BaudrateWeb.Plugs.SetLocale
    plug BaudrateWeb.Plugs.RateLimit, action: :share_target
    plug BaudrateWeb.Plugs.EnsureSetup
    plug BaudrateWeb.Plugs.SetTheme
    plug BaudrateWeb.Plugs.RefreshSession
  end

  # PWA Web Share Target (CSRF-exempt, OS sends POST without token)
  scope "/", BaudrateWeb do
    pipe_through :share_target
    post "/share", ShareTargetController, :create
  end

  pipeline :rate_limit_media do
    plug BaudrateWeb.Plugs.RateLimit, action: :media
  end

  # Media proxy — serves remote images from a local re-encoded copy so no
  # viewer's browser ever contacts a third-party host. Public (guests must be
  # able to render pages) but only reachable with a valid HMAC signature over a
  # URL this instance itself emitted. See `Baudrate.Media.Proxy`.
  scope "/media", BaudrateWeb do
    pipe_through [:rate_limit_media, BaudrateWeb.Plugs.ApiHeaders]

    get "/:sig/:encoded", MediaController, :show
  end

  pipeline :activity_pub do
    plug BaudrateWeb.Plugs.ApiHeaders
    plug BaudrateWeb.Plugs.RateLimit, action: :activity_pub
    plug BaudrateWeb.Plugs.CORS
    plug BaudrateWeb.Plugs.AuthorizedFetch
  end

  pipeline :activity_pub_inbox do
    plug BaudrateWeb.Plugs.ApiHeaders
    plug BaudrateWeb.Plugs.RateLimit, action: :activity_pub
    plug BaudrateWeb.Plugs.RequireAPContentType
    plug BaudrateWeb.Plugs.CacheBody
    plug BaudrateWeb.Plugs.VerifyHTTPSignature
    plug BaudrateWeb.Plugs.RateLimitDomain
  end

  pipeline :rate_limit_login do
    plug BaudrateWeb.Plugs.RateLimit, action: :login
  end

  pipeline :rate_limit_totp do
    plug BaudrateWeb.Plugs.RateLimit, action: :totp
  end

  # ActivityPub / Federation (content-negotiated, no session)
  scope "/.well-known", BaudrateWeb do
    pipe_through :activity_pub

    get "/webfinger", ActivityPubController, :webfinger
    get "/nodeinfo", ActivityPubController, :nodeinfo_redirect
  end

  scope "/nodeinfo", BaudrateWeb do
    pipe_through :activity_pub

    get "/2.0", ActivityPubController, :nodeinfo
    get "/2.1", ActivityPubController, :nodeinfo
  end

  scope "/ap", BaudrateWeb do
    pipe_through :activity_pub

    match :options, "/*path", ActivityPubController, :options_preflight
    get "/users/:username", ActivityPubController, :user_actor
    get "/users/:username/outbox", ActivityPubController, :user_outbox
    get "/users/:username/followers", ActivityPubController, :user_followers
    get "/users/:username/following", ActivityPubController, :user_following
    get "/boards", ActivityPubController, :boards_index
    get "/boards/:slug", ActivityPubController, :board_actor
    get "/boards/:slug/outbox", ActivityPubController, :board_outbox
    get "/boards/:slug/followers", ActivityPubController, :board_followers
    get "/boards/:slug/following", ActivityPubController, :board_following
    get "/site", ActivityPubController, :site_actor
    get "/site/outbox", ActivityPubController, :site_outbox
    get "/site/followers", ActivityPubController, :site_followers
    get "/articles/:slug", ActivityPubController, :article
    get "/articles/:slug/replies", ActivityPubController, :article_replies
    get "/comments/:id", ActivityPubController, :comment
    get "/polls/:id", ActivityPubController, :poll
    get "/quote_authorizations/:id", ActivityPubController, :quote_authorization
    get "/search", ActivityPubController, :search
  end

  scope "/ap", BaudrateWeb do
    pipe_through :activity_pub_inbox

    post "/inbox", ActivityPubController, :shared_inbox
    # The site actor advertises its own inbox; it resolves the target from the
    # activity exactly as the shared inbox does.
    post "/site/inbox", ActivityPubController, :shared_inbox
    post "/users/:username/inbox", ActivityPubController, :user_inbox
    post "/boards/:slug/inbox", ActivityPubController, :board_inbox
  end

  # Syndication feeds (RSS 2.0 / Atom 1.0)
  pipeline :feeds do
    plug BaudrateWeb.Plugs.ApiHeaders
    plug BaudrateWeb.Plugs.RateLimit, action: :feeds
  end

  scope "/feeds", BaudrateWeb do
    pipe_through :feeds

    get "/rss", SyndicationFeedController, :site_rss
    get "/atom", SyndicationFeedController, :site_atom
    get "/boards/:slug/rss", SyndicationFeedController, :board_rss
    get "/boards/:slug/atom", SyndicationFeedController, :board_atom
    get "/users/:username/rss", SyndicationFeedController, :user_rss
    get "/users/:username/atom", SyndicationFeedController, :user_atom
    get "/tags/:tag/rss", SyndicationFeedController, :tag_rss
    get "/tags/:tag/atom", SyndicationFeedController, :tag_atom
  end

  # What this instance tells a crawler, before it reads a page (ADR 0057).
  # `robots.txt` is a route rather than a file in priv/static because the
  # `Sitemap:` directive takes an absolute URL, which a file cannot know.
  pipeline :crawlers do
    plug BaudrateWeb.Plugs.ApiHeaders
    plug BaudrateWeb.Plugs.RateLimit, action: :sitemap
  end

  pipeline :remote_follow do
    plug BaudrateWeb.Plugs.RateLimit, action: :remote_follow
  end

  scope "/", BaudrateWeb do
    pipe_through :crawlers

    get "/robots.txt", SitemapController, :robots
    get "/sitemap.xml", SitemapController, :index
    get "/sitemap/:name", SitemapController, :child
  end

  # A revoked session's pages are sent to `/login`; this drops its stale
  # `live_socket_id` from the cookie first, so the sign-in page's socket is
  # not closed by the revocation's delayed "disconnect".
  pipeline :forget_revoked_session do
    plug BaudrateWeb.Plugs.ForgetRevokedSession
  end

  # Public (redirect if already authenticated)
  scope "/", BaudrateWeb do
    pipe_through [:browser, :forget_revoked_session]

    live_session :public,
      layout: {BaudrateWeb.Layouts, :app},
      on_mount: [
        {BaudrateWeb.AuthHooks, :rate_limit_mount},
        {BaudrateWeb.AuthHooks, :redirect_if_authenticated}
      ] do
      live "/login", LoginLive
      live "/register", RegisterLive
      live "/password-reset", PasswordResetLive
    end

    # Redeeming an admin-issued recovery link (ADR 0058) deliberately sits
    # outside `:public`: `:redirect_if_authenticated` would bounce a member who
    # still has a session on some device, which is precisely the person being
    # handed one. `:optional_auth` is what attaches the page-metadata hook that
    # `noindex` depends on, and the token is in the path — a page that names
    # itself canonically would publish it.
    live_session :recovery,
      layout: {BaudrateWeb.Layouts, :app},
      on_mount: [
        {BaudrateWeb.AuthHooks, :rate_limit_mount},
        {BaudrateWeb.AuthHooks, :optional_auth}
      ] do
      live "/account-reset/:token", AccountResetLive
    end

    live "/setup", SetupLive
  end

  # TOTP pages (require password auth only)
  scope "/totp", BaudrateWeb do
    pipe_through :browser

    live_session :totp,
      layout: {BaudrateWeb.Layouts, :app},
      on_mount: [
        {BaudrateWeb.AuthHooks, :rate_limit_mount},
        {BaudrateWeb.AuthHooks, :require_password_auth}
      ] do
      live "/verify", TotpVerifyLive
      live "/setup", TotpSetupLive
      live "/recovery", RecoveryCodeVerifyLive
    end
  end

  # Session controller routes (POST endpoints for session mutations)
  scope "/auth", BaudrateWeb do
    pipe_through [:browser, :rate_limit_login]

    post "/session", SessionController, :create
  end

  scope "/auth", BaudrateWeb do
    pipe_through [:browser, :rate_limit_totp]

    post "/totp-verify", SessionController, :totp_verify
    post "/webauthn-verify", SessionController, :webauthn_verify
    post "/totp-enable", SessionController, :totp_enable
    post "/totp-reset", SessionController, :totp_reset
    post "/recovery-verify", SessionController, :recovery_verify
    post "/ack-recovery-codes", SessionController, :ack_recovery_codes
    post "/admin-totp-verify", SessionController, :admin_totp_verify
    post "/webauthn-register", SessionController, :webauthn_register
    post "/admin-webauthn-verify", SessionController, :admin_webauthn_verify
  end

  pipeline :rate_limit_locale do
    plug BaudrateWeb.Plugs.RateLimit, action: :locale
  end

  # The footer language switcher. A plain form POST, so it works with
  # scripting off; CSRF comes from `:protect_from_forgery` in `:browser`.
  scope "/", BaudrateWeb do
    pipe_through [:browser, :rate_limit_locale]

    post "/locale", LocaleController, :update
  end

  pipeline :rate_limit_data_export_download do
    plug BaudrateWeb.Plugs.RateLimit, action: :data_export_download
  end

  # Data export download (ADR 0023). A single-use token from DataExportLive,
  # checked alongside Fetch Metadata and the session in ExportController. The
  # per-IP limit runs before the session and database lookups.
  scope "/exports", BaudrateWeb do
    pipe_through [:rate_limit_data_export_download, :browser]

    post "/:id/download", ExportController, :download
  end

  # Direct-message images (ADR 0071): served only after a participant check
  # in DmImageController, never by their path under /uploads.
  scope "/messages/images", BaudrateWeb do
    pipe_through :browser

    get "/:id", DmImageController, :show
  end

  # Authenticated routes (defined before public_browsable to ensure literal
  # paths like /articles/new match before wildcard /articles/:slug)
  scope "/", BaudrateWeb do
    pipe_through :browser

    live_session :authenticated,
      layout: {BaudrateWeb.Layouts, :app},
      on_mount: [
        {BaudrateWeb.AuthHooks, :rate_limit_mount},
        {BaudrateWeb.AuthHooks, :require_auth}
      ] do
      live "/boards/:slug/follows", BoardFollowsLive
      live "/boards/:slug/articles/new", ArticleNewLive
      live "/articles/new", ArticleNewLive
      live "/welcome", WelcomeLive
      live "/articles/:slug/edit", ArticleEditLive
      live "/profile", ProfileLive
      live "/profile/security", ProfileSecurityLive
      live "/profile/notifications", ProfileNotificationsLive
      live "/profile/privacy", ProfilePrivacyLive
      live "/profile/account", ProfileAccountLive
      live "/profile/totp-reset", TotpResetLive
      live "/profile/password", PasswordChangeLive
      live "/profile/export", DataExportLive
      live "/profile/import", DataImportLive
      live "/profile/move", AccountMigrationLive
      live "/profile/recovery-codes", RecoveryCodesLive
      live "/admin/verify", AdminTotpVerifyLive
      live "/drafts", DraftsLive
      live "/invites", UserInvitesLive
      live "/messages", ConversationsLive
      live "/messages/new", ConversationLive
      live "/messages/:id", ConversationLive
      live "/notifications", NotificationsLive
      live "/following", FollowingLive
      live "/followers", FollowersLive
      live "/watching", WatchingLive
      live "/timeline", TimelineLive
      live "/bookmarks", BookmarksLive
      # Board moderators are ordinary members, so their report queue lives
      # outside /admin; the LiveView scopes it to the boards they moderate.
      live "/moderation", ModerationLive
      # Posts waiting for review (ADR 0065), for the same people: the page
      # scopes itself to what each reviewer could approve.
      live "/moderation/held", HeldPostsLive
    end

    # Admin routes — separate live_session for TOTP re-verification (sudo mode).
    # Crossing from :authenticated to :admin forces a full page load, re-reading
    # the cookie session for a fresh admin_totp_verified_at timestamp.
    live_session :admin,
      layout: {BaudrateWeb.Layouts, :app},
      on_mount: [
        {BaudrateWeb.AuthHooks, :rate_limit_mount},
        {BaudrateWeb.AuthHooks, :require_auth},
        {BaudrateWeb.AuthHooks, :require_admin_or_moderator},
        {BaudrateWeb.AuthHooks, :require_admin_totp}
      ] do
      live "/admin/settings", Admin.SettingsLive
      live "/admin/announcements", Admin.AnnouncementsLive
      live "/admin/rules", Admin.RulesLive
      live "/admin/pending-users", Admin.PendingUsersLive
      live "/admin", Admin.DashboardLive
      live "/admin/federation", Admin.FederationLive
      live "/admin/federation/delivery", Admin.DeliveryLive
      live "/admin/federation/instances/:domain", Admin.InstanceDetailLive
      live "/admin/moderation", Admin.ModerationLive
      live "/admin/boards", Admin.BoardsLive
      live "/admin/users", Admin.UsersLive
      live "/admin/users/:id", Admin.UserDetailLive
      live "/admin/moderation-log", Admin.ModerationLogLive
      live "/admin/invites", Admin.InvitesLive
      live "/admin/login-attempts", Admin.LoginAttemptsLive
      live "/admin/ip-bans", Admin.IpBansLive
      live "/admin/filters", Admin.FiltersLive
      live "/admin/data-exports", Admin.DataExportsLive
      live "/admin/bots", Admin.BotsLive
    end

    delete "/logout", SessionController, :delete
    post "/account/deletion-requested", SessionController, :deletion_requested
  end

  # Handle redirect — Mastodon and other AP implementations use the actor `url`
  # field for profile links, which follows the /@username convention.
  scope "/", BaudrateWeb do
    pipe_through :browser

    get "/@:handle", HandleRedirectController, :show

    # The signed-in member's own profile.
    get "/me", MeController, :show

    # The personal stream moved from /feed to /timeline; members bookmark it.
    get "/feed", PageController, :feed_redirect

    # The service worker's offline fallback (ADR 0059). Reachable directly so
    # it can be precached, and so it can be looked at without pulling the
    # network cable.
    get "/offline", PageController, :offline
  end

  # "Follow from your instance" — a plain form post, so it works with
  # scripting off, and so the per-IP limiter has a plug to hang on. Each
  # submission makes this instance fetch a WebFinger document from a domain
  # the visitor named; `RateLimits.check_remote_follow_domain/1` is the other
  # half, keyed on that domain rather than on who asked.
  scope "/", BaudrateWeb do
    pipe_through [:browser, :remote_follow]

    post "/remote-follow", RemoteFollowController, :create
  end

  # Public browsable routes (accessible to guests and authenticated users)
  scope "/", BaudrateWeb do
    pipe_through [BaudrateWeb.Plugs.ArticleApContentNeg, :browser]

    live_session :public_browsable,
      layout: {BaudrateWeb.Layouts, :app},
      on_mount: [
        {BaudrateWeb.AuthHooks, :rate_limit_mount},
        {BaudrateWeb.AuthHooks, :optional_auth},
        # After :optional_auth, so `current_user` is set and the shared event
        # hooks it attaches answer first.
        BaudrateWeb.GuestEventGuard
      ] do
      live "/", HomeLive
      live "/search", SearchLive
      # The policy documents are readable by guests, and by signed-in members:
      # `live_session :public` would redirect the latter away.
      live "/terms", PolicyLive, :terms
      live "/rules", PolicyLive, :rules
      live "/privacy", PolicyLive, :privacy
      live "/users/:username", UserProfileLive
      live "/users/:username/articles", UserContentLive, :articles
      live "/users/:username/comments", UserContentLive, :comments
      live "/boards/:slug", BoardLive
      live "/articles/:slug", ArticleLive
      live "/articles/:slug/history", ArticleHistoryLive
      live "/comments/:id", CommentPermalinkLive
      live "/comments/:id/history", CommentHistoryLive
      live "/tags/:tag", TagLive
    end
  end

  # Enable LiveDashboard in development
  if Application.compile_env(:baudrate, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: BaudrateWeb.Telemetry
    end
  end
end
