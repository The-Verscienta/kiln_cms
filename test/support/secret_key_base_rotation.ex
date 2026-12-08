defmodule KilnCMS.Test.SecretKeyBaseRotation do
  @moduledoc """
  Rotates `SECRET_KEY_BASE` inside a test, the way a restart with a new value
  does, and puts the original back when the test exits (#3511).

  The running application reads the secret from two places, and a rotation
  has to change both:

    * the endpoint's ETS config (`KilnCMSWeb.Endpoint.config/1`), which
      `Phoenix.Token`, the session cookie and every module that calls
      `KilnCMSWeb.Endpoint.config(:secret_key_base)` read. `Application.put_env/3`
      does not reach it; `KilnCMSWeb.Endpoint.config_change/2` does;
    * the application env, which `KilnCMS.Keys.Vault` and
      `KilnCMS.Keys.ClientDigest` read, with `PREVIOUS_SECRET_KEY_BASE` as the
      vault's `:previous_secret_key_bases`.

  Both are node-wide, so a test module using this must be `async: false`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias KilnCMS.Keys.Vault

  @endpoint KilnCMSWeb.Endpoint

  @doc """
  Switch to `secret`. `PREVIOUS_SECRET_KEY_BASE` becomes the value switched
  away from, as the rotation procedure in `docs/secrets-rotation.md` sets it,
  unless `previous:` names a list. Returns the value switched away from, so a
  test can rotate back to it.

  Each call registers an `on_exit/1` restoring what it found; they run in
  reverse order, so the last to run puts back the value the test started with.
  """
  @spec rotate_to(String.t(), keyword()) :: String.t()
  def rotate_to(secret, opts \\ []) when is_binary(secret) do
    old = @endpoint.config(:secret_key_base)
    previous = Keyword.get(opts, :previous, [old])
    app_endpoint = Application.fetch_env!(:kiln_cms, @endpoint)
    vault = Application.fetch_env(:kiln_cms, Vault)
    ets_config = endpoint_config()

    on_exit(fn ->
      Application.put_env(:kiln_cms, @endpoint, app_endpoint)

      case vault do
        {:ok, config} -> Application.put_env(:kiln_cms, Vault, config)
        :error -> Application.delete_env(:kiln_cms, Vault)
      end

      :ok = @endpoint.config_change([{@endpoint, ets_config}], [])
    end)

    Application.put_env(
      :kiln_cms,
      @endpoint,
      Keyword.put(app_endpoint, :secret_key_base, secret)
    )

    vault_config = Application.get_env(:kiln_cms, Vault, [])

    Application.put_env(
      :kiln_cms,
      Vault,
      Keyword.put(vault_config, :previous_secret_key_bases, previous)
    )

    :ok =
      @endpoint.config_change(
        [{@endpoint, Keyword.put(ets_config, :secret_key_base, secret)}],
        []
      )

    old
  end

  @doc "A fresh secret, the length `mix phx.gen.secret` makes."
  @spec new_secret() :: String.t()
  def new_secret, do: 48 |> :crypto.strong_rand_bytes() |> Base.encode64()

  # The endpoint's live config, without Phoenix's own entries: its config
  # server's pid and the three-element `:cache` rows `config_change/2` clears.
  defp endpoint_config do
    for {key, value} <- :ets.tab2list(@endpoint), key != :__config__, do: {key, value}
  end
end
