defmodule KilnCMS.Backups.DestinationConfig.Validations.AdapterSettings do
  @moduledoc """
  Whether a `KilnCMS.Backups.DestinationConfig` may be saved as it stands
  (#2220), checked in this order, the first refusal winning:

    1. its `kind` is an installed adapter (`KilnCMS.Backups.Destination.adapter/1`),
       whose form fields can be read. A plugin that doesn't say in time, or
       fails, refuses the save (#4043): it is never taken for uninstalled;
    2. `settings` holds only the adapter's declared non-secret fields, each
       of its declared type: never a secret field, and never anything else
       (the env destination's `"remote"` included, which only
       `BACKUP_RCLONE_REMOTE` may set);
    3. the `:secrets` argument names only the adapter's `:secret` fields,
       each a string;
    4. on update, where it writes is unchanged (critic change 2): moving a
       destination is adding a new one. A plugin's destination is held once
       its adapter tells where the stored settings write
       (`c:Kiln.BackupDestination.location/1`, #3118): an edit after which it
       can't tell is refused as well (#3864), since it could be a move. One
       that can't tell for the stored settings stays editable. An adapter
       that doesn't answer in time refuses the edit;
    5. the stored secrets can be decrypted, unless new ones replace them;
    6. every required field is there, secrets included;
    7. at most `DestinationConfig.max_enabled/0` destinations are enabled
       (decision E8), counted again under a lock inside the transaction
       (`Changes.EnabledCap`, #2952);
    8. on create, an S3 destination's endpoint is a store's service
       endpoint, not a bucket's own name on it
       (`KilnCMS.Backups.Destination.S3.Endpoint.bucket_in_host/1`, #3141);
    9. on create, it neither is, contains nor sits inside the env remote or
       another destination (`Destination.overlap?/2`; a plugin's, only
       another of its own kind, #3118), and neither does a plugin's
       destination an edit makes tell where it writes for the first time. A
       plugin that doesn't answer in time, for this destination or another
       of its kind, refuses the save (#3864);
   10. the adapter's own `validate/1` accepts it, run through
       `Destination.call/4` (bounded, isolated, its error scrubbed of the
       secrets);
   11. for an S3 destination (#2221), its endpoint resolves only to
       addresses it may reach (`KilnCMS.Backups.Destination.S3.Endpoint.pin/2`),
       and for an SFTP or WebDAV destination (#2222) its host does
       (`KilnCMS.Backups.Destination.Sftp.Target.pin/2`,
       `KilnCMS.Backups.Destination.Webdav.Target.pin/2`): `validate/1` stays
       offline, as the contract asks, so the DNS check is the core's, here,
       and again before every call.

  Before any of them, an SFTP destination is refused as enabled while no
  host key is trusted for it (#2222, ADR 0079): it is saved disabled, and
  enabled once a platform admin has confirmed the server's key.

  An update that changes neither the settings nor the secrets, and does not
  enable the destination, is not checked: a destination whose plugin was
  removed can still be renamed, reordered or disabled.

  Declared `only_when_valid?: true`: a changeset that already carries an
  error (a refusal while the console shares an origin,
  `Validations.ConsoleOrigin`, a stale record, an attribute's own
  constraint) is not checked, so a refused write never reaches the adapter
  or the DNS.

  The other rows are read as the `:backups` system actor with
  `authorize_with: :error`, so a refused or failed read refuses the save
  rather than passing the cap or the overlap check on an empty list.
  """
  use Ash.Resource.Validation
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Ash.Error.Changes.InvalidAttribute
  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Destination, DestinationConfig}
  alias KilnCMS.Backups.Destination.{Answers, S3, Sftp, Webdav}
  alias KilnCMS.Backups.DestinationConfig.Changes.{EnabledCap, StoreSecrets}
  alias KilnCMS.Backups.DestinationConfig.Fields

  # A Save waits for the adapter's `validate/1` this long at most.
  @validate_timeout :timer.seconds(30)

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def validate(changeset, _opts, _context) do
    # One read of the plugins' answers for the whole check: the one
    # `Changes.Normalize` cast the settings by, when there was one (#4043).
    if checked?(changeset),
      do:
        Answers.once(changeset.context[:backup_destination_answers], fn -> check(changeset) end),
      else: :ok
  end

  defp checked?(%{action_type: :create}), do: true

  defp checked?(changeset) do
    Ash.Changeset.changing_attribute?(changeset, :settings) or
      StoreSecrets.given(changeset) != %{} or enabling?(changeset)
  end

  defp enabling?(changeset), do: EnabledCap.enabling?(changeset)

  defp check(changeset) do
    kind = Ash.Changeset.get_attribute(changeset, :kind)
    settings = Ash.Changeset.get_attribute(changeset, :settings) || %{}

    with :ok <- installed(kind),
         :ok <- host_key_first(changeset, kind),
         {:ok, fields} <- fields(kind),
         :ok <- known_settings(settings, fields),
         :ok <- known_secrets(changeset, fields),
         config = %Config{id: changeset.data.id, kind: kind, settings: settings},
         {:ok, config} <- with_secrets(changeset, config),
         # Before the location: a blank required field is often why a plugin
         # can't tell where it writes, and the field is what to fix.
         :ok <- required(config, fields),
         places = places(changeset, config),
         :ok <- same_location(places),
         :ok <- cap(changeset),
         :ok <- no_bucket_in_host(changeset, config),
         :ok <- no_overlap(places, config),
         :ok <- adapter_valid(config) do
      reachable(config)
    end
  end

  # Refused before anything is contacted: enabling is what sends backups.
  defp host_key_first(changeset, "sftp") do
    enabled? = Ash.Changeset.get_attribute(changeset, :enabled) == true
    trusted? = is_map(Ash.Changeset.get_attribute(changeset, :host_key))

    if enabled? and not trusted?,
      do:
        error(
          :enabled,
          dgettext_noop(
            "errors",
            "an SFTP destination stays disabled until its host key is confirmed"
          ),
          []
        ),
      else: :ok
  end

  defp host_key_first(_changeset, _kind), do: :ok

  defp installed(kind) do
    case Destination.adapter(kind) do
      {:ok, _module} ->
        :ok

      {:error, :plugin_unanswered} ->
        plugin_unanswered()

      {:error, :not_installed} ->
        error(
          :kind,
          dgettext_noop(
            "errors",
            "no installed backup destination has this kind (was its plugin removed?)"
          ),
          []
        )
    end
  end

  defp fields(kind) do
    case Destination.fields(kind) do
      {:ok, fields} -> {:ok, fields}
      {:error, :plugin_unanswered} -> plugin_unanswered()
      {:error, message} when is_binary(message) -> error(:kind, message, [])
    end
  end

  # Not "not installed": it may well be (#4043).
  defp plugin_unanswered do
    error(
      :kind,
      dgettext_noop(
        "errors",
        "a plugin didn't answer in time, or failed, when asked about this kind of destination; nothing was saved, try again"
      ),
      []
    )
  end

  defp known_settings(settings, fields) when is_map(settings) do
    types = Map.new(Fields.settings(fields), &{&1.name, &1.type})
    secret = Fields.secret_names(fields)

    Enum.find_value(settings, :ok, fn {name, value} ->
      name = to_string(name)

      cond do
        name in secret ->
          error(:settings, dgettext_noop("errors", "%{name} is a secret and can't be a setting"),
            name: name
          )

        not Map.has_key?(types, name) ->
          error(:settings, dgettext_noop("errors", "%{name} is not a setting of this kind"),
            name: name
          )

        not typed?(value, Map.fetch!(types, name)) ->
          error(:settings, dgettext_noop("errors", "%{name} has the wrong type"), name: name)

        true ->
          nil
      end
    end)
  end

  defp known_settings(_settings, _fields),
    do: error(:settings, dgettext_noop("errors", "must be a map of fields"), [])

  defp typed?(value, :string), do: is_binary(value)
  defp typed?(value, :boolean), do: is_boolean(value)
  defp typed?(value, :integer), do: is_integer(value)

  defp known_secrets(changeset, fields) do
    secret = Fields.secret_names(fields)

    case Ash.Changeset.get_argument(changeset, :secrets) do
      nil ->
        :ok

      secrets when is_map(secrets) ->
        Enum.find_value(secrets, :ok, &secret_refusal(&1, secret))

      _other ->
        error(:secrets, dgettext_noop("errors", "must be a map of fields"), [])
    end
  end

  defp secret_refusal({name, value}, secret) do
    name = to_string(name)

    cond do
      name not in secret ->
        error(:secrets, dgettext_noop("errors", "%{name} is not a secret of this kind"),
          name: name
        )

      not (is_binary(value) or is_nil(value)) ->
        error(:secrets, dgettext_noop("errors", "%{name} must be text"), name: name)

      true ->
        nil
    end
  end

  # Kiln's own adapters know where they write, and so does a plugin's that
  # implements `location/1` (#3118). One that doesn't, or that can't tell
  # (`:unknown`, or a raise) for the stored settings, can't be pinned, and the
  # edit is let through. One that could tell and can't any more is refused:
  # else blanking a setting would unpin it (#3864). Both sides are read under
  # the adapter installed now, so a destination saved before its plugin had
  # `location/1` is held from its first edit on, and a plugin upgrade that
  # changes how it reads its settings moves no stored row.
  defp same_location({before, after_edit}) do
    case pinned(before, after_edit) do
      :ok ->
        :ok

      :moved ->
        error(
          :settings,
          dgettext_noop(
            "errors",
            "where a destination writes can't be changed; add a new destination instead"
          ),
          []
        )

      :untold ->
        error(
          :settings,
          dgettext_noop(
            "errors",
            "with these settings the plugin can't tell where the destination writes, so Kiln can't check that it stays in the same place; add a new destination instead"
          ),
          []
        )

      :timed_out ->
        unanswered()
    end
  end

  defp pinned(before, after_edit) when :timed_out in [before, after_edit], do: :timed_out
  defp pinned(nil, _create), do: :ok
  defp pinned(:unknown, _after), do: :ok
  defp pinned({:plugin, _kind, _namespace, _segments}, :unknown), do: :untold
  defp pinned(_before, :unknown), do: :ok
  defp pinned(same, same), do: :ok
  defp pinned(_before, _after), do: :moved

  # Where the destination writes, before the write (`nil` for a create) and
  # after it: asked once, together (#3864). A write that leaves the settings
  # as they are stored (new secrets, or enabling it) moves nothing, so a
  # plugin isn't asked: one that is slow just then can't keep an admin from
  # replacing a leaked credential.
  defp places(%{action_type: :update} = changeset, config) do
    before = %Config{kind: changeset.data.kind, settings: changeset.data.settings || %{}}

    if before.settings == config.settings do
      {:unknown, :unknown}
    else
      read = Destination.plugin_locations([before, config])
      {Destination.location(before, read), Destination.location(config, read)}
    end
  end

  defp places(_create, config), do: {nil, Destination.location(config)}

  # The secrets as they will be stored: `Changes.StoreSecrets` ran first.
  defp with_secrets(changeset, config) do
    case changeset
         |> Ash.Changeset.get_attribute(:secrets_encrypted)
         |> DestinationConfig.decrypt_secrets() do
      {:ok, secrets} ->
        {:ok, %{config | secrets: secrets}}

      {:error, :undecryptable} ->
        error(
          :secrets,
          dgettext_noop(
            "errors",
            "the stored credentials can't be decrypted (was SECRET_KEY_BASE changed?); enter them again"
          ),
          []
        )
    end
  end

  defp required(config, fields) do
    Enum.find_value(fields, :ok, fn
      %{required?: true, type: :secret, name: name} ->
        if blank?(Map.get(config.secrets, name)),
          do: error(:secrets, dgettext_noop("errors", "%{name} is required"), name: name)

      %{required?: true, name: name} ->
        if blank?(Map.get(config.settings, name)),
          do: error(:settings, dgettext_noop("errors", "%{name} is required"), name: name)

      _optional ->
        nil
    end)
  end

  defp blank?(value), do: value in [nil, ""]

  # Counted again inside the transaction, under a lock (`Changes.EnabledCap`):
  # this early count spares an over-the-cap save the adapter's `validate/1`.
  defp cap(changeset), do: EnabledCap.check(changeset)

  # Create only (#3141): a destination stored before is still read, written
  # and edited (its location can't change), and `Destination.overlap?/2`
  # reads its endpoint both ways. Not in `S3.Endpoint.parse/2` or the
  # adapter's `validate/1`, which every call and update run.
  defp no_bucket_in_host(%{action_type: :create}, %Config{kind: "s3"} = config) do
    with {:s3, host, _port, _bucket, _prefix} <- Destination.location(config),
         {:ok, bucket, service} <- S3.Endpoint.bucket_in_host(host) do
      error(
        :settings,
        dgettext_noop(
          "errors",
          "the endpoint names a bucket (%{bucket}): use the service endpoint (https://%{service}) and put the bucket in the bucket field"
        ),
        bucket: bucket,
        service: service
      )
    else
      _none -> :ok
    end
  end

  defp no_bucket_in_host(_changeset, _config), do: :ok

  # A create, and an edit that makes a plugin's destination tell where it
  # writes, where it couldn't before (`same_location/1` let it through,
  # #3118): else clearing a setting and then filling it in again would move
  # it onto another destination unchecked. Every other update keeps its
  # location (`same_location/1`).
  defp no_overlap({nil, :unknown}, _config), do: :ok
  defp no_overlap({nil, location}, config), do: clear_of_others(location, config)

  defp no_overlap({:unknown, {:plugin, _kind, _namespace, _segments} = location}, config),
    do: clear_of_others(location, config)

  defp no_overlap(_pinned_or_unknown, _config), do: :ok

  defp clear_of_others(location, config) do
    with {:ok, taken} <- taken_locations(config), do: clear_of(location, taken)
  end

  # An overlap that is known comes first: trying again won't change it. A
  # plugin that didn't say in time where another of its destinations writes
  # may have hidden one (#3864).
  defp clear_of(location, taken) do
    cond do
      Enum.any?(taken, &Destination.overlap?(location, &1)) ->
        error(
          :settings,
          dgettext_noop(
            "errors",
            "this is, contains or is inside another destination; choose a place of its own"
          ),
          []
        )

      :timed_out in taken ->
        unanswered()

      true ->
        :ok
    end
  end

  # Where the env remote and every other stored destination write, as
  # `config` can be compared with them. Settings are enough for
  # `Destination.location/1`: no secret is decrypted here. A plugin's
  # location is compared only with its own kind's (#3118), so another
  # plugin's `location/1` is never called: its rows count as `:unknown`. The
  # kind's own rows are asked about together, under one deadline (#3864).
  defp taken_locations(%Config{id: id, kind: kind}) do
    core = Destination.core_kinds()

    case Backups.list_backup_destinations(actor: Backups.system(), authorize_with: :error) do
      {:ok, rows} ->
        others =
          for row <- rows,
              row.id != id,
              row.kind == kind or row.kind in core,
              do: %Config{kind: row.kind, settings: row.settings}

        read = Destination.plugin_locations(others)
        {:ok, env_location() ++ Enum.map(others, &Destination.location(&1, read))}

      {:error, _error} ->
        unreadable()
    end
  end

  defp env_location do
    with %{} = entry <- Destination.env_destination(),
         {:ok, config} <- Destination.resolve(entry) do
      [Destination.location(config)]
    else
      _ -> []
    end
  end

  defp adapter_valid(config) do
    case Destination.call(config, :validate, [], timeout: @validate_timeout) do
      :ok -> :ok
      {:error, reason} -> error(:settings, Destination.format_reason(reason), [])
      _other -> :ok
    end
  end

  defp reachable(%Config{kind: "s3", settings: settings}) do
    with {:ok, endpoint} <- S3.Endpoint.parse(settings),
         {:ok, _address} <- S3.Endpoint.pin(endpoint) do
      :ok
    else
      {:error, reason} -> error(:settings, Destination.format_reason(reason), [])
    end
  end

  defp reachable(%Config{kind: "sftp", settings: settings}) do
    with {:ok, target} <- Sftp.Target.parse(settings),
         {:ok, _address} <- Sftp.Target.pin(target) do
      :ok
    else
      {:error, reason} -> error(:settings, Destination.format_reason(reason), [])
    end
  end

  defp reachable(%Config{kind: "webdav", settings: settings}) do
    with {:ok, target} <- Webdav.Target.parse(settings),
         {:ok, _address} <- Webdav.Target.pin(target) do
      :ok
    else
      {:error, reason} -> error(:settings, Destination.format_reason(reason), [])
    end
  end

  defp reachable(_config), do: :ok

  defp unanswered do
    error(
      :settings,
      dgettext_noop(
        "errors",
        "the plugin didn't say in time where its destinations write; nothing was saved, try again"
      ),
      []
    )
  end

  defp unreadable do
    error(
      :settings,
      dgettext_noop("errors", "the other backup destinations couldn't be read; try again"),
      []
    )
  end

  defp error(field, message, vars),
    do: {:error, InvalidAttribute.exception(field: field, message: message, vars: vars)}
end
