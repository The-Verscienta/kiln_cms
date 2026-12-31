defmodule KilnCMS.ReadbackFixtures do
  @moduledoc """
  Shared setup for the read-back check tests (#3951): a site with a webhook
  endpoint and an approved target, a consumer whose page a test sets, and the
  steps of a check run one at a time.
  """
  alias KilnCMS.CMS
  alias KilnCMS.Readback.Marker

  @template "https://www.example.com/blog/{slug}"

  def template, do: @template

  def user(role) do
    n = System.unique_integer([:positive])

    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "readback-#{n}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  def endpoint!(admin, attrs \\ %{}, opts \\ []) do
    CMS.create_webhook_endpoint!(
      Map.merge(%{url: "https://consumer.test/hook"}, attrs),
      [actor: admin] ++ opts
    )
  end

  def target!(endpoint, admin, attrs \\ %{}) do
    CMS.create_readback_target!(
      Map.merge(
        %{endpoint_id: endpoint.id, document_type: "page", url_template: @template},
        attrs
      ),
      actor: admin,
      tenant: endpoint.org_id
    )
  end

  def draft!(admin, attrs \\ %{}) do
    n = System.unique_integer([:positive])
    CMS.create_page!(Map.merge(%{title: "Dose", slug: "dose-#{n}"}, attrs), actor: admin)
  end

  def page!(admin, attrs \\ %{}), do: CMS.publish_page!(draft!(admin, attrs), %{}, actor: admin)

  @doc "Every webhook is answered with `status`."
  def stub_hook(status \\ 200),
    do: Req.Test.stub(KilnCMS.Webhooks, &Plug.Conn.send_resp(&1, status, "{}"))

  @doc """
  The consumer's page, whatever is asked for: `{status, body}`, or a function
  of the connection. Each request is reported to the test as `{:looked, conn}`.
  """
  def serve(answer) do
    test = self()

    Req.Test.stub(KilnCMS.Readback, fn conn ->
      send(test, {:looked, conn})

      case answer do
        {status, body} -> Plug.Conn.send_resp(conn, status, body)
        fun when is_function(fun, 1) -> fun.(conn)
      end
    end)
  end

  @doc "A page showing `document` at `revision` (its own `updated_at` by default)."
  def shows(document, revision \\ nil),
    do: {200, html(Marker.value(document.id, revision || document.updated_at))}

  def html(value),
    do:
      ~s(<!doctype html><html><head><meta name="kiln-revision" content="#{value}"></head>) <>
        "<body><p>Dose</p></body></html>"

  @doc "Send the queued webhooks, and no look at any page."
  def deliver,
    do: Oban.drain_queue(queue: :webhooks, with_scheduled: true, with_recursion: true)

  # First looks and the first requeue add 1..1000 ms of jitter. Bound
  # the scheduling instant by the operation, including on a slow host.
  def schedule_window(operation, delay_seconds) do
    earliest = System.system_time(:microsecond) + delay_seconds * 1_000_000 + 1_000
    operation.()
    latest = System.system_time(:microsecond) + (delay_seconds + 1) * 1_000_000
    earliest..latest
  end

  def checks(opts \\ []) do
    CMS.list_readback_checks!(
      [authorize?: false, query: [sort: [transitioned_at: :asc, inserted_at: :asc]]] ++ opts
    )
  end

  def checks_of(document), do: Enum.filter(checks(), &(&1.document_id == document.id))
  def last_check(document), do: document |> checks_of() |> List.last()

  def reload(check), do: CMS.get_readback_check!(check.id, authorize?: false)

  @doc "Run one look of `check`: what the worker returned, and the check after it."
  def look(check) do
    result =
      Oban.Testing.perform_job(
        KilnCMS.Readback.CheckWorker,
        %{check_id: check.id, org_id: check.org_id},
        repo: KilnCMS.Repo
      )

    {result, reload(check)}
  end

  @doc "Move what `check` has seen so far `seconds` into the past."
  def age_looks(check, seconds \\ 60) do
    check = reload(check)

    observations =
      Enum.map(check.observations, &%{&1 | at: DateTime.add(&1.at, -seconds, :second)})

    Ash.Seed.update!(check, %{observations: observations})
  end

  @doc "Publish a page and verify it, so its address has been seen."
  def verified_page!(admin, attrs \\ %{}) do
    page = page!(admin, attrs)
    deliver()
    serve(shows(page))
    {:ok, %{state: :verified}} = look(last_check(page))
    page
  end
end
