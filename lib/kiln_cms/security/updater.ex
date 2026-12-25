defmodule KilnCMS.Security.Updater do
  @moduledoc """
  The actor a request from the updater runs as (ADR 0121): the program
  outside the app that verifies a signed release and swaps the image.

  It is not a person. It is admitted, by
  `KilnCMS.Security.Checks.Updater` alone, to three things: reading the open
  `KilnCMS.Security.UpgradeRequest`, claiming it, and writing a
  `KilnCMS.Security.UpgradeReport`.

  ## Shape

  `credential_id` only: the id of the credential the request presented.
  Deliberately **not** a `KilnCMS.Accounts.User`, and deliberately without an
  `:id` or a `:role`, as `KilnCMS.SystemActor` is and for the same reason:
  `KilnCMS.Accounts.Scoping` matches `%{id: id}` on any map and reads `:role`
  for the tier, so an actor with either could be admitted by a check written
  for people. With neither, `KilnCMS.Accounts.Scoping.effective_tier/2` is
  `:none` and `KilnCMS.Accounts.Scoping.audiences/2` is `[]`, and the only
  grant this actor ever gets is a `KilnCMS.Security.Checks.Updater` clause
  someone typed.
  `test/kiln_cms/security/updater_test.exs` pins that.

  The credential's own id is what a claim and a report are stamped with, from
  the actor and never from input, so a report can close only the request its
  own credential claimed.
  """

  @enforce_keys [:credential_id]
  defstruct [:credential_id]

  @type t :: %__MODULE__{credential_id: Ecto.UUID.t()}

  @doc """
  The updater actor for the credential `credential_id`, a uuid.

  The id is kept in its canonical lower-case form, which is how the database
  hands a `claimed_by_credential_id` back, so the comparison that decides
  whether a credential repeats its own claim or may close a request is
  between two strings written the same way. Anything that is not a uuid
  raises `ArgumentError`.

      iex> KilnCMS.Security.Updater.new("7B1E7A4C-0D5C-4A53-9D0E-5C6A1F0E1747")
      %KilnCMS.Security.Updater{credential_id: "7b1e7a4c-0d5c-4a53-9d0e-5c6a1f0e1747"}
  """
  @spec new(String.t()) :: t()
  def new(credential_id) when is_binary(credential_id) do
    case Ecto.UUID.cast(credential_id) do
      {:ok, canonical} ->
        %__MODULE__{credential_id: canonical}

      :error ->
        raise ArgumentError, "an updater's credential id must be a uuid"
    end
  end
end
