defmodule KilnCMS.ConsoleOriginHelpers do
  @moduledoc """
  The console-origin refusal's test seam (threat model, residual 16; ADR 0093).

  While `KILN_CONSOLE_HOST` is unset and a second organization exists, a
  person's platform-admin power authorizes no write outside a short list and
  no read of personal data (`KilnCMS.Accounts.ConsoleOrigin`). Most tests that
  create a second organization and then act as a platform admin are not about
  that refusal, and `KilnCMS.SecondFactorFixtures.with_console_host/0` is the
  wrong fix for them: it is VM-global, so it needs `async: false`, and it
  changes routing.

  `declare_console_host/0` instead declares a console host for the calling
  test process and everything that runs on its behalf (`$callers`: a
  LiveView, a Task, an inline Oban job), read by
  `KilnCMSWeb.Tenant.console_origin_refusal/0` alone. Routing and every other
  test are untouched. With nothing declared the refusal decides as in
  production, so the test build refuses by default.

  Tag a test, a `describe` or a module `:console_host_declared` and
  `KilnCMS.DataCase` / `KilnCMSWeb.ConnCase` declare it in setup.
  """

  @doc """
  Run the calling test (and its `$callers` descendants) as if
  `KILN_CONSOLE_HOST` were set. Process-local, so it ends with the test.
  """
  @spec declare_console_host() :: :ok
  def declare_console_host do
    Process.put(KilnCMSWeb.Tenant.console_origin_test_seam_key(), "console.seam.test")
    :ok
  end

  @doc "Undo `declare_console_host/0` in the calling process."
  @spec forget_console_host() :: :ok
  def forget_console_host do
    Process.delete(KilnCMSWeb.Tenant.console_origin_test_seam_key())
    :ok
  end

  @doc "Declare the console host when the test is tagged `:console_host_declared`."
  @spec maybe_declare(map()) :: :ok
  def maybe_declare(%{console_host_declared: true}), do: declare_console_host()
  def maybe_declare(_tags), do: :ok
end
