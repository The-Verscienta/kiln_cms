defmodule KilnCMS.Security.PluginHealthReport do
  @moduledoc """
  The plugin health check for monitoring as Ash actions, so its endpoints read
  and trigger it through a policy like everything else.

    * `:cached` (#2571, `GET /api/security/plugin-health`) answers
      `Kiln.Plugins.Health.cached/0`: a `Kiln.Plugins.Health.Report`, or `nil`
      when this node holds no fresh check. It **never** makes a request and
      never starts one, not even in the background (`Kiln.Plugins.Health.warm/1`
      is not called): reading health must not tell hex.pm or the notices feed
      anything. A disabled check and a deployment with nothing to check answer
      a report, since neither needs a request.
    * `:check` (#3136, `POST /api/security/plugin-health/check`) starts a
      forced check on this node in the background and answers at once with
      what happened (`Kiln.Plugins.Health.warm/1` with `force: true`):
      `:started`, `:in_flight`, `:floored` (a forced check ran less than a
      minute ago: the floor System's **Check plugins now** shares), `:busy`
      (nothing could be started, #3863), `:disabled` or `:nothing_to_check`.
      This is what asks hex.pm and the
      notices feed, so it is a write in every sense the policy cares about.
      Each call is logged, with the caller's id and the answer.

  No data layer: nothing is stored here (the cache is the health check's,
  per node).

  ## Who may read it, and who may start a check

  A platform administrator (`KilnCMS.Accounts.Checks.PlatformAdmin`: an
  effective platform role of `:admin`, so a live temporary grant counts and
  an expired one does not), unless they authenticated with a `:draft_write`
  API key, which may draft and nothing else
  (`KilnCMS.Accounts.Checks.DraftWriteKey`). A site's administrator is
  refused: which plugins are installed, and what is wrong with them, describe
  the whole deployment, as on System → Plugins. The report is the same on
  every site, so neither action takes a tenant.

  `:check` also refuses a read-only API key
  (`KilnCMS.Accounts.Checks.ApiKeyWithoutWriteAccess`): it makes the server
  send requests. Both stay available while the console shares an origin with
  several organizations' sites (ADR 0093): `:cached` is one of
  `KilnCMS.Accounts.ConsoleOrigin.operational_reads/0`, and `:check` the one
  entry of `KilnCMS.Accounts.ConsoleOrigin.power_neutral/0` (#3863).
  """
  use Ash.Resource,
    domain: KilnCMS.Security,
    authorizers: [Ash.Policy.Authorizer]

  require Logger

  @check_states [:started, :in_flight, :busy, :floored, :disabled, :nothing_to_check]

  actions do
    action :cached, :struct do
      description "The installed plugins' health from this node's cache, or nil when it " <>
                    "holds no fresh check. Never makes a request."

      constraints instance_of: Kiln.Plugins.Health.Report
      allow_nil? true

      run fn _input, _context -> {:ok, Kiln.Plugins.Health.cached()} end
    end

    action :check, :atom do
      description "Start a forced plugin health check on this node in the background, at " <>
                    "most once a minute, and answer at once with what happened."

      constraints one_of: @check_states

      run fn _input, context ->
        state = Kiln.Plugins.Health.warm(force: true)

        Logger.info(
          "Plugin health check requested by user #{__MODULE__.actor_id(context)}: #{state}"
        )

        {:ok, state}
      end
    end
  end

  policies do
    # Deployment-wide data: platform administrators only, as on System →
    # Plugins. A site administrator is not enough.
    policy action(:cached) do
      # A drafts-only key may draft and nothing else (#2273, DraftWriteKey's
      # moduledoc), whoever owns it.
      forbid_if KilnCMS.Accounts.Checks.DraftWriteKey
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end

    # Starting a check sends requests to hex.pm and the notices feed, so a
    # read-only key, which may only read, is refused too. Under a shared
    # console origin `PlatformAdmin` still matches it
    # (`ConsoleOrigin.power_neutral/0`).
    policy action(:check) do
      forbid_if KilnCMS.Accounts.Checks.DraftWriteKey
      forbid_if KilnCMS.Accounts.Checks.ApiKeyWithoutWriteAccess
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end
  end

  @doc false
  # The caller's id for the log line: the policy has already admitted a
  # person, so this is never anyone else's.
  def actor_id(%{actor: %{id: id}}), do: id
  def actor_id(_context), do: "unknown"
end
