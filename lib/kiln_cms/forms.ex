defmodule KilnCMS.Forms do
  @moduledoc """
  The public-form submission pipeline (admin-defined forms — see
  `KilnCMS.CMS.Form`).

  `submit/3` takes the raw visitor params and runs the whole gauntlet:

    * **honeypot** — the rendered form carries a visually-hidden `website`
      input; bots that fill it get a *fake success* (the submission is
      silently discarded, giving spam software nothing to learn from). No
      admin field may take that name (`reserved_field_names/0`, #2267): a
      field that already had it keeps working, but a visitor who fills it
      trips the honeypot, so the builder flags it. `locale` is reserved the
      same way (#2716): it is the param that records the submission's
      language (`submit/3`'s `:locale`);
    * **coercion + validation** per `FormField` (required, type coercion to
      JSON-native values, select membership, email shape), unknown keys
      dropped. Fields are taken in form order, and a field its condition
      hides (#2262, `KilnCMS.Forms.Logic`) is skipped: never required, and
      whatever was sent for it is dropped, so it reaches neither storage, the
      spam checks, the mail nor the webhook. A field whose type this release
      doesn't know (`known_fields/1`) is skipped the same way;
    * **human verification** (#2249) — only for a form that asks for it
      (`KilnCMS.Challenge.form_required?/2`), and only once the fields are
      valid, so a typo never spends the visitor's token. The token rides in
      `challenge_field/0` (or the field the configured provider's own markup
      posts, such as `g-recaptcha-response`). `KilnCMS.Challenge.Gate.form/3` decides: a refused
      token returns the form with an error, and a missing token, one solved
      on another host or one the provider could not check is *held* — stored
      as spam, so nothing below runs for it. The outcome is kept on the
      submission (`FormSubmission.challenge`);
    * **storage** as a `FormSubmission` (privacy-first: no IP/user agent),
      scored against the `Kiln.Forms.SpamCheck` registry (#477);
    * **notification** — when the form has a `notify_email` and the
      submission wasn't scored `:spam`, an Oban job on the `:mail` queue
      mails that address the answers, or only a link to the form's entries
      (`KilnCMS.Forms.NotificationContents`). The job carries the submission's id, never its
      data (#2992): the worker reads the submission back when it runs
      (`delivery_submission/2`), so a submission deleted or marked spam in
      the meantime sends nothing;
    * **autoresponder** (#468) — when the form has one turned on and declares
      an `:email` field the submission filled in, a token-templated
      confirmation email goes back to the *submitter* — see
      `KilnCMS.Forms.Autoresponder`. Same `:spam` exclusion. It is withheld,
      and only it, once the address's budget (`KilnCMS.Forms.AutoresponderThrottle`,
      one per ten minutes and five a day per site) or the hourly ceilings on
      anonymous mail (`KilnCMS.Mail.AnonymousCeiling`) are spent; the visitor
      sees no difference;
    * **webhook** — dispatches the `form.submitted` event with the form slug
      and coerced data, same `:spam` exclusion.

  Rate limiting happens at the controller (`KilnCMSWeb.RateLimit`, `:form`
  bucket) so the transient IP never reaches this module. What does reach it
  is `:client_key`, the limiter's own key for the address, which the byte
  budget for files is charged to and which is never stored.

  ## Files (#2263)

  A `:file` field takes one file. It is only looked at with the other fields
  (is it one file, how large is it really), and nothing reads it until the
  honeypot, every other field, the sizes and first bytes, human verification
  (which must be *passed* when the form asks for it: a submission with a file
  is never held) and the byte budget have all let the submission through. Then every file is checked,
  scanned and cleaned, then stored privately, and the entry is created with
  the files attached in its own transaction; its `data` holds each file's
  cleaned name and nothing else. See `KilnCMS.Forms.Uploads`.

  ## Who the pipeline runs as

  A visitor has no actor, so everything the pipeline does past the policy-
  checked `get_active/2` runs as `system/0` (#1659): a `KilnCMS.SystemActor`
  admitted by name to `Form`'s `read`, `FormField`'s `for_form`,
  `FormSubmission`'s `create` and `for_delivery`, and `SiteEmbedSettings`' and
  `SiteFormRedirects`' `read` — see `docs/policy-matrix.md`, "The system actor". It cannot edit or
  delete a form, and reads a submission back only by the id a mail job
  names; it cannot list, re-mark or delete one.
  """

  alias KilnCMS.Challenge.Gate
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Errors.FormEntryLimit
  alias KilnCMS.CMS.FormSubmission
  alias KilnCMS.CMS.Validations.FormFieldConfig
  alias KilnCMS.Forms.Autoresponder
  alias KilnCMS.Forms.AutoresponderThrottle
  alias KilnCMS.Forms.Availability
  alias KilnCMS.Forms.DateLimits
  alias KilnCMS.Forms.Files
  alias KilnCMS.Forms.Logic
  alias KilnCMS.Forms.UploadBudget
  alias KilnCMS.Forms.Uploads
  alias KilnCMS.Mail.AnonymousCeiling
  alias KilnCMS.StorableText

  # See `with_actor/2`.
  @actor_override {__MODULE__, :actor_override}

  @honeypot_field "website"
  # The param a submission's language is recorded from (`submit/3`'s
  # `:locale`, read by `KilnCMSWeb.FormController` from the same params as the
  # fields), so no field may take it either (#2716).
  @locale_field "locale"
  @rendered_at_field "_kiln_rendered_at"
  # The human-verification token (#2249), and the name Turnstile's own markup
  # would post it under — accepted when ours is absent, so a headless front
  # end that dropped in the stock widget is not held for the name. The
  # configured provider's own field (`response_field`) is accepted the same
  # way, before this one.
  @challenge_field "_kiln_challenge"
  @challenge_alias "cf-turnstile-response"
  @challenge_refused "did not pass the human-verification check"
  # With a file, and the provider could not be asked (#2263).
  @challenge_unavailable "could not be checked right now, try again later"
  # Carries the experiment variant the page was rendered with (#499).
  @variant_field "_kiln_variant"
  @rendered_at_salt "form_rendered_at"
  # Bounds how long a rendered-but-unsubmitted form is honored, so the token
  # can't be replayed indefinitely — not a security boundary (nothing sensitive
  # rides in it, just a millisecond timestamp), only a sanity window.
  @rendered_at_max_age :timer.hours(24)

  # The refusals that carry a bound. `submit/3` builds them from these
  # prefixes and `error_detail/1` parses them back with the same ones, so the
  # HTML form's translation (#2269) cannot drift from the JSON API's English.
  @min_prefix "must be at least "
  @max_prefix "must be at most "
  @step_prefix "must be a multiple of "
  @rating_prefix "must be a rating from 1 to "
  @too_long "is too long"
  # An address that has used up the form's `max_entries_per_email` (#2264).
  @email_used "has already been used to send this form"

  # File fields (#2263, `KilnCMS.Forms.Uploads`). `@files_field` carries a
  # refusal that is about the submission's files together, not one field.
  @files_field "_kiln_files"
  @files_too_large "are too large together"
  @files_over_budget "too many files were sent recently, try again later"
  @uploads_off "can't take a file right now, send the form without it"
  @uploads_headless "can't be sent through the API"

  @doc """
  The actor the form pipeline runs as: the submission write and the field
  read behind it, the notification and autoresponder workers' re-reads, the
  autoresponder-template validation's field read and the embed route's
  per-site default (`KilnCMS.Forms.EmbedPolicy`). See "Who the pipeline runs
  as" above.
  """
  @spec system() :: KilnCMS.SystemActor.t() | nil
  def system do
    case Process.get(@actor_override, :unset) do
      :unset -> KilnCMS.SystemActor.new(:forms)
      actor -> actor
    end
  end

  @doc false
  # Test seam (#1659): run `fun` with `system/0` answering `actor` in this
  # process. It exists so a test can take the grant away and prove that the
  # reads the pipeline decides on fail CLOSED rather than filtering to
  # "nothing", which is how a refused read answers. Process-local, and nothing
  # on a request path calls it; code that could call it could equally pass
  # any actor it liked.
  @spec with_actor(term(), (-> result)) :: result when result: term()
  def with_actor(actor, fun) do
    previous = Process.get(@actor_override, :unset)
    Process.put(@actor_override, actor)

    try do
      fun.()
    after
      if previous == :unset,
        do: Process.delete(@actor_override),
        else: Process.put(@actor_override, previous)
    end
  end

  @doc "The honeypot input name rendered into public forms."
  @spec honeypot_field() :: String.t()
  def honeypot_field, do: @honeypot_field

  @doc """
  The machine names no `KilnCMS.CMS.FormField` may take:

    * the honeypot input's (#2267). A field named like it would discard
      every submission that fills it;
    * `locale` (#2716), the param a submission's language is recorded from.
      A visitor's answer to a field named like it would also be recorded as
      the submission's language.

  `KilnCMS.CMS.Validations.ReservedFieldName` refuses them, the form builder
  flags a field that already carries one, and a form duplicate renames it in
  the copy. `reserved_field_reason/1` says which reason applies.
  """
  @spec reserved_field_names() :: [String.t()]
  def reserved_field_names, do: [@honeypot_field, @locale_field]

  @doc "Whether `name` is one of `reserved_field_names/0`."
  @spec reserved_field_name?(term()) :: boolean()
  def reserved_field_name?(name), do: name in reserved_field_names()

  @doc """
  Why `name` is reserved (`reserved_field_names/0`): `:honeypot` (spam
  protection), `:locale` (the submission's language), or `nil` for a name
  that isn't.
  """
  @spec reserved_field_reason(term()) :: :honeypot | :locale | nil
  def reserved_field_reason(@honeypot_field), do: :honeypot
  def reserved_field_reason(@locale_field), do: :locale
  def reserved_field_reason(_name), do: nil

  @doc """
  A machine name based on `base` that none of `fields` carries: `base` itself,
  else `base_2`, `base_3`, … (field duplicate and form duplicate). A reserved
  `base` is never returned as is.
  """
  @spec unique_field_name(String.t(), [map()]) :: String.t()
  def unique_field_name(base, fields) do
    taken = MapSet.new(fields, & &1.name)

    [base | Enum.map(2..1000, &"#{base}_#{&1}")]
    |> Enum.find(&(!MapSet.member?(taken, &1) and !reserved_field_name?(&1)))
  end

  @doc "The human-verification token's input name on public forms (#2249)."
  @spec challenge_field() :: String.t()
  def challenge_field, do: @challenge_field

  @doc """
  The human-verification token `params` carry for `form`: `challenge_field/0`;
  when that is absent or blank, the own field of the provider the form's site
  uses (reCAPTCHA's
  `g-recaptcha-response`, which its widget adds inside the form); and last
  Turnstile's `cf-turnstile-response`.
  """
  @spec challenge_token(map(), map() | nil) :: term()
  def challenge_token(params, form) when is_map(params) do
    [@challenge_field, provider_field(form), @challenge_alias]
    |> Enum.reject(&is_nil/1)
    |> Enum.find_value(fn field ->
      case Map.get(params, field) do
        blank when blank in [nil, ""] -> nil
        token -> token
      end
    end)
  end

  defp provider_field(form) do
    case KilnCMS.Challenge.SiteSettings.for_form(form).descriptor do
      %{response_field: field} when is_binary(field) -> field
      _none -> nil
    end
  end

  @doc """
  The error `submit/3` reports under `challenge_field/0` when the provider
  refused the token. Short English, like every other refusal here: the JSON
  API returns it verbatim, and the HTML form translates it.
  """
  @spec challenge_refused_message() :: String.t()
  def challenge_refused_message, do: @challenge_refused

  @doc "The fill-time token's hidden input name, rendered into public forms."
  @spec rendered_at_field() :: String.t()
  def rendered_at_field, do: @rendered_at_field

  @doc """
  A signed token carrying "now", minted when a public form renders — the
  fill-time spam signal (#477, `Kiln.Forms.SpamCheck.Checks.FillTime`).
  Signed (not encrypted): the value itself, a millisecond timestamp, is not
  sensitive; signing only stops a submitter from just supplying their own
  "I rendered ages ago" timestamp.
  """
  @spec rendered_at_token() :: String.t()
  def rendered_at_token,
    do:
      Phoenix.Token.sign(KilnCMSWeb.Endpoint, @rendered_at_salt, System.system_time(:millisecond))

  @doc """
  How long ago (in milliseconds) a form carrying `token` was rendered, or
  `nil` when the token is missing, forged, older than
  #{div(@rendered_at_max_age, 60_000)} minutes, or the computed delta is
  negative — a headless/JSON caller with no rendered page to time simply
  sends none, and gets `nil` here rather than an error.

  The negative case is deliberate, not a stray guard: on a multi-node
  deployment, the node that minted the token and the node verifying it can
  disagree by however much their clocks have drifted. Flooring a negative
  delta to `0` would read as "submitted instantly" on every request that
  happens to land on a node running slightly behind — indistinguishable from
  a genuine bot and, unlike a bot, load-bearing on nothing the visitor did.
  `nil` (no signal) is the honest answer to "we can't tell."
  """
  @spec fill_time_ms(term()) :: non_neg_integer() | nil
  def fill_time_ms(token) when is_binary(token) do
    case Phoenix.Token.verify(KilnCMSWeb.Endpoint, @rendered_at_salt, token,
           max_age: div(@rendered_at_max_age, 1000)
         ) do
      {:ok, rendered_at_ms} ->
        case System.system_time(:millisecond) - rendered_at_ms do
          delta when delta >= 0 -> delta
          _negative -> nil
        end

      {:error, _reason} ->
        nil
    end
  end

  def fill_time_ms(_token), do: nil

  @doc """
  One active form by slug within `org` (the request's site — epic #336), fields
  included, or nil. `org` defaults to the sole org so any tenant-less caller keeps
  working under the single-org rollout.
  """
  @spec get_active(String.t(), Ash.ToTenant.t() | nil) :: struct() | nil
  def get_active(slug, org \\ KilnCMS.Accounts.default_org_id()) when is_binary(slug) do
    case CMS.get_active_form_by_slug(slug, load: [:fields], authorize?: true, tenant: org) do
      {:ok, form} -> form
      _ -> nil
    end
  end

  @doc """
  One inactive form by slug within `org` that says why it is closed (#2264):
  `Form.:closed_by_slug`, which admits anyone and only a form with a
  `closed_message`. Its fields are not loaded, and could not be: they are
  unreadable while the form is inactive. nil for anything else.
  """
  @spec get_closed(String.t(), Ash.ToTenant.t() | nil) :: struct() | nil
  def get_closed(slug, org \\ KilnCMS.Accounts.default_org_id()) when is_binary(slug) do
    case CMS.get_closed_form_by_slug(slug, authorize?: true, tenant: org) do
      {:ok, form} -> form
      _ -> nil
    end
  end

  @doc """
  Validate and record one submission. Returns:

    * `{:ok, submission}` — stored (and notifications queued);
    * `{:ok, :discarded}` — the honeypot tripped: report success upstream,
      store nothing;
    * `{:error, errors}` — a `%{"field" => "message"}` map for re-rendering;
      a refused human-verification token is reported under
      `challenge_field/0`, and an address that has used up the form's
      `max_entries_per_email` under its email field;
    * `{:error, {:closed, reason}}` — the form takes no submissions now
      (#2264): `:not_open_yet` or `:ended` by its schedule, checked first, so
      a bot reads the same answer as a person; `:uploads_off` when it has a
      required file field and can't take files (#2263: its site can't, or
      the form is not held to a human check), checked
      next; `:full` once it holds `max_entries` entries, decided when the
      entry is stored (`KilnCMS.CMS.Changes.EnforceFormEntryLimits`);
    * `{:error, {:unsupported, :file_upload}}` — `uploads: false` and the
      form has a required file field (#2263).

  `opts`: `:locale` (recorded on the submission, or nil when the attribute
  would refuse it, such as one over its length limit) and `:remote_ip` (handed to
  the verification provider only when the operator turned `send_remote_ip`
  on; never stored). `:now` (a `DateTime`, for tests) is when the
  submission arrived, which a field's `no_past` limit and the form's schedule
  compare with (`KilnCMS.Forms.DateLimits`, `KilnCMS.Forms.Availability`).
  `uploads: false` is a route that takes no file (the JSON one): a file sent
  for an optional file field is refused on that field. `:client_key`
  (`KilnCMSWeb.RateLimit.client_key/1`) is who the files' bytes are charged
  to (`KilnCMS.Forms.UploadBudget`).

  The fill-time spam signal (#477) is read straight from `params` here
  (`rendered_at_field/0`), not from `opts` — unlike `:locale`, which the
  controller derives from request context, this rides on the form itself as
  an ordinary field, so a JSON caller with no rendered page to time simply
  omits it.
  """
  @spec submit(struct(), map(), keyword()) ::
          {:ok, struct() | :discarded}
          | {:error, %{optional(String.t()) => String.t()}}
          | {:error, {:closed, :not_open_yet | :ended | :full | :uploads_off}}
          | {:error, {:unsupported, :file_upload}}
  def submit(form, params, opts \\ []) when is_map(params) do
    utc_now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    schedule = Availability.schedule_status(form, utc_now)

    cond do
      not form.active ->
        {:error, %{"form" => "is no longer accepting submissions"}}

      # Before the honeypot (#2264): a closed form answers a bot and a person
      # alike.
      schedule != :open ->
        {:error, schedule}

      true ->
        submit_open(form, params, utc_now, opts)
    end
  end

  # An active form inside its schedule.
  defp submit_open(form, params, utc_now, opts) do
    form_fields = form |> fields() |> input_fields()
    uploads = uploads_mode(form, form_fields, opts)

    cond do
      # Before the honeypot, like the schedule: what the form is, not what
      # was sent, so a bot and a person read the same answer.
      uploads != :on and Uploads.required_file_field?(%{fields: form_fields}) ->
        if uploads == :off and not honeypot_tripped?(params), do: Gate.files_refused(form)
        {:error, no_files(uploads)}

      honeypot_tripped?(params) ->
        {:ok, :discarded}

      true ->
        context = %{now: DateLimits.local_now(form, utc_now), uploads: uploads}
        accept(form, form_fields, params, context, opts)
    end
  end

  defp no_files(:off), do: {:closed, :uploads_off}
  defp no_files(:headless), do: {:unsupported, :file_upload}

  # Whether this submission may carry files: `:on`; `:off` while the form
  # can't take any (`Uploads.available_for?/1`); `:headless` on a route that never
  # does. Not asked for a form with no file field.
  defp uploads_mode(form, form_fields, opts) do
    cond do
      not Enum.any?(form_fields, &Uploads.file_field?/1) -> :on
      Keyword.get(opts, :uploads, true) == false -> :headless
      Uploads.available_for?(form) -> :on
      true -> :off
    end
  end

  # Everything past the honeypot. The files are read last (`take_files/3`):
  # after every other field, their own sizes, and human verification.
  defp accept(form, form_fields, params, context, opts) do
    with {:ok, coerced, discarded} <- form_fields |> coerce(params, context) |> file_refusal(form),
         {data, candidates} = split_uploads(coerced),
         :ok <- within_total(candidates),
         {:ok, challenge} <- verify(form, params, opts),
         :ok <- verified_for_files(challenge, candidates),
         :ok <- room_for_files(form, candidates),
         {:ok, files} <- take_files(form, candidates, opts) do
      opts = opts |> Keyword.put(:challenge, challenge) |> Keyword.put(:files, files)

      case record_with_files(form, form_fields, name_files(data, files), params, opts) do
        {:ok, submission} ->
          {:ok, Ash.Resource.put_metadata(submission, :discarded_fields, discarded)}

        refused ->
          refused
      end
    end
  end

  # A file sent to a form that takes none now: its site hears of it when that is
  # because its own human-verification settings can't be used (#4017).
  defp file_refusal({:error, errors} = refused, form) do
    if @uploads_off in Map.values(errors), do: Gate.files_refused(form)
    refused
  end

  defp file_refusal(coerced, _form), do: coerced

  # A submission without files may be *held* when its human check was not
  # passed (no token, another host, a provider that is down): stored as spam
  # for an admin to look at. One with files may not: holding it would scan and
  # store whatever anyone sends without solving the check, for as long as spam
  # is kept. Only a passed check reads a file: a form that is not held to one
  # takes none at all (`Uploads.available_for?/1`).
  defp verified_for_files(_challenge, []), do: :ok
  defp verified_for_files(:passed, _candidates), do: :ok

  defp verified_for_files(:unavailable, _candidates),
    do: {:error, %{@challenge_field => @challenge_unavailable}}

  defp verified_for_files(_held, _candidates),
    do: {:error, %{@challenge_field => @challenge_refused}}

  # A full form is refused when its entry is stored, under a lock, and that
  # stays what decides. Asked here first, without the lock, so a form that is
  # plainly full spends no scan and stores no file.
  defp room_for_files(_form, []), do: :ok

  defp room_for_files(form, _candidates) do
    if KilnCMS.CMS.Changes.EnforceFormEntryLimits.full_now?(form),
      do: {:error, {:closed, :full}},
      else: :ok
  end

  # The files are stored by now. If the entry is not, nothing will ever link
  # them: give them up at once rather than in an hour.
  defp record_with_files(form, form_fields, data, params, opts) do
    files = Keyword.get(opts, :files, [])

    try do
      record(form, form_fields, data, params, opts)
    rescue
      error ->
        Files.release(files)
        reraise error, __STACKTRACE__
    else
      {:ok, submission} ->
        {:ok, submission}

      refused ->
        Files.release(files)
        refused
    end
  end

  # `coerce/3` leaves a file field's value as `{:upload, upload, bytes}`.
  defp split_uploads(coerced) do
    {uploads, data} = Enum.split_with(coerced, &match?({_name, {:upload, _upload, _bytes}}, &1))
    {Map.new(data), for({name, {:upload, upload, bytes}} <- uploads, do: {name, upload, bytes})}
  end

  defp within_total(candidates) do
    if Uploads.within_total?(candidates),
      do: :ok,
      else: {:error, %{@files_field => @files_too_large}}
  end

  defp take_files(_form, [], _opts), do: {:ok, []}

  defp take_files(form, candidates, opts) do
    bytes = Uploads.total_bytes(candidates)

    with :ok <- UploadBudget.charge(Keyword.get(opts, :client_key), form.id, bytes),
         {:ok, accepted} <- Uploads.accept_all(candidates) do
      Uploads.store_all(accepted, form)
    else
      :over -> {:error, %{@files_field => @files_over_budget}}
      {:error, errors} -> {:error, errors}
    end
  end

  # An entry's `data` holds a file's cleaned name, never where it is stored.
  defp name_files(data, files),
    do: Enum.reduce(files, data, &Map.put(&2, &1.field_name, &1.filename))

  @doc "The refusal for files that are too large together (#2263)."
  @spec files_too_large_message() :: String.t()
  def files_too_large_message, do: @files_too_large

  @doc "The key of a refusal about a submission's files together (#2263)."
  @spec files_field() :: String.t()
  def files_field, do: @files_field

  @doc """
  `fields` without the rows whose type this release doesn't know (a newer
  release's, read during a rolling deploy or after a rollback), in the order
  given. Every reader of a form's fields goes through this; see
  `KilnCMS.Forms.Logic`.
  """
  @spec known_fields([map()]) :: [map()]
  defdelegate known_fields(fields), to: KilnCMS.Forms.Logic

  @doc """
  `known_fields/1` without page breaks (#2266): the fields a visitor
  answers. Every reader of a form's answers goes through this.
  """
  @spec input_fields([map()]) :: [map()]
  defdelegate input_fields(fields), to: KilnCMS.Forms.Logic

  @doc """
  Whether `form` (fields loaded) has a field whose condition (#2262) this
  release applies: its public markup then carries the rules, and the page
  loads the script that applies them.
  """
  @spec conditional?(map()) :: boolean()
  def conditional?(%{fields: fields}) when is_list(fields),
    do: fields |> input_fields() |> KilnCMS.Forms.Logic.conditional?()

  def conditional?(_form), do: false

  @doc """
  The names of the fields whose values `submit/3` dropped from a stored
  `submission` because their condition hid them (#2262), in form order; `[]`
  when none was dropped or for anything else.
  """
  @spec discarded_fields(term()) :: [String.t()]
  def discarded_fields(%{__metadata__: %{discarded_fields: names}}) when is_list(names), do: names
  def discarded_fields(_submission), do: []

  @doc """
  The names of the fields of `form` that `params` gave a value but whose
  condition hides them for those params, in form order: what `submit/3`
  would drop. For an answer that must read like a real submission's without
  having run one (a tripped honeypot).
  """
  @spec hidden_answers(map(), map()) :: [String.t()]
  def hidden_answers(form, params) when is_map(params) do
    fields = form |> fields() |> input_fields()
    shown = Logic.visibility(fields, params)

    for field <- fields,
        shown[field.name] == false,
        not blank?(field, Map.get(params, field.name)),
        do: field.name
  end

  @doc """
  Parse a refusal message from `submit/3` back into its kind and bound, so a
  surface a person reads can show it as a translated sentence (#2269) while
  the JSON API keeps returning the English fragment verbatim.

  Returns `{:min, bound}`, `{:max, bound}`, `{:step, bound}` or
  `{:rating_max, max}`, with the bound as the message wrote it (`"0.25"`,
  `"-3"`), a date or time limit's `t:KilnCMS.Forms.DateLimits.detail/0`, and
  `{:message, message}` for any other message.
  """
  @spec error_detail(String.t()) ::
          {:min | :max | :step | :rating_max, String.t()}
          | DateLimits.detail()
          | {:message, String.t()}
  def error_detail(@min_prefix <> bound) when bound != "", do: {:min, bound}
  def error_detail(@max_prefix <> bound) when bound != "", do: {:max, bound}
  def error_detail(@step_prefix <> bound) when bound != "", do: {:step, bound}
  def error_detail(@rating_prefix <> max) when max != "", do: {:rating_max, max}

  def error_detail(message) when is_binary(message),
    do: DateLimits.error_detail(message) || {:message, message}

  @doc """
  The hidden field a rendered page uses to carry its assigned experiment variant
  back on submission (#499). Named like the other machinery fields so an editor's
  own field can never collide with it.
  """
  @spec variant_field() :: String.t()
  def variant_field, do: @variant_field

  @doc """
  Whether a public submission's params trip the honeypot (`honeypot_field/0`).

  The one rule every public surface that renders the honeypot shares — form
  submissions here and newsletter sign-up (`KilnCMSWeb.NewsletterController`,
  #1657). Only an absent field or the empty string a browser submits for an
  untouched input counts as a human. Anything else trips it: any non-empty
  string — whitespace-only included, since a human never sees the field to type
  a space into it — and any non-string value (a list or map no text input
  produces).
  """
  @spec honeypot_tripped?(map()) :: boolean()
  def honeypot_tripped?(params) when is_map(params) do
    case Map.get(params, @honeypot_field) do
      nil -> false
      "" -> false
      _filled -> true
    end
  end

  # `nil` when the form asks for no check; the outcome to store otherwise.
  defp verify(form, params, opts) do
    case Gate.form(form, challenge_token(params, form), remote_ip: Keyword.get(opts, :remote_ip)) do
      :not_required -> {:ok, nil}
      {:accept, outcome} -> {:ok, outcome}
      {:refuse, :failed} -> {:error, %{@challenge_field => @challenge_refused}}
    end
  end

  defp fields(%{fields: fields}) when is_list(fields), do: fields

  # `authorize_with: :error` (#1659): the field list is what the submission is
  # validated against. A refused read filtering to `[]` would accept any
  # submission — every required field skipped, every value dropped — and store
  # it empty. A refusal raises instead.
  defp fields(form) do
    CMS.form_fields_for!(form.id, actor: system(), authorize_with: :error, tenant: form.org_id)
  end

  defp record(form, form_fields, data, params, opts) do
    # Every write here is scoped to the form's own site (epic #336): the
    # submission lands in the form's org, and the webhook dispatch is scoped to it.
    CMS.create_form_submission(
      %{
        form_id: form.id,
        data: data,
        locale: recorded_locale(Keyword.get(opts, :locale)),
        fill_time_ms: fill_time_ms(Map.get(params, @rendered_at_field)),
        challenge: Keyword.get(opts, :challenge)
      },
      actor: system(),
      tenant: form.org_id,
      context:
        form
        |> KilnCMS.CMS.Changes.EnforceFormEntryLimits.limits_context()
        # The fields this submission was read with, loaded on the form or not:
        # the entry keeps the address the autoresponder is charged for.
        |> Map.put(:kiln_form_fields, form_fields)
        |> Map.put(:form_files, Keyword.get(opts, :files, []))
    )
    |> case do
      {:ok, submission} -> {:ok, after_record(form, form_fields, data, params, submission)}
      {:error, error} -> refused_by_limit(error)
    end
  end

  # An entry limit (#2264) is the one refusal the visitor hears about; any
  # other failure to store the entry raises, as it always did.
  defp refused_by_limit(%Ash.Error.Invalid{errors: errors} = error) do
    case Enum.find(errors, &match?(%FormEntryLimit{}, &1)) do
      %FormEntryLimit{limit: :total} -> {:error, {:closed, :full}}
      %FormEntryLimit{limit: :per_email, field: field} -> {:error, %{field => @email_used}}
      nil -> raise error
    end
  end

  defp refused_by_limit(error), do: raise(Ash.Error.to_error_class(error))

  defp after_record(form, form_fields, data, params, submission) do
    # #477: a submission the scorer flagged never reaches the autoresponder or
    # the webhook — mailing a spammer back (sender-reputation risk) or firing
    # an integration on payload that was never worth acting on. A submission
    # held by human verification (#2249) is scored as spam for this reason.
    if submission.status in FormSubmission.counted_statuses() do
      notify(form, submission)
      autorespond(form, form_fields, submission)
      count_experiment_conversion(params, form)
      KilnCMS.Webhooks.dispatch("form.submitted", %{form: form.slug, data: data}, form.org_id)
    end

    # #2503: held because its check was completed on a host this deployment
    # does not serve. The form's first such hold raises a security alert; the
    # rest record nothing (`KilnCMS.Forms.WrongHostHold`).
    if submission.challenge == :wrong_host, do: KilnCMS.Forms.WrongHostHold.record(form)

    submission
  end

  # The submission's language as the request gave it, or nil when the
  # `locale` attribute would refuse it (#3274). `:locale` comes straight from
  # the request, and a value over the attribute's `max_length` made the create
  # raise, so the whole submission was a 500. Checked against the attribute's
  # own type and constraints, so the two cannot drift. A value with a control
  # character is no language tag either, and is dropped the same way. A
  # language Kiln does not serve is kept, as before: a headless front end may
  # serve its own.
  defp recorded_locale(locale) do
    %{type: type, constraints: constraints} =
      Ash.Resource.Info.attribute(KilnCMS.CMS.FormSubmission, :locale)

    with false <- is_binary(locale) and String.match?(locale, ~r/[[:cntrl:]]/u),
         {:ok, cast} <- Ash.Type.cast_input(type, locale, constraints),
         {:ok, valid} <- Ash.Type.apply_constraints(type, cast, constraints) do
      valid
    else
      _refused -> nil
    end
  end

  # A/B experiments (#499). The rendered page injected the variant it served as a
  # hidden field, so the conversion is attributed to the arm the visitor actually
  # saw — which is why a form submission is the one goal that needs no visitor
  # state at all, and the goal v1 leads with.
  #
  # Inside the `if` deliberately: a submission the spam scorer flagged is not
  # a conversion, and counting it would let anyone move an experiment's numbers
  # by posting at it. A tripped honeypot never reaches here for the same reason.
  defp count_experiment_conversion(params, form) do
    params
    |> Map.get(@variant_field)
    |> KilnCMS.Experiments.Delivery.record_conversion(form.org_id, form_id: form.id)
  end

  # Both mail jobs carry ids only (#2992): job args sit in `oban_jobs`, in
  # Oban's log lines and in a failing job's Sentry event, and a visitor's
  # submission belongs in none of them. The worker reads the submission back
  # (`delivery_submission/2`). `org_id` scopes the worker's re-fetches to the
  # form's site (epic #336).
  defp notify(%{notify_email: email} = form, submission) when is_binary(email) and email != "" do
    form
    |> delivery_args(submission)
    |> KilnCMS.Forms.NotificationWorker.new()
    |> Oban.insert!()
  end

  defp notify(_form, _submission), do: :ok

  # #468: the submitter's confirmation email — `Autoresponder.eligible?/3` is
  # the single place that decides whether there's anyone to send it to. Asked
  # here so a submission with no one to confirm queues no job, and asked again
  # by the worker, which mails the address the submission holds when it runs.
  #
  # The address's own budget and then the hourly ceilings decide whether it
  # goes (`AutoresponderThrottle`, `AnonymousCeiling`). Charged here, after the
  # submission is stored and outside its transaction; a refusal skips this job
  # and nothing else.
  defp autorespond(form, form_fields, submission) do
    with {true, to} <- Autoresponder.eligible?(form, submission.data, form_fields),
         true <- may_autorespond?(form.org_id, to) do
      form
      |> delivery_args(submission)
      |> KilnCMS.Forms.AutoresponderWorker.new()
      |> Oban.insert!()
    else
      false -> :ok
    end
  end

  defp may_autorespond?(org_id, to) do
    AutoresponderThrottle.allow?(org_id, to) and ceiling_allows?(org_id, to)
  end

  # A mail the ceiling withholds hands its per-address units back, so the
  # address's owner is not short an autoresponder for one that never went.
  defp ceiling_allows?(org_id, to) do
    case AnonymousCeiling.charge(:form_autoresponder, org_id) do
      :allow ->
        true

      {:withhold, _scope} ->
        :ok = AutoresponderThrottle.refund(org_id, to)
        false
    end
  end

  defp delivery_args(form, submission),
    do: %{form_id: form.id, org_id: form.org_id, submission_id: submission.id}

  @doc """
  The submission a form mail job names (#2992), read as `system/0` through
  `KilnCMS.CMS.FormSubmission`'s `:for_delivery`, for
  `KilnCMS.Forms.NotificationWorker` and `KilnCMS.Forms.AutoresponderWorker`:

    * `{:ok, submission}` — mail it;
    * `:skip` — deleted since the job was queued, or marked spam: nothing
      to send, and the job is done;
    * `{:error, error}` — the job fails and retries. Either the entry's
      status is one a newer release added (#3508): whether to mail it is that
      release's to say, and a node that knows the status can take the job.
      Or the read failed. `authorize_with: :error`, so a withdrawn grant is a
      `Forbidden` here rather than reading as "deleted" and dropping the
      mail.
  """
  @spec delivery_submission(Ecto.UUID.t(), Ash.ToTenant.t()) ::
          {:ok, KilnCMS.CMS.FormSubmission.t()} | :skip | {:error, term()}
  def delivery_submission(submission_id, tenant) do
    with {:ok, submission} <-
           CMS.get_form_submission_for_delivery(submission_id,
             actor: system(),
             authorize_with: :error,
             tenant: tenant
           ) do
      cond do
        is_nil(submission) or submission.status == :spam ->
          :skip

        submission.status in FormSubmission.counted_statuses() ->
          {:ok, submission}

        true ->
          {:error, "submission status \"#{submission.status}\" is not one this release knows"}
      end
    end
  end

  # --- coercion ---------------------------------------------------------------

  # In form order, carrying what the conditions of later fields see (#2262,
  # `KilnCMS.Forms.Logic`): the coerced value of each shown field, or what was
  # sent when it doesn't cast, so a rule reads the same answer the browser
  # did and the visitor still hears about the bad value. A hidden field is
  # never resolved: not required, and anything sent for it is dropped and
  # named in `discarded`.
  #
  # A file field (#2263) comes back as `{:upload, upload, bytes}`: looked at,
  # not read. What a later rule sees of it is whether there is one.
  defp coerce(fields, params, context) do
    {data, errors, discarded, _scope} =
      fields
      |> Logic.effective_all()
      |> Enum.reduce({%{}, %{}, [], %{}}, fn {field, condition}, acc ->
        coerce_field(field, condition, Map.get(params, field.name), context, acc)
      end)

    if errors == %{}, do: {:ok, data, Enum.reverse(discarded)}, else: {:error, errors}
  end

  defp coerce_field(field, condition, raw, context, {data, errors, discarded, scope}) do
    if Logic.shown?(condition, scope) do
      case resolve(field, raw, context) do
        :skip ->
          {data, errors, discarded, Map.put(scope, field.name, seen(field, raw))}

        {:ok, value} ->
          {Map.put(data, field.name, value), errors, discarded,
           Map.put(scope, field.name, seen(field, value))}

        {:error, message} ->
          {data, Map.put(errors, field.name, message), discarded,
           Map.put(scope, field.name, seen(field, raw))}
      end
    else
      discarded = if blank?(field, raw), do: discarded, else: [field.name | discarded]
      {data, errors, discarded, scope}
    end
  end

  # What a later field's condition sees of this one. Never an upload itself:
  # a rule can only ask whether a file was chosen.
  defp seen(%{field_type: :file}, value), do: if(file_blank?(value), do: nil, else: "file")
  defp seen(_field, value), do: value

  defp file_blank?({:upload, _upload, _bytes}), do: false
  defp file_blank?(raw), do: Uploads.candidate(raw) == :blank

  defp resolve(%{field_type: :file} = field, raw, %{uploads: uploads}) do
    case Uploads.candidate(raw) do
      :blank when field.required == true -> {:error, "is required"}
      :blank -> :skip
      {:ok, upload, bytes} when uploads == :on -> {:ok, {:upload, upload, bytes}}
      {:ok, _upload, _bytes} when uploads == :headless -> {:error, @uploads_headless}
      {:ok, _upload, _bytes} -> {:error, @uploads_off}
      # On a route that takes no file, whatever was sent for the field (text,
      # a list, a map) hears the one thing that is true of it there.
      {:error, _message} when uploads == :headless -> {:error, @uploads_headless}
      {:error, message} -> {:error, message}
    end
  end

  defp resolve(field, raw, %{now: now}) do
    cond do
      blank?(field, raw) and field.required -> {:error, "is required"}
      blank?(field, raw) -> :skip
      true -> cast_within_limits(field, raw, now)
    end
  end

  # A value must be storable first: Postgres can't store U+0000 or invalid
  # UTF-8 in `data` (`KilnCMS.StorableText`), and the insert would fail
  # instead of the visitor hearing about the field. A date or time must then
  # be real, then within the field's limits.
  defp cast_within_limits(field, raw, now) do
    with :ok <- storable(raw),
         {:ok, value} <- cast(field, raw),
         :ok <- DateLimits.check(field, value, now) do
      {:ok, value}
    end
  end

  defp storable(raw),
    do: if(StorableText.storable?(raw), do: :ok, else: {:error, "is not valid"})

  # A checkboxes field posts a list (`name[]=a&name[]=b`), and an unticked
  # group arrives as `[]` or as a list of empty sentinels — blank, so a
  # required group says "is required" and an optional one stores nothing. A
  # list for any other type is not blank: `cast/2` refuses it (#751).
  defp blank?(%{field_type: :checkboxes}, raw) when is_list(raw), do: Enum.all?(raw, &blank?/1)
  defp blank?(%{field_type: :file}, raw), do: file_blank?(raw)
  defp blank?(_field, raw), do: blank?(raw)

  defp blank?(value), do: value in [nil, ""] or (is_binary(value) and String.trim(value) == "")

  @doc """
  The attributes of a `KilnCMS.CMS.FormField` that a copy carries (field
  duplicate, form duplicate): everything but identity (`form_id`, `name`,
  `position`), which the caller sets. One list, so a new attribute can't be
  copied by one site and dropped by the other.

  A `default_value` the public form can't pre-select (one an older release
  saved before `KilnCMS.CMS.Validations.FormFieldConfig` checked it, #2718)
  is left out: the copy's create would refuse it. Each caller tells the admin
  (`FormFieldConfig.default_value_matches?/1` says when).
  """
  @spec copyable_field_attrs(map()) :: map()
  def copyable_field_attrs(field) do
    field
    |> Map.take([
      :label,
      :field_type,
      :required,
      :options,
      :help_text,
      :placeholder,
      :default_value,
      :width,
      :min_value,
      :max_value,
      :step,
      :condition
      # Not one left over from another type, which has no effect and which a
      # create would refuse.
      | DateLimits.attributes(field.field_type)
    ])
    |> Map.update(:condition, nil, &copyable_condition/1)
    |> Map.update(:default_value, nil, &if(FormFieldConfig.default_value_matches?(field), do: &1))
  end

  # The condition as input for the copy (#2262). One whose action this
  # release doesn't know is not copied: it couldn't be written back, and this
  # release shows its field anyway (`KilnCMS.Forms.Logic`).
  defp copyable_condition(condition) when is_map(condition) do
    case Logic.stored(%{condition: condition}) do
      %{action: action, rule: rule} when action in [:show, :hide] -> %{action: action, rule: rule}
      _unknown -> nil
    end
  end

  defp copyable_condition(_none), do: nil

  @doc """
  A submitted value as display text, for every surface that shows a
  submission's `data` (notification mail, autoresponder tokens, the Entries
  tab, the CSV export): a list (checkboxes) is joined with `", "`, a float is
  written without an exponent, `nil` is `""`.
  """
  @spec display_value(term()) :: String.t()
  def display_value(nil), do: ""
  def display_value(value) when is_binary(value), do: value
  def display_value(value) when is_list(value), do: Enum.map_join(value, ", ", &display_value/1)

  def display_value(value) when is_float(value),
    do: value |> Decimal.from_float() |> Decimal.to_string(:normal)

  def display_value(value) when is_number(value) or is_boolean(value) or is_atom(value),
    do: to_string(value)

  def display_value(value), do: inspect(value)

  @doc """
  A stored `value` as `field` would accept it now: `{:ok, value}`, or `:error`
  when it is blank or `field`'s type, options or range no longer allow it (the
  field was retyped or its options changed since the submission). A date or
  time field's own limits are not asked again: some depend on the day.
  """
  @spec recast(KilnCMS.CMS.FormField.t(), term()) :: {:ok, term()} | :error
  def recast(field, value) do
    with false <- blank?(field, value),
         {:ok, cast} <- cast(field, value) do
      {:ok, cast}
    else
      _refused -> :error
    end
  end

  # A checkboxes value is the one list a field accepts: `name[]=a&name[]=b`, a
  # JSON array, or a lone string (one box). Every element must be a string
  # naming an option; blanks (the empty sentinel an unticked group posts) and
  # repeats are dropped, and the stored list follows the options' order.
  defp cast(%{field_type: :checkboxes, options: options}, value)
       when is_list(value) or is_binary(value) do
    picked = value |> List.wrap() |> Enum.reject(&blank?/1)

    cond do
      not Enum.all?(picked, &is_binary/1) ->
        {:error, "is not valid"}

      length(picked) > length(options) ->
        {:error, "is not valid"}

      true ->
        picked = picked |> Enum.map(&String.trim/1) |> MapSet.new()

        if MapSet.subset?(picked, MapSet.new(options)),
          do: {:ok, Enum.filter(options, &MapSet.member?(picked, &1))},
          else: {:error, "is not one of the allowed options"}
    end
  end

  # Any other shape (a map, a number, a boolean) is not a checkbox group.
  defp cast(%{field_type: :checkboxes}, _value), do: {:error, "is not valid"}

  # A submitted value arrives from a query string or a JSON body, so the client
  # chooses its shape: `message[a]=hi` is a map. Nothing below has a clause for
  # one and `to_string/1` raises on it, which would 500 an anonymous,
  # CSRF-exempt endpoint. Rejected as invalid input, which is what it is.
  defp cast(_field, value) when is_list(value) or is_map(value),
    do: {:error, "is not valid"}

  defp cast(%{field_type: type}, value) when type in [:string, :text] do
    {:ok, value |> to_string() |> String.trim()}
  end

  # The HTML5 `<input type="email">` pattern (WHATWG living standard) —
  # deliberately tighter than "not whitespace or @": the autoresponder (#468)
  # hands this value straight to Swoosh as a literal SMTP recipient, and
  # `,`/`;` are valid in `[^\s@]+` but not in a real address, which would let
  # a submitted value smuggle in an extra recipient.
  @email_pattern ~r/\A[a-zA-Z0-9.!#$%&'*+\/=?^_`{|}~-]+@[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+\z/

  defp cast(%{field_type: :email}, value) do
    str = value |> to_string() |> String.trim()

    if Regex.match?(@email_pattern, str),
      do: {:ok, str},
      else: {:error, "must be an email address"}
  end

  defp cast(%{field_type: :integer}, value) do
    case value do
      v when is_integer(v) ->
        {:ok, v}

      v ->
        case Integer.parse(to_string(v)) do
          {n, ""} -> {:ok, n}
          _ -> {:error, "must be a whole number"}
        end
    end
  end

  defp cast(%{field_type: :boolean}, value) do
    case value do
      v when is_boolean(v) -> {:ok, v}
      v when v in ["true", "1", "on"] -> {:ok, true}
      v when v in ["false", "0", "off"] -> {:ok, false}
      _ -> {:error, "must be a boolean"}
    end
  end

  defp cast(%{field_type: :date}, value) do
    case Date.from_iso8601(to_string(value)) do
      {:ok, date} -> {:ok, Date.to_iso8601(date)}
      _ -> {:error, "must be a date (YYYY-MM-DD)"}
    end
  end

  # A wall-clock time, and a date with one, stored exactly as the browser's
  # own picker sends them (`14:30`, `2026-12-01T14:30`). The server's value
  # and the browser's are then the same text, which is what a condition on
  # the field compares (`KilnCMS.Forms.Logic`).
  #
  # Matched before parsing: Elixir's ISO 8601 parsers read a UTC offset and
  # drop it, so `14:30Z` would be stored as a different time from the one
  # sent. No submitted value has a time zone, so an offset is refused. Seconds
  # are accepted only as `:00`, rather than rounded away.
  @time_pattern ~r/\A([0-9]{2}:[0-9]{2})(?::00)?\z/
  @datetime_pattern ~r/\A([0-9]{4}-[0-9]{2}-[0-9]{2})[T ]([0-9]{2}:[0-9]{2})(?::00)?\z/

  defp cast(%{field_type: :time}, value) do
    with [_all, time] <- Regex.run(@time_pattern, value |> to_string() |> String.trim()),
         {:ok, _time} <- Time.from_iso8601(time <> ":00") do
      {:ok, time}
    else
      _ -> {:error, "must be a time (HH:MM)"}
    end
  end

  defp cast(%{field_type: :datetime}, value) do
    with [_all, date, time] <-
           Regex.run(@datetime_pattern, value |> to_string() |> String.trim()),
         {:ok, _datetime} <- NaiveDateTime.from_iso8601(date <> "T" <> time <> ":00") do
      {:ok, date <> "T" <> time}
    else
      _ -> {:error, "must be a date and time (YYYY-MM-DDTHH:MM)"}
    end
  end

  defp cast(%{field_type: type, options: options}, value) when type in [:select, :radio] do
    str = value |> to_string() |> String.trim()
    if str in options, do: {:ok, str}, else: {:error, "is not one of the allowed options"}
  end

  # Digits and the separators people type; 6..15 digits (E.164's ceiling) in
  # at most 32 characters. Stored as typed (trimmed), not normalised. The
  # length is bounded before the pattern runs.
  @phone_pattern ~r/\A[0-9+() .\-]+\z/

  defp cast(%{field_type: :phone}, value) do
    str = value |> to_string() |> String.trim()

    if byte_size(str) <= 32 and Regex.match?(@phone_pattern, str) and
         digit_count(str) in 6..15,
       do: {:ok, str},
       else: {:error, "must be a phone number"}
  end

  # http(s) only, with a host and no credentials: the value is echoed in the
  # Entries tab and notification mail, so `javascript:`/`data:` and
  # `user:pass@` forms never get stored.
  defp cast(%{field_type: :url}, value) do
    str = value |> to_string() |> String.trim()

    if byte_size(str) <= KilnCMS.Limits.url() and url?(str),
      do: {:ok, str},
      else: {:error, "must be a URL starting with http:// or https://"}
  end

  # Free text by definition: the client sets it (a script fills utm params),
  # so it is bounded and nothing more.
  defp cast(%{field_type: :hidden}, value) do
    str = value |> to_string() |> String.trim()

    if String.length(str) <= KilnCMS.Limits.line(),
      do: {:ok, str},
      else: {:error, @too_long}
  end

  defp cast(%{field_type: :number} = field, value) do
    with {:ok, decimal} <- number_decimal(value),
         :ok <- number_in_range(field, decimal) do
      {:ok, number_value(decimal)}
    end
  end

  defp cast(%{field_type: :rating} = field, value) do
    max = rating_max(field)

    case rating_integer(value) do
      n when is_integer(n) and n >= 1 and n <= max -> {:ok, n}
      _ -> {:error, @rating_prefix <> to_string(max)}
    end
  end

  defp digit_count(str), do: str |> :binary.bin_to_list() |> Enum.count(&(&1 in ?0..?9))

  defp url?(str) do
    with false <- String.match?(str, ~r/[\s\x00-\x1f\x7f]/),
         %URI{scheme: scheme, host: host, userinfo: nil} <- URI.parse(str),
         true <- is_binary(scheme) and String.downcase(scheme) in ["http", "https"] do
      is_binary(host) and host != ""
    else
      _ -> false
    end
  end

  # A whole-or-decimal literal, built as a Decimal from the text (never via a
  # float): no exponent, `nan`/`inf`, `.5`, `5.` or `1_000`. JSON numbers
  # arrive as integers/floats, which are finite by construction.
  @number_pattern ~r/\A[+-]?[0-9]+(\.[0-9]+)?\z/

  defp number_decimal(value) when is_integer(value), do: {:ok, Decimal.new(value)}
  defp number_decimal(value) when is_float(value), do: {:ok, Decimal.from_float(value)}

  defp number_decimal(value) when is_binary(value) do
    str = String.trim(value)

    with true <- byte_size(str) <= 64 and Regex.match?(@number_pattern, str),
         {decimal, ""} <- Decimal.parse(str) do
      {:ok, decimal}
    else
      _ -> {:error, "must be a number"}
    end
  end

  defp number_decimal(_value), do: {:error, "must be a number"}

  defp number_in_range(%{min_value: min, max_value: max, step: step}, decimal) do
    with :ok <- check_min(min, decimal),
         :ok <- check_max(max, decimal) do
      check_step(step, min, decimal)
    end
  end

  defp check_min(min, decimal) when is_number(min) do
    if Decimal.lt?(decimal, bound(min)),
      do: {:error, @min_prefix <> bound_text(min)},
      else: :ok
  end

  defp check_min(_min, _decimal), do: :ok

  defp check_max(max, decimal) when is_number(max) do
    if Decimal.gt?(decimal, bound(max)),
      do: {:error, @max_prefix <> bound_text(max)},
      else: :ok
  end

  defp check_max(_max, _decimal), do: :ok

  defp check_step(step, min, decimal) when is_number(step) and step > 0 do
    if on_step?(decimal, bound(min || 0), bound(step)),
      do: :ok,
      else: {:error, @step_prefix <> bound_text(step)}
  end

  defp check_step(_step, _min, _decimal), do: :ok

  defp bound(number) when is_integer(number), do: Decimal.new(number)
  defp bound(number) when is_float(number), do: Decimal.from_float(number)

  defp bound_text(number),
    do: number |> bound() |> Decimal.normalize() |> Decimal.to_string(:normal)

  defp on_step?(decimal, base, step) do
    decimal |> Decimal.sub(base) |> Decimal.rem(step) |> Decimal.eq?(0)
  end

  # Whole values are stored as integers (`1.0` -> 1, `-0` -> 0), the rest as
  # floats.
  defp number_value(decimal) do
    if Decimal.integer?(decimal),
      do: Decimal.to_integer(decimal),
      else: Decimal.to_float(decimal)
  end

  defp rating_max(%{max_value: max}) when is_number(max), do: trunc(max)
  defp rating_max(_field), do: 5

  defp rating_integer(value) when is_integer(value), do: value

  defp rating_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp rating_integer(_value), do: nil
end
