defmodule KilnCMSWeb.Plugs.SecurityContext do
  @moduledoc """
  Hands the request's facts to the Ash actions a sign-in runs (#2241).

  `AshAuthentication`'s plugs call the strategy's action with
  `Ash.PlugHelpers.get_context/1`, so adding the client address, user agent and
  org here is how the sign-in action's audit hook
  (`KilnCMS.Security.Preparations.AuditSignIn`) knows whose log the event is
  for and where the request came from. Nothing else reads it: the context does
  not change what the action does, only what it reports.

  It also names the door for human verification (#2249): these are the browser
  doors, so `KilnCMS.Challenge.Gate` applies the operator's sign-in and
  registration modes to them. (Not the request's host: a `Host` header is the
  caller's to choose, so it never vouches for where a token was solved.)

  And it carries the known-device cookie, still encrypted, as
  `:known_device_cookie` among the door's facts (`KilnCMSWeb.KnownDeviceCookie`,
  `KilnCMS.Accounts.KnownDevice`), so a browser that signed in to an account
  before can be recognised for that account. Left out when there is none. The
  sign-in page's LiveView receives it through its session and carries it on
  (`KilnCMSWeb.SignInLive`).
  """
  @behaviour Plug

  alias KilnCMS.Challenge
  alias KilnCMS.Security.AuthEvents
  alias KilnCMSWeb.KnownDeviceCookie

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    existing = Ash.PlugHelpers.get_context(conn) || %{}

    context =
      existing
      |> Map.merge(AuthEvents.context(conn))
      |> Map.merge(Challenge.context(:browser, known_device(conn)))

    Ash.PlugHelpers.set_context(conn, context)
  end

  defp known_device(conn) do
    case KnownDeviceCookie.read(conn) do
      nil -> %{}
      raw -> %{known_device_cookie: raw}
    end
  end
end
