defmodule KilnCMSWeb.NotificationText do
  @moduledoc """
  The human sentence for a persisted notification (#1320).

  One module, because two surfaces render the same rows — `/editor/inbox` and
  the top bar's bell — and a notification that reads "New comment" in one place
  and "Someone commented" in the other is two features. It is also the place
  the wording is *complete*: every event in
  `KilnCMS.Notifications.Notification`'s `one_of` constraint has a clause here,
  and the test reads that constraint back, because a headline falling through
  to a bare event atom is a defect the reader sees.

  ## Two sentences per event, not one with a stand-in name

  Actor-less events are real rather than an omission: scheduled publishing has
  no acting user, and an editorial-intelligence reaction deliberately does not
  borrow one (#946). So each event carries its own actor-less wording instead
  of interpolating something like "An editor", which would be a claim about a
  person who does not exist.

  Spelled out per clause rather than run through one `String.replace/3` helper.
  The helper compiled and read more compactly, and it was wrong: `gettext/1`
  with no bindings logs `missing Gettext bindings: [:who]` on **every render**
  and leaves the locale's own interpolation unresolved, so a translation that
  moves `%{who}` — which several naturally do — would have broken. The binding
  belongs at the `gettext/2` call.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  @doc "One line naming what happened, with the actor's name when there is one."
  @spec headline(map()) :: String.t()
  def headline(%{event: :submitted_for_review} = notification) do
    case actor(notification) do
      nil -> gettext("Review requested")
      who -> gettext("%{who} asked for a review", who: who)
    end
  end

  # No actor-carrying variant: `:published` is dispatched actor-less by design
  # (it also covers scheduled publishing, where there is nobody to name), so a
  # row never has a name to render here.
  def headline(%{event: :published}), do: gettext("Published")

  def headline(%{event: :returned_to_draft} = notification) do
    case actor(notification) do
      nil -> gettext("Changes requested")
      who -> gettext("%{who} requested changes", who: who)
    end
  end

  def headline(%{event: :comment_added} = notification) do
    case actor(notification) do
      nil -> gettext("New comment")
      who -> gettext("%{who} commented", who: who)
    end
  end

  def headline(%{event: :comment_resolved} = notification) do
    case actor(notification) do
      nil -> gettext("Thread resolved")
      who -> gettext("%{who} resolved a thread", who: who)
    end
  end

  def headline(%{event: :comment_mention} = notification) do
    case actor(notification) do
      nil -> gettext("You were mentioned")
      who -> gettext("%{who} mentioned you", who: who)
    end
  end

  def headline(%{event: :task_assigned} = notification) do
    case actor(notification) do
      nil -> gettext("Task assigned")
      who -> gettext("%{who} assigned you a task", who: who)
    end
  end

  # Actor-less by nature: a delivery the pipeline gave up on (#1926).
  def headline(%{event: :retraction_lost}), do: gettext("Retraction not delivered")

  # Actor-less: the delivery pipeline decided (`KilnCMS.Webhooks.HealthNotice`).
  def headline(%{event: :webhook_failing}), do: gettext("A webhook is failing")
  def headline(%{event: :webhook_disabled}), do: gettext("A webhook was switched off")

  # Actor-less by design (#2251): the row is about the site's queue, and names
  # no applicant — not in the bell, not in the email.
  def headline(%{event: :registration_pending}),
    do: gettext("Registrations waiting for approval")

  # Actor-less by design (#2245): the row's excerpt names the alert, and the
  # site is its title. Neither names who caused it.
  def headline(%{event: :security_alert}), do: gettext("Security alert")

  # A platform admin signed out everyone on every site (#3487): a platform
  # notice, but nothing was turned down.
  def headline(%{
        event: :security_notice,
        details: %{"change" => "all_sessions_revoked_everywhere"}
      }),
      do: gettext("Everyone was signed out on every site")

  # The operator reset an account's two-step sign-in on the server (#3844):
  # a platform notice, but nothing was turned down.
  def headline(%{
        event: :security_notice,
        details: %{"change" => "second_factor_reset_from_server"}
      }),
      do: gettext("A two-step sign-in was reset on the server")

  # A site's security log retention was shortened: the site's own notice and
  # the platform admins' alike.
  def headline(%{event: :security_notice, details: %{"change" => change}})
      when change in ["security_log_retention_lowered", "site_security_log_retention_lowered"],
      do: gettext("Security log retention was shortened")

  # The un-mutable notice that a site's alerts were made quieter (#2245).
  def headline(%{event: :security_notice}), do: gettext("Security alerts were turned down")

  # Actor-less (#2229): the backup pipeline decided. The row's excerpt names
  # the run and its first error line, the instance's site name is its title.
  def headline(%{event: :backup_failed}), do: gettext("A backup failed")

  def headline(%{event: :backup_partly_offsite}),
    do: gettext("A backup reached only some destinations")

  # Actor-less (#3980): the read-back check decided. In the past tense, since
  # the row stays in the inbox and nobody looks at the page again.
  def headline(%{event: :withdrawn_page_still_shown}),
    do: gettext("A withdrawn page was still shown")

  # Actor-less: the media pipeline decided (`KilnCMS.Media.PublicCopyRemoval`).
  def headline(%{event: :restricted_file_still_public}),
    do: gettext("A file's earlier public copy could not be deleted")

  # An event this module has no sentence for — one a newer node wrote during a
  # rolling deploy, say. A neutral line rather than a crash of the whole bell;
  # the test holds every event this release knows to its own sentence.
  def headline(_notification), do: fallback()

  @doc """
  The row's excerpt, or `nil` when it has none.

  A security row with `details` (#2642) is said again from them in the
  current locale (`KilnCMS.Security.AlertText`), so an es or fr inbox does
  not show a translated headline over an English line. So is a still-shown
  notice (#3980). Every other row, and a security row written before `details`
  existed, shows its stored `excerpt` as it is.
  """
  @spec excerpt(map()) :: String.t() | nil
  def excerpt(%{event: event, details: %{"phase" => _phase} = details})
      when event in [:security_alert, :security_notice],
      do: KilnCMS.Security.AlertText.headline(details)

  def excerpt(%{
        event: :withdrawn_page_still_shown,
        excerpt: stored,
        details: %{"endpoint" => endpoint, "looked_at" => looked_at}
      })
      when is_binary(looked_at) do
    case DateTime.from_iso8601(looked_at) do
      {:ok, at, _offset} ->
        gettext(
          "The page fed by %{endpoint} still showed it when Kiln last looked, on %{time} UTC.",
          endpoint: endpoint,
          time: Calendar.strftime(at, "%Y-%m-%d %H:%M")
        )

      {:error, _reason} ->
        stored
    end
  end

  # Said in the reader's language: all that varies is whether the item is
  # still in the library (`KilnCMS.Media.PublicCopyRemoval`).
  def excerpt(%{event: :restricted_file_still_public, details: %{"item" => "gone"}}) do
    gettext(
      "The public copy it had before it was restricted could not be deleted and can still be fetched at its old address. The item itself is no longer in the media library: the server log names the files."
    )
  end

  def excerpt(%{event: :restricted_file_still_public, details: %{"item" => "unknown"}}) do
    gettext(
      "Kiln could not confirm that the public copy it had before it was restricted is deleted. It may still be fetched at its old address."
    )
  end

  def excerpt(%{event: :restricted_file_still_public}) do
    gettext(
      "The public copy it had before it was restricted could not be deleted and can still be fetched at its old address."
    )
  end

  def excerpt(%{excerpt: excerpt}), do: excerpt
  def excerpt(_notification), do: nil

  @doc "The neutral line for an event with no sentence of its own."
  @spec fallback() :: String.t()
  def fallback, do: gettext("Notification")

  # `""` is treated as absent, not as a name: `KilnCMS.Notifications` only ever
  # stores a non-empty `name` or nil (privacy #214 — never the email
  # local-part), but a blank string rendered as an actor would produce a
  # sentence with a hole in it.
  defp actor(%{actor_name: name}) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp actor(_notification), do: nil
end
