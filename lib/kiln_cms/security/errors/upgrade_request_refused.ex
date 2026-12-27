defmodule KilnCMS.Security.Errors.UpgradeRequestRefused do
  @moduledoc """
  A write to a `KilnCMS.Security.UpgradeRequest` refused by the request's own
  state, not by a policy (ADR 0121). Its own type, so a caller can tell the
  cases apart without reading a message:

    * `:already_open`: a request is pending or claimed, and there is one at a
      time;
    * `:not_open`: the request is cancelled, expired or closed, or its time
      ran out;
    * `:claimed`: it is claimed, so it can no longer be cancelled;
    * `:claimed_by_another`: it is claimed under another claim id, or by
      another credential;
    * `:credential_not_live`: the credential claiming it was revoked or
      expired by the time the claim held the request's lock.
  """
  use Splode.Error, fields: [:reason], class: :invalid

  @type reason ::
          :already_open | :not_open | :claimed | :claimed_by_another | :credential_not_live

  @impl true
  def message(%{reason: :already_open}), do: "an upgrade request is already open"
  def message(%{reason: :not_open}), do: "the upgrade request is no longer open"
  def message(%{reason: :claimed}), do: "the upgrade request is already claimed by the updater"

  def message(%{reason: :claimed_by_another}),
    do: "the upgrade request is claimed under another claim"

  def message(%{reason: :credential_not_live}),
    do: "the credential claiming the upgrade request is no longer live"

  def message(_error), do: "the upgrade request refused the change"

  @doc """
  Why `error` (an Ash error, a class or a list of them) was refused, or nil
  when it holds no `UpgradeRequestRefused`.
  """
  @spec reason(term()) :: reason() | nil
  def reason(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.find_value(fn
      %__MODULE__{reason: reason} -> reason
      _other -> nil
    end)
  end
end
