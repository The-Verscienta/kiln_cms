defmodule KilnCMS.CMS.Workers.SlugRegenerationWorker do
  @moduledoc """
  Runs a bulk slug regeneration (#455) off the request path — the admin UI
  enqueues here so large sites don't tie up a LiveView. Progress and the final
  summary broadcast on `"slug_regen:<org_id>"` for `/editor/slugs` to render.

  `max_attempts: 1`: the run is idempotent (already-renamed records no-op on a
  re-run), but a bulk admin action shouldn't silently restart itself — a
  failed job is visible in Oban and the admin re-triggers deliberately.

  ## The admin is checked again when the job runs

  The renames run with `authorize?: false` (`SlugRegeneration.run/3`) across
  the whole site, on the say-so of the admin who enqueued them
  (`KilnCMSWeb.SlugRegenLive` checks them then). A job can outlive that: a
  database restore brings back `oban_jobs` as they stood in the backup, and an
  admin can be demoted or erased while the job waits. So before renaming
  anything the job's `actor_id` must still name an account that exists, is
  not erased, is not held after a restore (`KilnCMS.Accounts.RestoreHold`),
  and is still `:admin` on the job's site by the rule the page used
  (`KilnCMS.Accounts.Scoping.effective_tier/2`). Otherwise the job is
  canceled with nothing renamed, the log line names the job, the site and the
  reason only, and `{:slug_regen_canceled, reason}` is broadcast so the page
  stops showing the run. A job with no `actor_id` is canceled too: the page
  always records one. An account or a tier that cannot be read is neither: the
  job fails with nothing renamed, and the page says so.
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.SlugRegeneration

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    %{"org_id" => org_id, "kind" => kind} = args

    case admin(args["actor_id"], org_id) do
      {:ok, actor} ->
        summary =
          SlugRegeneration.run(parse_kind(kind), org_id,
            include_pinned: args["include_pinned"] == true,
            actor: actor,
            on_progress: fn progress -> broadcast(org_id, {:slug_regen_progress, progress}) end
          )

        broadcast(org_id, {:slug_regen_done, summary})
        :ok

      {:cancel, reason} ->
        Logger.warning(
          "Slug regeneration job #{job.id} for org #{org_id} canceled: #{reason}; nothing renamed"
        )

        broadcast(org_id, {:slug_regen_canceled, reason})
        {:cancel, reason}

      {:error, error} ->
        # The job does not retry (`max_attempts: 1`), so the page is told it
        # is over. The error's module only: an Ash error can quote the query.
        broadcast(org_id, {:slug_regen_canceled, :actor_unreadable})
        {:error, "could not read the account that started the run: #{error_tag(error)}"}
    end
  end

  @doc "Enqueue a run for the admin UI."
  def enqueue(org_id, kind, include_pinned?, actor) do
    %{
      org_id: org_id,
      kind: to_string(kind),
      include_pinned: include_pinned?,
      actor_id: actor && actor.id
    }
    |> new()
    |> Oban.insert()
  end

  @doc false
  def topic(org_id), do: "slug_regen:#{org_id}"

  defp broadcast(org_id, message),
    do: Phoenix.PubSub.broadcast(KilnCMS.PubSub, topic(org_id), message)

  defp parse_kind("all"), do: :all
  defp parse_kind(kind), do: kind

  # The account that enqueued the run, if it may still run it: see "The admin
  # is checked again when the job runs". Its tier is the only gate in front of
  # the renames, so this is it.
  defp admin(nil, _org_id), do: {:cancel, :no_actor}

  defp admin(actor_id, org_id) do
    # authorize?: false — `User` reads are self-only, and the id was stamped by
    # the admin who enqueued the run; it is read to decide whether that admin
    # still may, and then as attribution for the renames' version history. A
    # system read grant on `User` would cover every account (#1402).
    case Accounts.get_user(actor_id, authorize?: false, not_found_error?: false) do
      {:ok, nil} -> {:cancel, :no_account}
      {:ok, %{anonymized_at: %DateTime{}}} -> {:cancel, :erased}
      {:ok, user} -> still_admin(user, org_id)
      {:error, error} -> {:error, error}
    end
  end

  defp still_admin(user, org_id) do
    if RestoreHold.held?(user) do
      {:cancel, :held}
    else
      case Scoping.fetch_tier(user, org_id) do
        {:ok, :admin} -> {:ok, user}
        {:ok, _not_admin} -> {:cancel, :not_an_admin}
        {:error, error} -> {:error, error}
      end
    end
  end

  defp error_tag(%{__struct__: module}), do: inspect(module)
end
