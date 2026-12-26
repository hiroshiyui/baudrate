defmodule BaudrateWeb.CoreComponents do
  @moduledoc """
  Provides core UI components.

  At first glance, this module may seem daunting, but its goal is to provide
  core building blocks for your application, such as tables, forms, and
  inputs. The components consist mostly of markup and are well-documented
  with doc strings and declarative assigns. You may customize and style
  them in any way you want, based on your application growth and needs.

  The foundation for styling is Tailwind CSS, a utility-first CSS framework,
  augmented with daisyUI, a Tailwind CSS plugin that provides UI components
  and themes. Here are useful references:

    * [daisyUI](https://daisyui.com/docs/intro/) - a good place to get
      started and see the available components.

    * [Tailwind CSS](https://tailwindcss.com) - the foundational framework
      we build on. You will use it for layout, sizing, flexbox, grid, and
      spacing.

    * [Heroicons](https://heroicons.com) - see `icon/1` for usage.

    * [Phoenix.Component](https://hexdocs.pm/phoenix_live_view/Phoenix.Component.html) -
      the component system used by Phoenix. Some components, such as `<.link>`
      and `<.form>`, are defined there.

  """
  use Phoenix.Component

  alias Baudrate.Moderation.PatternMatcher
  use Gettext, backend: BaudrateWeb.Gettext

  # `~p` for the one component here that posts to a route of its own
  # (`remote_follow/1`). Everything else takes its paths as attributes.
  use Phoenix.VerifiedRoutes,
    endpoint: BaudrateWeb.Endpoint,
    router: BaudrateWeb.Router,
    statics: BaudrateWeb.static_paths()

  alias Phoenix.LiveView.JS

  @doc """
  Returns a human-friendly display name for a user or remote actor.
  Delegates to `BaudrateWeb.Helpers.display_name/1`.
  """
  defdelegate display_name(entity), to: BaudrateWeb.Helpers

  @doc "Returns the best profile URL for a remote actor. See `BaudrateWeb.Helpers.remote_actor_profile_url/1`."
  defdelegate remote_actor_profile_url(actor), to: BaudrateWeb.Helpers

  @doc """
  The accessible name for a gallery image's link.
  See `BaudrateWeb.Helpers.image_link_label/2`.
  """
  defdelegate image_link_label(image, images), to: BaudrateWeb.Helpers

  @doc "What a list shows of a post: see `BaudrateWeb.LinkedData.post_excerpt/1`."
  defdelegate post_excerpt(post), to: BaudrateWeb.LinkedData

  @doc "Whether to render a like/boost toggle. See `BaudrateWeb.Helpers.interaction_toggle?/3`."
  defdelegate interaction_toggle?(user, author_id, active), to: BaudrateWeb.Helpers

  @doc "Whether the user is a moved, read-only account. See `BaudrateWeb.Helpers.moved_account?/1`."
  defdelegate moved_account?(user), to: BaudrateWeb.Helpers

  @doc "Formats a datetime in the site's configured timezone. See `BaudrateWeb.Helpers.format_datetime/2`."
  defdelegate format_datetime(datetime, format), to: BaudrateWeb.Helpers

  @doc "Formats a datetime in the site's configured timezone with default format. See `BaudrateWeb.Helpers.format_datetime/1`."
  defdelegate format_datetime(datetime), to: BaudrateWeb.Helpers

  @doc "Returns an ISO datetime string for HTML datetime attribute. See `BaudrateWeb.Helpers.datetime_attr/1`."
  defdelegate datetime_attr(datetime), to: BaudrateWeb.Helpers

  @doc "Formats date only (no time). See `BaudrateWeb.Helpers.format_date/1`."
  defdelegate format_date(datetime), to: BaudrateWeb.Helpers

  @doc "Returns the canonical display timestamp for an article (published_at || inserted_at). See `BaudrateWeb.Helpers.article_datetime/1`."
  defdelegate article_datetime(article), to: BaudrateWeb.Helpers

  @doc "Returns the fediverse handle for a local user or board. See `BaudrateWeb.Helpers.fediverse_handle/1`."
  defdelegate fediverse_handle(entity), to: BaudrateWeb.Helpers

  @doc """
  Renders flash notices.

  ## Examples

      <.flash kind={:info} flash={@flash} />
      <.flash kind={:info} phx-mounted={show("#flash")}>Welcome Back!</.flash>
  """
  attr :id, :string, doc: "the optional id of flash container"
  attr :flash, :map, default: %{}, doc: "the map of flash messages to display"
  attr :title, :string, default: nil
  attr :kind, :atom, values: [:info, :error], doc: "used for styling and flash lookup"
  attr :rest, :global, doc: "the arbitrary HTML attributes to add to the flash container"

  slot :inner_block, doc: "the optional inner block that renders the flash message"

  def flash(assigns) do
    assigns = assign_new(assigns, :id, fn -> "flash-#{assigns.kind}" end)

    ~H"""
    <div
      :if={msg = render_slot(@inner_block) || Phoenix.Flash.get(@flash, @kind)}
      id={@id}
      phx-click={JS.push("lv:clear-flash", value: %{key: @kind}) |> hide("##{@id}")}
      role="alert"
      class="flash-message toast toast-top toast-end z-50"
      {@rest}
    >
      <div class={[
        "alert w-80 sm:w-96 max-w-80 sm:max-w-96 text-wrap",
        @kind == :info && "alert-info",
        @kind == :error && "alert-error"
      ]}>
        <.icon :if={@kind == :info} name="hero-information-circle" class="size-5 shrink-0" />
        <.icon :if={@kind == :error} name="hero-exclamation-circle" class="size-5 shrink-0" />
        <div>
          <p :if={@title} class="font-semibold">{@title}</p>
          <p>{msg}</p>
        </div>
        <div class="flex-1" />
        <button
          type="button"
          class="flash-close group self-start cursor-pointer"
          aria-label={gettext("close")}
        >
          <.icon name="hero-x-mark" class="size-5 opacity-60 group-hover:opacity-90" />
        </button>
      </div>
    </div>
    """
  end

  @doc """
  Renders a button with navigation support.

  ## Examples

      <.button>Send!</.button>
      <.button phx-click="go" variant="primary">Send!</.button>
      <.button navigate={~p"/"}>Home</.button>
  """
  attr :rest, :global, include: ~w(href navigate patch method download name value disabled type)
  attr :class, :any
  attr :variant, :string, values: ~w(primary)
  slot :inner_block, required: true

  def button(%{rest: rest} = assigns) do
    variants = %{"primary" => "btn-primary", nil => "btn-primary btn-soft"}

    assigns =
      assign_new(assigns, :class, fn ->
        ["btn", Map.fetch!(variants, assigns[:variant])]
      end)

    if rest[:href] || rest[:navigate] || rest[:patch] do
      ~H"""
      <.link class={["core-button", @class]} {@rest}>
        {render_slot(@inner_block)}
      </.link>
      """
    else
      ~H"""
      <button class={["core-button", @class]} {@rest}>
        {render_slot(@inner_block)}
      </button>
      """
    end
  end

  @doc """
  Renders an input with label and error messages.

  A `Phoenix.HTML.FormField` may be passed as argument,
  which is used to retrieve the input name, id, and values.
  Otherwise all attributes may be passed explicitly.

  ## Types

  This function accepts all HTML input types, considering that:

    * You may also set `type="select"` to render a `<select>` tag

    * `type="checkbox"` is used exclusively to render boolean values

    * For live file uploads, see `Phoenix.Component.live_file_input/1`

  See https://developer.mozilla.org/en-US/docs/Web/HTML/Element/input
  for more information. Unsupported types, such as radio, are best
  written directly in your templates.

  ## Examples

  ```heex
  <.input field={@form[:email]} type="email" />
  <.input name="my-input" errors={["oh no!"]} />
  ```

  ## Select type

  When using `type="select"`, you must pass the `options` and optionally
  a `value` to mark which option should be preselected.

  ```heex
  <.input field={@form[:user_type]} type="select" options={["Admin": "admin", "User": "user"]} />
  ```

  For more information on what kind of data can be passed to `options` see
  [`options_for_select`](https://hexdocs.pm/phoenix_html/Phoenix.HTML.Form.html#options_for_select/2).
  """
  attr :id, :any, default: nil
  attr :name, :any
  attr :label, :string, default: nil
  attr :value, :any

  attr :type, :string,
    default: "text",
    values: ~w(checkbox color date datetime-local email file month number password
               search select tel text textarea time url week hidden)

  attr :field, Phoenix.HTML.FormField,
    doc: "a form field struct retrieved from the form, for example: @form[:email]"

  attr :errors, :list, default: []
  attr :checked, :boolean, doc: "the checked flag for checkbox inputs"
  attr :prompt, :string, default: nil, doc: "the prompt for select inputs"
  attr :options, :list, doc: "the options to pass to Phoenix.HTML.Form.options_for_select/2"
  attr :multiple, :boolean, default: false, doc: "the multiple flag for select inputs"
  attr :class, :any, default: nil, doc: "the input class to use over defaults"
  attr :error_class, :any, default: nil, doc: "the input error class to use over defaults"
  attr :label_class, :any, default: nil, doc: "additional CSS classes for the label text"

  attr :toolbar, :boolean,
    default: false,
    doc: "when true, attaches a Markdown formatting toolbar above the textarea"

  attr :rest, :global,
    include: ~w(accept autocomplete capture cols disabled form list max maxlength min minlength
                multiple pattern placeholder readonly required rows size step)

  def input(%{field: %Phoenix.HTML.FormField{} = field} = assigns) do
    errors = if Phoenix.Component.used_input?(field), do: field.errors, else: []

    assigns
    |> assign(field: nil, id: assigns.id || field.id)
    |> assign(:errors, Enum.map(errors, &translate_error(&1)))
    |> assign_new(:name, fn -> if assigns.multiple, do: field.name <> "[]", else: field.name end)
    |> assign_new(:value, fn -> field.value end)
    |> input()
  end

  def input(%{type: "hidden"} = assigns) do
    ~H"""
    <input class="core-input-hidden" type="hidden" id={@id} name={@name} value={@value} {@rest} />
    """
  end

  def input(%{type: "checkbox"} = assigns) do
    assigns =
      assign_new(assigns, :checked, fn ->
        Phoenix.HTML.Form.normalize_value("checkbox", assigns[:value])
      end)

    ~H"""
    <div class="core-field core-field-checkbox fieldset mb-2">
      <label>
        <input
          type="hidden"
          name={@name}
          value="false"
          disabled={@rest[:disabled]}
          form={@rest[:form]}
        />
        <span class={["label", @label_class]}>
          <input
            type="checkbox"
            id={@id}
            name={@name}
            value="true"
            checked={@checked}
            class={["core-checkbox", @class || "checkbox checkbox-sm"]}
            aria-invalid={@errors != [] && "true"}
            aria-describedby={@errors != [] && "#{@id}-error"}
            {@rest}
          />{@label}
        </span>
      </label>
      <div :if={@errors != []} class="core-field-error" id={"#{@id}-error"} role="alert">
        <.error :for={msg <- @errors}>{msg}</.error>
      </div>
    </div>
    """
  end

  def input(%{type: "select"} = assigns) do
    ~H"""
    <div class="core-field core-field-select fieldset mb-2">
      <label>
        <span :if={@label} class={["label mb-1", @label_class]}>{@label}</span>
        <select
          id={@id}
          name={@name}
          class={[
            "core-select",
            @class || "w-full select",
            @errors != [] && (@error_class || "select-error")
          ]}
          multiple={@multiple}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={@errors != [] && "#{@id}-error"}
          {@rest}
        >
          <option :if={@prompt} value="">{@prompt}</option>
          {Phoenix.HTML.Form.options_for_select(@options, @value)}
        </select>
      </label>
      <div :if={@errors != []} class="core-field-error" id={"#{@id}-error"} role="alert">
        <.error :for={msg <- @errors}>{msg}</.error>
      </div>
    </div>
    """
  end

  def input(%{type: "textarea"} = assigns) do
    ~H"""
    <div class="core-field core-field-textarea fieldset mb-2">
      <%!-- The <label> holds only the label text. The textarea, Markdown
           preview region and JS-populated toolbar are siblings, so the
           toolbar buttons and preview content never leak into the
           textarea's accessible name and clicks on them are not
           redirected to the textarea. --%>
      <label
        :if={@label}
        for={@id}
        class={["core-field-label core-textarea-label label mb-1", @label_class]}
      >
        {@label}
      </label>
      <div
        :if={@toolbar}
        id={"#{@id}-hashtag-wrap"}
        phx-hook="HashtagAutocompleteHook"
        data-i18n-suggestions={gettext("Suggestions: %{count}", count: "%{count}")}
        class="relative"
      >
        <textarea
          id={@id}
          name={@name}
          phx-hook="MarkdownToolbarHook"
          class={[
            "core-textarea",
            @class || "w-full textarea",
            @errors != [] && (@error_class || "textarea-error")
          ]}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={@errors != [] && "#{@id}-error"}
          {@rest}
        >{Phoenix.HTML.Form.normalize_value("textarea", @value)}</textarea>
      </div>
      <div
        :if={@toolbar}
        id={"#{@id}-md-preview"}
        class="hidden w-full prose prose-sm max-w-none border border-base-300 rounded-lg p-3 min-h-[6rem] bg-base-100"
        phx-update="ignore"
        role="region"
        aria-label={gettext("Markdown preview")}
      >
      </div>
      <div
        :if={@toolbar}
        id={"#{@id}-md-toolbar"}
        phx-update="ignore"
        data-i18n={
          Jason.encode!(%{
            bold: gettext("Bold"),
            italic: gettext("Italic"),
            strikethrough: gettext("Strikethrough"),
            heading: gettext("Heading"),
            link: gettext("Link"),
            image: gettext("Image"),
            inline_code: gettext("Inline Code"),
            code_block: gettext("Code Block"),
            blockquote: gettext("Blockquote"),
            bullet_list: gettext("Bullet List"),
            numbered_list: gettext("Numbered List"),
            horizontal_rule: gettext("Horizontal Rule"),
            preview: gettext("Preview"),
            write: gettext("Write"),
            toolbar_label: gettext("Markdown formatting"),
            nothing_to_preview: gettext("Nothing to preview."),
            content_too_large: gettext("Content too large to preview."),
            expand_toolbar: gettext("Expand toolbar"),
            collapse_toolbar: gettext("Collapse toolbar")
          })
        }
      >
      </div>
      <textarea
        :if={!@toolbar}
        id={@id}
        name={@name}
        class={[
          "core-textarea",
          @class || "w-full textarea",
          @errors != [] && (@error_class || "textarea-error")
        ]}
        aria-invalid={@errors != [] && "true"}
        aria-describedby={@errors != [] && "#{@id}-error"}
        {@rest}
      >{Phoenix.HTML.Form.normalize_value("textarea", @value)}</textarea>
      <div :if={@errors != []} class="core-field-error" id={"#{@id}-error"} role="alert">
        <.error :for={msg <- @errors}>{msg}</.error>
      </div>
    </div>
    """
  end

  # All other inputs text, datetime-local, url, password, etc. are handled here...
  def input(assigns) do
    ~H"""
    <div class="core-field fieldset mb-2">
      <label>
        <span :if={@label} class={["label mb-1", @label_class]}>{@label}</span>
        <input
          type={@type}
          name={@name}
          id={@id}
          value={Phoenix.HTML.Form.normalize_value(@type, @value)}
          class={[
            "core-input",
            @class || "w-full input",
            @errors != [] && (@error_class || "input-error")
          ]}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={@errors != [] && "#{@id}-error"}
          {@rest}
        />
      </label>
      <div :if={@errors != []} class="core-field-error" id={"#{@id}-error"} role="alert">
        <.error :for={msg <- @errors}>{msg}</.error>
      </div>
    </div>
    """
  end

  # Helper used by inputs to generate form errors
  defp error(assigns) do
    ~H"""
    <p class="core-field-error-message mt-1.5 flex gap-2 items-center text-sm text-error">
      <.icon name="hero-exclamation-circle" class="size-5" aria-hidden="true" />
      {render_slot(@inner_block)}
    </p>
    """
  end

  @doc """
  Renders a header with title.
  """
  slot :inner_block, required: true
  slot :subtitle
  slot :actions
  attr :id, :string, default: nil

  def header(assigns) do
    ~H"""
    <header
      id={@id}
      class={["core-header", @actions != [] && "flex items-center justify-between gap-6", "pb-4"]}
    >
      <div>
        <h1 class="core-header-title text-lg font-semibold leading-8">
          {render_slot(@inner_block)}
        </h1>
        <p :if={@subtitle != []} class="core-header-subtitle text-sm text-base-content/80">
          {render_slot(@subtitle)}
        </p>
      </div>
      <div class="core-header-actions flex-none">{render_slot(@actions)}</div>
    </header>
    """
  end

  @doc """
  Renders a table with generic styling.

  ## Examples

      <.table id="users" rows={@users}>
        <:col :let={user} label="id">{user.id}</:col>
        <:col :let={user} label="username">{user.username}</:col>
      </.table>
  """
  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :row_id, :any, default: nil, doc: "the function for generating the row id"

  attr :row_item, :any,
    default: &Function.identity/1,
    doc: "the function for mapping each row before calling the :col and :action slots"

  slot :col, required: true do
    attr :label, :string
  end

  slot :action, doc: "the slot for showing user actions in the last table column"

  def table(assigns) do
    assigns =
      with %{rows: %Phoenix.LiveView.LiveStream{}} <- assigns do
        assign(assigns, row_id: assigns.row_id || fn {id, _item} -> id end)
      end

    ~H"""
    <table class="core-table table table-zebra">
      <thead>
        <tr>
          <th :for={col <- @col} scope="col">{col[:label]}</th>
          <th :if={@action != []} scope="col">
            <span class="sr-only">{gettext("Actions")}</span>
          </th>
        </tr>
      </thead>
      <tbody
        class="core-table-body"
        id={@id}
        phx-update={is_struct(@rows, Phoenix.LiveView.LiveStream) && "stream"}
      >
        <tr :for={row <- @rows} class="core-table-row" id={@row_id && @row_id.(row)}>
          <td :for={col <- @col}>
            {render_slot(col, @row_item.(row))}
          </td>
          <td :if={@action != []} class="w-0 font-semibold">
            <div class="flex gap-4">
              <%= for action <- @action do %>
                {render_slot(action, @row_item.(row))}
              <% end %>
            </div>
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  @doc """
  Renders a data list.

  ## Examples

      <.list>
        <:item title="Title">{@post.title}</:item>
        <:item title="Views">{@post.views}</:item>
      </.list>
  """
  slot :item, required: true do
    attr :title, :string, required: true
  end

  attr :id, :string, default: nil

  def list(assigns) do
    ~H"""
    <ul id={@id} class="core-list list">
      <li :for={item <- @item} class="core-list-item list-row">
        <div class="list-col-grow">
          <div class="font-bold">{item.title}</div>
          <div>{render_slot(item)}</div>
        </div>
      </li>
    </ul>
    """
  end

  @doc """
  Renders a [Heroicon](https://heroicons.com).

  Heroicons come in three styles – outline, solid, and mini.
  By default, the outline style is used, but solid and mini may
  be applied by using the `-solid` and `-mini` suffix.

  You can customize the size and colors of the icons by setting
  width, height, and background color classes.

  Icons are extracted from the `deps/heroicons` directory and bundled within
  your compiled app.css by the plugin in `assets/vendor/heroicons.js`.

  ## Examples

      <.icon name="hero-x-mark" />
      <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
  """
  attr :name, :string, required: true
  attr :class, :any, default: "size-4"
  attr :rest, :global

  def icon(%{name: "hero-" <> _} = assigns) do
    ~H"""
    <span class={[@name, @class]} aria-hidden="true" {@rest} />
    """
  end

  @doc """
  The description field under an uploaded image's thumbnail.

  ## Why it is not a form field

  An uploaded image is a row before the composer is ever submitted —
  `auto_upload: true` plus a `progress:` callback insert it the moment the
  upload finishes — so this input has a row to write to already, and it saves
  itself against that row rather than riding along with the post.

  That is also what keeps it safe. It carries **no `name`**, so it never joins
  the form's params, and it sits in a `phx-update="ignore"` container, so the
  `phx-change` re-render that fires on every keystroke in the title or body
  cannot patch it back to what the server last rendered. An input inside a
  `phx-change` form that does not render its own value is wiped as soon as the
  member types in a sibling field, and this one deliberately renders its value
  once and is then left alone.

  Saved on blur *and* on a debounced keyup: blur alone loses a description
  typed and then submitted with the keyboard, and keyup alone loses one that
  was pasted.

  ## Examples

      <.image_alt_input image={img} />
  """
  attr :image, :map, required: true
  attr :class, :string, default: nil

  attr :event, :string,
    default: "save_image_alt",
    doc:
      "the handler to call; the timeline hosts two kinds of upload on one page, " <>
        "so its reply composer passes a name of its own"

  def image_alt_input(assigns) do
    # Ids of two kinds of upload can be equal, and the timeline shows both.
    key =
      if assigns.event == "save_image_alt",
        do: assigns.image.id,
        else: "#{assigns.event}-#{assigns.image.id}"

    assigns = assign(assigns, :key, key)

    ~H"""
    <div
      id={"image-alt-wrap-#{@key}"}
      phx-update="ignore"
      class={["image-alt-wrap", @class]}
    >
      <label for={"image-alt-#{@key}"} class="image-alt-label sr-only">
        {gettext("Describe this image for people who cannot see it")}
      </label>
      <input
        type="text"
        id={"image-alt-#{@key}"}
        class="image-alt-input input input-xs w-full mt-1"
        placeholder={gettext("Describe this image")}
        value={@image.alt}
        maxlength={Baudrate.Content.ImageAlt.max_length()}
        phx-blur={@event}
        phx-keyup={@event}
        phx-debounce="800"
        phx-value-id={@image.id}
      />
    </div>
    """
  end

  @doc """
  Renders a user avatar.

  Shows the uploaded avatar image if available, otherwise falls back to
  a DaisyUI circle with the first letter of the username.

  ## Examples

      <.avatar user={@current_user} size={120} />
      <.avatar user={@current_user} size={48} />
      <.avatar user={@current_user} size={36} />
  """
  attr :user, :map, required: true
  attr :size, :integer, default: 48, values: [120, 48, 36, 24]
  attr :class, :string, default: nil

  attr :decorative, :boolean,
    default: false,
    doc:
      "when true the avatar is hidden from assistive technology (empty alt, no role/label); " <>
        "use when the user's name is rendered as visible text right next to it"

  def avatar(%{user: %{avatar_id: avatar_id}} = assigns) when is_binary(avatar_id) do
    assigns = assign(assigns, :url, Baudrate.Avatar.avatar_url(avatar_id, assigns.size))

    ~H"""
    <div class={[
      "core-avatar",
      "avatar",
      @class
    ]}>
      <div class={size_class(@size)}>
        <img src={@url} alt={if @decorative, do: "", else: display_name(@user)} />
      </div>
    </div>
    """
  end

  def avatar(assigns) do
    # A deleted account keeps its username, and its initial would still be a
    # trace of it (ADR 0072); it gets a neutral mark instead.
    initial =
      case assigns.user do
        %{status: "deleted"} -> "·"
        user -> (user.display_name || user.username) |> String.first() |> String.upcase()
      end

    assigns = assign(assigns, :initial, initial)

    ~H"""
    <div
      class={[
        "core-avatar avatar avatar-placeholder",
        @class
      ]}
      role={if !@decorative, do: "img"}
      aria-label={if !@decorative, do: display_name(@user)}
      aria-hidden={if @decorative, do: "true"}
    >
      <div class={["bg-neutral text-neutral-content", size_class(@size)]}>
        <span
          aria-hidden="true"
          class={
            cond do
              @size == 120 -> "text-4xl"
              @size == 48 -> "text-lg"
              @size == 36 -> "text-sm"
              true -> "text-xs"
            end
          }
        >
          {@initial}
        </span>
      </div>
    </div>
    """
  end

  @doc """
  Links a local author's name to their profile, or renders it as plain text
  when the account deleted itself and has no profile (ADR 0072).
  """
  attr :user, :any, required: true
  attr :id, :string, default: nil
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def author_link(assigns) do
    assigns = assign(assigns, :path, BaudrateWeb.Helpers.author_path(assigns.user))

    ~H"""
    <.link :if={@path} id={@id} navigate={@path} class={@class}>{render_slot(@inner_block)}</.link>
    <span :if={!@path} id={@id} class={[@class, "author-deleted"]}>{render_slot(@inner_block)}</span>
    """
  end

  defp size_class(120), do: "w-[120px] rounded-full"
  defp size_class(48), do: "w-12 rounded-full"
  defp size_class(36), do: "w-9 rounded-full"
  defp size_class(24), do: "w-6 rounded-full"

  @doc """
  Says how many results a filter or a search left, for screen readers: the list
  itself changes silently. Always rendered, so a new count is announced.
  """
  attr :id, :string, required: true
  attr :count, :integer, required: true

  def result_status(assigns) do
    ~H"""
    <p id={@id} class="result-status sr-only" role="status">
      {ngettext("%{count} result", "%{count} results", @count, count: @count)}
    </p>
    """
  end

  @doc """
  Renders a pagination control using DaisyUI join buttons.

  Uses `patch` navigation so LiveView updates without full reload. After the
  page changes, `BaudrateWeb.PaginationScrollHook` scrolls to `scroll_target`
  (an element id) or, without one, to the page's `[data-focus-target]`.

  ## Examples

      <.pagination page={@page} total_pages={@total_pages} path={~p"/boards/general"} params={%{}} />
  """
  attr :page, :integer, required: true
  attr :total_pages, :integer, required: true
  attr :path, :string, required: true
  attr :params, :map, default: %{}

  attr :scroll_target, :string,
    default: nil,
    doc:
      "id of the element to scroll to after a page change (default: the page's data-focus-target)"

  def pagination(assigns) do
    assigns = assign(assigns, :page_range, pagination_range(assigns.page, assigns.total_pages))

    ~H"""
    <nav
      :if={@total_pages > 1}
      aria-label={gettext("Pagination")}
      class="pagination-nav flex justify-center mt-6"
      data-scroll-target={@scroll_target}
    >
      <div class="join">
        <.link
          :if={@page > 1}
          patch={"#{@path}?#{URI.encode_query(Map.put(@params, "page", @page - 1))}"}
          class="pagination-prev join-item btn btn-sm"
          aria-label={gettext("Previous page")}
        >
          &laquo;
        </.link>
        <button
          :if={@page <= 1}
          disabled
          class="pagination-prev join-item btn btn-sm"
          aria-label={gettext("Previous page")}
        >
          &laquo;
        </button>

        <%= for p <- @page_range do %>
          <.link
            :if={p != @page}
            patch={"#{@path}?#{URI.encode_query(Map.put(@params, "page", p))}"}
            class="pagination-page join-item btn btn-sm"
            aria-label={gettext("Page %{number}", number: p)}
          >
            {p}
          </.link>
          <span
            :if={p == @page}
            class="pagination-current join-item btn btn-sm btn-active"
            aria-current="page"
          >
            <span class="pagination-current-label sr-only">
              {gettext("Page %{number}", number: p)}
            </span>
            <span class="pagination-current-number" aria-hidden="true">{p}</span>
          </span>
        <% end %>

        <.link
          :if={@page < @total_pages}
          patch={"#{@path}?#{URI.encode_query(Map.put(@params, "page", @page + 1))}"}
          class="pagination-next join-item btn btn-sm"
          aria-label={gettext("Next page")}
        >
          &raquo;
        </.link>
        <button
          :if={@page >= @total_pages}
          disabled
          class="pagination-next join-item btn btn-sm"
          aria-label={gettext("Next page")}
        >
          &raquo;
        </button>
      </div>
    </nav>
    """
  end

  defp pagination_range(_current, total) when total <= 7, do: Enum.to_list(1..total)

  defp pagination_range(current, total) do
    start = max(current - 3, 1)
    finish = min(start + 6, total)
    start = max(finish - 6, 1)
    Enum.to_list(start..finish)
  end

  @doc """
  Renders a report modal dialog.

  Displays a DaisyUI modal with target info, a reason textarea, and
  submit/cancel buttons. Controlled by the `show` assign.

  ## Examples

      <.report_modal
        show={@show_report_modal}
        target_type={@report_target_type}
        target_label={@report_target_label}
        on_close="close_report_modal"
        on_submit="submit_report"
      />
  """
  attr :show, :boolean, required: true
  attr :target_type, :string, default: nil
  attr :target_label, :string, default: nil
  attr :on_close, :string, required: true
  attr :on_submit, :string, required: true

  def report_modal(assigns) do
    title =
      case assigns.target_type do
        "article" -> gettext("Report Article")
        "comment" -> gettext("Report Comment")
        "user" -> gettext("Report User")
        "timeline_item" -> gettext("Report Post")
        "message" -> gettext("Report Message")
        "remote_actor" -> gettext("Report Account")
        _ -> gettext("Report")
      end

    # Read only while the dialog is open. The component is invoked on every
    # render of the four pages that host it, and `:if={@show}` skips the markup
    # but not this function body.
    rules = if assigns.show, do: Baudrate.Setup.list_rules(), else: []

    assigns = assigns |> assign(:title, title) |> assign(:rules, rules)

    ~H"""
    <div
      :if={@show}
      id="report-modal"
      class="report-modal modal modal-open"
      role="dialog"
      aria-modal="true"
      aria-labelledby="report-modal-title"
      phx-hook="FocusTrapHook"
      phx-window-keydown={@on_close}
      phx-key="Escape"
    >
      <div class="report-modal-box modal-box">
        <h2 id="report-modal-title" class="report-modal-title dialog-title font-bold text-lg">
          {@title}
        </h2>
        <p :if={@target_label} class="report-modal-target text-sm text-base-content/70 mt-1 truncate">
          {@target_label}
        </p>
        <.form for={%{}} phx-submit={@on_submit} class="report-modal-form mt-4">
          <label for="report-category" class="label">
            <span class="label-text">{gettext("What is wrong?")}</span>
          </label>
          <select
            id="report-category"
            name="category"
            class="report-modal-category select select-bordered w-full"
            required
          >
            <option value="" selected>{gettext("Choose a reason")}</option>
            <option
              :for={category <- Baudrate.Moderation.Report.categories()}
              value={category}
            >
              {BaudrateWeb.Helpers.translate_report_category(category)}
            </option>
          </select>
          <%!-- Offered whenever rules are published, and never required: a
          reporter who cannot find the right number must still be able to
          report. The category already says "breaks a rule"; this says which. --%>
          <div :if={@rules != []} id="report-rule-field" class="report-modal-rule-field">
            <label for="report-rule" class="label">
              <span class="label-text">{gettext("Which rule? (optional)")}</span>
            </label>
            <select
              id="report-rule"
              name="rule_id"
              class="report-modal-rule select select-bordered w-full"
            >
              <option value="" selected>{gettext("Not about a specific rule")}</option>
              <option :for={{rule, index} <- Enum.with_index(@rules, 1)} value={rule.id}>
                {gettext("%{number}. %{title}", number: index, title: rule.title)}
              </option>
            </select>
          </div>
          <label for="report-reason" class="label">
            <span class="label-text">{gettext("Reason")}</span>
          </label>
          <textarea
            id="report-reason"
            name="reason"
            class="report-modal-reason textarea textarea-bordered w-full"
            rows="4"
            required
            maxlength="2000"
            placeholder={gettext("Please describe the issue...")}
          ></textarea>
          <div class="modal-action">
            <button type="button" phx-click={@on_close} class="report-modal-cancel btn">
              {gettext("Cancel")}
            </button>
            <button
              type="submit"
              class="report-modal-submit btn btn-error"
              phx-disable-with={gettext("Submitting...")}
            >
              {gettext("Report")}
            </button>
          </div>
        </.form>
      </div>
      <div class="report-modal-backdrop modal-backdrop" phx-click={@on_close}></div>
    </div>
    """
  end

  ## JS Commands

  def show(js \\ %JS{}, selector) do
    JS.show(js,
      to: selector,
      time: 300,
      transition:
        {"transition-all ease-out duration-300",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95",
         "opacity-100 translate-y-0 sm:scale-100"}
    )
  end

  def hide(js \\ %JS{}, selector) do
    JS.hide(js,
      to: selector,
      time: 200,
      transition:
        {"transition-all ease-in duration-200", "opacity-100 translate-y-0 sm:scale-100",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95"}
    )
  end

  @doc """
  Renders the hint under a TOTP code field that each code works once.

  Codes are consumed on use (ADR 0024), so two checks within the same
  30 seconds need two codes. The hint is always shown, never only after a
  failure: showing it for a reused code would tell whoever is guessing that
  the rest of the form was right. Point the input's `aria-describedby` at `id`.
  """
  attr :id, :string, required: true

  def totp_code_hint(assigns) do
    ~H"""
    <p id={@id} class="totp-code-hint text-xs text-base-content/70 mt-1">
      {gettext("Each code works only once. If you just used one, wait for the next code.")}
    </p>
    """
  end

  @doc """
  Renders the security-key answer to a step-up form (ADR 0093), for accounts
  with at least one key or passkey.

  The button asks for an authentication challenge and the
  `WebAuthnAuthenticate` hook, in event mode, hands the browser's assertion
  to `BaudrateWeb.ReauthKeyHook`, which keeps it for the form's submit. The
  form's handler passes `ReauthKeyHook.proof/2` to the context in place of
  the TOTP code. `confirmed` is whether an assertion is being held; the
  status line announces it. With `totp_enabled` the button is offered as the
  alternative to the code, and the code field must then not be `required`.
  `focus_after` is the id of the field to move focus to once the key has
  answered: the password, which comes earlier in the form.
  """
  attr :id, :string, required: true
  attr :focus_after, :string, required: true
  attr :totp_enabled, :boolean, default: false
  attr :confirmed, :boolean, default: false

  def reauth_key(assigns) do
    ~H"""
    <div
      id={@id}
      class="reauth-key space-y-2"
      phx-hook="WebAuthnAuthenticate"
      data-webauthn-mode="event"
    >
      <p :if={@totp_enabled} id={"#{@id}-alternative"} class="reauth-key-alternative text-sm">
        {gettext("Or confirm with your security key or passkey instead of a code.")}
      </p>
      <button
        id={"#{@id}-button"}
        type="button"
        class="reauth-key-button btn btn-sm btn-outline"
        phx-click="reauth_webauthn_begin"
        phx-value-target={@id}
        phx-value-focus={@focus_after}
        aria-describedby={"#{@id}-status"}
      >
        <.icon name={if @confirmed, do: "hero-check-circle", else: "hero-key"} class="w-4 h-4" />
        {if @confirmed,
          do: gettext("Security key confirmed"),
          else: gettext("Use Security Key")}
      </button>
      <p id={"#{@id}-status"} class="reauth-key-status text-xs text-base-content/70" role="status">
        {if @confirmed,
          do: gettext("Security key confirmed. Enter your password to continue."),
          else: gettext("Press the button, then touch or unlock your security key or passkey.")}
      </p>
    </div>
    """
  end

  @doc """
  Renders content behind its content warning, collapsed until the reader asks
  for it (ADR 0052).

  A `<details>` element, not a button and a JavaScript toggle: it is
  keyboard-operable, announced correctly by screen readers and works with
  scripting off, all without a hook. The whole point of a content warning is
  that it holds even when something else has gone wrong.

  `id` must be unique per rendered page (ADR 0018), so derive it from the
  record. The class names deliberately avoid every word a cosmetic-filter list
  targets — a warning hidden by a content blocker would show the content it
  was standing in front of.

  ## Example

      <.content_warning id={"comment-cw-\#{comment.id}"} summary={comment.summary}>
        <.body_html html={comment.body_html} />
      </.content_warning>
  """
  attr :id, :string, required: true
  attr :summary, :string, default: nil, doc: "the warning text; nil renders the generic one"
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def content_warning(assigns) do
    ~H"""
    <details id={@id} class={["content-warning", @class]}>
      <summary class="content-warning-summary cursor-pointer list-none flex items-center gap-2 rounded-lg border border-warning/40 bg-warning/10 px-3 py-2 text-sm">
        <.icon name="hero-eye-slash" class="size-4 shrink-0 text-warning" />
        <span class="content-warning-text font-medium break-words">
          {@summary || gettext("Sensitive content")}
        </span>
        <span class="content-warning-action ml-auto shrink-0 text-xs underline">
          {gettext("Show")}
        </span>
      </summary>
      <div class="content-warning-body mt-2">
        {render_slot(@inner_block)}
      </div>
    </details>
    """
  end

  @doc """
  The images attached to an article, as thumbnails for a list. A list shows
  none of an article behind a content warning (ADR 0052): its page does, once
  the reader opens the warning.
  """
  attr :article, :map, required: true
  attr :class, :any, default: "grid-cols-2 sm:grid-cols-4"

  def article_thumbnails(assigns) do
    ~H"""
    <div
      :if={@article.article_images != [] and !Baudrate.Content.ContentWarning.warned?(@article)}
      class={["article-thumbnails grid gap-2 mt-2", @class]}
    >
      <img
        :for={img <- @article.article_images}
        src={Baudrate.Content.ArticleImageStorage.image_url(img.filename)}
        width={img.width}
        height={img.height}
        class="article-thumbnail w-full aspect-square object-cover rounded-lg border border-base-300"
        loading="lazy"
        alt={Baudrate.Content.ImageAlt.describe(img) || gettext("Image attachment")}
      />
    </div>
    """
  end

  @doc """
  Renders someone else's post collapsed when it matches one of the viewer's
  muted words (ADR 0073), and untouched otherwise.

  Collapsed, never removed: the post keeps its place, so page counts stay
  right, and the reader can open it — the same `<details>` shape as
  `content_warning/1`, working with scripting off. The summary never says
  which word matched: the page may be on a screen someone else can see.

  `matchers` is the viewer's compiled list (`@muted_matchers`, assigned by
  `BaudrateWeb.AuthHooks`); `texts` are what the post shows — title, content
  warning, and the body as `{:html, body}`, whose markup is stripped only when
  there is a word to look for. Pass `own` for the viewer's own post, which is
  never collapsed. With no matchers nothing is built.
  """
  attr :id, :string, required: true
  attr :matchers, :list, default: []
  attr :texts, :list, default: []
  attr :own, :boolean, default: false
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def muted_collapse(assigns) do
    assigns =
      assign(
        assigns,
        :muted?,
        muted?(assigns.matchers, assigns.texts, assigns.own)
      )

    ~H"""
    <details :if={@muted?} id={@id} class={["muted-words", @class]}>
      <summary class="muted-words-summary cursor-pointer list-none flex items-center gap-2 rounded-lg border border-base-300 bg-base-200 px-3 py-2 text-sm">
        <.icon name="hero-speaker-x-mark" class="size-4 shrink-0 opacity-70" />
        <span class="muted-words-text font-medium">
          {gettext("Hidden by your muted words")}
        </span>
        <span class="muted-words-action ml-auto shrink-0 text-xs underline">
          {gettext("Show")}
        </span>
      </summary>
      <div class="muted-words-body mt-2">
        {render_slot(@inner_block)}
      </div>
    </details>
    <%= if !@muted? do %>
      {render_slot(@inner_block)}
    <% end %>
    """
  end

  @doc """
  Whether `muted_collapse/1` hides these texts. An accessible name built from
  the same texts asks this too, or it reads out what the page hides.
  """
  @spec muted?(list(), [String.t() | nil | {:html, String.t() | nil}], boolean() | nil) ::
          boolean()
  def muted?(matchers, texts, own \\ false) do
    own != true and matchers != [] and
      PatternMatcher.any_match?(matchers, Enum.map(texts, &muted_text/1))
  end

  defp muted_text({:html, html}), do: PatternMatcher.text_of(html)
  defp muted_text(text), do: text

  @doc """
  Renders the password policy checklist with a strength meter.

  `strength` is the map returned by `BaudrateWeb.Helpers.password_strength/1`
  (`:length`, `:lowercase`, `:uppercase`, `:digit`, `:special`). Met and unmet
  states are conveyed by icon, colour, and an `sr-only` "Met:"/"Not met:"
  prefix, so colour is never the only signal.
  """
  attr :id, :string, default: "password-strength"
  attr :class, :any, default: nil, doc: "extra classes, e.g. spacing"
  attr :strength, :map, required: true

  def password_requirements(assigns) do
    assigns =
      assign(assigns,
        items: [
          {:length, gettext("At least 12 characters")},
          {:lowercase, gettext("Contains a lowercase letter")},
          {:uppercase, gettext("Contains an uppercase letter")},
          {:digit, gettext("Contains a digit")},
          {:special, gettext("Contains a special character")}
        ],
        met: Enum.count(Map.values(assigns.strength), & &1)
      )

    ~H"""
    <div id={@id} class={["password-requirements space-y-1", @class]}>
      <p class="password-requirements-title text-sm font-medium">
        {gettext("Password requirements:")}
      </p>
      <ul class="password-requirements-list text-sm space-y-0.5">
        <li
          :for={{key, label} <- @items}
          id={"#{@id}-#{key}"}
          class="password-requirement flex items-center gap-1.5"
        >
          <.icon
            name={if @strength[key], do: "hero-check-circle-mini", else: "hero-x-circle-mini"}
            class={["size-4", if(@strength[key], do: "text-success", else: "text-error")]}
            aria-hidden="true"
          />
          <span class="sr-only">
            {if @strength[key], do: gettext("Met:"), else: gettext("Not met:")}
          </span>
          {label}
        </li>
      </ul>
      <progress
        id={"#{@id}-meter"}
        class={[
          "password-requirements-meter progress w-full",
          cond do
            @met <= 1 -> "progress-error"
            @met <= 3 -> "progress-warning"
            true -> "progress-success"
          end
        ]}
        value={@met}
        max="5"
        aria-label={gettext("Password strength")}
        aria-valuetext={
          cond do
            @met <= 1 -> gettext("Weak")
            @met <= 3 -> gettext("Fair")
            true -> gettext("Strong")
          end
        }
      ></progress>
    </div>
    """
  end

  @doc """
  Translates an error message using gettext.
  """
  def translate_error({msg, opts}) do
    # When using gettext, we typically pass the strings we want
    # to translate as a static argument:
    #
    #     # Translate the number of files with plural rules
    #     dngettext("errors", "1 file", "%{count} files", count)
    #
    # However the error messages in our forms and APIs are generated
    # dynamically, so we need to translate them by calling Gettext
    # with our gettext backend as first argument. Translations are
    # available in the errors.po file (as we use the "errors" domain).
    if count = opts[:count] do
      Gettext.dngettext(BaudrateWeb.Gettext, "errors", msg, msg, count, opts)
    else
      Gettext.dgettext(BaudrateWeb.Gettext, "errors", msg, opts)
    end
  end

  @doc """
  Translates the errors for a field from a keyword list of errors.
  """
  def translate_errors(errors, field) when is_list(errors) do
    for {^field, {msg, opts}} <- errors, do: translate_error({msg, opts})
  end

  @doc """
  Renders a link preview card for Open Graph metadata.

  Displays a card with the preview image (if available), title, description,
  and domain. For YouTube URLs, renders an embedded video player using the
  privacy-enhanced `youtube-nocookie.com` domain. For failed previews, shows
  a minimal card with just the URL and domain.

  ## Attributes

    * `preview` — a `%LinkPreview{}` struct (required)
    * `id` — unique per rendered page. A YouTube preview needs it for its
      `phx-hook`, and previews are deduplicated by URL, so two comments linking
      the same video share one `%LinkPreview{}` row and cannot derive a unique
      id from it. Callers scope it with the article, comment or message id.
  """
  attr :preview, :map, required: true
  attr :id, :string, default: nil

  def link_preview(%{preview: %{status: status, url: url}} = assigns)
      when status in ["fetched", "failed"] do
    case extract_youtube_video_id(url) do
      nil -> link_preview_card(assigns)
      video_id -> link_preview_youtube(assign(assigns, :video_id, video_id))
    end
  end

  def link_preview(assigns), do: ~H""

  # Click-to-load (ADR 0045). The poster is the thumbnail we already fetched and
  # stored locally, so nothing is requested from Google until the reader asks.
  # `phx-update="ignore"` keeps LiveView from patching the swapped-in player
  # away when something else on the page changes — a PubSub update used to be
  # enough to stop a playing video.
  defp link_preview_youtube(assigns) do
    assigns = assign_new(assigns, :id, fn -> "link-preview-#{assigns.preview.id}" end)

    ~H"""
    <div class="link-preview-card link-preview-youtube not-prose mt-3 max-w-lg">
      <div
        id={"#{@id}-video"}
        class="link-preview-video aspect-video rounded-lg overflow-hidden border border-base-300"
        phx-hook="YouTubeEmbedHook"
        phx-update="ignore"
        data-video-id={@video_id}
        data-frame-title={@preview.title || gettext("YouTube video")}
      >
        <button
          type="button"
          class="link-preview-video-play relative block h-full w-full cursor-pointer bg-base-300"
          aria-label={youtube_play_label(@preview.title)}
        >
          <img
            :if={@preview.image_path}
            src={@preview.image_path}
            alt=""
            class="link-preview-video-poster object-cover h-full w-full"
            loading="lazy"
          />
          <span class="link-preview-video-badge absolute inset-0 flex items-center justify-center">
            <span class="rounded-full bg-base-100/80 p-4 shadow">
              <.icon name="hero-play" class="size-8" />
            </span>
          </span>
        </button>
      </div>
      <div :if={@preview.title && @preview.status == "fetched"} class="mt-1.5">
        <a
          href={@preview.url}
          target="_blank"
          rel="nofollow noopener noreferrer"
          class="link-preview-title text-sm font-medium link link-hover line-clamp-1"
        >
          {@preview.title}
        </a>
      </div>
    </div>
    """
  end

  # Says where the player comes from, so the click is an informed one — that is
  # the whole point of click-to-load, and a bare "Play" would not be.
  defp youtube_play_label(nil), do: gettext("Play the video. The player loads from YouTube.")

  defp youtube_play_label(title),
    do: gettext("Play “%{title}”. The player loads from YouTube.", title: title)

  defp link_preview_card(%{preview: %{status: "failed"}} = assigns) do
    ~H"""
    <a
      href={@preview.url}
      target="_blank"
      rel="nofollow noopener noreferrer"
      class="link-preview-card link-preview-failed tappable-card card bg-base-200 not-prose overflow-hidden border border-base-300 mt-3 max-w-lg block"
    >
      <div class="card-body p-3">
        <span class="link-preview-url text-sm text-base-content/70 truncate">{@preview.url}</span>
        <span class="link-preview-domain text-xs text-base-content/70">{@preview.domain}</span>
      </div>
    </a>
    """
  end

  defp link_preview_card(%{preview: %{status: "fetched"}} = assigns) do
    ~H"""
    <a
      href={@preview.url}
      target="_blank"
      rel="nofollow noopener noreferrer"
      class="link-preview-card link-preview-fetched tappable-card card card-side bg-base-200 not-prose overflow-hidden border border-base-300 mt-3 max-w-lg"
      aria-label={gettext("Link preview: %{title}", title: @preview.title || @preview.url)}
    >
      <figure :if={@preview.image_path} class="link-preview-figure w-32 shrink-0">
        <img
          src={@preview.image_path}
          alt={gettext("Preview image for %{title}", title: @preview.title || @preview.url)}
          class="link-preview-image object-cover h-full w-full"
          loading="lazy"
          referrerpolicy="no-referrer"
        />
      </figure>
      <div class="card-body p-3">
        <h3 :if={@preview.title} class="link-preview-title card-title text-sm line-clamp-1">
          {@preview.title}
        </h3>
        <p
          :if={@preview.description}
          class="link-preview-description text-xs text-base-content/70 line-clamp-2"
        >
          {@preview.description}
        </p>
        <span class="link-preview-domain text-xs text-base-content/70">{@preview.domain}</span>
      </div>
    </a>
    """
  end

  defp link_preview_card(assigns), do: ~H""

  @doc """
  Renders the RSS and Atom links for one thing — a board, a profile, a tag.

  The site-wide pair lives in the footer; this is the per-page half of the
  same promise, so a reader who is looking at a board can subscribe to *that
  board* without knowing the path (ADR 0057). `id_prefix` gives both links a
  stable id, and the `type` attribute tells a browser extension what it is
  pointing at.
  """
  attr :id_prefix, :string, required: true
  attr :label, :string, required: true
  attr :rss, :string, required: true
  attr :atom, :string, required: true
  attr :class, :string, default: nil

  def feed_links(assigns) do
    ~H"""
    <nav id={@id_prefix} aria-label={@label} class={["feed-links", @class]}>
      <%!--
        Each item is a flex container so its link is a flex item rather than an
        inline box on a line. The RSS link's first child is the icon — a block
        with no text and so no baseline — so as an inline-flex its baseline was
        synthesized from its bottom edge, which made its `li` 22px against
        Atom's 20 and left the two words a pixel apart (2026-09-23).
      --%>
      <ul class="feed-link-list flex flex-wrap items-center gap-x-4 gap-y-1 text-sm opacity-70">
        <li class="feed-link-item flex">
          <.link
            id={"#{@id_prefix}-rss"}
            href={@rss}
            type="application/rss+xml"
            class="feed-link link link-hover inline-flex items-center gap-1"
          >
            <.icon name="hero-rss" class="size-4" />
            {gettext("RSS")}
          </.link>
        </li>
        <li class="feed-link-item flex">
          <.link
            id={"#{@id_prefix}-atom"}
            href={@atom}
            type="application/atom+xml"
            class="feed-link link link-hover inline-flex items-center gap-1"
          >
            {gettext("Atom")}
          </.link>
        </li>
      </ul>
    </nav>
    """
  end

  @doc """
  Offers a fediverse visitor a way to follow this user or board from their own
  instance.

  Two paths, and the first always works: the handle, with a copy button, to
  search for on their own server. Under it, a box for their handle — we ask
  their server where its follow page is and hand them a link to it, which
  saves a copy, a switch of tab and a search.

  A `<details>`, so it is one line until someone wants it, and a plain form
  post, so both halves survive scripting having gone wrong. The form carries
  the *kind and name*, never the actor URI:
  `BaudrateWeb.RemoteFollowController` rebuilds that and re-checks
  eligibility, because a posted URI could otherwise name something this page
  would never have offered.

  Render it only where following is actually possible — a board must satisfy
  `Content.Board.federated?/1`, not merely have `ap_enabled` set.
  """
  attr :id_prefix, :string, required: true
  attr :type, :string, required: true, values: ~w(user board)
  attr :name, :string, required: true, doc: "username or board slug"
  attr :handle, :string, required: true, doc: "the @name@host to show and copy"
  attr :class, :string, default: nil

  def remote_follow(assigns) do
    ~H"""
    <details id={"#{@id_prefix}-remote-follow"} class={["remote-follow", @class]}>
      <summary
        id={"#{@id_prefix}-remote-follow-summary"}
        class="remote-follow-summary btn btn-ghost btn-sm"
      >
        <.icon name="hero-globe-alt" class="size-4" />
        {gettext("Follow from your instance")}
      </summary>

      <div class="remote-follow-body card bg-base-200 mt-2 max-w-md">
        <div class="card-body gap-3 p-4">
          <div class="remote-follow-handle-row flex items-center gap-2 min-w-0">
            <code class="remote-follow-handle text-sm break-all min-w-0">{@handle}</code>
            <button
              id={"#{@id_prefix}-remote-follow-copy"}
              type="button"
              phx-hook="CopyToClipboardHook"
              class="remote-follow-copy btn btn-ghost btn-xs shrink-0"
              data-copy-text={@handle}
              data-copied-label={gettext("Copied!")}
              title={gettext("Copy this handle")}
              aria-label={gettext("Copy this handle")}
            >
              <.icon name="hero-clipboard-document" class="size-4" />
            </button>
          </div>

          <p class="remote-follow-hint text-sm text-base-content/70">
            {gettext("Search for this handle on your own server to follow from there.")}
          </p>

          <form
            id={"#{@id_prefix}-remote-follow-form"}
            method="post"
            action={~p"/remote-follow"}
            class="remote-follow-form flex flex-wrap items-end gap-2"
          >
            <input type="hidden" name="_csrf_token" value={Phoenix.Controller.get_csrf_token()} />
            <input type="hidden" name="type" value={@type} />
            <input type="hidden" name="name" value={@name} />

            <div class="remote-follow-field grow min-w-0">
              <label
                for={"#{@id_prefix}-remote-follow-input"}
                class="remote-follow-label label label-text text-sm"
              >
                {gettext("Or enter your own handle")}
              </label>
              <input
                id={"#{@id_prefix}-remote-follow-input"}
                type="text"
                name="handle"
                inputmode="email"
                autocomplete="off"
                spellcheck="false"
                class="remote-follow-input input input-bordered input-sm w-full"
                placeholder={gettext("@you@example.social")}
              />
            </div>

            <button
              type="submit"
              id={"#{@id_prefix}-remote-follow-submit"}
              class="remote-follow-submit btn btn-primary btn-sm"
            >
              {gettext("Go")}
            </button>
          </form>
        </div>
      </div>
    </details>
    """
  end

  @youtube_url_pattern ~r/^https?:\/\/(?:www\.|m\.)?(?:youtube\.com\/watch\?.*v=|youtu\.be\/|youtube\.com\/embed\/|youtube\.com\/shorts\/)([a-zA-Z0-9_-]{11})/

  @doc false
  def extract_youtube_video_id(url) when is_binary(url) do
    case Regex.run(@youtube_url_pattern, url) do
      [_, video_id] -> video_id
      _ -> nil
    end
  end

  def extract_youtube_video_id(_), do: nil
end
