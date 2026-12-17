defmodule KilnCMS.Backups.Crypt.Config do
  @moduledoc """
  The backup encryption keys this node runs with (#2224, ADR 0112), from
  four environment variables (a variable or its `_FILE` twin, never both):

    * `BACKUP_ENCRYPTION_RECIPIENT` or `BACKUP_ENCRYPTION_RECIPIENT_FILE`: one
      or more age post-quantum recipients (`age1pq1…`), separated by commas,
      spaces or lines; `#` lines are comments. **Recipient mode**: the node
      can encrypt, not decrypt.
    * `BACKUP_ENCRYPTION_KEY` or `BACKUP_ENCRYPTION_KEY_FILE`: an age
      post-quantum identity (`AGE-SECRET-KEY-PQ-1…`). **Key mode**: the node
      derives the recipient from it, so it can encrypt, verify and restore.
      Recipients set beside it get every backup too, so a key kept offline
      can still restore them if the node and its key are lost.

  None set is **off**. Every backup started while it is on is encrypted
  (#3824): the run's start step reads `decision/0` once and records it, and
  every later step seals to the recipients recorded there
  (`KilnCMS.Backups.Seal`).

  At most 16 recipients in all, counted after duplicates are dropped and
  with the key's own recipient (key mode): an artifact records at most that
  many key ids.

  ## Refuse to boot, not warn

  `read/2` runs in `config/runtime/prod/backups.exs`. Unlike that file's
  other readers, which keep a default and warn, a value here that can't be
  used (malformed, unreadable, a variable set beside its `_FILE` twin, or a
  node whose
  `:crypto` has no ML-KEM-768) stops the boot: the default is "no
  encryption", and falling back to it would write plaintext backups for an
  operator who asked for encrypted ones. The error names the variable and
  never repeats its value.

  ## Where the secret is not

  In key mode the application environment holds the derived recipient, its
  key id and *where* the identity is (`{:env, %{"var" => …}}` or
  `{:file, %{"path" => …}}`), never the identity itself. `identity/0` reads it
  from there each time, through `KilnCMS.Keys.Providers`, and refuses one
  that no longer matches the recipient the node booted with.
  """

  alias KilnCMS.Backups.Crypt
  alias KilnCMS.Backups.Crypt.{Identity, Recipient}
  alias KilnCMS.Crypto.Capabilities
  alias KilnCMS.Keys.Providers

  @recipient "BACKUP_ENCRYPTION_RECIPIENT"
  @recipient_file "BACKUP_ENCRYPTION_RECIPIENT_FILE"
  @key "BACKUP_ENCRYPTION_KEY"
  @key_file "BACKUP_ENCRYPTION_KEY_FILE"
  @vars [@recipient, @recipient_file, @key, @key_file]
  @max_recipients 16

  @type mode :: :off | :recipient | :key

  @doc "The four variables, in the order the error messages name them."
  @spec vars() :: [String.t()]
  def vars, do: @vars

  @doc """
  Reads the variables through `getenv` (blank is unset) and checks them
  against `capabilities`. `{:ok, opts}` for `config :kiln_cms,
  KilnCMS.Backups.Crypt, opts`, or `{:error, message}` for the boot to raise.

  A variable and its `_FILE` twin may not both be set. The key and the
  recipients may: backups then go to the key's own recipient and to each
  recipient given, so an offline key can restore them if the node and its key
  are lost.

  `opts` holds `:mode` (`:key` when a key is set, else `:recipient`, else
  `:off`), `:recipients` (every `age1pq1…` string backups go to, the key's
  own first; public), `:key_id` (the key's own, key mode only),
  `:recipient_key_ids` (those of the recipients given), `:key_source` (key
  mode only), `:set` (the variables set, by their own names) and `:sources`, the Settings tab's map
  (`KilnCMS.Backups.Settings`): `"BACKUP_ENCRYPTION_RECIPIENT"` and
  `"BACKUP_ENCRYPTION_KEY"`, each `:env` when it or its `_FILE` twin is set.
  """
  @spec read((String.t() -> String.t() | nil), Capabilities.t()) ::
          {:ok, keyword()} | {:error, String.t()}
  def read(getenv, %Capabilities{} = capabilities) when is_function(getenv, 1) do
    set = for var <- @vars, present?(getenv.(var)), do: var

    with :ok <- one_of_pair(set, @recipient, @recipient_file),
         :ok <- one_of_pair(set, @key, @key_file),
         :ok <- check_capabilities(set, capabilities),
         {:ok, recipients} <- read_recipients(set, getenv),
         {:ok, key} <- read_key(set, getenv),
         opts = opts(key, recipients),
         :ok <- check_count(set, opts) do
      named = for var <- [@key, @key_file, @recipient, @recipient_file], var in set, do: var
      {:ok, opts ++ [set: named]}
    end
  end

  @doc "The most recipients backups can be encrypted to, the key's own included."
  @spec max_recipients() :: pos_integer()
  def max_recipients, do: @max_recipients

  # The combined list (the key's own recipient first, then the given ones,
  # duplicates dropped), as `opts/2` built it.
  defp check_count(set, opts) do
    count = length(Keyword.get(opts, :recipients, []))

    if count > @max_recipients do
      vars = Enum.filter(set, &(&1 in [@recipient, @recipient_file]))

      {:error,
       "#{Enum.join(vars, " and ")} gives #{count} recipients#{own_counted(set)}; at most " <>
         "#{@max_recipients} are allowed. Backups are not written in plaintext instead; " <>
         "remove some."}
    else
      :ok
    end
  end

  defp own_counted(set) do
    if Enum.any?(set, &(&1 in [@key, @key_file])),
      do: " (with the key's own, from #{Enum.find(set, &(&1 in [@key, @key_file]))})",
      else: ""
  end

  defp present?(nil), do: false
  defp present?(raw), do: String.trim(raw) != ""

  defp one_of_pair(set, var, file_var) do
    if var in set and file_var in set,
      do: {:error, "Set #{var} or #{file_var}, not both; both are set."},
      else: :ok
  end

  defp check_capabilities([], _capabilities), do: :ok

  defp check_capabilities([var | _], capabilities) do
    if Capabilities.ml_kem?(capabilities) do
      :ok
    else
      {:error,
       "#{var} is set, but this node's crypto library has no ML-KEM-768, which backup " <>
         "encryption needs (#{Capabilities.summary(capabilities)}). Run a release built " <>
         "against OpenSSL 3.5 or later, or unset #{var}. Backups are not written in plaintext " <>
         "instead."}
    end
  end

  defp read_recipients(set, getenv) do
    case Enum.find([@recipient, @recipient_file], &(&1 in set)) do
      nil ->
        {:ok, []}

      var ->
        with {:ok, text} <- value(var, getenv.(var)) do
          parse_recipients(var, text)
        end
    end
  end

  defp read_key(set, getenv) do
    case Enum.find([@key, @key_file], &(&1 in set)) do
      nil ->
        {:ok, nil}

      var ->
        with {:ok, text} <- value(var, getenv.(var)) do
          parse_key(var, text, getenv)
        end
    end
  end

  # A _FILE value is shown only when it looks like a path. A key pasted into
  # BACKUP_ENCRYPTION_KEY_FILE by mistake must not reach the boot log.
  defp shown_path(path) do
    if String.starts_with?(path, "/") and
         not String.contains?(String.downcase(path), "age-secret-key"),
       do: path,
       else: "a value that is not an absolute path (not shown)"
  end

  defp parse_recipients(var, text) do
    case Crypt.parse_recipients(text) do
      {:ok, recipients} ->
        {:ok, recipients}

      {:error, reason} ->
        {:error, refused(var, "a list of age post-quantum recipients (age1pq1…)", reason)}
    end
  end

  defp parse_key(var, text, getenv) do
    case Crypt.parse_identity(text) do
      {:ok, identity} ->
        {:ok, {Crypt.to_recipient(identity), key_source(var, getenv.(var))}}

      {:error, reason} ->
        {:error, refused(var, "an age post-quantum identity (AGE-SECRET-KEY-PQ-1…)", reason)}
    end
  end

  defp opts(nil, []), do: [mode: :off, sources: sources(false, false)]

  defp opts(nil, recipients) do
    [
      mode: :recipient,
      recipients: Enum.map(recipients, &to_string/1),
      recipient_key_ids: Enum.map(recipients, &Crypt.key_id/1),
      sources: sources(true, false)
    ]
  end

  defp opts({own, source}, recipients) do
    others = Enum.reject(recipients, &(&1 == own))

    [
      mode: :key,
      recipients: Enum.map([own | others], &to_string/1),
      key_id: Crypt.key_id(own),
      recipient_key_ids: Enum.map(recipients, &Crypt.key_id/1),
      key_source: source,
      sources: sources(recipients != [], true)
    ]
  end

  # The path is the operator's own _FILE setting, read once at boot; no
  # request input reaches it.
  # sobelow_skip ["Traversal.FileModule"]
  defp value(var, raw) when var in [@recipient_file, @key_file] do
    path = String.trim(raw)

    case File.read(path) do
      {:ok, text} ->
        {:ok, text}

      {:error, posix} ->
        {:error, "#{var} names #{shown_path(path)}, which can't be read (#{posix})."}
    end
  end

  defp value(_var, raw), do: {:ok, raw}

  # Where `identity/0` reads the key again; the key itself is not kept.
  defp key_source(@key, _raw), do: {:env, %{"var" => @key}}
  defp key_source(@key_file, raw), do: {:file, %{"path" => String.trim(raw)}}

  defp refused(var, expected, reason) do
    "#{var} is not #{expected}: #{describe(reason)}. Its value is not shown. " <>
      "Backups are not written in plaintext instead; fix or unset it."
  end

  defp describe(:empty), do: "it holds no key"
  defp describe(:not_one_key), do: "it holds more than one key"
  defp describe(:not_bech32), do: "a key in it is not a valid Bech32 string (a typo, or cut off)"
  defp describe(:wrong_type), do: "a key in it is a different kind of age key"
  defp describe(:wrong_length), do: "a key in it has the wrong length"
  defp describe(:invalid_key), do: "a key in it is not a usable ML-KEM-768 + X25519 key"

  defp sources(recipient?, key?) do
    %{
      @recipient => if(recipient?, do: :env, else: :default),
      @key => if(key?, do: :env, else: :default)
    }
  end

  @doc "This node's mode: `:off`, `:recipient` or `:key`."
  @spec mode() :: mode()
  def mode do
    case Keyword.get(env(), :mode) do
      mode when mode in [:recipient, :key] -> mode
      _off_or_unknown -> :off
    end
  end

  @doc "Whether a recipient or a key is configured."
  @spec configured?() :: boolean()
  def configured?, do: mode() != :off

  @doc "The key id of the configured key (key mode), or `nil`."
  @spec key_id() :: String.t() | nil
  def key_id, do: if(mode() == :key, do: Keyword.get(env(), :key_id))

  @doc "The key ids of the recipients given in `BACKUP_ENCRYPTION_RECIPIENT*`."
  @spec recipient_key_ids() :: [String.t()]
  def recipient_key_ids do
    case Keyword.get(env(), :recipient_key_ids) do
      ids when is_list(ids) and ids != [] -> if(configured?(), do: ids, else: [])
      _none -> []
    end
  end

  @doc """
  Every recipient backups would be encrypted to: the key's own first (key
  mode), then the ones given.
  """
  @spec recipients() :: {:ok, [Recipient.t(), ...]} | {:error, :not_configured}
  def recipients do
    with true <- configured?(),
         [_ | _] = texts <- Keyword.get(env(), :recipients),
         {:ok, recipients} <- texts |> Enum.join("\n") |> Crypt.parse_recipients() do
      {:ok, recipients}
    else
      _ -> {:error, :not_configured}
    end
  end

  @typedoc """
  What a backup run is encrypted to (#3824): the recipients and their key ids,
  sorted. Public keys only, never an identity.
  """
  @type decision :: %{recipients: [Recipient.t(), ...], key_ids: [String.t(), ...]}

  @doc """
  Whether a backup started now is encrypted, and to whom: `:off`, or
  `{:ok, decision}` with every configured recipient (`recipients/0`).

  `{:error, {:encryption, message}}` when it is configured but can't be
  applied: this node's `:crypto` has no ML-KEM-768
  (`KilnCMS.Backups.Seal.available?/0`), the recipients no longer parse, or
  there are more than #{@max_recipients}. The message names the variables,
  never a value. Read once per run, by its start step (and by the
  pre-migrate backup); nothing falls back to plaintext.
  """
  @spec decision() :: :off | {:ok, decision()} | {:error, {:encryption, String.t()}}
  def decision do
    cond do
      not configured?() ->
        :off

      not KilnCMS.Backups.Seal.available?() ->
        {:error,
         {:encryption,
          "#{set_vars()} #{if set_count() > 1, do: "are", else: "is"} set, but this node's crypto library has no ML-KEM-768, which " <>
            "backup encryption needs. Run a release built against OpenSSL 3.5 or later. " <>
            "Backups are not written in plaintext instead."}}

      true ->
        case recipients() do
          {:ok, recipients} when length(recipients) <= @max_recipients ->
            ids = recipients |> Enum.map(&Crypt.key_id/1) |> Enum.sort()
            {:ok, %{recipients: recipients, key_ids: ids}}

          {:ok, recipients} ->
            {:error,
             {:encryption,
              "#{set_vars()} gives #{length(recipients)} recipients; at most " <>
                "#{@max_recipients} are allowed. Backups are not written in plaintext instead."}}

          {:error, :not_configured} ->
            {:error,
             {:encryption,
              "#{set_vars()} #{if set_count() > 1, do: "are", else: "is"} set, but its recipients can't be read back. Restart the " <>
                "server. Backups are not written in plaintext instead."}}
        end
    end
  end

  # The settings in use, as the Settings tab names them.
  defp set_vars do
    case set_list() do
      [] -> "Backup encryption"
      vars -> Enum.join(vars, " and ")
    end
  end

  defp set_count, do: length(set_list())

  # The variables actually set, `_FILE` twins named as such (`read/2`'s
  # `:set`); config written without it falls back to the Settings tab's names.
  defp set_list do
    case Keyword.fetch(env(), :set) do
      {:ok, set} ->
        set

      :error ->
        sources = Keyword.get(env(), :sources, %{})
        for var <- [@key, @recipient], Map.get(sources, var) == :env, do: var
    end
  end

  @doc """
  The identity, in key mode only, read from its variable or file now.

  `{:error, :not_configured}` outside key mode; `{:error, :unreadable}` when
  the variable is now unset or the file unreadable; `{:error, :key_changed}`
  when it no longer derives the recipient the node booted with (a key swapped
  without a restart); a `t:KilnCMS.Backups.Crypt.parse_error/0` when it no
  longer parses.
  """
  @spec identity() ::
          {:ok, Identity.t()}
          | {:error, :not_configured | :unreadable | :key_changed | Crypt.parse_error()}
  def identity do
    with :key <- mode(),
         {:ok, {provider, config}} <- fetch_source(),
         {:ok, text} <- fetch(provider, config),
         {:ok, identity} <- Crypt.parse_identity(text) do
      if Crypt.key_id(identity) == Keyword.get(env(), :key_id),
        do: {:ok, identity},
        else: {:error, :key_changed}
    else
      mode when is_atom(mode) -> {:error, :not_configured}
      {:error, _reason} = error -> error
    end
  end

  defp fetch_source do
    case Keyword.get(env(), :key_source) do
      {provider, %{} = config} when provider in [:env, :file] -> {:ok, {provider, config}}
      _missing -> {:error, :not_configured}
    end
  end

  defp fetch(:env, config), do: unreadable(Providers.Env.fetch(config))
  defp fetch(:file, config), do: unreadable(Providers.File.fetch(config))

  defp unreadable({:ok, text}), do: {:ok, text}
  defp unreadable({:error, _reason}), do: {:error, :unreadable}

  defp env, do: Application.get_env(:kiln_cms, KilnCMS.Backups.Crypt, [])
end
