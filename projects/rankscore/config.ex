defmodule Rankscore.Config do
  @moduledoc """
  The plugin's settings, read from the environment each time they are needed.

  See `projects/rankscore/README.md` for what each variable does. Nothing
  falls back to a default site or account: content calls without a tenant
  write to the default site, so a missing setting has to stop the sync.
  """

  @default_base "https://dashboard.rankscore.co/api/integrations/v1"
  @default_poll_minutes 15
  @min_poll_minutes 5

  # The key is left out of `inspect/1`, so it can't reach a log or a crash report.
  @derive {Inspect, except: [:api_key]}
  @enforce_keys [:api_key, :api_base, :site, :actor_id]
  defstruct [
    :api_key,
    :api_base,
    :site,
    :actor_id,
    publish?: false,
    import_existing?: false,
    poll_minutes: @default_poll_minutes
  ]

  @type t :: %__MODULE__{
          api_key: String.t(),
          api_base: String.t(),
          site: String.t(),
          actor_id: Ecto.UUID.t(),
          publish?: boolean(),
          import_existing?: boolean(),
          poll_minutes: pos_integer()
        }

  @doc """
  The settings in `env` (the system environment by default).

  `:disabled` without `RANKSCORE_API_KEY`; `{:error, message}` when the key is
  set and another setting is missing or unusable.
  """
  @spec load(%{optional(String.t()) => String.t()}) ::
          {:ok, t()} | :disabled | {:error, String.t()}
  def load(env \\ System.get_env()) do
    case value(env, "RANKSCORE_API_KEY") do
      nil -> :disabled
      api_key -> build(env, api_key)
    end
  end

  defp build(env, api_key) do
    with {:ok, site} <- required(env, "RANKSCORE_SITE"),
         {:ok, actor_id} <- actor_id(env),
         {:ok, api_base} <- api_base(env),
         {:ok, poll_minutes} <- poll_minutes(env) do
      {:ok,
       %__MODULE__{
         api_key: api_key,
         api_base: api_base,
         site: site,
         actor_id: actor_id,
         publish?: enabled?(env, "RANKSCORE_PUBLISH"),
         import_existing?: enabled?(env, "RANKSCORE_IMPORT_EXISTING"),
         poll_minutes: poll_minutes
       }}
    end
  end

  defp required(env, name) do
    case value(env, name) do
      nil -> {:error, "#{name} is not set"}
      value -> {:ok, value}
    end
  end

  defp actor_id(env) do
    with {:ok, value} <- required(env, "RANKSCORE_ACTOR_ID") do
      case Ecto.UUID.cast(value) do
        {:ok, id} -> {:ok, id}
        :error -> {:error, "RANKSCORE_ACTOR_ID is not a user id (a UUID)"}
      end
    end
  end

  # HTTPS only: every request carries the API key.
  defp api_base(env) do
    base = env |> value("RANKSCORE_API_BASE") |> Kernel.||(@default_base)

    case URI.new(base) do
      {:ok, %URI{scheme: "https", host: host, query: nil, fragment: nil, userinfo: nil}}
      when is_binary(host) and host != "" ->
        {:ok, String.trim_trailing(base, "/")}

      _other ->
        {:error, "RANKSCORE_API_BASE must be a plain https:// URL"}
    end
  end

  defp poll_minutes(env) do
    case value(env, "RANKSCORE_POLL_MINUTES") do
      nil ->
        {:ok, @default_poll_minutes}

      value ->
        case Integer.parse(value) do
          {minutes, ""} when minutes >= @min_poll_minutes ->
            {:ok, minutes}

          _other ->
            {:error,
             "RANKSCORE_POLL_MINUTES must be a whole number, #{@min_poll_minutes} or more"}
        end
    end
  end

  # Off unless clearly switched on: a typo must not publish.
  defp enabled?(env, name) do
    env |> value(name) |> to_string() |> String.downcase() |> Kernel.in(~w(true 1 yes on))
  end

  defp value(env, name) do
    case env |> Map.get(name, "") |> String.trim() do
      "" -> nil
      value -> value
    end
  end
end
