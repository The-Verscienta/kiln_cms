defmodule KilnCMS.AnonymousCeilingFixtures do
  @moduledoc """
  Turns `KilnCMS.Mail.AnonymousCeiling` on for one test.

  `config/test.exs` turns the ceilings off for the suite (see the comment
  there), so a test that asserts on them calls `enable!/1` from `setup`, in an
  `async: false` module: the switch is application config, and the counter
  rows are shared by every test that mails in the same site.
  """

  alias KilnCMS.Mail.AnonymousCeiling
  alias KilnCMS.Test.BudgetWindow

  @doc """
  Turns the ceilings on, with `opts` (`site_hourly:`, `instance_hourly:`)
  merged over the shipped defaults, and a window pinned so it cannot roll over
  during the test. Restores the previous config on exit.
  """
  @spec enable!(keyword()) :: :ok
  def enable!(opts \\ []) do
    original = Application.get_env(:kiln_cms, AnonymousCeiling, [])

    config =
      original
      |> Keyword.merge(enabled: true, window: BudgetWindow.fresh_window_ms(0, db_now_ms()))
      |> Keyword.merge(opts)

    Application.put_env(:kiln_cms, AnonymousCeiling, config)
    ExUnit.Callbacks.on_exit(fn -> Application.put_env(:kiln_cms, AnonymousCeiling, original) end)
  end

  # The clock `ThrottleStore` indexes windows by.
  defp db_now_ms do
    %{rows: [[now]]} =
      KilnCMS.Repo.query!("SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint")

    now
  end
end
