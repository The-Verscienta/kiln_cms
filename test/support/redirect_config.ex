defmodule KilnCMS.Test.RedirectConfig do
  @moduledoc """
  Sets `KilnCMS.Forms.Redirect`'s `check_timeout` for one test (#3550). The
  same config entry holds `allow_local_http`, which `config/test.exs` turns
  on, so this changes only its own key and puts the whole entry back after.
  Node-wide: only for `async: false` tests.
  """
  import ExUnit.Callbacks, only: [on_exit: 1]

  @spec put_check_timeout(non_neg_integer()) :: :ok
  def put_check_timeout(ms) do
    previous = Application.fetch_env(:kiln_cms, KilnCMS.Forms.Redirect)
    current = Application.get_env(:kiln_cms, KilnCMS.Forms.Redirect, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Forms.Redirect,
      Keyword.put(current, :check_timeout, ms)
    )

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:kiln_cms, KilnCMS.Forms.Redirect, value)
        :error -> Application.delete_env(:kiln_cms, KilnCMS.Forms.Redirect)
      end
    end)

    :ok
  end
end
