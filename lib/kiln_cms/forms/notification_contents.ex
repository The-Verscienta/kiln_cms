defmodule KilnCMS.Forms.NotificationContents do
  @moduledoc """
  Whether a form's notification mail carries the submitted answers, or only a
  link to the form's entries in Kiln (#3826).

  Mail crosses relays whose key exchange Kiln can't choose, so on a site that
  collects health data the answers are better left out. Each form chooses with
  `KilnCMS.CMS.Form.notify_contents`:

    * `:include` — the mail holds the answers;
    * `:omit` — the mail says a submission arrived and links to the form's
      Entries tab;
    * `:default` — this installation's answer: `:omit` under
      `KILN_CRYPTO_PROFILE=pq_required`, else `:include`.

  A stored value this release doesn't know (`KilnCMS.Types.UnknownAtom`, a
  choice a later release added) omits: whatever it means, leaving the answers
  out discloses nothing.

  `KilnCMS.Forms.NotificationWorker` asks when it sends, not when the visitor
  submits, so a change also applies to mail that is queued or retrying.
  """

  alias KilnCMS.CMS.Form
  alias KilnCMS.Crypto.TLS

  @choices [:default, :include, :omit]

  @doc "What `notify_contents` can be set to."
  @spec choices() :: [:default | :include | :omit]
  def choices, do: @choices

  @doc "Whether `form`'s notification mail includes the submitted answers."
  @spec include?(Form.t(), TLS.profile()) :: boolean()
  def include?(form, profile \\ TLS.profile())
  def include?(%Form{notify_contents: :include}, _profile), do: true
  def include?(%Form{notify_contents: :default}, profile), do: include_by_default?(profile)
  def include?(%Form{}, _profile), do: false

  @doc "What `:default` means on this installation."
  @spec include_by_default?(TLS.profile()) :: boolean()
  def include_by_default?(profile \\ TLS.profile()), do: profile != :pq_required

  @doc """
  `form`'s choice as one of `choices/0`: a stored value this release doesn't
  know is `:omit`, which is how it is treated.
  """
  @spec choice(Form.t()) :: :default | :include | :omit
  def choice(%Form{notify_contents: choice}) when choice in @choices, do: choice
  def choice(%Form{}), do: :omit
end
