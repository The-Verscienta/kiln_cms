defmodule KilnCMS.Challenge.SiteSettings do
  @moduledoc """
  Which human-verification provider and keys a site's public forms use
  (#2505): the site's own (`KilnCMS.CMS.SiteChallengeSettings`, set at
  `/editor/human-verification`) or the operator's (`CHALLENGE_*`).

  The only reader of that row. Everything that draws a form's widget, widens a
  page's policy for it, fingerprints it, describes it or verifies its token
  takes the `KilnCMS.Challenge.Config` this module answers, so they cannot
  disagree. **Forms only**: sign-in and registration read
  `KilnCMS.Challenge.config/0` and never come here.

  ## Precedence

    1. The operator turned forms off (`CHALLENGE_FORMS=false`, or the kill
       switch): **no form asks**, whatever the site saved
       (`docs/decisions/0018-*`).
    2. No row — the **operator's** configuration, exactly as before this existed.
    3. The row's mode is `:off` — no form on the site asks.
    4. The row names a provider — the **site's** provider and keys, and nothing of
       the operator's. The operator need not have a provider of their own.
    5. The row names none — the operator's configuration.

  Each form keeps its own setting; this decides only what `:always` means.

  ## Fail direction

  A row that exists but cannot be used never reads as "no check", and never as
  the operator's keys: a token solved with one account's key means nothing to
  another's, and the admin would not learn that anything is wrong.

    * **The row could not be read, or its provider is gone** (a plugin removed, or
      no longer the one the operator names) — a `held` config. A form that asks
      for a check still needs one, there is no widget, and everything it is sent
      is held for review.
    * **The secret cannot be used** — it does not decrypt (`SECRET_KEY_BASE` was
      rotated, see `docs/secrets-rotation.md`), or the provider refuses it. The
      widget is still drawn, submissions are held, and the settings page asks for
      the secret again.
    * **The table does not exist yet**, on a node that a rolling deploy started
      before its migration ran — no site can have a row, so it reads as "no row".

  ## What is cached

  The mode, provider and site key, all of which a page shows anyway, for five
  minutes and dropped on every node by a save. Never the secret, nor whether it
  decrypts: `secret/1` reads the row again for each check, and refuses to pair a
  secret with a provider or site key other than the ones the check was drawn for.
  """

  require Logger

  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Cache
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.Config
  alias KilnCMS.CMS
  alias KilnCMS.CMS.SiteChallengeSettings
  alias KilnCMS.Keys.Vault
  alias KilnCMS.OrgSettings

  @ttl :timer.minutes(5)

  # The form's metadata key `pin/2` keeps a resolved config under.
  @pinned :kiln_challenge_config

  @typedoc """
  Where a site's forms get their check from:

    * `:not_allowed` — the operator turned it off for forms;
    * `:site_off` — the site turned it off for its forms;
    * `:site` — the site's own provider and keys;
    * `:operator` — the operator's;
    * `:none` — the operator allows it, but nobody has set up a provider;
    * `:held` — the site's settings are set and cannot be used.
  """
  @type status :: :not_allowed | :site_off | :site | :operator | :none | :held

  @doc """
  The configuration `form` is drawn and verified with. A form that names no
  site (`org_id`) has none to ask, and gets the operator's.
  """
  @spec for_form(map() | nil) :: Config.t()
  def for_form(%{__metadata__: %{@pinned => %Config{} = config}}), do: config
  def for_form(%{org_id: org_id}), do: for_org(org_id)
  def for_form(_no_site), do: Challenge.config()

  @doc """
  `form` carrying the configuration in force now, which `for_form/1` then
  answers for it. For a response that asks more than once: its policy, its ETag,
  its widget and its verdict must come from one read, or a save (or a failed
  read) landing between two of them would draw a widget the policy blocks.

  Only a form that asks for a check is looked up; any other is returned as it
  is. `config` is for a page that resolved it already.
  """
  @spec pin(form, Config.t() | nil) :: form when form: map() | nil
  def pin(form, config \\ nil)

  def pin(%{__metadata__: _, challenge: :always} = form, config),
    do: Ash.Resource.put_metadata(form, @pinned, config || for_form(form))

  def pin(form, _config), do: form

  @doc """
  Whether `config` is a fault of the moment rather than a state of the site: its
  row could not be read. A page drawn from it must not reach a shared cache,
  which would go on serving a form without its widget after the fault has passed.
  """
  @spec transient?(Config.t()) :: boolean()
  def transient?(%Config{held: held}), do: held == :settings_unreadable

  @doc "The configuration in force for the public forms of the site `org_id`."
  @spec for_org(Ash.UUID.t() | nil) :: Config.t()
  def for_org(org_id), do: org_id |> resolve() |> elem(1)

  @doc "Why the site's forms are checked, or not, the way they are."
  @spec status(Ash.UUID.t() | nil) :: status()
  def status(org_id), do: org_id |> resolve() |> elem(0)

  @doc "`status/1` and `for_org/1` from one read."
  @spec resolve(Ash.UUID.t() | nil) :: {status(), Config.t()}
  def resolve(org_id) when is_binary(org_id) do
    if Challenge.forms_allowed?(),
      do: org_id |> settings() |> build(org_id),
      else: {:not_allowed, Challenge.config()}
  end

  def resolve(_no_site) do
    if Challenge.forms_allowed?(), do: operator(), else: {:not_allowed, Challenge.config()}
  end

  defp build({:ok, :none}, _org_id), do: operator()
  defp build({:ok, %{mode: :off}}, org_id), do: {:site_off, Challenge.site_off_config(org_id)}
  defp build({:ok, %{provider: nil}}, _org_id), do: operator()

  defp build({:ok, %{provider: provider, site_key: site_key}}, org_id) do
    case Challenge.site_config(org_id, provider, site_key) do
      {:ok, config} ->
        {:site, config}

      :provider_gone ->
        log_once(
          org_id,
          :provider_gone,
          "the provider it chose (#{provider}) is no longer available to sites here. Its form " <>
            "submissions are held for review until the site picks another or removes its keys " <>
            "(/editor/human-verification on that site)."
        )

        {:held, Challenge.held_config(org_id, :provider_gone)}
    end
  end

  defp build(:error, org_id),
    do: {:held, Challenge.held_config(org_id, :settings_unreadable)}

  defp operator do
    config = Challenge.config()
    {if(Challenge.forms_available?(config), do: :operator, else: :none), config}
  end

  # The cacheable part of the row, or `:none`. `OrgSettings.fetch/2`, not
  # `resolve/2`: "could not be read" has to stay distinct from "no row".
  defp settings(org_id) do
    OrgSettings.fetch(org_id,
      cache_key: Cache.site_challenge_key(org_id),
      ttl: @ttl,
      read: reader(),
      build: &cacheable/1,
      label: "human verification",
      warn: &log_once(org_id, :unreadable, &1)
    )
  end

  defp cacheable(nil), do: :none
  defp cacheable(row), do: Map.take(row, [:mode, :provider, :site_key])

  # A system read (#1659): a public page has no actor, and the row is
  # admin-only. The actor is taken here, in the caller, because a cache miss runs
  # the function on another process (see `KilnCMS.OrgSettings`).
  defp reader do
    actor = OrgSettings.system(:challenge)

    fn org_id ->
      [tenant: org_id, actor: actor, authorize_with: :error]
      |> CMS.list_site_challenge_settings()
      |> no_table_is_no_row()
    end
  end

  defp no_table_is_no_row({:error, error}),
    do: if(table_missing?(error), do: {:ok, []}, else: {:error, error})

  defp no_table_is_no_row(read), do: read

  # Ash keeps only the text of a database error. `undefined_table` in it is
  # Postgrex's name for SQLSTATE 42P01, so it reads the same in every locale.
  defp table_missing?(error) when is_exception(error) do
    message = Exception.message(error)
    message =~ "undefined_table" and message =~ "site_challenge_settings"
  end

  defp table_missing?(_error), do: false

  @doc """
  The secret for a check with `config`, a site's own: read and decrypted now.

  `{:error, :changed}` when the site has since changed its provider or site key
  (or removed them): this node drew the widget from settings that are out of
  date, and the secret belongs to the new ones. The stale entry is dropped, so
  the next page is right.
  """
  @spec secret(Config.t()) ::
          {:ok, String.t()} | {:error, :unreadable | :settings_unreadable | :changed}
  def secret(%Config{source: {:site, org_id}, descriptor: %{id: provider}, site_key: site_key}) do
    case row(org_id) do
      {:ok, %SiteChallengeSettings{provider: ^provider, site_key: ^site_key} = row} ->
        decrypt(row)

      {:ok, _changed} ->
        Cache.bust_site_challenge(org_id)
        {:error, :changed}

      :error ->
        {:error, :settings_unreadable}
    end
  end

  defp row(org_id) do
    case OrgSettings.resolve_uncached(org_id,
           read: reader(),
           build: &{:ok, &1},
           label: "human verification",
           warn: &log_once(org_id, :unreadable, &1)
         ) do
      nil -> :error
      found -> found
    end
  end

  @doc """
  Whether the stored secret can be used, for the settings page: the row itself
  still looks fine after `SECRET_KEY_BASE` is rotated.
  """
  @spec secret_readable?(SiteChallengeSettings.t()) :: boolean()
  def secret_readable?(%{provider: nil}), do: true
  def secret_readable?(row), do: match?({:ok, _secret}, decrypt(row))

  @typedoc """
  Why a site's own settings can't be used until someone changes something
  (#4017): the provider it chose is gone, its stored secret does not decrypt,
  or the provider refuses the secret.
  """
  @type unusable :: :provider_gone | :secret_unreadable | :secret_refused

  @doc """
  When the settings that are unusable for `reason` were last saved, for a check
  that began at `checked_at` and found them so.

  `:changed` when the row in force is not the one that check used: it was saved
  since, removed or switched off, or what was wrong no longer is. (That a
  provider still refuses the secret is not asked again.) `:error` when the row
  can't be read. Reads the row now, never the cache.
  """
  @spec unusable_since(Ash.UUID.t(), unusable(), DateTime.t()) ::
          {:ok, DateTime.t()} | :changed | :error
  def unusable_since(org_id, reason, %DateTime{} = checked_at) do
    case row(org_id) do
      {:ok, %SiteChallengeSettings{mode: :inherit, provider: provider} = row}
      when is_binary(provider) ->
        if DateTime.compare(row.updated_at, checked_at) != :gt and unusable?(row, reason),
          do: {:ok, row.updated_at},
          else: :changed

      {:ok, _nothing_in_force} ->
        :changed

      :error ->
        :error
    end
  end

  @doc """
  Whether the site's own settings can be used now, as far as this server can
  tell without asking the provider (`KilnCMS.Challenge.UnusableSettings.status/1`).

  `{:ok, provider, saved_at}` when the provider is one the site may use and the
  secret decrypts. `:not_in_force` when no form is checked with keys of the
  site's own: it has none, turned the check off, or the operator has it off for
  forms. `:error` when the row can't be read. Reads the row now, never the cache.
  """
  @spec own_settings(Ash.UUID.t()) ::
          {:ok, String.t(), DateTime.t()}
          | {:unusable, String.t(), :provider_gone | :secret_unreadable}
          | :not_in_force
          | :error
  def own_settings(org_id) when is_binary(org_id) do
    if Challenge.forms_allowed?(),
      do: org_id |> row() |> own_settings_state(),
      else: :not_in_force
  end

  defp own_settings_state({:ok, %SiteChallengeSettings{mode: :inherit, provider: provider} = row})
       when is_binary(provider) do
    cond do
      unusable?(row, :provider_gone) -> {:unusable, provider, :provider_gone}
      unusable?(row, :secret_unreadable) -> {:unusable, provider, :secret_unreadable}
      true -> {:ok, provider, row.updated_at}
    end
  end

  defp own_settings_state({:ok, _none_or_off}), do: :not_in_force
  defp own_settings_state(:error), do: :error

  defp unusable?(row, :provider_gone),
    do: Challenge.site_config(row.org_id, row.provider, row.site_key) == :provider_gone

  defp unusable?(row, :secret_unreadable), do: not secret_readable?(row)
  defp unusable?(_row, :secret_refused), do: true

  @doc """
  Encrypts `secret` for `provider`. The provider is part of what is encrypted:
  a secret that ends up beside another provider's name, however that came about,
  reads as unusable instead of being sent there.
  """
  @spec encrypt(String.t(), String.t()) :: binary()
  def encrypt(secret, provider), do: Vault.encrypt(provider <> ":" <> secret)

  defp decrypt(%{secret_encrypted: encrypted, provider: provider})
       when is_binary(encrypted) and is_binary(provider) do
    prefix = provider <> ":"

    case Vault.decrypt(encrypted) do
      {:ok, plaintext} when binary_part(plaintext, 0, byte_size(prefix)) == prefix ->
        {:ok, String.replace_prefix(plaintext, prefix, "")}

      _unusable ->
        {:error, :unreadable}
    end
  end

  defp decrypt(_no_secret), do: {:error, :unreadable}

  @typedoc """
  What testing the saved keys showed. `:accepted` — the provider took the
  secret. `:reached` — Google answered, which says nothing about the secret: it
  answers a wrong one exactly as it answers a bad token. `:refused` — the
  provider said the secret is wrong. `:unreachable` — no answer to go by.
  `:unreadable` — the stored secret cannot be read. `:settings_unreadable` — the
  row could not be, which says nothing about the secret. `:not_testable` — there is
  nothing saved to test, a plugin's provider, or the operator has forms off.
  """
  @type test_result ::
          :accepted
          | :reached
          | :refused
          | :unreachable
          | :unreadable
          | :settings_unreadable
          | :not_testable

  @doc """
  Whether the settings page offers a test for `row`: keys for a provider Kiln
  ships, while the operator allows the check on forms.
  """
  @spec testable?(SiteChallengeSettings.t() | nil) :: boolean()
  def testable?(%{provider: provider}) when is_binary(provider) do
    Challenge.forms_allowed?() and
      Enum.any?(Challenge.Registry.built_in(), &(&1.id() == provider))
  end

  def testable?(_no_keys), do: false

  @doc """
  Tests the secret the site has saved, by asking its provider about a token that
  cannot be genuine. Changes nothing, whatever the answer. The caller checks
  that whoever asked may edit the settings.
  """
  @spec test_keys(Ash.UUID.t()) :: test_result()
  def test_keys(org_id) do
    with {:ok, row} <- row(org_id),
         true <- testable?(row),
         {:ok, config} <- Challenge.site_config(org_id, row.provider, row.site_key),
         {:ok, secret} <- decrypt(row) do
      config |> Challenge.probe_secret(secret) |> test_result(row.provider)
    else
      {:error, :unreadable} -> :unreadable
      :error -> :settings_unreadable
      _nothing_to_test -> :not_testable
    end
  end

  defp test_result(:answered, "recaptcha"), do: :reached
  defp test_result(:answered, _provider), do: :accepted
  defp test_result(:not_supported, _provider), do: :not_testable
  defp test_result(outcome, _provider), do: outcome

  @doc false
  # A fault in one site's settings, at most once a minute per site, kind and
  # node: public pages reach every line here. Names the site and never a key.
  @spec log_once(Ash.UUID.t(), atom(), String.t()) :: :ok
  def log_once(org_id, kind, message) do
    allowed? =
      try do
        match?(
          {:allow, _count},
          ThrottleStore.Local.hit({:site_challenge_logged, kind, org_id}, :timer.minutes(1), 1)
        )
      rescue
        ArgumentError -> true
      end

    if allowed?, do: Logger.warning("Human verification for site #{org_id}: #{message}")
    :ok
  end
end
