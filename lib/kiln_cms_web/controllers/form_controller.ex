defmodule KilnCMSWeb.FormController do
  @moduledoc """
  Public endpoints for admin-defined forms (`KilnCMS.CMS.Form`):

    * `GET /api/forms/:slug` — the form's schema as JSON (fields, labels,
      types, options, and each field's `condition`, #2262), so headless
      frontends can render `data-kiln-form` placeholders themselves;
    * `GET /forms/:slug/embed` — the iframe document `/embed.js` frames;
    * `POST /forms/:slug` — the on-site browser submission (form-encoded),
      rendering a thank-you page inside the site's public chrome
      (`KilnCMSWeb.FormHTML.message/1`, #2338), or the iframe's own when the
      submission came from an embed;
    * `POST /api/forms/:slug` — the same pipeline for JSON submissions. A
      success lists under `discarded` the fields whose values were dropped
      because their condition hid them (#2262), when there are any.

  The form's own public page, `GET /forms/:slug` (#2138), is not served here:
  it is the last fallback of `KilnCMSWeb.ContentController`'s miss funnel, so
  a content type that owns the `forms` segment, a path alias or a redirect at
  the same URL keeps precedence. It renders `KilnCMSWeb.FormHTML.show/1`.

  No CSRF (the endpoints are anonymous and fired artifacts couldn't carry a
  token); abuse is bounded by the honeypot (`KilnCMS.Forms`) and the tight
  per-IP `:form` rate bucket in the router pipeline. Submitted IPs feed the
  limiter transiently and are never stored.

  ## Human verification (#2249)

  A form set to `challenge: :always` (and a deployment where forms may ask —
  `KilnCMS.Challenge.form_required?/2`) draws the provider's widget, and every
  submission carries its token as `_kiln_challenge` (or the field the
  provider's own markup posts, such as `g-recaptcha-response`). `KilnCMS.Forms.submit/3` decides; here that
  becomes:

    * the schema's `challenge` — `null`, or what a headless front end needs to
      draw the widget itself;
    * a JSON submission's `challenge` — `"verified"`, or `"held"` when the
      submission was kept for review (no token, solved on a host this
      deployment does not serve, or the provider could not answer). Present
      only when the form asks for a check. A refused token is a 422 with
      `errors._kiln_challenge` and `challenge: "failed"`;
    * the Content-Security-Policy, widened with the provider's origins only on
      a response that draws the widget (`Plugs.ChallengeCsp.widen_for_forms/2`,
      `Embed.content_security_policy/2`).

  A tripped honeypot is never verified, and never calls the provider. A JSON
  answer reads `"verified"` when any token was sent and `"held"` when none
  was, which is what a real submission gets, except for a token the provider
  would refuse: with the honeypot empty, a junk token is the 422 above. So a
  bot that sends junk can tell a tripped honeypot apart, a residual
  `docs/threat-model.md` names.

  ## Redirects (#2264)

  A form can send the visitor somewhere after a successful submission.
  `KilnCMS.Forms.Redirect.after_submission/3` decides where, from what is
  stored and nothing that was submitted, once `KilnCMS.Forms.submit/3` is done.
  Whatever goes wrong there, the answer is the normal success message. Here it
  becomes:

    * on Kiln's own page, a path, or this site's main address in full, when
      the form was served there: a 303. If that page then redirects to
      another origin, Chromium can block it, as below, and the visitor stays
      on the form. The form builder warns about that, for both;
    * on Kiln's own page, any other address: a 200 page with `Refresh`, a
      link and the address (`KilnCMSWeb.FormHTML.continue/1`), and not a
      redirect. The pages' CSP has `form-action 'self'`, and Chromium applies
      it to where a form's answer redirects, so a cross-origin 303 is blocked
      there. A page that then moves on is a navigation of its own, so it needs
      no wider CSP and no script;
    * in an embed: the message, a link that opens in the top window, and the
      address as text, as a sandboxed frame can block the link. It never moves
      on by itself;
    * over JSON: `redirect_url`, the form's stored text, only when there is one
      to use. A path belongs to the site showing the form. The caller decides
      what to do with it.

  A tripped honeypot gets the same answers.

  ## Closed forms (#2264)

  A form outside its open/close schedule, one that holds `max_entries`
  entries, and an inactive one with a `closed_message`
  (`KilnCMS.Forms.get_closed/2`) are closed (`KilnCMS.Forms.Availability`).
  The embed draws the message in place of the fields. A submission gets:

    * on Kiln's own page, a 200 page with the message;
    * in an embed, the iframe's own page with the message;
    * over JSON, a 422 with `closed: true`, `reason` (`"not_open_yet"`,
      `"ended"`, `"full"` or `"inactive"`), `message` and
      `errors.form`, the same text an inactive form was always refused with.

  The schema says whether the form is `accepting` now by its schedule and
  `active` flag. A full form reads `accepting: true` until a submission is
  refused: counting entries is a read of visitor data the schema does not
  make.

  ## Files (#2263)

  A `:file` field takes one file, on the HTML routes only
  (`KilnCMS.Forms.Uploads`). The rendered form is then `multipart/form-data`.

    * The schema lists the field with `type: "file"`, `supported: false`
      (every other field reads `true`), `accept` and `max_bytes`: a headless
      front end can show that the field exists, and can't send it.
    * `POST /api/forms/:slug` takes no file, whatever the body's type. A form
      with a required file field is refused with a 422 and
      `code: "file_upload_unsupported"`; a file sent for an optional one is an
      error on that field.
    * While the form can't take files (its site can't, or the form is not
      held to a human check), a form with a required file field is
      closed on the HTML routes (`{:closed, :uploads_off}`), and the schema's
      `accepting` is false. `POST /api/forms/:slug` never answers that
      reason: it refuses such a form as above, open or not.
    * A request whose files are over 8 MB together never reaches this
      controller: the endpoint's parser answers 413, which
      `KilnCMSWeb.ErrorHTML` words for a form.

  ## Steps (#2266)

  A form split by page breaks is answered in steps. The schema's `fields`
  never lists a page break; the additive top-level `steps` does the
  grouping: `[%{title, description, fields: [name]}]`, in form order
  (`KilnCMS.Forms.Logic.steps/1`). A form with no page break has one step
  holding every field, and a closed one (or one with no field) has none. A
  client may show one step at a time; it still submits every answer once,
  at the end, to the same address.
  """
  use KilnCMSWeb, :controller

  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.SiteSettings
  alias KilnCMS.Forms
  alias KilnCMS.Forms.Availability
  alias KilnCMS.Forms.DateLimits
  alias KilnCMS.Forms.EmbedPolicy
  alias KilnCMS.Forms.Logic
  alias KilnCMS.Forms.Redirect
  alias KilnCMS.Forms.Uploads
  alias KilnCMS.I18n
  alias KilnCMSWeb.ApiError
  alias KilnCMSWeb.Embed
  alias KilnCMSWeb.Params
  alias KilnCMSWeb.Plugs.ChallengeCsp
  alias KilnCMSWeb.Plugs.PublicJsBundle
  alias KilnCMSWeb.Plugs.UrlLocale
  alias KilnCMSWeb.Tenant

  require Logger

  # The embed document is `public` and shared-cacheable under its URL, so its
  # language is the URL's, never the session's (#2595). Not the submissions:
  # a POST is never cached, and its locale already comes from the pinned path.
  plug UrlLocale when action in [:embed]

  # The on-site thank-you, not-found and refused re-render pages load
  # `public.js`, not app.js (#2402): dead renders in `Layouts.public` whose
  # only script is the challenge mount. The embed loads neither (its root
  # layout is its own), and the JSON actions render no page. See
  # `KilnCMSWeb.Plugs.PublicJsBundle`.
  plug PublicJsBundle

  # The embed page is public and changes only when an admin edits the form, so a
  # short shared-cache window is safe; a deactivated form disappears within it.
  #
  # Since #648 the response also carries a `frame-ancestors` the admin can edit
  # at runtime, and a `Cache-Control` window is a window on the *revocation*
  # too: for up to this long after an org narrows its allowlist, a shared cache
  # can still hand the removed parent the permissive policy. Kept at 60s rather
  # than dropped, because that is the same exposure a deactivated form already
  # had and shortening it would not remove the class — a purge would, and there
  # is no CDN API here to purge with. Stated in docs/forms.md so an operator
  # revoking a partner knows to wait a minute rather than assume instant.
  @embed_max_age_seconds 60

  @doc """
  The standalone iframe document a third-party site frames via `/embed.js`.

  Serves the framing-friendly CSP (`KilnCMSWeb.Embed`) in place of the site-wide
  one, whose `frame-ancestors 'self'` would otherwise block cross-origin embeds.
  """
  # Same false positive as `submit/2`: the only `embed_page/2` call here passes
  # a literal, translated string, and `embed_page/2` HTML-escapes every
  # interpolation anyway. No request data reaches the markup raw.
  # sobelow_skip ["XSS.HTML"]
  def embed(conn, %{"slug" => slug} = params) do
    conn = put_embed_locale(conn, params)

    # One header, once the form is known. A raise before it (`Tenant.current_org_id/1`
    # raises by design when the tenant is unresolved, #563) could not carry an
    # earlier one to its 500 anyway: `Phoenix.Controller.Pipeline` hands the
    # error renderer the conn from before this action ran, so an error page is
    # sent under the `:form_embed` pipeline's own policy (#3267).
    #
    # Since #648 it is the form that says who may frame it. A 404 (`form` is
    # nil) gets the deployment-wide policy: naming a form's own allowlist
    # for a slug that does not exist would answer whether it exists.
    form = active_or_closed(slug, Tenant.current_org_id(conn))
    conn = put_embed_csp(conn, form)

    # The response is about to be 200 and then discarded by the browser if this
    # is a cross-origin frame and the policy is closed. Say so once, server-side,
    # so an operator whose embeds broke on upgrade finds out from their own logs
    # rather than from someone else's console (#650).
    Embed.warn_if_framing_blocked(conn, EmbedPolicy.effective(form))

    case form do
      nil ->
        conn
        |> put_status(404)
        |> html(embed_page(gettext("Form not found."), :error))

      form ->
        conn
        |> put_embed_cache(form)
        # The page is rendered through gettext in the URL's locale
        # (`Plugs.UrlLocale`, #2595), or the `?locale=` the snippet asked for
        # (`put_embed_locale/2`, #2597). It used to fall back to the session's on
        # an unprefixed URL, which no `Vary` could key a shared cache on.
        # `Vary` is kept as the rule published HTML follows
        # (docs/performance.md).
        |> put_resp_header("vary", "accept-language")
        |> put_view(KilnCMSWeb.FormHTML)
        |> render(:embed, form: form, action: pinned_action(conn.assigns.locale, form))
    end
  end

  # Never shared while the site's own verification settings could not be read
  # (#2505): the page has no widget, and the next one will.
  defp put_embed_cache(conn, form) do
    if form |> SiteSettings.for_form() |> SiteSettings.transient?(),
      do: put_resp_header(conn, "cache-control", "private, no-store"),
      else: KilnCMSWeb.SharedCache.put_public(conn, "public, max-age=#{@embed_max_age_seconds}")
  end

  # The embed's language. The URL's prefix (`/fr/forms/<slug>/embed`) wins, as
  # on every delivery page (#2595). Unprefixed, `?locale=` picks one: what
  # `embed.js` sends for a `data-kiln-locale` attribute (#2597), since the
  # snippet cannot know which prefixes the site serves. A value the site does
  # not support is the default locale, never a 404, so a typo still draws the
  # form. It is part of the URL, so a shared cache keys on it.
  defp put_embed_locale(%{assigns: %{path_locale: locale}} = conn, _params)
       when is_binary(locale),
       do: conn

  defp put_embed_locale(conn, params) do
    locale = params |> Params.string("locale") |> I18n.normalize()
    Gettext.put_locale(KilnCMSWeb.Gettext, locale)
    assign(conn, :locale, locale)
  end

  # Replace the site-wide CSP (frame-ancestors 'self') with the embed policy.
  # `put_resp_header/3` overwrites, so this wins over `put_secure_browser_headers`.
  #
  # `EmbedPolicy.effective/1` resolves the org rung (#1131) before `Embed` ever
  # sees the form — a form with no list of its own is handed to `Embed` already
  # carrying its org's configured default, so `Embed` itself needs no change.
  #
  # A form that draws the human-verification widget (#2249) gets the provider's
  # origins on every one of its embed responses — the form, its thank-you page
  # and a refused re-render — and no other form does.
  defp put_embed_csp(conn, form) do
    put_resp_header(
      conn,
      "content-security-policy",
      Embed.content_security_policy(EmbedPolicy.effective(form), challenge_sources(form))
    )
  end

  # The same, once `run/3` is done, when the entry may be stored (#3550). The
  # form's policy can need its org's default, which is a read, and nothing
  # that read does may turn a stored entry into an error page: a visitor who
  # sees one sends the form again. So whatever it raises, exits with or
  # throws, the page gets a closed policy (`'self'` only, as an unreadable
  # org default already does in `EmbedPolicy.org_default/1`) and the normal
  # answer. Only the exception's name or the kind is logged, as a database
  # error can carry its query's values.
  defp put_saved_embed_csp(conn, form) do
    put_embed_csp(conn, form)
  rescue
    error -> closed_embed_csp(conn, form, error.__struct__)
  catch
    kind, _reason -> closed_embed_csp(conn, form, kind)
  end

  defp closed_embed_csp(conn, form, reason) do
    Logger.warning(
      "form #{form && form.id}: its framing policy could not be read after a submission " <>
        "(#{inspect(reason)}); framing was closed to other sites"
    )

    put_resp_header(
      conn,
      "content-security-policy",
      Embed.content_security_policy(%{embed_origins: []})
    )
  end

  defp challenge_sources(nil), do: %{}

  defp challenge_sources(form) do
    config = SiteSettings.for_form(form)

    if Challenge.form_required?(config, form),
      do: Challenge.csp_sources(config, :forms),
      else: %{}
  end

  # An embedded form marks its submission so the thank-you page keeps a framing-
  # friendly CSP — otherwise it would render blank inside the iframe.
  defp embedded?(params), do: params["_kiln_embed"] == "1"

  # The active form by its slug, else an inactive one with a closed message
  # (#2264), which renders that message and nothing else.
  #
  # Pinned to the human-verification settings in force now (#2505), so the
  # policy, the widget, the schema and the verdict of one response agree.
  defp active_or_closed(slug, org_id),
    do: SiteSettings.pin(Forms.get_active(slug, org_id) || Forms.get_closed(slug, org_id))

  def schema(conn, %{"slug" => slug}) do
    case active_or_closed(slug, Tenant.current_org_id(conn)) do
      nil ->
        ApiError.send(conn, :not_found, "not_found", "Form not found.")

      %{active: false} = form ->
        json(conn, Map.merge(schema_head(form), %{challenge: nil, fields: [], steps: []}))

      form ->
        json(
          conn,
          Map.merge(schema_head(form), %{
            challenge: schema_challenge(form),
            fields: schema_fields(form),
            steps: schema_steps(form)
          })
        )
    end
  end

  # What every schema carries. `accepting`, `closed_message`, `opens_at` and
  # `closes_at` are additive (#2264): whether the form takes submissions now
  # by its schedule and `active` flag, and the text to show while it does
  # not (nil while it does).
  defp schema_head(form) do
    {accepting, closed_message} =
      case Availability.render_status(form) do
        :open -> {true, nil}
        {:closed, reason} -> {false, Availability.closed_text(form, reason)}
      end

    %{
      slug: form.slug,
      name: form.name,
      description: form.description,
      success_message: form.success_message,
      submit_label: form.submit_label,
      honeypot_field: Forms.honeypot_field(),
      submit_url: "/forms/#{form.slug}",
      accepting: accepting,
      closed_message: closed_message,
      opens_at: form.opens_at && DateTime.to_iso8601(form.opens_at),
      closes_at: form.closes_at && DateTime.to_iso8601(form.closes_at)
    }
  end

  # Additive (#2266): the page breaks' grouping of `fields`, by name. Never
  # called `step`: a field already has a numeric `step`.
  defp schema_steps(form) do
    for step <- Logic.steps(form.fields) do
      %{
        title: step.title,
        description: step.description,
        fields: Enum.map(step.fields, & &1.name)
      }
    end
  end

  defp schema_fields(form) do
    form.fields
    |> Forms.input_fields()
    |> Logic.effective_all()
    |> Enum.map(fn {field, condition} ->
      %{
        name: field.name,
        label: field.label,
        type: field.field_type,
        required: field.required,
        options: field.options,
        help_text: field.help_text,
        placeholder: field.placeholder,
        default_value: field.default_value,
        width: field.width,
        min: schema_min(field),
        max: schema_max(field),
        step: schema_step(field),
        # Additive, like the rest: null unless the field has a limit.
        limits: DateLimits.schema(field, form),
        condition: schema_condition(condition),
        # Additive (#2263): false for a file field, which this API can't
        # take; `accept` and `max_bytes` are null for every other type.
        supported: not Uploads.file_field?(field),
        accept: if(Uploads.file_field?(field), do: Uploads.accept_attribute()),
        max_bytes: if(Uploads.file_field?(field), do: Uploads.max_bytes())
      }
    end)
  end

  # `min`/`max`/`step` are additive (#2261): null for every type that has no
  # such notion. A rating's `max` is its effective star count (5 when unset)
  # and its `min` is always 1.
  defp schema_min(%{field_type: :rating}), do: 1
  defp schema_min(%{field_type: :number, min_value: min}), do: whole_or_float(min)
  defp schema_min(_field), do: nil

  defp schema_max(%{field_type: :rating, max_value: nil}), do: 5
  defp schema_max(%{field_type: :rating, max_value: max}), do: trunc(max)
  defp schema_max(%{field_type: :number, max_value: max}), do: whole_or_float(max)
  defp schema_max(_field), do: nil

  defp schema_step(%{field_type: :number, step: step}), do: whole_or_float(step)
  defp schema_step(_field), do: nil

  # `condition` is additive (#2262): null, or the one this release applies
  # (`Logic.effective/2`), so a rule it can't apply (broken, naming a missing
  # or later field) reads as null and the field as always shown, as it is here.
  defp schema_condition(nil), do: nil
  defp schema_condition(%{action: action, rule: rule}), do: %{action: action, rule: rule}

  # A stored float `5.0` reads as `5` on the wire; `0.5` stays `0.5`.
  defp whole_or_float(value) when is_float(value) and value == trunc(value), do: trunc(value)
  defp whole_or_float(value), do: value

  # What a headless front end needs to draw the widget itself (#2249), or nil
  # when the form asks for no check, or the site's own settings cannot be used
  # and there is no widget to draw (what it is sent is then held).
  defp schema_challenge(form) do
    config = SiteSettings.for_form(form)

    with true <- Challenge.form_required?(config, form),
         %{} = widget <- Challenge.widget(config, :form) do
      Map.merge(Challenge.headless_widget(widget), %{
        required: true,
        field: Forms.challenge_field(),
        without_token: "held"
      })
    else
      _not_required -> nil
    end
  end

  # Form-encoded submission → a thank-you page: on-site inside the site's
  # chrome (`FormHTML.message/1`), embedded as the iframe's own document.
  #
  # The XSS.HTML warning is about the embedded branches' `html/2` and is a
  # false positive: `embed_page/2` HTML-escapes every interpolated value (the
  # admin's success message and the translated heading, via `h/1`) — no
  # request data lands in the markup raw. The on-site pages are HEEx.
  # sobelow_skip ["XSS.HTML"]
  def submit(conn, %{"slug" => slug}) do
    params = submission_params(conn)
    embedded? = embedded?(params)

    # The embed policy goes on after `run/3`, below. A raise inside `run/3` (a
    # DB error, a failed notify enqueue) could not carry an earlier one into
    # its 500: the error renderer gets the conn from before this action ran, so
    # the page is sent under the `:public_form` pipeline's own policy (#3267).
    #
    # The thank-you page has to stay framable by the same parents as the form it
    # was posted from, and since #648 that is the *form's* policy — which needs
    # the form. `run/3` reads `conn` and returns a result; it does not build one,
    # so nothing is lost by resolving the header after it.
    result = run(conn, slug, params, [])
    conn = if embedded?, do: put_saved_embed_csp(conn, submitted_form(result)), else: conn

    case result do
      :not_found when embedded? ->
        conn
        |> put_status(404)
        |> html(embed_page(gettext("Form not found."), :error))

      :not_found ->
        render_message(
          conn,
          404,
          :not_found,
          gettext("This form doesn't exist or no longer takes submissions."),
          nil
        )

      # A tripped honeypot lands here too, and must read exactly like the real
      # thing.
      {:ok, form, _submission} ->
        message = form.success_message || gettext("Thanks — we got your message.")
        redirect = redirect_after(conn, form)

        if embedded?,
          do: html(conn, embed_page(message, :ok, embed_address(redirect))),
          else: render_success(conn, form, message, redirect)

      {:error, form, errors} ->
        render_invalid(conn, form, errors, params, embedded?)

      # Closed by its schedule, full, or inactive with a message (#2264).
      {:closed, form, reason} ->
        render_closed(conn, form, reason, embedded?)
    end
  end

  # The XSS.HTML warning is the same false positive as `submit/2`'s:
  # `embed_page/2` HTML-escapes the admin's closed message.
  # sobelow_skip ["XSS.HTML"]
  defp render_closed(conn, form, reason, embedded?) do
    message = Availability.closed_text(form, reason)

    if embedded?,
      do: html(conn, embed_page(message, :closed)),
      else: render_message(conn, 200, :closed, message, back(conn))
  end

  # After `run/3`, so the entry is already stored. Never raises, and takes
  # nothing from the submission (#2264).
  defp redirect_after(conn, form),
    do: Redirect.after_submission(form, conn.assigns[:current_org], {conn.host, conn.port})

  # A path: a 303, so the browser fetches it with a GET. The target passed
  # every rule `redirect/2` raises on.
  defp render_success(conn, _form, _message, {:ok, %{kind: :local, target: path}}) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_status(303)
    |> redirect(to: path)
  end

  # Another site, or another of this site's hosts. See "Redirects" in the moduledoc for why it isn't a 303.
  #
  # The cache header is Plug's default, set here because this page depends on
  # it. With `no-store`, Back from the other site is an error page in Chromium
  # and Firefox. `private` still keeps shared caches from storing the answer to
  # a submission.
  defp render_success(conn, form, message, {:ok, %{kind: :external, target: url} = redirect}) do
    case Redirect.refresh_header(url, form.id) do
      {:ok, refresh} ->
        conn
        |> put_resp_header("refresh", refresh)
        |> put_resp_header("cache-control", "max-age=0, private, must-revalidate")
        |> put_resp_header("referrer-policy", "no-referrer")
        |> render_public(200, :continue,
          message: message,
          url: url,
          own_site?: redirect.own_site?,
          page_title: KilnCMSWeb.FormHTML.message_heading(:ok)
        )

      :error ->
        render_success(conn, form, message, :none)
    end
  end

  defp render_success(conn, _form, message, :none),
    do: render_message(conn, 200, :ok, message, back(conn))

  # `nil` for a path on a site whose own address isn't known: a link out of
  # the frame must never go to the main site instead.
  defp embed_address({:ok, %{address: address}}), do: address
  defp embed_address(:none), do: nil

  # A refused submission gets the SAME form back (#1683), not a page in its
  # place: the visitor's values filled in, each error against its field's label,
  # and a focused summary on top. It used to be a one-line message page whose
  # Back link was a fresh GET — everything typed was gone, and inside an iframe
  # there was no way back at all. Still a 422, so nothing reading the status
  # (the tests, a monitoring probe, a headless caller that posted form-encoded)
  # sees a change there.
  #
  # Embedded, it is the iframe document again, under the framing policy `submit/2`
  # already put on the conn; on-site, it is the form inside the site's public
  # chrome, under the strict CSP the pipeline set.
  defp render_invalid(conn, form, errors, params, embedded?) do
    assigns = [
      form: form,
      errors: errors,
      values: submitted_values(form, params),
      rendered_at: submitted_rendered_at(params),
      variant: Params.string(params, Forms.variant_field()),
      action: pinned_action(conn.assigns[:path_locale], form)
    ]

    conn = conn |> put_status(422) |> put_view(KilnCMSWeb.FormHTML)

    if embedded? do
      render(conn, :embed, assigns)
    else
      conn
      |> widen_for_challenge(form)
      |> put_root_layout(html: {KilnCMSWeb.Layouts, :root})
      |> put_layout(false)
      |> render(
        :invalid,
        assigns ++
          [
            current_org: conn.assigns[:current_org],
            locale: Gettext.get_locale(KilnCMSWeb.Gettext),
            page_title: form.name
          ]
      )
    end
  end

  # The on-site thank-you and not-found pages (#2338): the same root layout and
  # `Layouts.public` chrome, org and locale as the 422 re-render, under the
  # strict CSP the `:public_form` pipeline set. They used to be a bare string
  # page with no site header, footer or branding. No challenge widening: these
  # pages draw no widget.
  defp render_message(conn, status, kind, message, back_href) do
    render_public(conn, status, :message,
      kind: kind,
      message: message,
      back_href: back_href,
      page_title: KilnCMSWeb.FormHTML.message_heading(kind)
    )
  end

  defp render_public(conn, status, template, assigns) do
    conn
    |> put_status(status)
    |> put_view(KilnCMSWeb.FormHTML)
    |> put_root_layout(html: {KilnCMSWeb.Layouts, :root})
    |> put_layout(false)
    |> render(
      template,
      [
        current_org: conn.assigns[:current_org],
        locale: Gettext.get_locale(KilnCMSWeb.Gettext)
      ] ++ assigns
    )
  end

  # Where a served form posts back to. Posted from `/fr/forms/<slug>` (#2138),
  # or from a content page whose form is pinned to its language (#2465), the
  # corrected re-submit keeps the prefix and so the visitor's language — the
  # default locale's too, since an unprefixed path would take the session's.
  #
  # The embed passes the URL's locale, default included (#2595), so even an
  # unprefixed embed posts under a prefix. A submission's re-render passes the
  # prefix it was posted under, as before.
  defp pinned_action(locale, form),
    do: I18n.pinned_path(locale, "/forms/" <> form.slug)

  # The re-render draws a fresh widget when the form asks for one (#2249), so
  # its policy must allow the provider; any other refusal keeps the strict one.
  defp widen_for_challenge(conn, form) do
    config = SiteSettings.for_form(form)

    if Challenge.form_required?(config, form),
      do: ChallengeCsp.widen_for_forms(conn, config),
      else: conn
  end

  # What goes back into the re-rendered inputs: the form's OWN fields only, and
  # only as plain strings. That leaves out, by construction, every machinery
  # field (`_kiln_*`), anything a bot added, a `%Plug.Upload{}` or a nested
  # map/list, and — named explicitly, since an admin's field could in principle
  # share its name — the honeypot: echoing a honeypot value back would hand the
  # bot the one thing it must never learn it tripped.
  defp submitted_values(form, params) do
    honeypot = Forms.honeypot_field()

    for %{name: name} = field <- Forms.input_fields(form.fields),
        name != honeypot,
        value = submitted_value(field, Map.get(params, name)),
        into: %{},
        do: {name, value}
  end

  # A checkboxes group posts `name[]=a&name[]=b`: a list of strings is kept for
  # it alone. Everything else must be a plain string.
  defp submitted_value(%{field_type: :checkboxes}, list) when is_list(list),
    do: if(Enum.all?(list, &is_binary/1), do: list)

  defp submitted_value(_field, value) when is_binary(value), do: value
  defp submitted_value(_field, _value), do: nil

  # The visitor's original fill-time token (#477), when it still verifies, so a
  # corrected re-submit is timed from when they first opened the form. Anything
  # else — missing, forged, expired — gets a fresh one from the component, the
  # same as a first render; the spam check itself is untouched.
  defp submitted_rendered_at(params) do
    token = Params.string(params, Forms.rendered_at_field())
    if Forms.fill_time_ms(token), do: token
  end

  # What a submission is read from: the request body alone (#3273). Phoenix
  # merges the path's `slug` over the body's, so a field named `slug` read
  # from the merged params got the form's slug in place of the visitor's
  # answer. Every value a submission carries (the fields, the honeypot, the
  # language, the challenge token, the embed marker) travels in the body: the
  # rendered form, the embed and both client libraries post it there.
  defp submission_params(conn), do: conn.body_params

  # Headless (JSON) submission.
  def submit_json(conn, %{"slug" => slug}) do
    params = submission_params(conn)

    # `uploads: false`: this route takes no file (#2263), whatever the body's
    # type. A multipart body is parsed like any other, and its files refused.
    case run(conn, slug, params, uploads: false) do
      :not_found ->
        ApiError.send(conn, :not_found, "not_found", "Form not found.")

      {:unsupported, _form, :file_upload} ->
        conn
        |> put_status(422)
        |> json(%{
          ok: false,
          code: "file_upload_unsupported",
          errors: %{
            "form" => "has a required file upload, which can't be sent through the API"
          }
        })

      {:ok, form, submission} ->
        body =
          %{ok: true, message: form.success_message}
          |> put_challenge(json_challenge(form, submission, params))
          |> put_discarded(json_discarded(form, submission, params))
          |> put_redirect(redirect_after(conn, form))

        json(conn, body)

      {:error, _form, %{} = errors} when is_map_key(errors, "_kiln_challenge") ->
        conn
        |> put_status(422)
        |> json(%{ok: false, errors: errors, challenge: "failed"})

      {:error, _form, errors} ->
        conn |> put_status(422) |> json(%{ok: false, errors: errors})

      # Additive (#2264): `errors.form` is what an inactive form was always
      # refused with, so a client that reads only `errors` still shows it.
      {:closed, form, reason} ->
        conn
        |> put_status(422)
        |> json(%{
          ok: false,
          closed: true,
          reason: Availability.reason_text(reason),
          message: Availability.closed_text(form, reason),
          errors: %{"form" => "is no longer accepting submissions"}
        })
    end
  end

  # `challenge` in a JSON submission's answer (#2249): only when the form asks
  # for a check. A tripped honeypot was never verified, and answers as the real
  # thing would have — "verified" with a token, "held" without one, and "held"
  # either way while the site has no provider to ask (`config.held`). A secret
  # that does not decrypt is only found by the check itself, like an outage of the
  # provider, and those answer "verified" here.
  defp json_challenge(_form, %{challenge: :passed}, _params), do: "verified"
  defp json_challenge(_form, %{challenge: held}, _params) when not is_nil(held), do: "held"

  defp json_challenge(form, :discarded, params) do
    config = SiteSettings.for_form(form)

    if Challenge.form_required?(config, form) do
      if config.held != nil or Forms.challenge_token(params, form) in [nil, ""],
        do: "held",
        else: "verified"
    end
  end

  defp json_challenge(_form, _submission, _params), do: nil

  defp put_challenge(body, nil), do: body
  defp put_challenge(body, value), do: Map.put(body, :challenge, value)

  # `discarded` in a JSON submission's answer (#2262), additive: the fields
  # whose values were sent but dropped because their condition hid them, in
  # form order. Only when there are any. A tripped honeypot answers as the
  # real thing would have.
  defp json_discarded(form, :discarded, params), do: Forms.hidden_answers(form, params)
  defp json_discarded(_form, submission, _params), do: Forms.discarded_fields(submission)

  defp put_discarded(body, []), do: body
  defp put_discarded(body, names), do: Map.put(body, :discarded, names)

  # `redirect_url` in a JSON submission's answer (#2264), additive: the form's
  # stored text, only when it passed the checks just now.
  defp put_redirect(body, {:ok, %{saved: saved}}), do: Map.put(body, :redirect_url, saved)
  defp put_redirect(body, :none), do: body

  # The form a `run/3` result was about, if it found one — the thank-you page's
  # framing policy comes from it (#648).
  #
  # No catch-all: `run/4` is twenty lines below and returns exactly these four
  # on the HTML route (`{:unsupported, …}` only with `uploads: false`),
  # and a fourth one added later should fail loudly in the suite rather than
  # quietly fall back to the deployment policy on a public route.
  defp submitted_form({:ok, form, _submission}), do: form
  defp submitted_form({:error, form, _errors}), do: form
  defp submitted_form({:closed, form, _reason}), do: form
  defp submitted_form(:not_found), do: nil

  defp run(conn, slug, params, extra) do
    case active_or_closed(slug, Tenant.current_org_id(conn)) do
      nil ->
        :not_found

      %{active: false} = form ->
        {:closed, form, :inactive}

      form ->
        opts =
          [
            locale: Params.string(params, "locale"),
            remote_ip: client_ip(conn),
            # Who a file's bytes are charged to (#2263); never stored.
            client_key: KilnCMSWeb.RateLimit.client_key(conn.remote_ip)
          ] ++ extra

        case Forms.submit(form, params, opts) do
          # A tripped honeypot reports success too (see the moduledoc for
          # the one answer it cannot mimic).
          {:ok, submission_or_discarded} -> {:ok, form, submission_or_discarded}
          {:error, {:closed, reason}} -> {:closed, form, reason}
          {:error, {:unsupported, what}} -> {:unsupported, form, what}
          {:error, errors} -> {:error, form, errors}
        end
    end
  end

  # The client's address (behind trusted proxies, `Plugs.ClientIp`), for the
  # verification provider only when the operator turned `send_remote_ip` on.
  defp client_ip(%Plug.Conn{remote_ip: ip}) when is_tuple(ip),
    do: ip |> :inet.ntoa() |> to_string()

  defp client_ip(_conn), do: nil

  # The embedded thank-you / not-found page: a chrome-free iframe document. It
  # loads `app.css` so the message shares the site kit (ember tokens, `.card`)
  # with the embed form, and `/embed-frame.js` so the iframe shrinks to the
  # message. External script only, so the embed CSP stays `script-src 'self'`.
  # The on-site equivalents are `FormHTML.message/1` (#2338).
  #
  # `address` (#2264) is where the form's redirect goes. The link opens it in
  # the top window, and it is shown as text too, for a frame whose sandbox
  # blocks the link.
  defp embed_page(message, kind, address \\ nil) do
    {tone_class, heading} = embed_tone(kind)

    """
    <!DOCTYPE html>
    <html lang="#{h(Gettext.get_locale(KilnCMSWeb.Gettext))}">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <title>#{h(message)}</title>
      <link rel="stylesheet" href="/assets/css/app.css">
      <script defer src="/embed-frame.js"></script>
    </head>
    <body class="kiln-embed-body bg-transparent p-4">
      <div class="card card-pad">
        <h1 class="text-lg font-semibold tracking-tight #{tone_class}">#{h(heading)}</h1>
        <p class="mt-2 text-sm text-base-content/80">#{h(message)}</p>#{embed_continue(address)}
      </div>
    </body>
    </html>
    """
  end

  defp embed_continue(nil), do: ""

  defp embed_continue(address) do
    """

        <p class="mt-4">
          <a data-role="continue" href="#{h(address)}" target="_top" rel="noreferrer noopener" class="btn btn-primary btn-sm">#{h(gettext("Continue"))}</a>
        </p>
        <p class="mt-3 text-xs text-base-content/70">#{h(gettext("If the link doesn't open, copy this address into your browser:"))}</p>
        <p data-role="redirect-address" class="mt-1 break-all font-mono text-xs">#{h(address)}</p>
    """
    |> String.trim_trailing("\n")
  end

  defp embed_tone(:error), do: {"text-error", gettext("Something needs fixing")}
  defp embed_tone(:ok), do: {"text-base-content", gettext("Thank you")}
  defp embed_tone(:closed), do: {"text-base-content", gettext("This form is closed")}

  # Only same-origin referers are offered as a back link (an open redirect
  # otherwise). Anything else falls back to no link.
  defp back(conn) do
    with [referer] <- get_req_header(conn, "referer"),
         %URI{host: host, path: path} when is_binary(path) <- URI.parse(referer),
         true <- host in [nil, conn.host],
         true <- local_path?(path) do
      path
    else
      _ -> nil
    end
  end

  # A same-host referer can still carry a path a browser reads as another
  # host: `//evil.example/x` is protocol-relative, and browsers treat `\`
  # like `/`, so `/\evil.example` is one too.
  defp local_path?("/" <> rest), do: not String.starts_with?(rest, ["/", "\\"])
  defp local_path?(_path), do: false

  defp h(value) do
    value |> to_string() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
  end
end
