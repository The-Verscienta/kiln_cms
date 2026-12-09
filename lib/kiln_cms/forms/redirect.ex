defmodule KilnCMS.Forms.Redirect do
  @moduledoc """
  Where a form may send a visitor after a submission (#2264), and the only code
  that decides it.

  `KilnCMS.CMS.Form.redirect_url` is either a path on the form's own site, or
  an address on a site listed in `KilnCMS.CMS.SiteFormRedirects`. It is checked
  when it is saved (`for_save/2`) and **again before every redirect**
  (`after_submission/3`), by the same functions. Nothing a visitor submits
  takes part in either.

  ## The rules

  `parse/1` holds the ones that need nothing but the text. They are strict, so
  that a browser has little room to read an address differently, and nothing
  unsafe is repaired. International (Punycode) names haven't been compared
  with real browsers:

    * printable ASCII only, with no quote, backslash or angle bracket, and at
      most `KilnCMS.Limits.url/0` bytes;
    * every percent escape complete, and none of them hiding a slash, a
      backslash, a control character or a dot segment. The text is decoded
      once, as a browser would, and never again;
    * a path must start with exactly one `/`, hold no `//`, and pass both
      `KilnCMSWeb.SafeRedirect` and the rules `Phoenix.Controller.redirect/2`
      raises on;
    * a full address must be HTTPS. With `allow_local_http` (development, test
      and e2e only), plain HTTP is also allowed to `localhost`, `127.0.0.1` and
      `[::1]`.

  The authority (host and port) is read from the **raw text**, then compared
  with what `URI` found. `URI` cannot tell `https://host:/` from
  `https://host/`, so `URI` alone would let an empty port through.

  ## Origins match exactly

  An origin is its scheme, host and port, in one form (`origin/1`): lowercase,
  with the scheme's own port left off. Origins are compared with `==` and never
  by prefix, suffix or wildcard. `KilnCMS.CMS.Validations.CspOrigins` is only
  the first check on a listed origin, because it allows wildcards.

  ## The form's own site

  A full address on the form's own site needs no listing. Its path and query
  are checked again **as a path**, which is what refuses
  `https://own.example//other`. It is still stored and used as a full address:
  one site can answer on several hosts, and a path opens on whichever one the
  visitor is using. After a submission it is a `:local` redirect only if its
  host and port are where the form was served. Otherwise it is `:external`, as
  a cross-origin redirect would be blocked. Where the form was served comes
  from the request, so it only chooses between those two. It never decides
  where either one goes.

  Only a loaded `Organization` whose id matches the form's says what that site
  is. Never an id: `KilnCMSWeb.Tenant.base_url/1` answers the main site's
  address for an id it can't look up. Nor is the `:forms` system actor allowed
  to read `Organization`. Without the right struct, the form has no known
  site: an address on its own site is then refused unless it is listed, while
  paths and other listed sites work as before.

  ## When something can't be read

  A list that can't be read is never an empty list. A save that needs it is
  refused. After a submission, the entry is already stored, so
  `after_submission/3` answers `:none` for any failure, and the visitor sees
  the normal success message.

  ## How long the check after a submission may take

  `after_submission/3` reads the form, and for an address that isn't a path
  on the form's own site, the site's list too. Each read has the database's
  own time limits, but nothing limited the two together, so a slow database
  could keep the visitor waiting until a proxy gave up and showed an error
  page (#3550). The check therefore runs in a task with one overall limit,
  `check_timeout/0`: 2 seconds, set by `config :kiln_cms, KilnCMS.Forms.Redirect,
  check_timeout: ms`. At the limit the task is stopped, the redirect isn't
  used, and the visitor sees the success message.

  Measured on a development machine with the test database, the whole check
  takes about 1 ms for a path and 2 to 3 ms for a listed site, so the limit
  is far above a normal answer and well below a proxy's usual 30 or 60 seconds.
  """

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Organization
  alias KilnCMS.CMS
  alias KilnCMS.CMS.SiteFormRedirects
  alias KilnCMS.CMS.Validations.CspOrigins
  alias KilnCMS.Forms
  alias KilnCMS.HTMLSanitizer
  alias KilnCMS.I18n
  alias KilnCMS.Limits
  alias KilnCMSWeb.SafeRedirect
  alias KilnCMSWeb.Tenant

  require Logger

  @typedoc "A full address: its exact origin, its one form, and its path, query and fragment."
  @type absolute :: %{origin: String.t(), url: String.t(), local: String.t()}

  @typedoc """
  Why a redirect was refused:

    * `:invalid` — not a path or address this accepts;
    * `:https_required` — an address that isn't HTTPS;
    * `:own_form` — the form's own submission address;
    * `:origin_not_allowed` — another site, which isn't listed;
    * `:origins_unavailable` — another site, and the list couldn't be read.
  """
  @type reason ::
          :invalid | :https_required | :own_form | :origin_not_allowed | :origins_unavailable

  @typedoc """
  A checked redirect, ready to use:

    * `kind` — `:local` (a path, on the host that served the form) or
      `:external` (a full address: a listed site, or the form's own site on
      another host);
    * `own_site?` — whether it stays on the form's own site, which an
      `:external` one on another of its hosts does. Only for wording;
    * `target` — the path or address to send the visitor to;
    * `saved` — the form's stored text, which is exactly what was checked. The
      JSON API returns it;
    * `address` — `target` as a full address, for a link that leaves an
      embed's frame. `nil` for a path when the form's site isn't known.
  """
  @type t :: %{
          kind: :local | :external,
          own_site?: boolean(),
          target: String.t(),
          saved: String.t(),
          address: String.t() | nil
        }

  # Printable ASCII without `"`, `'`, `<`, `>` and `\`. Everything else in
  # this range that isn't a URL character is refused by `URI.new/1`.
  @text ~r/\A[!#-&(-;=?-\[\]-~]+\z/

  @broken_escape ~r/%(?![0-9A-Fa-f]{2})/
  # An escaped slash, backslash, C0 control character or DEL. The C1 ones are
  # two escapes long, so they are looked for in the decoded text.
  @hidden_character ~r/%(?:2f|5c|7f|[01][0-9a-f])/i

  # The raw authority is everything up to the first `/`, `?` or `#`.
  @absolute ~r/\A(https?):\/\/([^\/?#]*)(.*)\z/i
  # A port may not be empty, zero or zero-padded.
  @authority ~r/\A(\[::1\]|[a-z0-9.-]+)(?::([1-9][0-9]{0,4}))?\z/i
  @label ~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/
  # A name a browser reads as an IPv4 address, whatever its other labels say.
  @numeric_label ~r/\A(?:[0-9]+|0x[0-9a-f]*)\z/

  @local_http_hosts ["localhost", "127.0.0.1", "[::1]"]
  @max_port 65_535

  @check_timeout 2_000

  # ── What a redirect may look like ──────────────────────────────────────────

  @doc """
  Reads a redirect, using only its text: `{:local, path}` or
  `{:absolute, parts}`. See the module doc for the rules.

  This alone never allows an address. `for_save/2` and `after_submission/3`
  decide whether its site may be used, and whether a path is the form's own.
  """
  @spec parse(term()) ::
          {:ok, {:local, String.t()} | {:absolute, absolute()}}
          | {:error, :invalid | :https_required}
  def parse(value) when is_binary(value) do
    value = if String.valid?(value), do: String.trim(value), else: ""

    cond do
      not safe_text?(value) -> {:error, :invalid}
      String.starts_with?(value, "/") -> parse_local(value)
      true -> parse_absolute(value)
    end
  end

  def parse(_value), do: {:error, :invalid}

  @doc """
  An allowed origin in the one form origins are compared in, or `:error` when
  `value` isn't an exact origin.
  """
  @spec origin(term()) :: {:ok, String.t()} | :error
  def origin(value) when is_binary(value) do
    value = value |> String.trim() |> String.downcase(:ascii)

    with true <- CspOrigins.valid_origin?(value),
         [_, scheme, authority, ""] <- Regex.run(@absolute, value),
         {:ok, host, port} <- authority(scheme, authority),
         true <- secure?(scheme, host) do
      {:ok, join_origin(scheme, host, port)}
    else
      _refused -> :error
    end
  end

  def origin(_value), do: :error

  @doc """
  Whether `path` (already accepted by `parse/1`) is where the form with this
  `slug` is posted to: `/forms/<slug>` or `/api/forms/<slug>`, with or without
  a locale prefix (`KilnCMSWeb.Plugs.SetLocale`). Segments are decoded once and
  empty ones dropped, as the router does.
  """
  @spec own_form?(String.t(), String.t()) :: boolean()
  def own_form?(path, slug) do
    segments = path |> path_part() |> String.split("/", trim: true) |> Enum.map(&URI.decode/1)

    case segments do
      [first | rest] ->
        submit_route?(segments, slug) or (I18n.supported?(first) and submit_route?(rest, slug))

      [] ->
        false
    end
  end

  @doc """
  The value of a `Refresh` header that moves on to `url` at once, or `:error`.

  `url` is checked again here, next to the header it goes into, so that no
  caller can put anything else in it.
  """
  @spec refresh_header(term()) :: {:ok, String.t()} | :error
  def refresh_header(url) do
    case parse(url) do
      {:ok, {:absolute, %{url: ^url}}} -> {:ok, "0; url=" <> url}
      _not_one_form -> :error
    end
  end

  @doc """
  `refresh_header/1` for the redirect of the form with `form_id`, after a
  submission. A refusal is logged with the form's ID and a reason, never the
  address, which `after_submission/3` had already accepted, so normal checks
  never get here (#3550).
  """
  @spec refresh_header(term(), String.t()) :: {:ok, String.t()} | :error
  def refresh_header(url, form_id) do
    with :error <- refresh_header(url) do
      Logger.warning(
        "form #{form_id}: its redirect passed the check after a submission, but not the " <>
          "one for a Refresh header (:not_one_form); the success message was shown instead"
      )

      :error
    end
  end

  # ── Saving ─────────────────────────────────────────────────────────────────

  @doc """
  The checks on a form's redirect that need no reads. `:ok`, or why it is
  refused. Runs while a save is being built, for a quick answer; `for_save/2`
  then makes the decision.
  """
  @spec check_text(term(), String.t() | nil) :: :ok | {:error, reason()}
  def check_text(value, slug) do
    with {:ok, {:local, path}} <- parse(value),
         {:ok, _path} <- check_path(path, slug) do
      :ok
    else
      {:ok, {:absolute, _parts}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The text to store for a form's new redirect, or why it is refused.

  ## Options

    * `:org_id` (required) — the form's site;
    * `:slug` (required) — the form's slug;
    * `:tenant` — the save's tenant. If it's an `Organization`, it must be the
      form's own, and is used as is. Otherwise the organization is read as
      `:actor`, with that person's access and no more;
    * `:actor` — who is saving.

  Only a full address reads anything. Runs after the save is authorized
  (`KilnCMS.CMS.Changes.NormalizeFormRedirect`), so that someone who may not
  edit the form can't use refusals to find out which sites are listed.
  """
  @spec for_save(term(), keyword()) :: {:ok, String.t()} | {:error, reason()}
  def for_save(value, opts) do
    org_id = Keyword.fetch!(opts, :org_id)
    slug = Keyword.fetch!(opts, :slug)

    with {:ok, parsed} <- parse(value),
         {:ok, decision} <-
           decide(parsed, slug, org_id, fn -> saver_org(org_id, opts) end, Forms.system()) do
      {:ok, decision.text}
    end
  end

  @doc """
  What the console says about `form`'s stored redirect. It allows nothing.

    * `:none` — there isn't one;
    * `:here` — a path, or an address on the form's own site;
    * `:away` — an address on a listed site;
    * `:unused` — it would be refused after a submission, by the same checks,
      so visitors see the success message. Its site may have been removed from
      the list, the form's site may have a new address, or the list can't be
      read.

  Any failure is `:unused`: a note must not take the page down.
  """
  @spec stored_status(map(), term()) :: :none | :here | :away | :unused
  def stored_status(form, organization) do
    case usable(form, organization, Forms.system()) do
      :none -> :none
      {:ok, %{kind: :external}} -> :away
      {:ok, _path_or_own} -> :here
      {:error, _reason} -> :unused
    end
  rescue
    _error -> :unused
  catch
    _kind, _reason -> :unused
  end

  # An `Organization` passed as the tenant is the caller's own answer. If it's
  # another site's, something is wrong, and looking the right one up would
  # only hide that.
  defp saver_org(org_id, opts) do
    case opts[:tenant] do
      %Organization{} = org ->
        org

      _id_or_nil ->
        case Accounts.get_organization(org_id,
               actor: opts[:actor],
               authorize?: true,
               authorize_with: :error
             ) do
          {:ok, org} -> org
          {:error, _reason} -> nil
        end
    end
  end

  # ── After a submission ─────────────────────────────────────────────────────

  @doc """
  Where to send the visitor who just submitted `form`, or `:none` for the
  normal success message.

  Reads the form's stored redirect and the site's list again, so it goes by
  what is saved now and not by what the page was drawn with. `organization` is
  the one the request was resolved to (`conn.assigns.current_org`). If it's
  missing or another site's, an address on the form's own site isn't used, and
  a path has no `address`. `served_on` is the host and port that served the
  form. See "The form's own site" above.

  A stored value that isn't exactly the text a save would store isn't used,
  so that `saved` can't mean anything but what was checked.

  By now the entry is stored. **This never raises, and never takes much longer
  than `check_timeout/0`**: whatever goes wrong is logged and answered with
  `:none`, because an error page or a timeout here would tell the visitor to
  send it again. See "How long the check after a submission may take" above.
  """
  @spec after_submission(map(), term(), {String.t(), :inet.port_number()}) ::
          {:ok, t()} | :none
  def after_submission(%{id: form_id} = form, organization, served_on) do
    # A task doesn't have its caller's process dictionary, so what the check
    # reads there is handed over: the repo (one per process in a test), the
    # actor, and the log metadata, so that its log lines keep the request ID.
    repo = KilnCMS.Repo.get_dynamic_repo()
    actor = Forms.system()
    metadata = Logger.metadata()
    started = System.monotonic_time(:millisecond)

    task =
      Task.async(fn ->
        KilnCMS.Repo.put_dynamic_repo(repo)
        Logger.metadata(metadata)
        check(form, organization, served_on, actor)
      end)

    case Task.yield(task, check_timeout()) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        result

      # `check/4` catches everything, so this is a task that was killed.
      {:exit, _reason} ->
        skip(form_id, :exit)

      nil ->
        skip(form_id, {:timeout, System.monotonic_time(:millisecond) - started})
    end
  end

  @doc """
  How long `after_submission/3` may take, in milliseconds.
  """
  @spec check_timeout() :: non_neg_integer()
  def check_timeout do
    :kiln_cms
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:check_timeout, @check_timeout)
  end

  defp check(%{id: form_id, org_id: org_id}, organization, served_on, actor) do
    with {:ok, form} <- stored_form(form_id, org_id, actor),
         {:ok, decision} <- usable(form, organization, actor) do
      {:ok, result(decision, own_origin(organization, org_id), served_on)}
    else
      :none ->
        :none

      {:error, reason} ->
        skip(form_id, reason)
    end
  rescue
    # The boundary for "the entry is saved": see the doc above. Only the
    # exception's name is logged, as a database error can carry its query's
    # values.
    error -> skip(form_id, error.__struct__)
  catch
    # A pool checkout, or a call to a process that has stopped, exits. A hook
    # could throw. What was thrown can hold anything, so it isn't logged.
    kind, _reason -> skip(form_id, kind)
  end

  # Whether the redirect stored on `form` may be used now.
  defp usable(form, organization, actor) do
    with {:ok, parsed} <- parse_stored(form.redirect_url),
         {:ok, decision} <-
           decide(parsed, form.slug, form.org_id, fn -> organization end, actor),
         :ok <- same_text(decision.text, form.redirect_url),
         do: {:ok, decision}
  end

  defp stored_form(form_id, org_id, actor) do
    case CMS.get_form(form_id,
           actor: actor,
           authorize?: true,
           authorize_with: :error,
           tenant: org_id
         ) do
      {:ok, form} -> {:ok, form}
      {:error, _reason} -> {:error, :form_unavailable}
    end
  end

  defp parse_stored(blank) when blank in [nil, ""], do: :none
  defp parse_stored(value), do: parse(value)

  defp skip(form_id, reason) do
    Logger.warning(
      "form #{form_id}: its redirect was not used after a submission (#{inspect(reason)}); " <>
        "the success message was shown instead"
    )

    :none
  end

  defp same_text(text, text), do: :ok
  defp same_text(_checked, _stored), do: {:error, :not_normalized}

  defp result(%{kind: :local, text: path}, own, _served_on) do
    address =
      case own do
        {:ok, origin} -> origin <> path
        :error -> nil
      end

    %{kind: :local, own_site?: true, target: path, saved: path, address: address}
  end

  defp result(%{kind: :own, text: url, path: path, origin: origin}, _own, served_on) do
    if served_on?(origin, served_on),
      do: %{kind: :local, own_site?: true, target: path, saved: url, address: url},
      else: %{kind: :external, own_site?: true, target: url, saved: url, address: url}
  end

  defp result(%{kind: :external, text: url}, _own, _served_on),
    do: %{kind: :external, own_site?: false, target: url, saved: url, address: url}

  # Behind a proxy that ends TLS, a request for an address with no port can
  # have either scheme's own port here. A wrong "no" is harmless: the visitor
  # gets the page that goes to the full address. A wrong "yes" needs a proxy
  # that drops a custom port from `Host`. The visitor then stays on the host
  # and port they are already using.
  defp served_on?(origin, {host, port}) when is_binary(host) do
    own = URI.parse(origin)

    # `URI` drops an IPv6 address's brackets, and the request keeps them.
    own.host == unbracket(String.downcase(host, :ascii)) and
      (own.port == port or (own.port == default_port(own.scheme) and port in [80, 443]))
  end

  # ── The decision ───────────────────────────────────────────────────────────

  # What may be used: its `kind`, and the one `text` to store for it. An `:own`
  # one, a full address on the form's own site, also has its `path` and
  # `origin`.
  #
  # `load_org` answers the form's organization, or anything else when it isn't
  # known. Called for a full address only. `actor` reads the site's list: the
  # form pipeline's system actor (`KilnCMS.Forms.system/0`).
  defp decide({:local, path}, slug, _org_id, _load_org, _actor) do
    with {:ok, path} <- check_path(path, slug), do: {:ok, %{kind: :local, text: path}}
  end

  defp decide({:absolute, parts}, slug, org_id, load_org, actor) do
    case own_origin(load_org.(), org_id) do
      {:ok, own} when own == parts.origin -> own_address(parts, slug)
      _another_site_or_unknown -> listed(parts, org_id, actor)
    end
  end

  # Checked again from the start: what was a safe path in a full address may
  # not be one by itself (`https://own.example//other`).
  defp own_address(parts, slug) do
    with {:ok, {:local, path}} <- parse(parts.local),
         {:ok, path} <- check_path(path, slug) do
      {:ok, %{kind: :own, text: parts.url, path: path, origin: parts.origin}}
    else
      {:error, :own_form} -> {:error, :own_form}
      _not_a_path -> {:error, :invalid}
    end
  end

  defp check_path(path, slug) do
    if is_binary(slug) and own_form?(path, slug), do: {:error, :own_form}, else: {:ok, path}
  end

  defp listed(parts, org_id, actor) do
    case allowed_origins(org_id, actor) do
      {:ok, origins} ->
        if parts.origin in origins,
          do: {:ok, %{kind: :external, text: parts.url}},
          else: {:error, :origin_not_allowed}

      :error ->
        {:error, :origins_unavailable}
    end
  end

  # As the form pipeline's system actor, with `authorize_with: :error`: without
  # it a refused read answers "no row", which would pass for an empty list.
  # Each stored entry is checked again, so one that got past the save's checks
  # some other way allows nothing.
  defp allowed_origins(org_id, actor) do
    case CMS.list_site_form_redirects(
           actor: actor,
           authorize?: true,
           authorize_with: :error,
           tenant: org_id
         ) do
      {:ok, []} ->
        {:ok, []}

      {:ok, [%SiteFormRedirects{redirect_origins: origins}]} when is_list(origins) ->
        {:ok, for(entry <- origins, {:ok, origin} <- [origin(entry)], do: origin)}

      _unreadable ->
        :error
    end
  end

  # Only a loaded organization with the form's own id, and never an id alone:
  # see "The form's own site" above.
  defp own_origin(%Organization{id: org_id} = org, org_id) when is_binary(org_id) do
    with [_, scheme, authority, _path] <- Regex.run(@absolute, Tenant.base_url(org)),
         {:ok, host, port} <- authority(String.downcase(scheme, :ascii), authority) do
      {:ok, join_origin(String.downcase(scheme, :ascii), host, port)}
    else
      _no_usable_address -> :error
    end
  end

  defp own_origin(_unknown_or_another_site, _org_id), do: :error

  # ── Text, paths and authorities ────────────────────────────────────────────

  defp safe_text?(value) do
    byte_size(value) <= Limits.url() and Regex.match?(@text, value) and
      not Regex.match?(@broken_escape, value) and
      not Regex.match?(@hidden_character, value) and
      safe_decoded?(URI.decode(value)) and
      HTMLSanitizer.safe_href(value) == value
  end

  defp safe_decoded?(decoded), do: String.valid?(decoded) and not (decoded =~ ~r/\p{Cc}/u)

  defp parse_local(path) do
    if not String.contains?(path_part(path), "//") and not dot_segment?(path) and
         SafeRedirect.safe_local_path?(path) and
         match?({:ok, %URI{scheme: nil, host: nil, userinfo: nil, port: nil}}, URI.new(path)),
       do: {:ok, {:local, path}},
       else: {:error, :invalid}
  end

  defp parse_absolute(value) do
    with [_, scheme, authority, rest] <- Regex.run(@absolute, value),
         scheme = String.downcase(scheme, :ascii),
         {:ok, host, port} <- authority(scheme, authority),
         {:ok, %URI{userinfo: nil} = uri} <- URI.new(value),
         # `URI` must read the same place as the raw text does.
         true <- String.downcase(uri.host || "", :ascii) == unbracket(host) and uri.port == port,
         false <- dot_segment?(rest) do
      if secure?(scheme, host) do
        origin = join_origin(scheme, host, port)
        {:ok, {:absolute, %{origin: origin, url: origin <> rest, local: local_part(rest)}}}
      else
        {:error, :https_required}
      end
    else
      _refused -> {:error, :invalid}
    end
  end

  defp local_part("/" <> _ = rest), do: rest
  defp local_part(rest), do: "/" <> rest

  defp path_part(text), do: text |> String.split(["?", "#"], parts: 2) |> hd()

  defp dot_segment?(text) do
    text |> path_part() |> String.split("/") |> Enum.any?(&(URI.decode(&1) in [".", ".."]))
  end

  defp submit_route?(["forms", slug], slug), do: true
  defp submit_route?(["api", "forms", slug], slug), do: true
  defp submit_route?(_segments, _slug), do: false

  # The host in lowercase and the real port, from the raw authority text. No
  # `@`, escape or letter outside ASCII can match `@authority`.
  defp authority(scheme, text) do
    with [_, host | port] <- Regex.run(@authority, text),
         host = String.downcase(host, :ascii),
         true <- host?(host),
         port = real_port(scheme, port),
         true <- port <= @max_port do
      {:ok, host, port}
    else
      _refused -> :error
    end
  end

  defp real_port(_scheme, [port]), do: String.to_integer(port)
  defp real_port(scheme, []), do: default_port(scheme)

  defp default_port("https"), do: 443
  defp default_port("http"), do: 80

  defp host?("[::1]"), do: true

  defp host?(host) do
    labels = String.split(host, ".")

    if Regex.match?(@numeric_label, List.last(labels)),
      do: ipv4?(host),
      else: Enum.all?(labels, &Regex.match?(@label, &1))
  end

  # Only the form a browser would write it in, so `127.1`, `0177.0.0.1` and
  # `2130706433` are all refused.
  defp ipv4?(host) do
    case :inet.parse_ipv4strict_address(to_charlist(host)) do
      {:ok, ip} -> to_string(:inet.ntoa(ip)) == host
      {:error, :einval} -> false
    end
  end

  defp secure?("https", _host), do: true
  defp secure?("http", host), do: host in @local_http_hosts and allow_local_http?()

  # On in development, test and e2e (`config/`). Never in a release.
  defp allow_local_http? do
    :kiln_cms |> Application.get_env(__MODULE__, []) |> Keyword.get(:allow_local_http, false)
  end

  defp join_origin(scheme, host, port) do
    if port == default_port(scheme),
      do: "#{scheme}://#{host}",
      else: "#{scheme}://#{host}:#{port}"
  end

  defp unbracket("[::1]"), do: "::1"
  defp unbracket(host), do: host
end
