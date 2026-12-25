defmodule BaudrateWeb.Features.LayoutTest do
  @moduledoc """
  Checks rendered layout in the default themes (Aqua light and dark) and the
  text mode pair (ADR 0105) at a narrow and a desktop width: no page scrolls
  sideways, every dropdown menu opens inside the viewport with each item
  reachable, and text and form controls have WCAG AA contrast.

  The narrow width is Firefox's minimum window, 500 px (a 488 px viewport):
  Firefox refuses anything smaller, whatever the window size, pixel ratio or
  flags. It is below Tailwind's first breakpoint (640 px), so it renders the
  phone layout, though a 360 px phone has less room still.

  Pixel screenshots break with every browser update, so these are geometric
  assertions instead, aimed at the layout bugs that shipped: a long
  unbreakable token widening the page (the grid track blowout in CLAUDE.md),
  and the Aqua themes clipping card menus so most timeline item actions could not
  be clicked (v1.19.1). An item is reachable when `elementFromPoint` at its
  centre lands inside the menu, which fails for clipped and covered items
  alike.
  """

  use BaudrateWeb.FeatureCase, async: false

  @moduletag :feature
  # Each crawl checks every page in two themes at two widths. The pairs are
  # separate features so that they can run side by side in two partitions.
  @moduletag timeout: 600_000

  alias Baudrate.{Content, Federation, Messaging, Repo}
  alias Baudrate.Federation.RemoteActor

  @aqua [{"light", "aquaosx"}, {"dark", "aquaosxdark"}]
  @textmode [{"light", "textmode"}, {"dark", "textmodedark"}]
  @sizes [narrow: {500, 844}, desktop: {1280, 900}]

  # Returns the page's horizontal overflow, naming the innermost elements that
  # stick out (elements inside a scrolling or clipping container are allowed).
  @overflow """
  const vw = document.documentElement.clientWidth;
  const describe = (el) => el.tagName.toLowerCase() + (el.id ? "#" + el.id : "") +
    (typeof el.className === "string" && el.className.trim() ? "." + el.className.trim().split(/\\s+/).slice(0, 2).join(".") : "");
  if (document.documentElement.scrollWidth <= vw + 1) return [];
  const contained = (el) => {
    for (let p = el.parentElement; p && p !== document.body; p = p.parentElement) {
      if (["auto", "scroll", "hidden", "clip"].includes(getComputedStyle(p).overflowX)) return true;
    }
    return false;
  };
  // An element sticks out when its box does, or when its content overflows a
  // box that shows it (text in a narrow box does not widen the box itself).
  const sticksOut = [...document.body.querySelectorAll("*")].filter((el) => {
    if (contained(el)) return false;
    const r = el.getBoundingClientRect();
    if (r.width > 0 && r.right > vw + 1) return true;
    return getComputedStyle(el).overflowX === "visible" && el.scrollWidth > el.clientWidth + 1 &&
      r.left + el.scrollWidth > vw + 1;
  });
  const innermost = sticksOut.filter((el) => !sticksOut.some((o) => o !== el && el.contains(o)));
  return ["page is " + document.documentElement.scrollWidth + "px wide in a " + vw + "px window: " +
    innermost.slice(0, 4).map(describe).join(", ")];
  """

  # WCAG contrast as rendered: text (1.4.3), placeholders, and the edge of each
  # form control (1.4.11). Colours go through a canvas, which resolves oklch and
  # color-mix. Text over a gradient is skipped; the Aqua gel buttons have their
  # ratios worked out in the stylesheet.
  @contrast """
  const canvas = document.createElement("canvas");
  canvas.width = canvas.height = 1;
  const pen = canvas.getContext("2d", {willReadFrequently: true});
  const seen = {};
  const rgba = (colour) => {
    if (!seen[colour]) {
      pen.clearRect(0, 0, 1, 1);
      pen.fillStyle = colour;
      pen.fillRect(0, 0, 1, 1);
      const d = pen.getImageData(0, 0, 1, 1).data;
      seen[colour] = [d[0], d[1], d[2], d[3] / 255];
    }
    return seen[colour];
  };
  const blend = (top, under, alpha) => [0, 1, 2].map((i) => top[i] * alpha + under[i] * (1 - alpha));
  const luminance = (c) => {
    const [r, g, b] = c.map((v) => v / 255).map((v) => v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4);
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
  };
  const ratio = (a, b) => {
    const [hi, lo] = [luminance(a), luminance(b)].sort((x, y) => y - x);
    return (hi + 0.05) / (lo + 0.05);
  };
  // The colour behind an element's text, or null over a gradient.
  const behind = (el) => {
    const layers = [];
    for (let p = el; p; p = p.parentElement) {
      const s = getComputedStyle(p);
      if (s.backgroundImage.includes("gradient") && !p.matches("select")) return null;
      const c = rgba(s.backgroundColor);
      if (c[3] > 0) layers.push(c);
      if (c[3] === 1) break;
    }
    return layers.reverse().reduce((under, c) => blend(c, under, c[3]), [255, 255, 255]);
  };
  const opacity = (el) => {
    let o = 1;
    for (let p = el; p; p = p.parentElement) o *= Number(getComputedStyle(p).opacity);
    return o;
  };
  // More than 2px each way leaves out sr-only text.
  const visible = (el) => {
    const r = el.getBoundingClientRect();
    return r.width > 2 && r.height > 2 && getComputedStyle(el).visibility !== "hidden" && opacity(el) > 0;
  };
  const describe = (el) => el.tagName.toLowerCase() + (el.id ? "#" + el.id : "") + "." +
    (el.getAttribute("class") || "").trim().split(/\\s+/).slice(0, 3).join(".");
  const problems = new Set();
  const check = (what, el, measured, wanted) => {
    if (measured < wanted - 0.02) problems.add(what + " " + measured.toFixed(2) + ":1 on " + describe(el));
  };

  const texts = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
  while (texts.nextNode()) {
    const el = texts.currentNode.parentElement;
    if (!texts.currentNode.textContent.trim() || !visible(el)) continue;
    if (el.closest(":disabled, [aria-disabled=true], script, style, svg")) continue;
    const under = behind(el);
    if (!under) continue;
    const s = getComputedStyle(el);
    const colour = rgba(s.color);
    const size = parseFloat(s.fontSize);
    const large = size >= 24 || (size >= 18.66 && Number(s.fontWeight) >= 700);
    check("text", el, ratio(blend(colour, under, colour[3] * opacity(el)), under), large ? 3 : 4.5);
  }

  for (const el of document.querySelectorAll("input:not([type=hidden]), select, textarea")) {
    if (el.disabled || !visible(el)) continue;
    const outside = behind(el.parentElement);
    const inside = behind(el);
    if (!outside || !inside) continue;
    const s = getComputedStyle(el);
    const line = rgba(s.borderTopColor);
    const edge = parseFloat(s.borderTopWidth) > 0 ? ratio(blend(line, outside, line[3]), outside) : 1;
    check("control edge", el, Math.max(edge, ratio(inside, outside)), 3);
    if (el.placeholder && !el.value) {
      const p = getComputedStyle(el, "::placeholder");
      const colour = rgba(p.color);
      check("placeholder", el, ratio(blend(colour, inside, colour[3] * Number(p.opacity)), inside), 4.5);
    }
  }
  return [...problems];
  """

  # Each visible header control must lie inside the window, on one row.
  @header_problems """
  const vw = document.documentElement.clientWidth;
  const header = document.getElementById("header-controls").closest("header");
  const problems = [];
  if (document.documentElement.scrollWidth > vw + 1)
    problems.push("page is " + document.documentElement.scrollWidth + "px wide in " + vw + "px");
  for (const el of header.querySelectorAll("#nav-logo, .nav-link, #header-controls button")) {
    if (el.getClientRects().length === 0 || el.closest(".dropdown-content")) continue;
    const r = el.getBoundingClientRect();
    if (r.left < -1 || r.right > vw + 1)
      problems.push((el.id || el.className) + " spans " + Math.round(r.left) + " to " + Math.round(r.right));
  }
  const nav = document.getElementById("desktop-nav").getBoundingClientRect();
  const logo = document.getElementById("nav-logo").getBoundingClientRect();
  if (logo.right > nav.left + 1) problems.push("the site name runs under the menu");
  if (header.offsetHeight > 40) problems.push("the menu bar is " + header.offsetHeight + "px high, not one line");
  const line = document.getElementById("status-line");
  if (line.scrollWidth > line.clientWidth + 1 || line.offsetHeight > 30) problems.push("the status line does not fit");
  return problems;
  """

  # Opens every visible dropdown in turn and records menus that stick out of
  # the viewport or have items another element covers or clips. Results land
  # in window.__menuProblems.
  @menus """
  window.__menuProblems = null;
  (async () => {
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
    const vw = document.documentElement.clientWidth;
    const describe = (el) => el.tagName.toLowerCase() + (el.id ? "#" + el.id : "") +
      (typeof el.className === "string" && el.className.trim() ? "." + el.className.trim().split(/\\s+/).slice(0, 2).join(".") : "");
    // Scroll only the window: scrollIntoView also scrolls an overflow: hidden
    // ancestor, which would reveal exactly the clipped items being looked for.
    const centre = async (el) => {
      const r = el.getBoundingClientRect();
      if (r.top < 100 || r.bottom > window.innerHeight - 100) {
        window.scrollBy(0, r.top + r.height / 2 - window.innerHeight / 2);
        await sleep(50);
      }
    };
    const problems = [];
    // Two shapes: the focus-driven menus (a button with aria-haspopup) and the
    // <details> disclosures, which the browser opens by itself and which
    // therefore carry no aria-haspopup — a disclosure is not a menu widget,
    // and labelling one as a pop-up to be found here would be a lie told to
    // screen readers for a test's convenience.
    const triggers = [...document.querySelectorAll(".dropdown > [aria-haspopup], details.dropdown > summary")]
      .filter((t) => t.getClientRects().length > 0);
    for (const trigger of triggers) {
      const root = trigger.closest(".dropdown");
      const menu = root.querySelector(".dropdown-content");
      if (!menu) continue;
      const disclosure = root.tagName === "DETAILS" ? root : null;
      await centre(trigger);
      if (disclosure) { disclosure.open = true; } else { trigger.focus(); }
      await sleep(200);
      const r = menu.getBoundingClientRect();
      if (r.width === 0 || getComputedStyle(menu).visibility === "hidden") {
        problems.push(describe(trigger) + ": menu did not open");
      } else {
        if (r.left < -1 || r.right > vw + 1) {
          problems.push(describe(menu) + " sticks out of the viewport (" + Math.round(r.left) + " to " + Math.round(r.right) + " of " + vw + "px)");
        }
        for (const item of menu.querySelectorAll(":scope > li > a, :scope > li > button")) {
          if (item.getClientRects().length === 0) continue;
          await centre(item);
          const ir = item.getBoundingClientRect();
          const hit = document.elementFromPoint(ir.left + ir.width / 2, ir.top + ir.height / 2);
          if (!hit || !menu.contains(hit)) {
            problems.push(describe(item) + " in " + describe(menu) + " is covered or clipped by " + (hit ? describe(hit) : "nothing"));
          }
        }
      }
      if (disclosure) { disclosure.open = false; } else { trigger.blur(); }
      await sleep(150);
    }
    window.__menuProblems = problems;
  })();
  """

  setup do
    user = setup_user("user")
    other = setup_user("user")
    board = create_board(%{})
    # A long unbreakable token, as in federated and RSS content (no URL, so no
    # link preview fetch is started).
    long_token = String.duplicate("unbrokenpath", 20)

    article =
      create_article(user, board, %{
        title: "Layout " <> String.slice(long_token, 0, 200),
        body: "See " <> long_token <> " #layouttag"
      })

    other_article = create_article(other, board, %{})

    {:ok, _} =
      Content.create_comment(%{body: long_token, article_id: other_article.id, user_id: user.id})

    # Put the long title on the bookmarks, notifications and moderation pages.
    {:ok, _} = Content.bookmark_article(user.id, article.id)

    {:ok, reply} =
      Content.create_comment(%{body: long_token, article_id: article.id, user_id: other.id})

    Baudrate.Notification.Hooks.notify_comment_created(reply)

    {:ok, _} =
      Baudrate.Moderation.create_report(%{
        category: "spam",
        reason: long_token,
        reporter_id: other.id,
        article_id: article.id
      })

    {:ok, conversation} = Messaging.find_or_create_conversation(user, other)
    {:ok, _} = Messaging.create_message(conversation, other, %{"body" => long_token})

    # A long post, and a one-line one whose card is shorter than its menu (the
    # Aqua themes clipped that menu).
    follow_remote_actor_with_posts(user, [long_token, "Short post"])

    # The policy pages carry admin-written prose with an unbreakable URL in it,
    # and the footer that links them appears on every page below. The version is
    # deliberately *not* published here: a pending acceptance changes what these
    # pages do (the composer redirects), which is the gate working, not layout.
    Baudrate.Setup.update_eua("These are the terms. See https://#{long_token}.example/full-text")
    # Two rules, so /rules renders a numbered list and the admin page renders
    # its reorder controls with a long unbreakable title in the row.
    {:ok, _} =
      Baudrate.Setup.create_rule(%{
        "title" => "Rule one: #{String.slice(long_token, 0, 120)}",
        "body" => "See https://#{long_token}.example/rules"
      })

    {:ok, _} = Baudrate.Setup.create_rule(%{"title" => "Rule two"})
    Baudrate.Setup.update_policy(:privacy, "We log. See https://#{long_token}.example/privacy")

    # /watching and /followers with a row in each list (ADR 0070).
    {:ok, _} = Baudrate.Content.toggle_board_watch(user, board.id)
    {:ok, _} = Baudrate.Content.toggle_article_watch(user, article.id)
    {:ok, _} = Baudrate.Federation.create_local_follow(other, user)

    %{
      user: user,
      paths: [
        "/",
        "/timeline",
        "/search?q=layout",
        "/boards/#{board.slug}",
        "/articles/#{article.slug}",
        "/articles/#{other_article.slug}",
        "/articles/#{article.slug}/edit",
        "/articles/#{article.slug}/history",
        "/users/#{user.username}/comments",
        "/articles/new",
        "/users/#{other.username}",
        "/users/#{user.username}",
        "/tags/layouttag",
        "/users/#{user.username}/articles",
        "/profile",
        "/profile/security",
        "/profile/notifications",
        "/profile/privacy",
        "/profile/account",
        "/profile/export",
        "/profile/import",
        "/messages",
        "/messages/#{conversation.id}",
        "/messages?q=message",
        "/notifications",
        "/invites",
        "/bookmarks",
        "/following",
        "/followers",
        "/watching",
        "/terms",
        "/rules",
        "/privacy"
      ]
    }
  end

  @tag theme_pair: :aqua
  feature "member pages fit the screen and their menus open fully, Aqua themes", %{
    session: session,
    user: user,
    paths: paths
  } do
    session = log_in_via_browser(session, user)
    assert check_layout(session, paths, @aqua) == []
  end

  @tag theme_pair: :textmode
  feature "member pages fit the screen and their menus open fully, text mode themes", %{
    session: session,
    user: user,
    paths: paths
  } do
    session = log_in_via_browser(session, user)
    assert check_layout(session, paths, @textmode) == []
  end

  # The desktop menu starts at 1024 px, where a member's name used to push the
  # user menu past the right edge. The crawl above skips that width.
  feature "the header fits from the first desktop width, with a long name", %{
    session: session,
    user: user
  } do
    session = log_in_via_browser(session, user)

    problems =
      for theme <- ["aquaosx", "textmode"],
          _ =
            for(pref <- ["light", "dark"], do: Baudrate.Setup.set_setting("theme_#{pref}", theme)),
          locale <- ["en", "ja_JP"],
          _ =
            user
            |> Repo.reload!()
            |> Ecto.Changeset.change(
              display_name: "A Rather Long Display Name",
              preferred_locales: [locale]
            )
            |> Repo.update!(),
          width <- [1024, 1280],
          session = resize_window(session, width, 900),
          problem <- session |> visit("/") |> js_value(@header_problems) do
        "#{theme} #{locale} #{width}px — #{problem}"
      end

    assert problems == []
  end

  # One CJK character is two letters wide in the text mode themes (ADR 0105), in
  # either weight, with neither a gap where the scripts meet nor full-width
  # punctuation squeezed together. The CJK half needs a CJK font on the machine,
  # which the CI image has not: there only the letters are measured.
  feature "CJK characters and letters share one grid in the text mode themes", %{
    session: session
  } do
    for {pref, theme} <- @textmode, do: Baudrate.Setup.set_setting("theme_#{pref}", theme)
    session = visit(session, "/")

    execute_script(session, """
    window.__widths = null;
    (async () => {
      await Promise.all(["16px", "bold 16px"].map((f) => document.fonts.load(f + " 'Iosevka Fixed'", "a")));
      const width = (text, weight, lang) => {
        const span = document.createElement("span");
        span.lang = lang;
        span.style.cssText = "position:absolute;white-space:pre;font-size:16px;font-weight:" + weight;
        span.textContent = text;
        document.getElementById("main-content").append(span);
        const w = span.getBoundingClientRect().width;
        span.remove();
        return Math.round(w * 10) / 10;
      };
      const found = {};
      for (const text of ["abcdefgh", "iiiiWWWW", "台灣漢語", "ひらカナ", "漢a語b文", "「（漢）」"])
        for (const weight of [400, 700])
          for (const lang of ["zh-TW", "ja-JP"]) found[[text, weight, lang].join(" ")] = width(text, weight, lang);
      window.__widths = found;
    })();
    """)

    widths = wait_for_value(session, "return window.__widths", 50)

    # 8 px a cell at 16 px.
    cells = %{"漢a語b文" => 8, "「（漢）」" => 10}

    {cjk_fonts, 0} = System.cmd("fc-list", [":lang=zh-tw:lang=ja", "family"])

    for {key, width} <- widths,
        [text | _] = String.split(key, " "),
        cjk_fonts != "" or text =~ ~r/^[a-zA-Z]+$/ do
      assert {key, width} == {key, Map.get(cells, text, 8) * 8}
    end
  end

  # A link whose first child is an icon must not ride a pixel higher than one
  # that is only text. `inline-flex` takes its baseline from its first flex
  # item, and the icon is a block with no text and so no baseline, so the
  # browser synthesized one from the link's bottom edge: the RSS item's box
  # came out 22px against Atom's 20, and the two words sat a pixel apart
  # (2026-09-23). Measured rather than eyeballed, because one pixel is exactly
  # what nobody sees in a screenshot and everybody sees on the page.
  feature "the RSS and Atom links sit on the same line", %{session: session, user: user} do
    session = visit(session, "/users/#{user.username}")

    [rss, atom] =
      js_value(session, """
      const top = (id) => {
        const el = document.getElementById(id);
        for (const node of el.childNodes) {
          if (node.nodeType === 3 && node.textContent.trim()) {
            const range = document.createRange();
            range.selectNode(node);
            return Math.round(range.getBoundingClientRect().top * 100) / 100;
          }
        }
        return null;
      };
      return [top('user-profile-feed-rss'), top('user-profile-feed-atom')];
      """)

    assert is_number(rss) and is_number(atom), "the feed links were not both rendered"

    assert rss == atom,
           "RSS text sits at #{rss} and Atom at #{atom}: the two feed links are off by " <>
             "#{Float.round(abs(atom - rss) / 1, 2)}px"
  end

  @tag theme_pair: :aqua
  feature "admin pages fit the screen and their menus open fully, Aqua themes", %{
    session: session
  } do
    assert check_admin_layout(session, @aqua) == []
  end

  @tag theme_pair: :textmode
  feature "admin pages fit the screen and their menus open fully, text mode themes", %{
    session: session
  } do
    assert check_admin_layout(session, @textmode) == []
  end

  defp check_admin_layout(session, themes) do
    {session, admin, secret} = log_in_admin_via_browser(session)
    session = visit_admin(session, "/admin/settings", {admin, secret})

    # The user detail page carries the widest table in the admin area (six
    # columns of staff-written text), so it is crawled with a real record.
    member = sanctioned_member(admin)
    domain = blocked_instance(admin)
    :ok = held_and_filtered(admin)

    paths = [
      "/admin/settings",
      "/admin",
      "/admin/announcements",
      "/admin/federation",
      "/admin/federation/delivery",
      "/admin/federation/instances/#{domain}",
      "/admin/moderation",
      "/admin/boards",
      "/admin/users",
      "/admin/users/#{member.id}",
      "/admin/rules",
      "/admin/moderation-log",
      "/admin/invites",
      "/admin/login-attempts",
      "/admin/data-exports",
      "/admin/bots",
      "/admin/ip-bans",
      "/admin/filters",
      "/moderation/held"
    ]

    check_layout(session, paths, themes)
  end

  # What a visitor meets before signing in, and the pages shown when something
  # is wrong. No route matches the last one, so no plug has assigned the theme.
  @tag theme_pair: :aqua
  feature "guest, setup and error pages fit the screen, Aqua themes", %{session: session} do
    check_signed_out_pages(session, @aqua)
  end

  @tag theme_pair: :aqua
  feature "open dialogs are readable, Aqua themes", %{session: session, user: member} do
    check_dialogs(session, member, @aqua)
  end

  @tag theme_pair: :textmode
  feature "guest, setup and error pages fit the screen, text mode themes", %{session: session} do
    check_signed_out_pages(session, @textmode)
  end

  @tag theme_pair: :textmode
  feature "open dialogs are readable, text mode themes", %{session: session, user: member} do
    check_dialogs(session, member, @textmode)
  end

  # The browser's own bar follows the menu bar when the theme changes.
  feature "theme-color is the menu bar's colour", %{session: session} do
    for {pref, theme} <- @textmode, do: Baudrate.Setup.set_setting("theme_#{pref}", theme)
    colour = "return document.querySelector('meta[name=theme-color]').content"
    bar = "return getComputedStyle(document.getElementById('site-header')).backgroundColor"

    session = session |> visit("/") |> execute_script(set_theme("dark")) |> visit("/")
    assert js_value(session, colour) == "rgb(207, 207, 207)"

    for {pref, theme} <- @aqua, do: Baudrate.Setup.set_setting("theme_#{pref}", theme)
    session = visit(session, "/")
    dark = js_value(session, colour)
    assert dark == js_value(session, bar)

    execute_script(session, "document.querySelector('[data-phx-theme=light]').click()")
    assert js_value(session, colour) == js_value(session, bar)
    refute js_value(session, colour) == dark
  end

  # The crawl above allows a table to scroll inside its own container. These
  # must not at a desktop width: their actions were out of sight past the edge.
  # Nor may a cell clip its text, which hid delivery errors and the reasons in
  # the moderation log.
  feature "wide tables fit a desktop window and clip no text", %{session: session} do
    {session, admin, secret} = log_in_admin_via_browser(session)
    failing_bot("a_rather_long_bot_name")
    failing_bot("another_feed_bot")
    active_invite(admin)
    failed_delivery()
    # Writes a moderation log entry with a long reason.
    sanctioned_member(admin)

    session = visit_admin(session, "/admin/bots", {admin, secret})

    problems =
      for width <- [1280, 1024],
          session = resize_window(session, width, 900),
          {path, table} <- [
            {"/admin/bots", "admin-bots-table"},
            {"/admin/boards", "boards-table"},
            {"/admin/invites", "admin-invite-codes-table"},
            {"/invites", "invite-codes-table"},
            {"/admin/federation/delivery", "admin-delivery-jobs-table"},
            {"/admin/federation/delivery", "admin-delivery-circuits-table"},
            {"/admin/moderation-log", "admin-moderation-log-table"}
          ],
          problem <-
            session
            |> visit(path)
            |> js_value(table_problems(table)) do
        "#{width}px #{path} — #{problem}"
      end

    assert problems == []
  end

  defp table_problems(id) do
    """
    const table = document.getElementById("#{id}");
    if (!table) return ["no ##{id}"];
    const box = table.closest(".overflow-x-auto");
    const problems = [];
    if (box.scrollWidth > box.clientWidth + 1)
      problems.push("table is " + box.scrollWidth + "px in " + box.clientWidth + "px");
    for (const cell of table.querySelectorAll("th, td"))
      if (cell.scrollWidth > cell.clientWidth + 1) problems.push("clipped: " + cell.className);
    return problems;
    """
  end

  defp active_invite(admin) do
    Repo.insert!(%Baudrate.Auth.InviteCode{
      code: "WmWmWmWmWmWmWmWmWmWmWm",
      created_by_id: admin.id,
      expires_at: DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)
    })
  end

  defp failed_delivery do
    domain = "social.some-longer-instance.example"
    error = "HTTP 503 Service Unavailable: upstream connect error or disconnect before headers"
    later = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)

    Repo.insert!(%Baudrate.Federation.DeliveryJob{
      activity_json: "{}",
      activity_id: "https://local.example/activities/1",
      inbox_url: "https://#{domain}/users/someone/inbox",
      domain: domain,
      actor_uri: "https://local.example/ap/users/someone",
      status: "failed",
      attempts: 6,
      last_error: error,
      next_retry_at: later
    })

    Repo.insert!(%Baudrate.Federation.DeliveryCircuit{
      domain: domain,
      failures: 5,
      trips: 2,
      open_until: later,
      last_error: error
    })
  end

  # Every column filled, and every action an active bot can offer.
  defp failing_bot(username) do
    board = create_board(%{name: "A Board With A Long Name"})

    {:ok, bot} =
      Baudrate.Bots.create_bot(%{
        "username" => username,
        "feed_url" =>
          "https://news.example.com/a/long/path/to/the/syndication/feed-#{username}.xml",
        "board_ids" => [board.id]
      })

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    bot
    |> Ecto.Changeset.change(
      last_fetched_at: now,
      next_fetch_at: now,
      error_count: 3,
      last_error: "HTTP 503 from https://news.example.com/a/long/path/to/the/syndication/feed"
    )
    |> Repo.update!()
  end

  # A member with a sanction whose reason is long and unbreakable — the shape
  # that widens a table before short test text ever does.
  # The instance page renders remote handles and staff-written reasons, both of
  # which are long unbreakable tokens from elsewhere — the shape that widens a
  # page rather than wrapping.
  defp blocked_instance(admin) do
    domain = "a-very-long-instance-name-from-the-fediverse.example"

    Baudrate.Repo.insert!(%Baudrate.Federation.RemoteActor{
      ap_id: "https://#{domain}/users/someone-with-a-very-long-handle-indeed",
      username: "someone-with-a-very-long-handle-indeed",
      domain: domain,
      display_name: "Someone With A Rather Long Display Name Too",
      public_key_pem: elem(Baudrate.Federation.KeyStore.generate_keypair(), 0),
      inbox: "https://#{domain}/users/someone-with-a-very-long-handle-indeed/inbox",
      actor_type: "Person",
      fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
    })

    {:ok, _} =
      Baudrate.Federation.DomainBlocks.block_domain(domain, admin, %{
        reason:
          "Sustained harassment, see https://example.com/a-very-long-unbreakable-link-about-the-incident"
      })

    domain
  end

  defp sanctioned_member(admin) do
    member = setup_user("user")

    {:ok, _} =
      Baudrate.Auth.issue_sanction(admin, member, "silence",
        reason:
          "Repeatedly posted https://example.com/a-very-long-unbreakable-link-that-should-wrap-rather-than-widen-the-page",
        expires_at:
          DateTime.utc_now() |> DateTime.add(7 * 86_400, :second) |> DateTime.truncate(:second)
      )

    member
  end

  defp check_layout(session, paths, themes) do
    # The site's own setting, so that the pages name the pair being checked.
    for {pref, theme} <- themes, do: Baudrate.Setup.set_setting("theme_#{pref}", theme)

    for {pref, theme} <- themes,
        # The theme preference is per browser (localStorage), set once per theme.
        session = session |> visit(hd(paths)) |> execute_script(set_theme(pref)),
        {size_name, {width, height}} <- @sizes,
        session = resize_window(session, width, height),
        path <- paths,
        problem <- check_page(session, path, theme) do
      "#{theme} #{size_name} #{path} — #{problem}"
    end
  end

  defp set_theme(pref), do: "localStorage.setItem('phx:theme', '#{pref}')"

  defp check_page(session, path, theme) do
    session = visit(session, path)
    assert current_path(session) == URI.parse(path).path, "#{path} redirected"

    assert js_value(session, "return document.documentElement.getAttribute('data-theme')") ==
             theme

    js_value(session, @overflow) ++ js_value(session, @contrast) ++ menu_problems(session)
  end

  defp check_open_page(session),
    do: js_value(session, @overflow) ++ js_value(session, @contrast)

  defp check_signed_out_pages(session, themes) do
    paths = ["/login", "/register", "/password-reset", "/offline", "/no-such-page"]
    assert check_layout(session, paths, themes) == []

    Repo.delete!(Repo.get_by!(Baudrate.Setup.Setting, key: "setup_completed"))
    assert check_layout(session, ["/setup"], themes) == []

    session = visit(session, "/setup")
    session = click(session, Query.button("Next"))
    session = assert_has(session, Query.css("#site_site_name"))
    assert check_open_page(session) == []

    session =
      session
      |> fill_in(Query.css("#site_site_name"), with: "A Board")
      |> click(Query.button("Next"))
      |> assert_has(Query.css("#admin_username"))

    assert check_open_page(session) == []
  end

  defp check_dialogs(session, member, themes) do
    {session, admin, secret} = log_in_admin_via_browser(session)
    board = create_board(%{name: "Dialogs"})
    article = create_article(member, board, %{title: "Reported", body: "Text"})

    {:ok, _} =
      Baudrate.Moderation.create_report(%{
        category: "spam",
        reason: "Spam",
        reporter_id: member.id,
        article_id: article.id
      })

    {:ok, invite} = Baudrate.Auth.generate_invite_code(admin)
    session = visit_admin(session, "/admin/settings", {admin, secret})

    dialogs = [
      {"/articles/#{article.slug}", ["#article-menu-report"], "#report-modal"},
      {"/articles/#{article.slug}", ["[data-keyboard-help]"], "#keyboard-help"},
      {"/admin/users", ["#admin-users-ban-#{member.id}"], "#ban-modal"},
      {"/admin/users", ["#admin-users-select-#{member.id}", "#admin-users-bulk-ban"],
       "#bulk-ban-modal"},
      {"/admin/moderation", ["#admin-moderation-select-all", "#admin-moderation-bulk-resolve"],
       "#bulk-resolve-modal"},
      {"/admin/invites", ["#admin-invites-qr-#{invite.id}"], "#qr-modal"}
    ]

    for {pref, theme} <- themes, do: Baudrate.Setup.set_setting("theme_#{pref}", theme)

    problems =
      for {pref, theme} <- themes,
          session = session |> visit("/") |> execute_script(set_theme(pref)),
          {path, controls, dialog} <- dialogs,
          problem <- check_dialog(session, path, controls, dialog) do
        "#{theme} #{path} #{dialog} — #{problem}"
      end

    assert problems == []
  end

  # Clicks by script: some of the controls sit in a closed menu.
  defp check_dialog(session, path, controls, dialog) do
    session = visit(session, path)

    for control <- controls do
      wait_for_value(session, "return document.querySelector('#{control}') && true", 50)
      execute_script(session, "document.querySelector('#{control}').click()")
    end

    # Half faded in, its text would measure too faint.
    wait_for_value(
      session,
      """
      const d = document.querySelector('#{dialog}');
      return d && getComputedStyle(d).visibility === 'visible' &&
        d.getAnimations({subtree: true}).length === 0 && d.querySelector('h2') ? true : null;
      """,
      50
    )

    check_open_page(session)
  end

  defp menu_problems(session) do
    execute_script(session, @menus)
    wait_for_menu_problems(session, 100)
  end

  defp wait_for_menu_problems(_session, 0), do: ["menu check did not finish"]

  defp wait_for_menu_problems(session, tries) do
    case js_value(session, "return window.__menuProblems") do
      nil -> Process.sleep(200) && wait_for_menu_problems(session, tries - 1)
      problems -> problems
    end
  end

  defp wait_for_value(_session, script, 0), do: raise("no value from: #{script}")

  defp wait_for_value(session, script, tries) do
    case js_value(session, script) do
      nil -> Process.sleep(100) && wait_for_value(session, script, tries - 1)
      value -> value
    end
  end

  defp follow_remote_actor_with_posts(user, bodies) do
    uid = System.unique_integer([:positive])

    actor =
      %RemoteActor{}
      |> RemoteActor.changeset(%{
        ap_id: "https://remote.example/users/layout-#{uid}",
        username: "layout_#{uid}",
        domain: "remote.example",
        public_key_pem: "-----BEGIN PUBLIC KEY-----\nfake\n-----END PUBLIC KEY-----",
        inbox: "https://remote.example/users/layout-#{uid}/inbox",
        actor_type: "Person",
        fetched_at: DateTime.utc_now() |> DateTime.truncate(:second)
      })
      |> Repo.insert!()

    {:ok, follow} = Federation.create_user_follow(user, actor)
    {:ok, _} = Federation.accept_user_follow(follow.ap_id)

    for {body, n} <- Enum.with_index(bodies) do
      {:ok, _} =
        Federation.create_timeline_item(%{
          remote_actor_id: actor.id,
          activity_type: "Create",
          object_type: "Note",
          ap_id: "https://remote.example/notes/layout-#{uid}-#{n}",
          body: body,
          body_html: "<p>#{body}</p>",
          source_url: "https://remote.example/notes/layout-#{uid}-#{n}",
          published_at:
            DateTime.add(DateTime.utc_now(), -n * 60, :second) |> DateTime.truncate(:second)
        })
    end
  end

  # A held post and a filter, each carrying the long unbreakable token that
  # widens a page before short test text ever does (ADR 0065's two pages).
  defp held_and_filtered(admin) do
    long = String.duplicate("unbreakable", 12)

    {:ok, _} =
      Baudrate.Moderation.HeldPosts.hold_article(
        %{"title" => "Held #{long}", "body" => "Body #{long}", "user_id" => admin.id},
        [],
        [],
        "first_posts",
        nil
      )

    {:ok, _} =
      Baudrate.Moderation.ContentFilters.create_filter(
        %{"pattern" => long, "kind" => "substring", "action" => "hold", "note" => "Note #{long}"},
        admin
      )

    :ok
  end
end
