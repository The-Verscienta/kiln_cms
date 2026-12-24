defmodule KilnCMS.Accounts.Errors.ErasureFailed do
  @moduledoc """
  An account erasure that failed part-way and was rolled back (#4018).

  `error` says what kind of error it was (`KilnCMS.ErrorSummary`), as text.
  The original error is not kept: Postgres quotes the failing row in it, so
  anything that printed this one would print personal data.

  `step` is the step of `KilnCMS.Accounts.Changes.AnonymizeUser` that failed.
  Before the account's row is written:

    * `:lock_account` — taking the account's row `FOR UPDATE`;
    * `:clear_totp` — reading the two-step sign-in columns to clear;
    * `:remember_address` — reading the address the mail steps look for.

  Around that write:

    * `:account_row` — the last-admin and registration checks, and the write
      of the account's own row.

  After it, in this order:

    * `:revoke_tokens` — sessions and other stored tokens;
    * `:remove_identities` — single sign-on links;
    * `:remove_passkeys`;
    * `:revoke_api_keys`;
    * `:clear_audiences` — audiences on the account;
    * `:clear_account_grant` — a temporary platform role;
    * `:demote_memberships` — site memberships;
    * `:cancel_memberships` — paid memberships;
    * `:newsletter` — linked newsletter subscriptions;
    * `:push_subscriptions`;
    * `:saved_views` — private saved views;
    * `:notifications_received` — the account's own inbox;
    * `:mail` — waiting and finished mail jobs, and the suppression lists;
    * `:history` — the actor on content history events;
    * `:billing_events` — the actor on paid membership events;
    * `:notifications_caused` — the name in other people's inboxes;
    * `:security_log` — security log events they acted in or were the target of.

  `:invalid`-class. A `:forbidden` one would tell the admin they lack
  permission, and would stop a bulk rejection at that row
  (`KilnCMS.Accounts.Registrations`).
  """
  use Splode.Error, fields: [:step, :error], class: :invalid

  @impl true
  def message(%{step: step, error: error}),
    do: "the account was not erased: step #{step} failed (#{error})"

  @doc "The failed erasure `error` carries, if any."
  @spec find(term()) :: Exception.t() | nil
  def find(%__MODULE__{} = failed), do: failed
  def find(%{errors: [_ | _] = errors}), do: find(errors)
  def find(errors) when is_list(errors), do: Enum.find_value(errors, &find/1)
  def find(_other), do: nil
end
