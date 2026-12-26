defmodule KilnCMSWeb.BlockComponents do
  @moduledoc """
  Renders content blocks to HTML. Shared by public delivery, the previews and
  the in-context editor. Each block is a map `view_blocks/1` builds from the
  typed blocks, with `:type` (string) and `:content`.

  Rich-text HTML and image URLs are sanitized via `KilnCMS.HTMLSanitizer`
  before rendering.
  """
  use Phoenix.Component
  use Gettext, backend: KilnCMSWeb.Gettext
  use KilnCMSWeb, :verified_routes

  alias KilnCMS.Blocks
  alias KilnCMS.Blocks.Outline
  alias KilnCMS.CMS.TypedBlocks
  alias KilnCMS.Forms.Availability
  alias KilnCMS.Forms.DateLimits
  alias KilnCMS.Forms.Logic
  alias KilnCMS.Forms.Uploads
  alias KilnCMS.HTMLSanitizer
  alias KilnCMS.I18n
  alias KilnCMSWeb.ChallengeComponents

  # The rendered width of an image block in the stock reading column.
  @column_image_sizes "(max-width: 768px) 100vw, 768px"

  # The blocks that title themselves at their place in the outline (#3290).
  @titled Outline.titled()

  @doc "The image `sizes` for a block laid out in the reading column."
  @spec column_image_sizes() :: String.t()
  def column_image_sizes, do: @column_image_sizes

  @doc """
  Renders its inner block with Gettext in `locale` — a content record's — so
  the strings Kiln writes into a page's article (a form's labels, a sign-up's
  fields, an embed's fallback title, the byline) are in the language the page
  declares in `<html lang>`, not the request's (#2465).

  Wrapping a component call in `Gettext.with_locale/3` cannot do this: HEEx
  evaluates a template's dynamic parts when the outermost template is turned
  into iodata, long after the wrapper returned. So the slot is rendered to
  iodata here, eagerly, inside the locale, and handed back as already-escaped
  safe HTML. A `nil` locale renders the slot as it is, in the request's locale.
  """
  attr :locale, :string, default: nil
  slot :inner_block, required: true

  def in_locale(%{locale: nil} = assigns) do
    ~H"{render_slot(@inner_block)}"
  end

  def in_locale(assigns) do
    html =
      KilnCMS.CodeBlocks.with_content_locale(assigns.locale, fn ->
        Phoenix.HTML.Safe.to_iodata(~H"{render_slot(@inner_block)}")
      end)

    assigns = assign(assigns, :html, {:safe, html})

    ~H"{@html}"
  end

  attr :block, :map, required: true
  # An image block's `sizes`. Delivery passes `100vw` for a theme that bleeds
  # images past the column (`KilnCMSWeb.ContentHTML.image_sizes/1`). Not
  # threaded into `columns` children, because a cell is never wider than the
  # column.
  attr :image_sizes, :string, default: @column_image_sizes
  # The experiment variant this page was rendered with (#499), threaded down so
  # a form block can carry it back on submission. `nil` on every ordinary page.
  attr :variant, :string, default: nil
  # The locale of the page this block is on. On a multi-locale site a form or
  # sign-up block posts to a path pinned to it (`KilnCMS.I18n.pinned_path/2`),
  # so the response to a submission is in the page's language (#2465). nil —
  # the previews — posts to the bare path.
  attr :locale, :string, default: nil

  # A block whose own render is empty — a video, audio or file placeholder
  # with nothing picked yet, a plugin block with nothing to show, an
  # unexpanded fragment — renders nothing at all, not an empty `.kiln-block`
  # box (#3290). The fired artifact has nothing there either.
  def render_block(%{block: %{type: type, content: nil}} = assigns)
      when type in ~w(video audio file plugin fragment) do
    ~H""
  end

  def render_block(%{block: %{type: type}} = assigns) do
    assigns = assign(assigns, :type, type)

    ~H"""
    <%!-- `data-block-id` is the anchor every surface that wants to point AT a
          block needs — comment pins in the shared preview (#802) first, and
          `KilnCMSWeb.InContextEditLive` already does the same thing with its
          own wrapper. `@block[:id]`, not `@block.id`: a legacy or hand-built
          block map may carry none, and Phoenix omits a nil attribute rather
          than emitting an empty one.

          It rides on public delivery too, since this is the shared render
          path. That is a block's own opaque id and nothing else — no comment,
          author or state travels with it, and `KilnCMS.CMS.Comment` stays
          unreachable from the public and headless surfaces. --%>
    <div class="kiln-block" data-block-id={@block[:id]}>
      <%= cond do %>
        <% @type == "heading" -> %>
          <%!-- `:anchor` is set only on public delivery
                (`KilnCMS.HeadingAnchors.anchor_tree/1`); the LiveView
                previews render without one. The tag is the block's own level
                (#2769), as the fired artifact has it; the size comes from the
                `.kiln-block h1`..`h6` rules. --%>
          <.dynamic_tag phx-no-format tag_name={heading_tag(@block)} id={@block[:anchor]}>{@block.content}</.dynamic_tag>
        <% @type == "rich_text" -> %>
          <%!-- `content` is sanitized-or-trusted at build time (the single
                boundary is the block's own `:web` serializer, see `view/1`);
                rendering it raw avoids re-parsing span-dense highlighted HTML
                on every request. --%>
          <div class="space-y-2">{built_rich_text(@block.content)}</div>
        <% @type == "quote" -> %>
          <blockquote class="border-l-4 border-base-300 pl-3 italic">{@block.content}</blockquote>
        <% @type == "image" -> %>
          <%!-- `<picture>` so a browser that supports WebP/AVIF takes the
                smaller encoding and every other one falls through to the `<img>`
                (#473). The `<source>`s are ordered most-efficient-first by
                `Media.Presentation.sources/1`, because the browser takes the
                first `type` it understands and stops looking. With no
                alternates the element degrades to exactly the `<img>` that was
                here before. --%>
          <picture :if={src = HTMLSanitizer.safe_image_src(@block.content)}>
            <source
              :for={source <- @block[:sources] || []}
              type={source.type}
              srcset={source.srcset}
              sizes={@image_sizes}
            />
            <img
              src={src}
              srcset={@block[:srcset]}
              sizes={@block[:srcset] && @image_sizes}
              alt={@block[:alt] || ""}
              width={@block[:width]}
              height={@block[:height]}
              style={@block[:focal]}
              loading="lazy"
              class="max-w-full rounded"
            />
          </picture>
        <% @type == "columns" -> %>
          <%!-- Nested-layout container (#335): a CSS grid whose cells each hold a
                recursively-rendered child block list. `style` is built from
                allowlisted layout/gap presets (KilnCMS.Blocks.Columns), so it's
                safe as an attribute value. --%>
          <div class="kiln-columns" style={@block[:style]}>
            <div :for={col <- @block[:columns] || []} class="kiln-column space-y-2">
              <.render_block
                :for={child <- col.blocks}
                block={child}
                variant={@variant}
                locale={@locale}
              />
            </div>
          </div>
        <% @type == "gallery" -> %>
          <%!-- Image collection (#482): heading in content, items in :images.
                `style` comes from an allowlisted layout key
                (KilnCMS.Blocks.Gallery.layout_style/1), so it is safe as an
                attribute value — same rule the columns grid follows. Each item
                carries its own srcset/focal/dimensions, resolved by delivery's
                batch media load. --%>
          <section class="kiln-gallery space-y-2">
            <.dynamic_tag
              :if={@block.content not in [nil, ""]}
              tag_name={title_tag(@block)}
              class="text-xl font-bold"
            >
              {@block.content}
            </.dynamic_tag>
            <%!-- A carousel scrolls, so it takes keyboard focus and a name (#2590);
                  grid and masonry have no scroll label and stay untouched. --%>
            <div
              class="kiln-gallery-items"
              style={@block[:style]}
              tabindex={@block[:scroll_label] && "0"}
              role={@block[:scroll_label] && "group"}
              aria-label={@block[:scroll_label]}
            >
              <%!-- Filtered, not guarded per-element: the block's own `:web`
                    serializer drops url-less items entirely, and guarding only
                    the `<img>` would leave an empty captioned figure here that
                    the fired artifact does not have. --%>
              <figure
                :for={image <- gallery_images(@block)}
                class="kiln-gallery-item m-0"
              >
                <picture :if={src = HTMLSanitizer.safe_image_src(image[:url])}>
                  <source
                    :for={source <- image[:sources] || []}
                    type={source.type}
                    srcset={source.srcset}
                    sizes="(max-width: 768px) 50vw, 320px"
                  />
                  <img
                    src={src}
                    srcset={image[:srcset]}
                    sizes={image[:srcset] && "(max-width: 768px) 50vw, 320px"}
                    alt={image[:alt] || ""}
                    width={image[:width]}
                    height={image[:height]}
                    style={image[:focal]}
                    loading="lazy"
                    class="w-full rounded"
                  />
                </picture>
                <figcaption
                  :if={image[:caption] not in [nil, ""]}
                  class="mt-1 text-sm text-base-content/70"
                >
                  {image[:caption]}
                </figcaption>
              </figure>
            </div>
          </section>
        <% @type == "accordion" -> %>
          <%!-- Collapsible panels (#482). Deliberately identical in markup to the
                faq branch below and deliberately different in meaning: this one
                contributes nothing to the structured-data graph. See
                KilnCMS.Blocks.Accordion. --%>
          <section class="kiln-accordion space-y-2">
            <.dynamic_tag
              :if={@block.content not in [nil, ""]}
              tag_name={title_tag(@block)}
              class="text-xl font-bold"
            >
              {@block.content}
            </.dynamic_tag>
            <%!-- Indexed AFTER filtering, matching the block's own serializer.
                  Indexing first would open panel zero of the raw list — so a
                  blank leading row (one click too many on "Add panel") leaves
                  the on-site page with nothing open while the fired artifact
                  opens the first real panel. --%>
            <details
              :for={{panel, index} <- Enum.with_index(accordion_panels(@block))}
              open={index == 0 && @block[:first_open] == true}
              class="kiln-accordion-item rounded border border-base-300 p-2"
            >
              <summary class="cursor-pointer font-medium">{panel["title"]}</summary>
              <p class="mt-1">{panel["content"]}</p>
            </details>
          </section>
        <% @type == "faq" -> %>
          <%!-- GEO Q&A block (#357): title in content, item rows in :items. --%>
          <section class="kiln-faq space-y-2">
            <.dynamic_tag
              :if={@block.content not in [nil, ""]}
              tag_name={title_tag(@block)}
              class="text-xl font-bold"
            >
              {@block.content}
            </.dynamic_tag>
            <details
              :for={item <- @block[:items] || []}
              :if={item["question"] not in [nil, ""]}
              class="kiln-faq-item rounded border border-base-300 p-2"
            >
              <summary class="cursor-pointer font-medium">{item["question"]}</summary>
              <p class="mt-1">{item["answer"]}</p>
            </details>
          </section>
        <% @type == "how_to" -> %>
          <%!-- GEO step-by-step block (#357): name in content, rows in :steps. --%>
          <section class="kiln-howto space-y-2">
            <.dynamic_tag
              :if={@block.content not in [nil, ""]}
              tag_name={title_tag(@block)}
              class="text-xl font-bold"
            >
              {@block.content}
            </.dynamic_tag>
            <p :if={@block[:description] not in [nil, ""]} class="text-base-content/80">
              {@block[:description]}
            </p>
            <ol class="list-decimal space-y-1 pl-5">
              <li :for={step <- @block[:steps] || []} :if={step["text"] not in [nil, ""]}>
                <strong :if={step["name"] not in [nil, ""]}>{step["name"]}</strong>
                {step["text"]}
              </li>
            </ol>
          </section>
        <% @type == "claim" -> %>
          <%!-- GEO sourced claim (#357): the citation renders inline on-site too. --%>
          <p class="kiln-claim">
            {@block.content}
            <cite :if={@block[:source_title] || @block[:source_url]} class="text-sm">
              <%= if href = HTMLSanitizer.safe_href(@block[:source_url]) do %>
                <a href={href} rel="noopener" class="underline">
                  {@block[:source_title] || href}
                </a>
              <% else %>
                {@block[:source_title]}
              <% end %>
            </cite>
          </p>
        <% @type == "divider" -> %>
          <hr class="border-base-300" />
        <% @type == "form" -> %>
          <%!-- nil form (unknown slug, or inactive with no closed message)
                renders nothing on-site. --%>
          <.public_form
            :if={@block[:form]}
            form={@block[:form]}
            variant={@variant}
            action={I18n.pinned_path(@locale, "/forms/" <> @block[:form].slug)}
          />
        <% @type == "newsletter_signup" -> %>
          <.newsletter_signup block={@block} locale={@locale} />
        <% @type == "embed" -> %>
          <%!-- Two shapes, and only the allowlisted hosts get an iframe. --%>
          <div :if={embed = HTMLSanitizer.safe_embed_url(@block.content)} class="aspect-video">
            <iframe
              src={embed}
              title={@block[:title] || gettext("Embedded media")}
              class="h-full w-full rounded"
              allow="accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture"
              allowfullscreen
            />
          </div>
          <%!-- Everything else with resolved oEmbed metadata renders as a card
                (#489): a link, a thumbnail and a title, all escaped scalars. The
                provider's own `html` is never used — see KilnCMS.OEmbed. An
                embed with no metadata falls through to nothing, which is what it
                rendered before the feature existed. --%>
          <a
            :if={embed_card?(@block)}
            href={HTMLSanitizer.safe_href(@block.content)}
            rel="noopener"
            class="kiln-embed-card flex gap-3 rounded border border-base-300 p-3 no-underline hover:bg-base-200"
          >
            <img
              :if={thumb = HTMLSanitizer.safe_image_src(@block[:thumbnail_url])}
              src={thumb}
              alt=""
              loading="lazy"
              class="size-20 shrink-0 rounded object-cover"
            />
            <span class="min-w-0">
              <span class="block font-medium">{@block[:title]}</span>
              <span :if={byline = embed_byline(@block)} class="block text-sm text-base-content/70">
                {byline}
              </span>
            </span>
          </a>
        <% @type in ~w(video audio file plugin) -> %>
          <%!-- The block's own `:web` render, already safe (see `own_web_html/1`). --%>
          {@block.content}
        <% @type == "fragment" -> %>
          <%!-- An unexpanded fragment renders nothing, as its `:web` render does.
                Every surface that can resolve it inlines it first
                (`KilnCMSWeb.BlockViews.document_view_blocks/3`). --%>
        <% true -> %>
          <p>{@block.content}</p>
      <% end %>
    </div>
    """
  end

  @doc """
  The live public form for a form block (see `KilnCMS.CMS.Form`): one input
  per admin-defined field, a visually-hidden honeypot, POSTing to
  `/forms/<slug>` (no CSRF — the endpoint is anonymous and honeypot +
  rate-limited, and fired artifacts couldn't carry a token anyway).

  Set `embed` when rendering inside the iframe page (`/forms/:slug/embed`): it
  adds a hidden marker so the submit response knows to serve the framing-friendly
  CSP, otherwise the thank-you page would be blocked by `frame-ancestors 'self'`.
  Also shared with `KilnCMSWeb.FormHTML`, so new field types work in both places.

  `values` and `errors` are the re-render after a refused submission (#1683):
  the visitor's own input filled back in, and `%{"field" => "message"}` from
  `KilnCMS.Forms.submit/3` shown inline against each field, with a focused
  summary at the top linking to every one. Both default to empty, which is the
  first render. `values` must only ever carry the admin-defined fields' string
  values — the caller builds it (`FormController`), and the honeypot is never
  among them: this component renders it empty unconditionally.

  A field whose type this release doesn't know is not drawn. A form with a
  field condition (#2262, `KilnCMS.Forms.Logic`) is marked for the form
  script (`assets/js/form_enhance.js`, loaded through `challenge_static.js`):
  with no script every field shows, and a conditional field is never
  browser-required. Inside a LiveView (previews) the script leaves the form
  alone, so every field shows there too. A form with no condition renders
  byte for byte as before.

  A form split by page breaks (#2266, `KilnCMS.Forms.Logic.steps/1`) draws
  each step as a `<fieldset>` headed by its title, and the same script
  (`assets/js/form_steps.js`) shows one step at a time with Back and Next, a
  progress line and per-step validation. With no script every step shows,
  one after another, and the form posts once at the end either way. After a
  refused submission the form names the first step with an error
  (`data-kiln-step-open`), so the script opens that one. A form with one
  step renders exactly as one with no page break.
  """
  attr :form, :map, required: true
  attr :embed, :boolean, default: false
  # The experiment variant this page was rendered with (#499), or nil.
  attr :variant, :string, default: nil
  attr :values, :map, default: %{}, doc: "submitted string values by field name (#1683)"
  attr :errors, :map, default: %{}, doc: "field name => error message (#1683)"

  # The fill-time token (#477) to carry. nil mints a fresh one; a re-render
  # passes the visitor's original, still-valid token so the signal keeps
  # measuring from when they first saw the form rather than from the refusal.
  attr :rendered_at, :string, default: nil

  # Where the form posts. nil is the bare `/forms/<slug>`; the standalone form
  # page (#2138) passes the locale-prefixed path it was served under, so a
  # refused submission re-renders in the visitor's language.
  attr :action, :string, default: nil

  def public_form(assigns) do
    # A closed form (#2264) shows why in place of its fields: inactive (only
    # one with a closed message is ever loaded for a public page), or outside
    # its schedule. Decided here, at render time, from the form this page
    # holds, so a page from the cache opens and closes on time. A full form
    # is not known here: its fields render until a submission is refused.
    #
    # A form that needs a file its site can't take (#2263) is closed the same
    # way (`Availability.uploads_status/1`); the submission decides again.
    case Availability.render_status(assigns.form) do
      :open ->
        open_public_form(assigns)

      {:closed, reason} ->
        closed_public_form(
          assign(assigns, :closed_text, Availability.closed_text(assigns.form, reason))
        )
    end
  end

  defp closed_public_form(assigns) do
    ~H"""
    <div
      data-kiln-form-closed={@form.slug}
      class="kiln-form-closed rounded-lg border border-base-300 p-4"
      role="status"
    >
      <p class="text-sm text-base-content/80">{@closed_text}</p>
    </div>
    """
  end

  defp open_public_form(assigns) do
    # A field whose type this release doesn't know (a newer release's) is not
    # drawn (#2262); each field comes with the condition this release applies.
    # A page break (#2266) is not drawn as a field: it splits the form into
    # `steps`, drawn only when there is more than one.
    #
    # A file field (#2263) is not drawn while the form can't take files: an
    # optional one is left out here (a required one closed the form above),
    # and with no file field drawn the form is not `multipart`. A form with
    # one loads the form script for its size check (`file_script`), unless a
    # condition or the steps already do.
    #
    # Conditions are worked out over every field, the undrawn file fields
    # included: a later field whose rule names one keeps its rule, and the
    # form script reads the file as empty (`absent`), as the server does.
    drawn = drawn_fields(assigns.form)
    drawn_names = MapSet.new(drawn, & &1.name)
    all = assigns.form.fields |> KilnCMS.Forms.input_fields() |> Logic.effective_all()
    fields = Enum.filter(all, fn {field, _condition} -> field.name in drawn_names end)

    absent =
      if Enum.any?(fields, &(elem(&1, 1) != nil)),
        do: for({field, _condition} <- all, field.name not in drawn_names, do: field.name),
        else: []

    steps = step_groups(drawn, fields)
    files? = Enum.any?(fields, fn {field, _condition} -> Uploads.file_field?(field) end)

    assigns =
      assigns
      |> assign(:id_prefix, "kiln-form-" <> assigns.form.slug)
      |> assign(:action, assigns.action || "/forms/" <> assigns.form.slug)
      |> assign(:error_items, error_items(assigns.form, assigns.errors, fields))
      |> assign(:multipart, files? && "multipart/form-data")
      |> assign(:file_script, files? and steps == [] and Enum.all?(fields, &is_nil(elem(&1, 1))))
      |> assign(:reselect, files? and assigns.errors != %{})
      |> assign(:fields, fields)
      |> assign(:absent, absent)
      |> assign(:now, DateLimits.local_now(assigns.form))
      |> assign(:conditional, Enum.any?(fields, &(elem(&1, 1) != nil)))
      |> assign(:script_field, Enum.find_value(fields, fn {f, c} -> c && f.name end))
      |> assign(:steps, steps)
      |> assign(:open_step, open_step(steps, assigns.errors))

    # A form with a condition (#2262) is marked for the form script
    # (`assets/js/form_enhance.js`): every field wrapper names its field and a
    # conditional one carries its rule and `condition_extras/1`. A form with
    # none renders byte for byte as before, which is why the wrapper is
    # `phx-no-format`: an absent extra must leave no whitespace behind
    # (`PublicFormGoldenTest`).
    ~H"""
    <form
      method="post"
      action={@action}
      enctype={@multipart}
      class="kiln-form space-y-4 rounded-lg border border-base-300 p-4"
      data-kiln-enhance={@conditional}
      data-kiln-steps={@steps != []}
      data-kiln-step-open={@open_step}
      data-kiln-group-required={@steps != [] && gettext("Tick at least one option.")}
    >
      <%!-- The error summary (#1683). `autofocus` moves focus here on load with
            no script (the page is a plain POST response), and `role="alert"`
            announces it; each item links to its field. --%>
      <div
        :if={@error_items != []}
        id={@id_prefix <> "-error-summary"}
        role="alert"
        tabindex="-1"
        autofocus
        aria-labelledby={@id_prefix <> "-error-summary-title"}
        class="rounded-lg border border-error/40 bg-error/5 p-4 focus:outline-none focus-visible:ring-2 focus-visible:ring-error"
      >
        <h2 id={@id_prefix <> "-error-summary-title"} class="text-sm font-semibold text-error">
          {gettext("There is a problem with your submission")}
        </h2>
        <ul class="mt-2 list-disc space-y-1 ps-5 text-sm">
          <li :for={item <- @error_items}>
            <a
              :if={item.anchor}
              href={"#" <> @id_prefix <> "-" <> item.anchor}
              class="text-error underline underline-offset-2"
            >
              {item.text}
            </a>
            <span :if={!item.anchor} class="text-error">{item.text}</span>
          </li>
        </ul>
      </div>

      <p :if={@form.description} class="text-sm text-base-content/70">{@form.description}</p>

      <%!-- Underscore-prefixed so it can't collide with an admin-defined field name. --%>
      <input :if={@embed} type="hidden" name="_kiln_embed" value="1" />

      <%!-- The fill-time spam signal (#477): a signed "now", so the submit
            handler can tell how long the visitor actually had the form open.
            Also underscore-prefixed. --%>
      <input
        type="hidden"
        name={KilnCMS.Forms.rendered_at_field()}
        value={@rendered_at || KilnCMS.Forms.rendered_at_token()}
      />

      <%!-- The A/B variant this page was rendered with (#499), so a conversion
            is attributed to the arm the visitor actually saw. This is what lets
            a form-submission goal work with no visitor cookie at all: the
            assignment travels with the page rather than with the person. --%>
      <input
        :if={@variant}
        type="hidden"
        name={KilnCMS.Forms.variant_field()}
        value={@variant}
      />

      <%!-- Honeypot: hidden from humans, irresistible to bots. --%>
      <div style="position:absolute;left:-9999px" aria-hidden="true">
        <label>
          {gettext("Leave this field empty")}
          <input type="text" name={KilnCMS.Forms.honeypot_field()} tabindex="-1" autocomplete="off" />
        </label>
      </div><span :for={name <- @absent} hidden data-kiln-field={name}></span>

      <.stepped_fields
        :if={@steps != []}
        steps={@steps}
        form={@form}
        embed={@embed}
        id_prefix={@id_prefix}
        values={@values}
        errors={@errors}
        now={@now}
        reselect={@reselect}
      /><div :if={@steps == []} class="grid grid-cols-1 gap-4 sm:grid-cols-6">
        <div
          :for={{field, condition} <- @fields}
          class={[field_width_class(field), field.field_type == :hidden && "hidden"]}
          data-kiln-field={@conditional && field.name}
          data-kiln-condition={condition && Jason.encode!(condition)}
          phx-no-format
        >
          <.public_form_field
            field={field}
            id_prefix={@id_prefix}
            value={Map.get(@values, field.name, field.default_value)}
            error={Map.get(@errors, field.name)}
            native_required={is_nil(condition)}
            now={@now}
            reselect={@reselect}
          /><.condition_extras :if={condition} script?={field.name == @script_field} />
        </div>
      </div><script :if={@file_script} type="module" src={~p"/assets/js/challenge_static.js"}>
      </script>

      <%!-- Human verification (#2249): nothing unless this form asks for it.
            The token is never echoed back — a re-render draws a fresh one. --%>
      <ChallengeComponents.form_challenge
        :if={@steps == []}
        form={@form}
        id={@id_prefix}
        embedded={@embed}
      />

      <button :if={@steps == []} type="submit" class="btn btn-primary">
        {@form.submit_label || gettext("Submit")}
      </button>
    </form>
    """
  end

  # The steps of a form split by page breaks (#2266), with everything only a
  # stepped form has: the progress line and the Back/Next bar (both hidden
  # until the script shows them), and the last step's end, which holds the
  # human-verification widget and the submit button, and loads the script.
  # One component, placed inline, so a form with one step renders byte for
  # byte as before (`PublicFormGoldenTest`).
  attr :steps, :list, required: true
  attr :form, :map, required: true
  attr :embed, :boolean, required: true
  attr :id_prefix, :string, required: true
  attr :values, :map, required: true
  attr :errors, :map, required: true
  attr :now, :any, required: true
  attr :reselect, :boolean, default: false

  defp stepped_fields(assigns) do
    ~H"""
    <%!-- Stepped (#2266): the script fills this in and shows it. --%>
    <p
      id={@id_prefix <> "-step-progress"}
      class="kiln-form-step-progress text-sm font-medium text-base-content/70"
      aria-live="polite"
      data-kiln-step-progress={
        gettext("Step %{current} of %{total}", current: "%{current}", total: "%{total}")
      }
      hidden
    >
    </p>

    <fieldset
      :for={{step, index} <- Enum.with_index(@steps)}
      id={@id_prefix <> "-step-" <> Integer.to_string(index + 1)}
      class="kiln-form-step space-y-3"
      data-kiln-step={index}
    >
      <legend class="w-full">
        <h2
          id={@id_prefix <> "-step-" <> Integer.to_string(index + 1) <> "-title"}
          tabindex="-1"
          data-kiln-step-title
          class="text-base font-semibold focus:outline-none focus-visible:ring-2 focus-visible:ring-primary rounded"
        >
          {step.title || gettext("Step %{number}", number: index + 1)}
        </h2>
      </legend>
      <p :if={step.description} class="text-sm text-base-content/70">{step.description}</p>
      <div class="grid grid-cols-1 gap-4 sm:grid-cols-6">
        <div
          :for={{field, condition} <- step.fields}
          class={[field_width_class(field), field.field_type == :hidden && "hidden"]}
          data-kiln-field={field.name}
          data-kiln-condition={condition && Jason.encode!(condition)}
        >
          <.public_form_field
            field={field}
            id_prefix={@id_prefix}
            value={Map.get(@values, field.name, field.default_value)}
            error={Map.get(@errors, field.name)}
            native_required={is_nil(condition)}
            now={@now}
            reselect={@reselect}
          />
          <.condition_extras :if={condition} script?={false} />
        </div>
      </div>
    </fieldset>

    <div
      class="kiln-form-step-nav flex items-center justify-between gap-3"
      data-kiln-step-nav
      hidden
    >
      <button type="button" class="btn btn-ghost" data-kiln-step-back>
        {gettext("Back")}
      </button>
      <button type="button" class="btn btn-primary ms-auto" data-kiln-step-next>
        {gettext("Next")}
      </button>
    </div>
    <%!-- Stepped (#2266): the last step's end. The script shows it only
            there; with no script it follows every step. --%>
    <div class="space-y-4" data-kiln-step-final>
      <ChallengeComponents.form_challenge form={@form} id={@id_prefix} embedded={@embed} />
      <button type="submit" class="btn btn-primary">
        {@form.submit_label || gettext("Submit")}
      </button>
    </div>
    <script type="module" src={~p"/assets/js/challenge_static.js"}>
    </script>
    """
  end

  # The form's fields without the file fields it can't take now (#2263). Asked
  # only of a form that has one: the answer needs the site's storage settings.
  defp drawn_fields(form) do
    if Uploads.file_fields(form) != [] and not Uploads.available_for?(form),
      do: Enum.reject(form.fields, &Uploads.file_field?/1),
      else: form.fields
  end

  # The steps to draw (#2266), each with its fields as `{field, condition}`
  # from `fields` (`Logic.effective_all/1` of the input fields), or `[]`
  # when the form has one step or none: it is then drawn as it always was.
  defp step_groups(all_fields, fields) do
    case Logic.steps(all_fields) do
      [_, _ | _] = steps ->
        by_name = Map.new(fields, fn {field, _condition} = pair -> {field.name, pair} end)

        Enum.map(steps, fn step ->
          %{step | fields: Enum.map(step.fields, &Map.fetch!(by_name, &1.name))}
        end)

      _one_or_none ->
        []
    end
  end

  # The step to open after a refused submission (#2266): the first one
  # holding a field with an error, else, for an error on no field (the
  # human-verification check, a form switched off), the last, where the
  # submit button is. `nil` on a first render or an unstepped form.
  defp open_step([], _errors), do: nil
  defp open_step(_steps, errors) when errors == %{}, do: nil

  defp open_step(steps, errors) do
    Enum.find_index(steps, fn step ->
      Enum.any?(step.fields, fn {field, _condition} -> Map.has_key?(errors, field.name) end)
    end) || length(steps) - 1
  end

  # What a field with a condition (#2262) adds after its control: a line
  # saying why it may not apply, which shows only without the script (it
  # hides it once it runs), and on the form's first such field the script
  # itself. An external module, never inline, so every page's
  # `script-src 'self'` covers it, and only on a page with a conditional
  # form, so no other page grows. A module runs once however many forms load
  # it, so the URL is the one `ChallengeComponents` uses, digest included. It
  # is the embed's own bundle (`kiln_challenge_embed`), which also
  # mounts the human-verification widget, idempotently beside public.js or
  # app.js.
  attr :script?, :boolean, required: true

  defp condition_extras(assigns) do
    ~H"""
    <p class="kiln-form-condition-hint mt-1 text-xs text-base-content/70">
      {gettext("Depends on an earlier answer; leave it blank if it doesn't apply.")}
    </p>
    <script :if={@script?} type="module" src={~p"/assets/js/challenge_static.js"}>
    </script>
    """
  end

  # The on-site twin of `KilnCMS.Blocks.NewsletterSignup`'s `:web` render
  # (#1870): same action, same inputs, same honeypot, in the site's kit
  # classes. No CSRF token — `/newsletter/subscribe` is on `:public_form`.
  attr :block, :map, required: true
  attr :locale, :string, default: nil

  defp newsletter_signup(assigns) do
    assigns = assign(assigns, :id_prefix, "kiln-newsletter-" <> (assigns.block[:id] || "signup"))

    ~H"""
    <form
      method="post"
      action={I18n.pinned_path(@locale, KilnCMS.Blocks.NewsletterSignup.action())}
      class="kiln-newsletter-signup space-y-3 rounded-lg border border-base-300 p-4"
    >
      <.dynamic_tag
        :if={present?(@block.content)}
        tag_name={title_tag(@block)}
        class="text-xl font-bold"
      >
        {@block.content}
      </.dynamic_tag>
      <p :if={present?(@block[:intro])} class="text-sm text-base-content/70">{@block[:intro]}</p>

      <div style="position:absolute;left:-9999px" aria-hidden="true">
        <label>
          {gettext("Leave this field empty")}
          <input type="text" name={KilnCMS.Forms.honeypot_field()} tabindex="-1" autocomplete="off" />
        </label>
      </div>

      <div class="flex flex-col gap-3 sm:flex-row sm:items-end">
        <div :if={@block[:collect_name]} class="sm:flex-1">
          <label for={@id_prefix <> "-name"} class="field-label mb-1 block text-sm font-medium">
            {gettext("Name")}
          </label>
          <input
            id={@id_prefix <> "-name"}
            type="text"
            name="name"
            autocomplete="name"
            class="field-input w-full"
          />
        </div>
        <div class="sm:flex-1">
          <label for={@id_prefix <> "-email"} class="field-label mb-1 block text-sm font-medium">
            {gettext("Email")}
          </label>
          <input
            id={@id_prefix <> "-email"}
            type="email"
            name="email"
            required
            autocomplete="email"
            class="field-input w-full"
          />
        </div>
        <button type="submit" class="btn btn-primary">{@block[:button_label]}</button>
      </div>
    </form>
    """
  end

  @doc """
  One admin-defined field of a public form: label, input (typed, with
  placeholder/default), and help text. Extracted from `public_form/1` so the
  form builder's canvas (`FormBuilderLive`) renders the exact same markup —
  the preview can't drift from the public form.
  """
  attr :field, :map, required: true

  # Scopes the input `id` the `<label for>` points at. `public_form/1` passes
  # the form's slug, so two forms on one page that share a field name (both
  # asking for `email`) still get distinct ids.
  attr :id_prefix, :string, default: "kiln-form"

  # What the input shows. `:default` is the first render (the field's own
  # `default_value`); a re-render after a refusal passes the submitted string.
  attr :value, :any, default: :default

  # The refusal message for this field from `KilnCMS.Forms.submit/3`, or nil.
  attr :error, :string, default: nil

  # Whether a required field's controls carry the browser's `required`. A
  # field with a condition (#2262) passes false: it may be hidden, so the
  # browser must not demand an answer the server would then drop. Its
  # controls carry `data-kiln-required` instead, which the form script turns
  # back into `required` while the field is shown, and the server decides.
  attr :native_required, :boolean, default: true

  # The current time in the form's time zone
  # (`KilnCMS.Forms.DateLimits.local_now/2`), which a `no_past` date input's
  # `min` comes from. `nil` uses the deployment's zone.
  attr :now, :any, default: nil

  # A file field after a refused submission (#2263): a browser never keeps a
  # chosen file, so the field says to choose it again.
  attr :reselect, :boolean, default: false

  # A page break (#2266) asks nothing, so it has no control, label or help:
  # the public form draws it as a step, the builder as a divider.
  def public_form_field(%{field: %{field_type: :page_break}} = assigns), do: ~H""

  def public_form_field(assigns) do
    field_id = "#{assigns.id_prefix}-#{assigns.field.name}"
    error_id = assigns.error && field_id <> "-error"
    help_id = assigns.field.help_text && field_id <> "-help"

    current =
      case assigns.value do
        :default -> assigns.field.default_value
        value -> value
      end

    limits_id = if assigns.field.field_type == :file, do: field_id <> "-limits"
    described_by = id_list([error_id, help_id, limits_id])

    assigns =
      assign(assigns,
        # These render their own caption (a legend, the checkbox's own text) or
        # none at all (hidden), so the shared `<label for>` is skipped.
        unlabelled: [:boolean, :radio, :checkboxes, :rating, :hidden],
        field_id: field_id,
        error_id: error_id,
        help_id: help_id,
        limits_id: limits_id,
        current: current,
        described_by: described_by,
        limits: input_limits(assigns.field, assigns.now),
        kiln_required: assigns.field.required == true and not assigns.native_required
      )
      |> assign(:native_required, assigns.field.required == true and assigns.native_required)

    ~H"""
    <label
      :if={@field.field_type not in @unlabelled}
      for={@field_id}
      class="field-label mb-1 block text-sm font-medium"
    >
      {@field.label}
      <span :if={@field.required} class="text-error">
        <span aria-hidden="true">*</span>
        <span class="sr-only">{gettext("required")}</span>
      </span>
    </label>

    <%= case @field.field_type do %>
      <% :text -> %>
        <textarea
          id={@field_id}
          name={@field.name}
          required={@native_required}
          data-kiln-required={@kiln_required}
          placeholder={@field.placeholder}
          aria-invalid={@error && "true"}
          aria-describedby={@described_by}
          class="field-input w-full"
        >{@current}</textarea>
      <% :select -> %>
        <select
          id={@field_id}
          name={@field.name}
          required={@native_required}
          data-kiln-required={@kiln_required}
          aria-invalid={@error && "true"}
          aria-describedby={@described_by}
          class="field-select w-full"
        >
          <option value="">{gettext("Select…")}</option>
          <option :for={opt <- @field.options} value={opt} selected={opt == @current}>
            {opt}
          </option>
        </select>
      <% :boolean -> %>
        <label class="flex items-center gap-2 text-sm">
          <input type="hidden" name={@field.name} value="false" />
          <input
            id={@field_id}
            type="checkbox"
            name={@field.name}
            value="true"
            checked={@current == "true"}
            aria-invalid={@error && "true"}
            aria-describedby={@described_by}
          />
          <span class="font-medium">
            {@field.label}
            <span :if={@field.required} class="text-error">
              <span aria-hidden="true">*</span>
              <span class="sr-only">{gettext("required")}</span>
            </span>
          </span>
        </label>
      <% :radio -> %>
        <fieldset
          id={@field_id}
          aria-invalid={@error && "true"}
          aria-describedby={@described_by}
          class="min-w-0 border-0 p-0"
        >
          <.field_legend field={@field} />
          <div class="space-y-1">
            <label
              :for={{opt, i} <- Enum.with_index(@field.options)}
              class="flex items-center gap-2 text-sm"
            >
              <input
                id={"#{@field_id}-#{i}"}
                type="radio"
                name={@field.name}
                value={opt}
                required={@native_required}
                data-kiln-required={@kiln_required}
                checked={opt == @current}
                class={if i == 0, do: group_target_class()}
              />
              <span>{opt}</span>
            </label>
          </div>
        </fieldset>
      <% :checkboxes -> %>
        <%!-- No per-input `required`: it would demand EVERY box. The group's
              requirement is on the fieldset, and the server enforces it. --%>
        <fieldset
          id={@field_id}
          aria-required={@field.required && "true"}
          aria-invalid={@error && "true"}
          aria-describedby={@described_by}
          class="min-w-0 border-0 p-0"
        >
          <.field_legend field={@field} />
          <div class="space-y-1">
            <label
              :for={{opt, i} <- Enum.with_index(@field.options)}
              class="flex items-center gap-2 text-sm"
            >
              <input
                id={"#{@field_id}-#{i}"}
                type="checkbox"
                name={@field.name <> "[]"}
                value={opt}
                checked={opt in checked_options(@current)}
                class={if i == 0, do: group_target_class()}
              />
              <span>{opt}</span>
            </label>
          </div>
        </fieldset>
      <% :rating -> %>
        <fieldset
          id={@field_id}
          aria-invalid={@error && "true"}
          aria-describedby={@described_by}
          class="min-w-0 border-0 p-0"
        >
          <.field_legend field={@field} />
          <div class="flex flex-wrap gap-3">
            <label
              :for={n <- 1..rating_max(@field)//1}
              class="flex items-center gap-1 text-sm"
            >
              <input
                id={"#{@field_id}-#{n}"}
                type="radio"
                name={@field.name}
                value={n}
                required={@native_required}
                data-kiln-required={@kiln_required}
                checked={to_string(n) == to_string(@current)}
                class={if n == 1, do: group_target_class()}
              />
              <span aria-hidden="true">{n} ★</span>
              <span class="sr-only">
                {gettext("%{n} of %{max}", n: n, max: rating_max(@field))}
              </span>
            </label>
          </div>
        </fieldset>
      <% :hidden -> %>
        <input id={@field_id} type="hidden" name={@field.name} value={@current} />
      <% :file -> %>
        <%!-- One file (#2263). Never a value: a browser sets none on a file
              input. The data attributes are the form script's size check
              (`assets/js/form_files.js`); the server checks either way. --%>
        <input
          id={@field_id}
          type="file"
          name={@field.name}
          required={@native_required}
          data-kiln-required={@kiln_required}
          accept={Uploads.accept_attribute()}
          data-kiln-max-bytes={Uploads.max_bytes()}
          data-kiln-max-total-bytes={Uploads.max_total_bytes()}
          data-kiln-too-large={form_error_message(Uploads.too_large_message())}
          data-kiln-total-too-large={form_error_message(KilnCMS.Forms.files_too_large_message())}
          aria-invalid={@error && "true"}
          aria-describedby={@described_by}
          class="field-input w-full"
        />
        <p id={@limits_id} class="mt-1 text-xs text-base-content/70">
          {gettext(
            "One file: PDF, Word, Excel, PowerPoint or an image. Up to %{file} MB per file, and %{total} MB for all the files of this form.",
            file: megabytes(Uploads.max_bytes()),
            total: megabytes(Uploads.max_total_bytes())
          )}
        </p>
        <p :if={@reselect} class="mt-1 text-xs text-base-content/70" data-kiln-file-reselect>
          {gettext("Choose your file again: it was not kept.")}
        </p>
      <% :number -> %>
        <input
          id={@field_id}
          type="number"
          name={@field.name}
          required={@native_required}
          data-kiln-required={@kiln_required}
          placeholder={@field.placeholder}
          value={@current}
          min={range_attr(@field.min_value)}
          max={range_attr(@field.max_value)}
          step={range_attr(@field.step) || "any"}
          aria-invalid={@error && "true"}
          aria-describedby={@described_by}
          class="field-input w-full"
        />
      <% type
         when type in [:string, :email, :integer, :date, :time, :datetime, :phone, :url] -> %>
        <input
          id={@field_id}
          type={form_input_type(type)}
          name={@field.name}
          required={@native_required}
          data-kiln-required={@kiln_required}
          placeholder={@field.placeholder}
          value={@current}
          min={@limits.min}
          max={@limits.max}
          step={@limits.step}
          aria-invalid={@error && "true"}
          aria-describedby={@described_by}
          class="field-input w-full"
        />
    <% end %>

    <p :if={@error} id={@error_id} class="mt-1 text-sm text-error">
      <span class="sr-only">{gettext("Error:")}</span>
      {form_error_message(@error)}
    </p>
    <p
      :if={@field.help_text && @field.field_type != :hidden}
      id={@help_id}
      class="mt-1 text-xs text-base-content/70"
    >
      {@field.help_text}
    </p>
    """
  end

  # The caption of a radio / checkboxes / rating group: a `<legend>` carries
  # the label (and the required marker) for the whole fieldset.
  attr :field, :map, required: true

  defp field_legend(assigns) do
    ~H"""
    <legend class="field-label mb-1 block text-sm font-medium">
      {@field.label}
      <span :if={@field.required} class="text-error">
        <span aria-hidden="true">*</span>
        <span class="sr-only">{gettext("required")}</span>
      </span>
    </legend>
    """
  end

  # The first input of a radio / checkboxes / rating group is where the error
  # summary's link lands (`error_anchor/1`). Following a fragment link scrolls
  # its target to the top of the viewport, which would hide the group's
  # legend above it; the scroll margin keeps the legend in view.
  defp group_target_class, do: "scroll-mt-12"

  # The checked options of a checkboxes group: the re-rendered submission (a
  # list) or the field's default (a single option).
  defp checked_options(value) when is_list(value), do: value
  defp checked_options(value) when is_binary(value), do: [value]
  defp checked_options(_value), do: []

  defp rating_max(%{max_value: max}) when is_number(max), do: max(trunc(max), 1)
  defp rating_max(_field), do: 5

  defp input_limits(field, nil), do: input_limits(field, DateLimits.local_now(nil))
  defp input_limits(field, now), do: DateLimits.input_attrs(field, now)

  # The ids that are there, as an `aria-describedby` value, or nil for none.
  defp id_list(ids) do
    case Enum.reject(ids, &is_nil/1) do
      [] -> nil
      ids -> Enum.join(ids, " ")
    end
  end

  defp megabytes(bytes), do: div(bytes, 1_000_000)

  defp range_attr(nil), do: nil
  defp range_attr(number), do: KilnCMS.Forms.display_value(number)

  # The summary's lines (#1683), in the form's own field order so it reads top
  # to bottom like the form, keyed to each field's LABEL (the raw `name` is an
  # admin's machine key, not something a visitor has ever seen). An error on no
  # field (`"form"`, when the form was switched off) has no anchor to link to
  # and goes last.
  #
  # A field that is not drawn (a file field while the form can't take files,
  # #2263) has nothing to link to either.
  defp error_items(_form, errors, _drawn) when errors == %{}, do: []

  defp error_items(form, errors, drawn) do
    drawn = MapSet.new(drawn, fn {field, _condition} -> field.name end)

    fields =
      form.fields |> KilnCMS.Forms.input_fields() |> Enum.filter(&Map.has_key?(errors, &1.name))

    names = MapSet.new(fields, & &1.name)

    field_items =
      Enum.map(fields, fn field ->
        %{
          anchor: if(MapSet.member?(drawn, field.name), do: error_anchor(field)),
          text:
            gettext("%{label}: %{message}",
              label: field.label,
              message: form_error_message(errors[field.name])
            )
        }
      end)

    other_items =
      errors
      |> Enum.reject(fn {name, _} -> MapSet.member?(names, name) end)
      |> Enum.sort()
      |> Enum.map(fn {_name, message} -> %{anchor: nil, text: form_error_message(message)} end)

    field_items ++ other_items
  end

  # Where a summary link points (#2268). Following a fragment link focuses its
  # target when that target can take focus, with no script. A group's id is
  # its `<fieldset>`, which cannot, so the link goes to the group's first
  # input instead: focus lands on a control the visitor can act on, and a
  # screen reader announces the legend with it. Radio and checkboxes count
  # their inputs from 0, rating from 1 (`public_form_field/1`). A hidden
  # input can never take focus, so its error is listed without a link. A
  # group with no options (legacy data) has no input to point at.
  defp error_anchor(%{field_type: type, name: name, options: [_ | _]})
       when type in [:radio, :checkboxes],
       do: name <> "-0"

  defp error_anchor(%{field_type: :rating, name: name}), do: name <> "-1"
  defp error_anchor(%{field_type: :hidden}), do: nil
  defp error_anchor(%{name: name}), do: name

  # `KilnCMS.Forms.submit/3` reports refusals as short English fragments. The
  # headless JSON API returns them verbatim as part of its response shape, so
  # they stay untranslated there; the HTML form is read by a person in the
  # page's locale, so the known ones become whole translated sentences here.
  # Anything unrecognised (a message added later) still shows, as-is.
  defp form_error_message("is required"), do: gettext("This field is required.")

  # File fields (#2263, `KilnCMS.Forms.Uploads`).
  defp form_error_message("must be a file"), do: gettext("Choose a file.")
  defp form_error_message("is empty"), do: gettext("This file is empty.")
  defp form_error_message("takes one file only"), do: gettext("Choose one file only.")

  # The JSON route's refusal for anything sent to a file field. An HTML form
  # never gets it; it has a sentence so that none falls through in English.
  defp form_error_message("can't be sent through the API"),
    do: gettext("A file can't be sent this way. Use the form on its own page.")

  defp form_error_message("is too large"),
    do:
      gettext("This file is too large: %{max} MB at most.",
        max: megabytes(Uploads.max_bytes())
      )

  defp form_error_message("are too large together"),
    do:
      gettext("The files are too large together: %{max} MB at most for the whole form.",
        max: megabytes(Uploads.max_total_bytes())
      )

  defp form_error_message("is not a type of file this form takes"),
    do:
      gettext(
        "This kind of file isn't accepted. Send a PDF, a Word, Excel or PowerPoint file, or an image."
      )

  defp form_error_message("has macros, which are not accepted"),
    do:
      gettext(
        "This file has macros, which aren't accepted. Save it without macros and try again."
      )

  defp form_error_message("is protected by a password or restricted"),
    do:
      gettext(
        "This file is protected by a password or restricted. Remove the protection and try again."
      )

  defp form_error_message("could not be accepted, it may be damaged or unsafe"),
    do: gettext("This file couldn't be accepted. It may be damaged or unsafe.")

  defp form_error_message("could not be checked right now, try again later"),
    do: gettext("This couldn't be checked right now. Try again in a few minutes.")

  defp form_error_message("too many files were sent recently, try again later"),
    do: gettext("Too many files were sent recently. Try again in a few minutes.")

  defp form_error_message("can't take a file right now, send the form without it"),
    do: gettext("Files can't be taken right now. Send the form without the file.")

  defp form_error_message("must be an email address"),
    do: gettext("Enter an email address, like name@example.com.")

  defp form_error_message("must be a whole number"), do: gettext("Enter a whole number.")

  defp form_error_message("must be a date (YYYY-MM-DD)"),
    do: gettext("Enter a date in the format YYYY-MM-DD.")

  defp form_error_message("must be a time (HH:MM)"),
    do: gettext("Enter a time in 24-hour format, like 14:30.")

  defp form_error_message("must be a date and time (YYYY-MM-DDTHH:MM)"),
    do: gettext("Enter a date and a 24-hour time, like 2026-12-01 14:30.")

  defp form_error_message("is not one of the allowed options"),
    do: gettext("Choose one of the listed options.")

  defp form_error_message("is no longer accepting submissions"),
    do: gettext("This form is no longer accepting submissions.")

  defp form_error_message("must be a phone number"),
    do: gettext("Enter a phone number, like +1 555 010 0199.")

  defp form_error_message("must be a URL starting with http:// or https://"),
    do: gettext("Enter a web address starting with http:// or https://.")

  defp form_error_message("must be a number"), do: gettext("Enter a number.")

  defp form_error_message("has already been used to send this form"),
    do: gettext("This email address has already been used to send this form.")

  defp form_error_message("did not pass the human-verification check"),
    do:
      gettext("The human-verification check didn't pass. Complete it again, then send the form.")

  defp form_error_message(message) when message in ["is not valid", "must be a boolean"],
    do: gettext("This value isn't valid.")

  defp form_error_message("is too long"), do: gettext("This value is too long.")

  # The refusals that carry a bound (#2269), parsed by the module that builds
  # them. The bound is shown as the server wrote it (`0.5`, not `0,5`): it is
  # the value the visitor has to type, and the number input takes a period.
  defp form_error_message(message) when is_binary(message) do
    case KilnCMS.Forms.error_detail(message) do
      {:min, min} -> gettext("Enter a number of at least %{min}.", min: min)
      {:max, max} -> gettext("Enter a number of at most %{max}.", max: max)
      # The step counts from the minimum, so "steps of", not "a multiple of".
      {:step, step} -> gettext("Enter a number in steps of %{step}.", step: step)
      {:rating_max, max} -> gettext("Choose a rating from 1 to %{max}.", max: max)
      {:message, message} -> message
      date_limit -> date_limit_message(date_limit)
    end
  end

  defp form_error_message(message), do: to_string(message)

  # A refusal from `KilnCMS.Forms.DateLimits`.
  defp date_limit_message(:in_past), do: gettext("Choose a date or time that hasn't passed.")

  defp date_limit_message({:date_min, date}),
    do: gettext("Choose a date on or after %{date}.", date: date)

  defp date_limit_message({:date_max, date}),
    do: gettext("Choose a date on or before %{date}.", date: date)

  defp date_limit_message({:time_min, time}),
    do: gettext("Choose a time no earlier than %{time}.", time: time)

  defp date_limit_message({:time_max, time}),
    do: gettext("Choose a time no later than %{time}.", time: time)

  # "min" rather than "minutes", so a 1-minute slot needs no plural form.
  defp date_limit_message({:slot, minutes, from}) do
    gettext("Choose a time in steps of %{minutes} min, counting from %{time}.",
      minutes: minutes,
      time: from
    )
  end

  @doc """
  Every form the enriched `blocks` render (`columns` children included), in
  order, duplicates kept. Unresolved form blocks (an inactive or unknown slug)
  render nothing and are not listed. Delivery decides a page's
  human-verification policy and ETag from these (#2249).
  """
  @spec block_forms([map()]) :: [map()]
  def block_forms(blocks) when is_list(blocks) do
    Enum.flat_map(blocks, fn
      %{type: "columns", columns: cols} -> Enum.flat_map(List.wrap(cols), &block_forms(&1.blocks))
      %{type: "form", form: %{} = form} -> [form]
      _block -> []
    end)
  end

  def block_forms(_blocks), do: []

  @doc "The enriched `blocks` with `fun` applied to every form `block_forms/1` lists."
  @spec map_block_forms([map()], (map() -> map())) :: [map()]
  def map_block_forms(blocks, fun) when is_list(blocks) do
    Enum.map(blocks, fn
      %{type: "columns", columns: cols} = block ->
        %{block | columns: Enum.map(List.wrap(cols), &map_column_forms(&1, fun))}

      %{type: "form", form: %{} = form} = block ->
        %{block | form: fun.(form)}

      block ->
        block
    end)
  end

  def map_block_forms(blocks, _fun), do: blocks

  defp map_column_forms(column, fun), do: %{column | blocks: map_block_forms(column.blocks, fun)}

  @doc """
  The field's column span on the public form's 6-column grid (`width` on
  `KilnCMS.CMS.FormField`). Shared with the builder canvas.
  """
  @spec field_width_class(map()) :: String.t()
  def field_width_class(%{width: :half}), do: "sm:col-span-3"
  def field_width_class(%{width: :third}), do: "sm:col-span-2"
  def field_width_class(_field), do: "sm:col-span-6"

  defp form_input_type(:email), do: "email"
  defp form_input_type(:integer), do: "number"
  defp form_input_type(:date), do: "date"
  defp form_input_type(:time), do: "time"
  defp form_input_type(:datetime), do: "datetime-local"
  defp form_input_type(:phone), do: "tel"
  defp form_input_type(:url), do: "url"
  defp form_input_type(:string), do: "text"

  # A rich-text view's `content`, which only `view/1` builds, from the block's own
  # `:web` serializer: Portable Text rendered, or stored HTML through the sanitizer.
  # sobelow_skip ["XSS.Raw"]
  defp built_rich_text(html), do: Phoenix.HTML.raw(html)

  @doc """
  The maps `render_block/1` takes, built straight from typed blocks (anything
  `KilnCMS.CMS.TypedBlocks.to_typed/1` accepts: structs, `%Ash.Union{}`s,
  stored or input maps).

  One map per block, with a string `:type`, `:content` (the block's primary
  text, sanitized HTML for rich text), its `:id`, and the data-side fields the
  renderer reads for that type. A `columns` block recurses, carrying its child
  tree and grid `:style`. Every surface renders from these — public delivery
  (which adds media and form enrichment on top, keyed by `:media_id` and
  `:form_slug`), the pop-out and token previews, the release preview and the
  in-context editor — so they cannot disagree about what a block shows.

  This used to go through `TypedBlocks.to_legacy/1` and then a second
  projection off the legacy `%{type, content, data}` shape (#1537). A block
  type with no clause of its own renders as an empty `custom` block, which is
  what that path gave it too. Every core block type has a clause (the block
  view tests check each one), so only a struct that is neither core nor a
  registered plugin's can reach that fallback.

  Fragments are not expanded here: this function has no org or audience to
  resolve one with. `KilnCMSWeb.BlockViews.document_view_blocks/3` inlines
  them first and then calls this.
  """
  @spec view_blocks([term()] | nil) :: [map()]
  def view_blocks(blocks), do: blocks |> TypedBlocks.to_typed() |> view_placed(1)

  # Each block at its place in the outline (#3290): a titled block carries the
  # level its title renders at, and a `columns` block hands its cells the
  # level they nest under — the same walk the fired artifact takes
  # (`KilnCMS.Blocks.Outline`).
  defp view_placed(typed, context) do
    typed
    |> Outline.with_levels(context)
    |> Enum.map(fn {block, level} ->
      block |> view(level) |> Map.put(:id, Map.get(block, :id))
    end)
  end

  defp view(%Blocks.Columns{} = b, context) do
    cols =
      for col <- List.wrap(b.columns), is_map(col) do
        blocks = col |> Map.get("blocks", Map.get(col, :blocks, [])) |> TypedBlocks.to_typed()
        %{blocks: view_placed(blocks, context)}
      end

    %{
      type: "columns",
      content: nil,
      columns: cols,
      style: Blocks.Columns.grid_style(b.layout, b.gap, length(cols))
    }
  end

  defp view(%module{} = b, level) when module in @titled,
    do: b |> view() |> Map.put(:title_level, level)

  defp view(b, _level), do: view(b)

  # The level rides along (#2769), clamped by the block's own rule, so a
  # Markdown `#`/`###` outline is not flattened to `<h2>`s on the live page.
  defp view(%Blocks.Heading{} = b),
    do: %{type: "heading", content: b.text, level: Blocks.Heading.level(b)}

  # The single sanitize boundary for delivered and previewed rich text is the
  # block's own `:web` serializer: stored `legacy_html` is untrusted HTML and is
  # scrubbed there, while Portable Text renders trusted by construction.
  # `render_block/1` prints `content` raw, so rich-text HTML must never reach
  # it any other way.
  defp view(%Blocks.RichText{} = b),
    do: %{type: "rich_text", content: IO.iodata_to_binary(Blocks.render(b, :web) || "")}

  # The alt rides along so every surface shows the alt delivery ships, and
  # `media_id` so delivery can add the srcset, focal point and dimensions of the
  # library item (a loaded MediaItem is a delivery concern, not a preview one).
  defp view(%Blocks.Image{} = b),
    do: %{type: "image", content: b.url, alt: b.alt || "", media_id: b.media_id}

  defp view(%Blocks.Quote{} = b), do: %{type: "quote", content: b.text}

  # Embed metadata (#489) so the previews and the in-context editor show the
  # same card delivery does, rather than an empty figure.
  defp view(%Blocks.Embed{} = b) do
    %{
      type: "embed",
      content: b.url,
      title: b.title,
      author_name: b.author_name,
      provider_name: b.provider_name,
      thumbnail_url: b.thumbnail_url,
      resolved_url: b.resolved_url
    }
  end

  defp view(%Blocks.Divider{}), do: %{type: "divider", content: nil}

  defp view(%Blocks.Form{} = b),
    do: %{type: "form", content: b.form_slug, form_slug: b.form_slug}

  defp view(%Blocks.NewsletterSignup{} = b) do
    %{
      type: "newsletter_signup",
      content: b.heading,
      intro: b.intro,
      button_label: Blocks.NewsletterSignup.button_label(b),
      collect_name: b.collect_name == true
    }
  end

  # Repeating-item blocks (#482): item keys are atoms, to match what
  # `render_block/1` reads; `:srcset`/`:focal` are delivery's to add.
  defp view(%Blocks.Gallery{} = b) do
    %{
      type: "gallery",
      content: b.title,
      style: Blocks.Gallery.layout_style(b.layout),
      scroll_label: Blocks.Gallery.scroll_label(b.layout),
      images:
        for image <- Blocks.Gallery.images(b) do
          %{
            url: image["url"],
            alt: image["alt"],
            caption: image["caption"],
            media_id: image["media_id"]
          }
        end
    }
  end

  defp view(%Blocks.Accordion{} = b) do
    %{
      type: "accordion",
      content: b.title,
      first_open: b.first_open == true,
      panels: Blocks.Accordion.panels(b)
    }
  end

  # GEO blocks (#357): the data-side fields the renderer reads, so every
  # surface shows item rows and citations, not just the primary text.
  defp view(%Blocks.Faq{} = b), do: %{type: "faq", content: b.title, items: Blocks.Faq.items(b)}

  defp view(%Blocks.HowTo{} = b) do
    %{
      type: "how_to",
      content: b.name,
      description: b.description,
      steps: Blocks.HowTo.steps(b)
    }
  end

  defp view(%Blocks.Claim{} = b) do
    %{
      type: "claim",
      content: b.text,
      source_title: b.source_title,
      source_url: b.source_url
    }
  end

  defp view(%Blocks.Custom{} = b), do: %{type: "custom", content: b.content}

  # Self-hosted media and file downloads (#481, #494, #2767) render their own
  # `:web` HTML, the exact fragment the fired artifact carries, so autoplay,
  # caption tracks, scheme filtering and the size badge cannot drift between
  # the two. They resolve no media: every `src`/`href` is the
  # `/media/:id/stream` or `/media/:id/download` route, which
  # `KilnCMSWeb.MediaDownloadController` authorizes on each request. Delivery
  # must never enrich them with a storage URL: that would hand out a gated
  # item's bytes, and stay handed out after an item is gated post-placement.
  defp view(%Blocks.Video{} = b), do: %{type: "video", content: own_web_html(b)}
  defp view(%Blocks.Audio{} = b), do: %{type: "audio", content: own_web_html(b)}
  defp view(%Blocks.File{} = b), do: %{type: "file", content: own_web_html(b)}

  # An unexpanded fragment: nothing, as its own `:web` render gives.
  defp view(%Blocks.Fragment{}), do: %{type: "fragment", content: nil}

  # A plugin-contributed block (D18) has no clause above, and this module cannot
  # grow one per plugin. Its own `:web` serializer is the render: the same HTML
  # the firing engine already publishes for it (`Kiln.Firing.Engine`), so live
  # delivery and every preview agree with the fired artifact instead of drawing
  # an empty `<p>`. Plugin field values are stored raw (`TypedBlocks` sanitizes
  # core types only), which is why `Kiln.Block.Renderer` makes escaping the
  # plugin's job — the same trust this HTML already has when fired.
  defp view(block) do
    if plugin_block?(block) do
      %{type: "plugin", content: own_web_html(block)}
    else
      %{type: "custom", content: nil}
    end
  end

  # Reviewed XSS.Raw: the block's own escaping `:web` render, the exact
  # fragment `Kiln.Firing.Engine` publishes unmodified as the `web` surface;
  # marking it safe here grants it no trust it doesn't already have. Only the
  # plugin fallback and the core media blocks (whose renderers escape every
  # field and scheme-filter pasted URLs) reach it.
  # sobelow_skip ["XSS.Raw"]
  #
  # `nil` when the render is empty, so `render_block/1` draws no wrapper.
  defp own_web_html(block) do
    case block |> Blocks.render(:web) |> List.wrap() |> IO.iodata_to_binary() do
      "" -> nil
      html -> Phoenix.HTML.raw(html)
    end
  end

  defp plugin_block?(%module{}), do: module in Kiln.Plugins.blocks()
  defp plugin_block?(_block), do: false

  # A hand-built or broadcast map may carry no level: it renders as the h2
  # every heading was before levels reached this renderer.
  defp heading_tag(%{level: level}) when level in 1..6, do: "h#{level}"
  defp heading_tag(_block), do: "h2"

  # A titled block's title (#3290), at the level `view_blocks/1` placed it. A
  # hand-built map with none is titled as it always was, directly under the
  # page title.
  defp title_tag(%{title_level: level}) when level in 2..6, do: "h#{level}"
  defp title_tag(_block), do: "h2"

  # The items each renderable surface actually shows, filtered the same way the
  # block modules' own `:web` serializers filter. Two renderers over one block
  # that disagree about which items count is a bug that only shows up as "the
  # published page looks different from the preview".
  defp gallery_images(block) do
    for image <- block[:images] || [], present?(image[:url]), do: image
  end

  defp accordion_panels(block) do
    for panel <- block[:panels] || [], present?(panel["title"]), do: panel
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  # One predicate, shared with the block module's own `card?/1`, so the fired
  # artifact and the live site cannot disagree about when a card exists — the
  # drift the #482 review found between the gallery/accordion renderers.
  defp embed_card?(block) do
    is_nil(HTMLSanitizer.safe_embed_url(block.content)) and
      KilnCMS.Blocks.Embed.card?(%KilnCMS.Blocks.Embed{
        url: block.content,
        title: block[:title],
        resolved_url: block[:resolved_url]
      })
  end

  # "Provider · Author", omitting whichever is missing, nil when both are.
  defp embed_byline(block) do
    case [block[:provider_name], block[:author_name]] |> Enum.filter(&present?/1) do
      [] -> nil
      parts -> Enum.join(parts, " · ")
    end
  end
end
