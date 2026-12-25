defmodule KilnCMS.Notifications.MailContents do
  @moduledoc """
  What workflow and task mail says when it leaves this server.

  Mail crosses relays whose key exchange Kiln can't choose, so one recorded
  today could be read by a future quantum computer. The protection Kiln has is
  to send nothing worth reading. `mode/1` picks one of:

    * `:full` — what `KilnCMS.Notifications.WorkflowMailWorker` and
      `KilnCMS.Notifications.TaskMailWorker` compose: the document's title, the
      names of the people involved, the comment or task note, and a link to the
      document on its site's own host (`site/1`).
    * `:minimal` — `minimal_email/2`: something happened, and a link to the
      inbox, where the detail is read over TLS.

  `KILN_WORKFLOW_MAIL_CONTENTS` sets it. Unset, it is `:minimal` under
  `KILN_CRYPTO_PROFILE=pq_required` and `:full` otherwise.

  The workers ask when they send, so a change also covers mail that is queued
  or retrying. It decides only what the mail says: who gets it, and whether it
  is still due, are settled first and the same way in both modes.

  ## Why it links to the inbox and names no event

  A document's address holds its content type and its id, and a type called
  "HIV intake" says enough. `minimal_email/2` is given only the site's id and
  which page to open, so nothing else can get in. The daily task digest writes
  no inbox row, so its mail links to the task list instead.

  The link is on the site's own host, because the inbox and the task list show
  one site at a time. That host, the sender, the recipient and the time still
  show, whatever this setting says. The text doesn't name the site.

  ## Other mail

  This covers review, publishing, comment and task mail. Form mail has its own
  setting (`KilnCMS.Forms.NotificationContents`), and so do push notifications
  (`KilnCMS.Push.Payload`). Automation rules' email is not covered: an
  administrator chose its address and can write its text.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  import Swoosh.Email

  alias KilnCMS.Accounts
  alias KilnCMS.Crypto.TLS
  alias KilnCMSWeb.Plugs.ConsoleHost

  @modes %{"full" => :full, "minimal" => :minimal}

  @type mode :: :full | :minimal

  @doc "The mode in force. A configured value that isn't a mode is `:minimal`."
  @spec mode(TLS.profile()) :: mode()
  def mode(profile \\ TLS.profile()) do
    case :kiln_cms |> Application.get_env(__MODULE__, []) |> Keyword.get(:mode) do
      nil -> if profile == :pq_required, do: :minimal, else: :full
      :full -> :full
      _minimal_or_unknown -> :minimal
    end
  end

  @doc """
  `KILN_WORKFLOW_MAIL_CONTENTS` as a mode, or `nil` where it is unset or blank.
  Any other value raises: a typo of `minimal` must not go on mailing titles.
  """
  @spec env_mode!(String.t() | nil) :: mode() | nil
  def env_mode!(value \\ System.get_env("KILN_WORKFLOW_MAIL_CONTENTS")) do
    case (value || "") |> String.trim() |> String.downcase() do
      "" ->
        nil

      name ->
        case Map.fetch(@modes, name) do
          {:ok, mode} ->
            mode

          :error ->
            raise ArgumentError,
                  "KILN_WORKFLOW_MAIL_CONTENTS=#{inspect(value)} is not a setting: use full " <>
                    "or minimal, or leave it unset. See docs/environment-variables.md."
        end
    end
  end

  @doc """
  The `:minimal` mail for a site, without its sender and recipient. `page` is
  what it links to: the reader's `:inbox`, or their `:tasks`.

  In the installation's default language: an account stores none, and a worker
  has no request. A site that cannot be read is an error, so the job retries.
  """
  @spec minimal_email(String.t() | nil, :inbox | :tasks) ::
          {:ok, Swoosh.Email.t()} | {:error, term()}
  def minimal_email(org_id, page) when page in [:inbox, :tasks] do
    with {:ok, org} <- site(org_id) do
      {:ok,
       Gettext.with_locale(KilnCMSWeb.Gettext, KilnCMS.I18n.default_locale(), fn ->
         compose(text(page), ConsoleHost.org_url(path(page), org))
       end)}
    end
  end

  @doc """
  The site a queued mail is about, whose host its links are on, in either mode.
  `nil`, a job that names no site, stays `nil`: the default one, as everywhere
  else. A site that cannot be read is an error, so the job retries rather than
  linking to another site's console.
  """
  @spec site(String.t() | nil) :: {:ok, Accounts.Organization.t() | nil} | {:error, term()}
  def site(nil), do: {:ok, nil}

  def site(org_id),
    do: Accounts.get_organization(org_id, actor: Accounts.system(), authorize_with: :error)

  defp path(:inbox), do: "/editor/inbox"
  defp path(:tasks), do: "/editor/tasks"

  defp text(:inbox) do
    %{
      subject: gettext("New notification in Kiln"),
      line: gettext("You have a notification in Kiln."),
      link: gettext("Open your inbox"),
      note: gettext("This email leaves out the details. Sign in to read them.")
    }
  end

  defp text(:tasks) do
    %{
      subject: gettext("You have open tasks in Kiln"),
      line: gettext("You have tasks that are due soon or overdue."),
      link: gettext("View your tasks"),
      note: gettext("This email leaves out the details. Sign in to read them.")
    }
  end

  defp compose(text, url) do
    new()
    |> subject(text.subject)
    |> html_body("""
    <p>#{h(text.line)}</p>
    <p><a href="#{h(url)}">#{h(text.link)}</a></p>
    <p>#{h(text.note)}</p>
    """)
    |> text_body("""
    #{text.line}

    #{text.link}: #{url}

    #{text.note}
    """)
  end

  defp h(value), do: value |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
