defmodule KilnCMS.Notifications.Link do
  @moduledoc """
  Where a notification points — one place, for all three channels (#1320).

  A notification names its subject as `content_type` + `content_id` + an
  optional `block_id` (see `KilnCMS.Notifications.Notification`). This turns
  that trio into the console link: `path/1` for the in-app bell and inbox,
  `url/1` for the email, which needs an absolute one.

  ## The block anchor is a query param, not a fragment

  A block-anchored notification (a comment thread, a task on a paragraph)
  links to `?comment=<block_id>`, which `ContentEditorLive` reads at mount to
  open that block's thread — the same deep link the shared preview's comment
  pins use (#802), and the reason this module exists rather than a `#block-…`
  fragment.

  There is no fragment to aim at. `KilnCMS.HeadingAnchors` adds `id`
  attributes in `ContentController.blocks/3` only, for **public** delivery; the
  editor and the LiveView previews are deliberately id-less so one page can
  render the same block twice without minting duplicate ids (#1439). What the
  editor's own block cards carry is `id="block-<index>"` — positional, so it
  moves when a block moves and is no use as a stored anchor. The query param is
  the only durable console anchor, and it is also the better one: it opens the
  thread panel rather than merely scrolling near it.

  ## `nil` block

  A document-level event (published, returned to draft, a task on the whole
  record) has no `block_id` and links to the document.

  ## A lost retraction links to the governance trail

  `:retraction_lost` (#1926) is about what a webhook consumer was told, not
  about the document's content, and the document may be in the trash, where
  the editor cannot open it. It links to the document's governance trail,
  which lists the failed delivery.

  `:withdrawn_page_still_shown` (#3980) links there too: the document is
  withdrawn, and its trail has the check and every look at the page.

  ## A webhook health notice links to the webhooks page

  `:webhook_failing` and `:webhook_disabled` are about an endpoint, not a
  document: `content_id` is the endpoint's id. They link to `/editor/webhooks`,
  where its deliveries, last error and Disabled badge are.

  ## A restricted file that is still public links to the media library

  `:restricted_file_still_public` is about a media item: `content_id` is the
  item's id. It links to `/media` with the item's drawer open, which
  says which of its earlier public files are left and offers to try again.
  For an item in the trash that page opens the trash, where the item says
  the same. A notice about an item that was already gone when it was written
  links to the library alone.

  ## A registration notice links to the queue

  `:registration_pending` (#2251) is about a site's registration queue, not a
  document: its `content_id` is the site's id. It links to
  `/editor/registrations`, and its URL opens on that site's own console host
  when the subject carries the site (`:org`), as the email's does. The bell
  and inbox row does too (#2515): `Notifications.Registrations` writes the
  site's console URL into its `details` (`"console_url"`), and
  `external_url/1` returns it, so an admin who reads the bell on another
  site's host lands on the right queue. A row written before that has no
  such detail and keeps the relative link.

  ## A security alert links to the security log

  `:security_alert` and `:security_notice` (#2245) are not about a document:
  their `content_id` is the alert's dispatch row, which nobody can open. An
  alert links to `/editor/security-log`, where its event is; a notice that the
  site's alerts were turned down links to `/editor/security-alerts`, where the
  change can be seen and undone. A notice that everyone was signed out on
  every site (#3487) links to `/editor/instance-security-log`, where it is
  recorded. A notice that a site's security log retention was shortened links
  to `/editor/security-log`; the platform admins' copy links to that site's
  own console (`external_url/1`), or, when the site was gone at delivery, to
  `/editor/instance-security-log`, never to the default console's own log.

  ## A backup notice links to the Backups page

  `:backup_failed` and `:backup_partly_offsite` (#2229) are about the
  instance's backups: their `content_id` is the default org's id. They link
  to `/editor/backups`, where the run's row, its error and its destinations
  are.

  ## An unknown event links to the inbox

  An event this release does not know (one a newer release created, loaded as
  `KilnCMS.Types.UnknownAtom`, #2509) may not be about a document at all, so it
  is not guessed at: it links to `/editor/inbox`, where the row is listed.

  ## An email's link is on the site's own host

  The console shows the site its host resolves to, so a link has to name the
  site as well as the document. `editor_url/4` and `site_url/2` take the
  organization and build the URL with `KilnCMSWeb.Plugs.ConsoleHost.org_url/2`:
  the site's console host under `KILN_CONSOLE_HOST`, else its own domain or
  subdomain. The default site keeps the endpoint's URL, which resolves to it,
  and is redirected to the console host when there is one. The bell and inbox
  need none of this: they are read on the site's console already.

  ## Named `editor_path` / `editor_url`, not `path` / `url`

  `Phoenix.VerifiedRoutes` imports `path/2,3` and `url/2,3` as macros, and an
  imported macro wins over a same-name local function — a `path/3` here would
  silently expand to the route macro and fail to compile. The longer names are
  also what the mail workers' own private helpers were already called.
  """
  use KilnCMSWeb, :verified_routes

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Organization
  alias KilnCMS.Types.UnknownAtom
  alias KilnCMSWeb.Plugs.ConsoleHost

  @typedoc """
  Anything carrying the anchor trio — a `Notification`, a `Task`, or a plain map.

  Open (`optional(any()) => any()`) on purpose, and not merely for looseness:
  a closed map type here is one dialyzer *narrows the caller's variable to*.
  The bell renders `Link.editor_path(notification)` and
  `NotificationText.headline(notification)` from the same comprehension
  variable, and with the trio-only type the first call taught dialyzer the
  value had no `:event` key — so it called the second unreachable. The type
  was describing a requirement as if it were the whole shape.
  """
  @type subject :: %{
          required(:content_type) => String.t(),
          required(:content_id) => String.t(),
          optional(:block_id) => String.t() | nil,
          optional(any()) => any()
        }

  @doc """
  The registration queue's console path: where a `:registration_pending`
  notice opens, and the path its `details["console_url"]` is built from
  (#2515).
  """
  @spec registrations_path() :: String.t()
  def registrations_path, do: ~p"/editor/registrations"

  @doc """
  The console path for a notification's subject.

      iex> KilnCMS.Notifications.Link.editor_path(%{content_type: "post", content_id: "abc"})
      "/editor/content/post/abc"

      iex> KilnCMS.Notifications.Link.editor_path("recipe", "r1", "b2")
      "/editor/content/recipe/r1?comment=b2"
  """
  @spec editor_path(subject()) :: String.t()
  def editor_path(%{event: %UnknownAtom{}}), do: ~p"/editor/inbox"
  def editor_path(%{event: :registration_pending}), do: registrations_path()

  def editor_path(%{event: event}) when event in [:webhook_failing, :webhook_disabled],
    do: ~p"/editor/webhooks"

  def editor_path(%{event: :restricted_file_still_public, details: %{"item" => "gone"}}),
    do: ~p"/media"

  def editor_path(%{event: :restricted_file_still_public, content_id: id}),
    do: ~p"/media?#{[id: id]}"

  def editor_path(%{event: event}) when event in [:backup_failed, :backup_partly_offsite],
    do: ~p"/editor/backups"

  def editor_path(%{event: :security_alert}), do: ~p"/editor/security-log"

  def editor_path(%{event: :security_notice, details: %{"change" => change}})
      when change in ["all_sessions_revoked_everywhere", "second_factor_reset_from_server"],
      do: ~p"/editor/instance-security-log"

  # A shortened security log retention is set, and seen, on the log's page.
  def editor_path(%{
        event: :security_notice,
        details: %{"change" => "security_log_retention_lowered"}
      }),
      do: ~p"/editor/security-log"

  # The platform admins' copy is about another site: its link is that site's
  # console (`external_url/1`). Without one (the site was gone at delivery)
  # it is never this console's own log, which is the wrong site's; the
  # instance security log is where platform admins look instead.
  def editor_path(%{
        event: :security_notice,
        details: %{"change" => "site_security_log_retention_lowered"}
      }),
      do: ~p"/editor/instance-security-log"

  def editor_path(%{event: :security_notice}), do: ~p"/editor/security-alerts"

  def editor_path(%{event: event, content_type: content_type, content_id: content_id})
      when event in [:retraction_lost, :withdrawn_page_still_shown],
      do: ~p"/editor/governance/#{to_string(content_type)}/#{content_id}"

  def editor_path(%{content_type: content_type, content_id: content_id} = subject),
    do: editor_path(content_type, content_id, Map.get(subject, :block_id))

  @doc "The console path, from the three parts."
  @spec editor_path(String.t() | atom(), String.t(), String.t() | nil) :: String.t()
  def editor_path(content_type, content_id, block_id)

  def editor_path(content_type, content_id, nil), do: document_path(content_type, content_id)

  def editor_path(content_type, content_id, block_id) do
    document_path(content_type, content_id) <> "?" <> URI.encode_query(comment: block_id)
  end

  @doc """
  The absolute URL for the same link — what an email has to carry.

  A document's is on its site's own host when the subject carries the site
  (`:org`, an `Organization`); otherwise it can only be the default site's.
  """
  @spec editor_url(subject()) :: String.t()
  def editor_url(%{event: %UnknownAtom{}} = subject),
    do: KilnCMSWeb.Endpoint.url() <> editor_path(subject)

  # On the site's own host when the subject carries the site; a bare row (no
  # `:org`) can only say the endpoint's.
  def editor_url(%{event: :registration_pending} = subject) do
    case Map.get(subject, :org) do
      %Organization{} = org ->
        ConsoleHost.org_url(editor_path(subject), org)

      _no_site ->
        KilnCMSWeb.Endpoint.url() <> editor_path(subject)
    end
  end

  # A document's governance page, so on its site's own host as a document is.
  def editor_url(%{event: :withdrawn_page_still_shown} = subject),
    do: site_url(editor_path(subject), subject_org(subject))

  def editor_url(%{event: :security_notice} = subject) when is_map_key(subject, :details) do
    external_url(subject) || KilnCMSWeb.Endpoint.url() <> editor_path(subject)
  end

  def editor_url(%{event: event} = subject)
      when event in [
             :retraction_lost,
             :backup_failed,
             :backup_partly_offsite,
             :security_alert,
             :security_notice,
             :webhook_failing,
             :webhook_disabled,
             :restricted_file_still_public
           ],
      do: KilnCMSWeb.Endpoint.url() <> editor_path(subject)

  def editor_url(%{content_type: content_type, content_id: content_id} = subject),
    do: editor_url(content_type, content_id, Map.get(subject, :block_id), subject_org(subject))

  # A stored row's `:org` is `Ash.NotLoaded` unless it was loaded.
  defp subject_org(%{org: %Organization{} = org}), do: org
  defp subject_org(_no_site), do: nil

  @doc """
  The absolute URL a row links to on **another** console, or `nil` when it
  links within this one (`editor_path/1`). Two kinds of row have one, both
  written at delivery as `details["console_url"]`, the URL their mail
  carries: a platform notice that a site's security log retention was
  shortened (its row is in the default org's console, and it links to that
  site's security log on the site's own console host), and a registration
  notice (#2515), which links to the site's queue on its own console host.
  Followed with a full page load, unless it is on the console it is read on
  (`destination/2`).
  """
  @spec external_url(map()) :: String.t() | nil
  def external_url(%{
        event: :security_notice,
        details: %{
          "change" => "site_security_log_retention_lowered",
          "console_url" => "http" <> _ = url
        }
      }) do
    if String.starts_with?(url, ["https://", "http://"]), do: url
  end

  def external_url(%{
        event: :registration_pending,
        details: %{"console_url" => "http" <> _ = url}
      }) do
    if String.starts_with?(url, ["https://", "http://"]), do: url
  end

  def external_url(_subject), do: nil

  @doc """
  How the bell and the inbox follow a row, given the URI of the console it is
  read on (`socket.host_uri`, or the URI `handle_params/3` was given).

  `{:navigate, path}` is a live navigation within this console;
  `{:external, url}` is a full page load. A row's `external_url/1` is
  external only when it is on another origin: when its scheme, host and port
  are the current console's own (an admin reading a registration notice on
  the site it is about), it is followed live, to its path and query, like
  any other row. A host that differs only in its port is another origin, and
  a current URI that is not a `URI` (a LiveView not mounted at the router)
  cannot be compared, so both keep the full page load.

      iex> KilnCMS.Notifications.Link.destination(
      ...>   %{event: :registration_pending, details: %{"console_url" => "https://a.test/editor/registrations"}},
      ...>   URI.parse("https://a.test/editor/inbox")
      ...> )
      {:navigate, "/editor/registrations"}
  """
  @spec destination(subject(), URI.t() | term()) ::
          {:navigate, String.t()} | {:external, String.t()}
  def destination(subject, current_uri) do
    case external_url(subject) do
      nil -> {:navigate, editor_path(subject)}
      url -> follow(URI.parse(url), current_uri, url)
    end
  end

  defp follow(%URI{} = target, %URI{} = current, url) do
    here = origin(current)

    if here != :none and origin(target) == here do
      {:navigate, (target.path || "/") <> if(target.query, do: "?" <> target.query, else: "")}
    else
      {:external, url}
    end
  end

  defp follow(_target, _not_a_uri, url), do: {:external, url}

  # Hostnames are case-insensitive and a rooted FQDN's trailing dot names the
  # same host, as `KilnCMSWeb.Plugs.ConsoleHost` normalizes them. `URI.parse/1`
  # fills in the scheme's default port, so `https://a.test` and
  # `https://a.test:443` are one origin.
  defp origin(%URI{scheme: scheme, host: host, port: port})
       when is_binary(scheme) and is_binary(host) and host != "" do
    {String.downcase(scheme), host |> String.trim_trailing(".") |> String.downcase(), port}
  end

  defp origin(_no_host), do: :none

  @doc """
  Where the "N unread platform alerts" entry another site's console shows
  links to (#2642): the unread inbox of the default org's console, on that
  console's own host, where the rows are and can be read. An absolute URL,
  so the console it is shown in follows it with a full page load
  (`KilnCMS.Notifications.unread_platform_alert_count/2`).
  """
  @spec platform_alerts_url() :: String.t()
  def platform_alerts_url do
    case Accounts.default_org() do
      %Organization{} = org -> unread_inbox_url(org)
      _unreadable -> KilnCMSWeb.Endpoint.url() <> ~p"/editor/inbox?filter=unread"
    end
  end

  @doc """
  The unread inbox of `org`'s console, on that console's own host: where an
  entry about another site's unread notifications leads
  (`KilnCMS.Notifications.unread_on_other_sites/2`). Takes the organization
  itself, never `nil`, which would mean the default site.
  """
  @spec unread_inbox_url(Organization.t()) :: String.t()
  def unread_inbox_url(%Organization{} = org),
    do: ConsoleHost.org_url(~p"/editor/inbox?filter=unread", org)

  @doc """
  The absolute URL, from the three parts and the site the document belongs to.
  `nil` is the default site. There is no shorter form on purpose: a link
  without its site opens the default one's console.
  """
  @spec editor_url(String.t() | atom(), String.t(), String.t() | nil, Organization.t() | nil) ::
          String.t()
  def editor_url(content_type, content_id, block_id, org),
    do: site_url(editor_path(content_type, content_id, block_id), org)

  @doc """
  The absolute URL of a console path on `org`'s own console
  (`KilnCMSWeb.Plugs.ConsoleHost.org_url/2`). For the default site, or `nil`,
  it is the endpoint's URL.
  """
  @spec site_url(String.t(), Organization.t() | nil) :: String.t()
  def site_url(path, org) do
    if Accounts.org_id(org) == Accounts.default_org_id(),
      do: KilnCMSWeb.Endpoint.url() <> path,
      else: ConsoleHost.org_url(path, org)
  end

  # Every type, pages and posts included, compiled or dynamic `:entry`, goes
  # through `/content/`. The `/editor/pages|posts/:id` aliases this used to
  # build for pages and posts are deprecated (#1538) and 1.0 removes them; mail
  # already sent keeps working through them until then.
  #
  # `to_string/1` first: callers hand over both the string `content_type` a
  # notification stores and the `kind` atom the editor works in, and
  # `Phoenix.Param` has no atom implementation — an atom would raise here
  # rather than build a path.
  defp document_path(content_type, id),
    do: ~p"/editor/content/#{to_string(content_type)}/#{id}"
end
