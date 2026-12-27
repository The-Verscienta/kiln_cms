defmodule KilnCMSWeb.Plugs.IdempotencyTest do
  @moduledoc """
  `Idempotency-Key` on the headless writes (`KilnCMSWeb.Plugs.Idempotency`):
  a retried create or transition replays the first response instead of running
  twice.
  """
  use KilnCMSWeb.ConnCase, async: true

  require Ash.Query

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.IdempotentRequest
  alias KilnCMS.CMS
  alias KilnCMS.NewerReleaseRows
  alias KilnCMS.Types.UnknownAtom

  @accept "application/vnd.api+json"

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "idem-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp key(owner) do
    owner.id
    |> Accounts.mint_api_key!(
      "idempotency",
      DateTime.add(DateTime.utc_now(), 1, :day),
      %{access: :read_write},
      actor: user(:admin)
    )
    |> Ash.Resource.get_metadata(:plaintext_api_key)
  end

  defp slug, do: "idem-#{System.unique_integer([:positive])}"

  defp req(method, path, key, body, idempotency_key) do
    conn =
      build_conn()
      |> put_req_header("accept", @accept)
      |> put_req_header("content-type", @accept)
      |> put_req_header("authorization", "Bearer #{key}")

    conn =
      if idempotency_key,
        do: put_req_header(conn, "idempotency-key", idempotency_key),
        else: conn

    dispatch(conn, @endpoint, method, path, Jason.encode!(body))
  end

  defp create_body(title, slug),
    do: %{data: %{type: "page", attributes: %{title: title, slug: slug}}}

  defp pages_titled(title, admin),
    do: CMS.list_pages!(actor: admin, query: [filter: [title: title]])

  defp ledger_row(key) do
    IdempotentRequest
    |> Ash.Query.filter(key == ^key)
    |> Ash.read_one!(authorize?: false)
  end

  defp backdate(record, at) do
    KilnCMS.Repo.query!(
      "UPDATE idempotent_requests SET inserted_at = $1, updated_at = $1 WHERE id = $2",
      [at, Ecto.UUID.dump!(record.id)]
    )
  end

  setup do
    admin = user(:admin)
    %{admin: admin, key: key(admin)}
  end

  test "a retried create replays the first response and creates once", ctx do
    title = "Once #{System.unique_integer([:positive])}"
    body = create_body(title, slug())

    first = req(:post, "/api/json/pages", ctx.key, body, "create-1")
    assert first.status == 201
    assert get_resp_header(first, "idempotency-replayed") == []

    second = req(:post, "/api/json/pages", ctx.key, body, "create-1")
    assert second.status == 201
    assert get_resp_header(second, "idempotency-replayed") == ["true"]
    assert second.resp_body == first.resp_body
    assert get_resp_header(second, "content-type") == get_resp_header(first, "content-type")

    assert [_one] = pages_titled(title, ctx.admin)
  end

  test "without the header, a retry creates twice (nothing changed)", ctx do
    title = "Twice #{System.unique_integer([:positive])}"

    assert req(:post, "/api/json/pages", ctx.key, create_body(title, slug()), nil).status == 201
    assert req(:post, "/api/json/pages", ctx.key, create_body(title, slug()), nil).status == 201

    assert [_, _] = pages_titled(title, ctx.admin)
  end

  test "the same key on a different request is refused with 422", ctx do
    assert req(:post, "/api/json/pages", ctx.key, create_body("A", slug()), "k-2").status == 201

    conn = req(:post, "/api/json/pages", ctx.key, create_body("B", slug()), "k-2")
    assert conn.status == 422
    assert [%{"code" => "idempotency_key_reused"}] = Jason.decode!(conn.resp_body)["errors"]
  end

  test "the fingerprint ignores key order in the body", ctx do
    s = slug()
    title = "Order #{System.unique_integer([:positive])}"
    body_a = ~s({"data":{"type":"page","attributes":{"title":"#{title}","slug":"#{s}"}}})
    body_b = ~s({"data":{"attributes":{"slug":"#{s}","title":"#{title}"},"type":"page"}})

    send_raw = fn raw ->
      build_conn()
      |> put_req_header("accept", @accept)
      |> put_req_header("content-type", @accept)
      |> put_req_header("authorization", "Bearer #{ctx.key}")
      |> put_req_header("idempotency-key", "order-1")
      |> dispatch(@endpoint, :post, "/api/json/pages", raw)
    end

    assert send_raw.(body_a).status == 201
    replay = send_raw.(body_b)
    assert get_resp_header(replay, "idempotency-replayed") == ["true"]
    assert [_one] = pages_titled(title, ctx.admin)
  end

  test "keys are per actor: another user's identical key runs for real", ctx do
    other_admin = user(:admin)
    other_key = key(other_admin)
    title = "Per actor #{System.unique_integer([:positive])}"

    assert req(:post, "/api/json/pages", ctx.key, create_body(title, slug()), "shared").status ==
             201

    conn = req(:post, "/api/json/pages", other_key, create_body(title, slug()), "shared")
    assert conn.status == 201
    assert get_resp_header(conn, "idempotency-replayed") == []
    assert [_, _] = pages_titled(title, ctx.admin)
  end

  test "a retried publish replays instead of failing on the second transition", ctx do
    page = CMS.create_page!(%{title: "Pub", slug: slug()}, actor: ctx.admin)
    body = %{data: %{type: "page", id: page.id, attributes: %{}}}
    path = "/api/json/pages/#{page.id}/publish"

    first = req(:patch, path, ctx.key, body, "publish-1")
    assert first.status == 200

    # Without the key this retry is a 409 (already published); with it, the
    # client gets the answer it missed.
    second = req(:patch, path, ctx.key, body, "publish-1")
    assert second.status == 200
    assert get_resp_header(second, "idempotency-replayed") == ["true"]
    assert req(:patch, path, ctx.key, body, nil).status == 409
  end

  test "a request still in flight answers 409; an abandoned one is taken over", ctx do
    title = "Busy #{System.unique_integer([:positive])}"
    body = create_body(title, slug())
    assert req(:post, "/api/json/pages", ctx.key, body, "busy").status == 201

    [record] =
      IdempotentRequest
      |> Ash.Query.filter(key == "busy")
      |> Ash.read!(authorize?: false)

    # As if the first request were still running.
    record = Ash.Seed.update!(record, %{status: :in_progress, updated_at: DateTime.utc_now()})

    conn = req(:post, "/api/json/pages", ctx.key, body, "busy")
    assert conn.status == 409
    assert get_resp_header(conn, "retry-after") == ["1"]

    assert [%{"code" => "idempotency_request_in_progress"}] =
             Jason.decode!(conn.resp_body)["errors"]

    # As if it had died before it could answer: a retry runs for real. (Here
    # the first attempt did land, so the re-run trips the slug check — the
    # documented cost of a claim whose request crashed.)
    Ash.Seed.update!(record, %{updated_at: DateTime.add(DateTime.utc_now(), -120, :second)})
    conn = req(:post, "/api/json/pages", ctx.key, body, "busy")
    refute conn.status == 409
    assert get_resp_header(conn, "idempotency-replayed") == []
  end

  describe "a status this release does not know (#3508)" do
    setup ctx do
      title = "Newer #{System.unique_integer([:positive])}"
      body = create_body(title, slug())
      assert req(:post, "/api/json/pages", ctx.key, body, "newer").status == 201
      record = ledger_row("newer")
      NewerReleaseRows.triggered_column!("idempotent_requests", record.id, "status")
      %{title: title, body: body, record: record}
    end

    test "neither runs the write again nor replays it, whatever the row's age", ctx do
      assert ledger_row("newer").status == %UnknownAtom{value: NewerReleaseRows.unknown()}

      # Fresh; past the takeover of an abandoned claim; past the key's 24 hours.
      for hours <- [0, 1, 48] do
        at = DateTime.add(DateTime.utc_now(), -hours, :hour)
        backdate(ctx.record, at)
        stored = NewerReleaseRows.stored_row("idempotent_requests", ctx.record.id)

        conn = req(:post, "/api/json/pages", ctx.key, ctx.body, "newer")
        assert conn.status == 409
        assert get_resp_header(conn, "retry-after") == ["60"]
        assert get_resp_header(conn, "idempotency-replayed") == []

        assert [%{"code" => "idempotency_request_in_progress"}] =
                 Jason.decode!(conn.resp_body)["errors"]

        assert NewerReleaseRows.stored_row("idempotent_requests", ctx.record.id) == stored
      end

      assert [_one] = pages_titled(ctx.title, ctx.admin)
    end

    test "a different request with the key is still a 422", ctx do
      conn = req(:post, "/api/json/pages", ctx.key, create_body("Other", slug()), "newer")
      assert conn.status == 422
    end
  end

  describe "the ledger row is written only as it was read (#3508)" do
    setup ctx do
      body = create_body("Race #{System.unique_integer([:positive])}", slug())
      assert req(:post, "/api/json/pages", ctx.key, body, "race").status == 201
      record = Ash.Seed.update!(ledger_row("race"), %{status: :in_progress})
      backdate(record, DateTime.add(DateTime.utc_now(), -120, :second))
      %{record: ledger_row("race")}
    end

    defp assert_stale(result),
      do:
        assert({:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} = result)

    defp opts(record), do: [authorize?: false, tenant: record.org_id]

    defp writes(record) do
      [
        fn -> Accounts.reclaim_idempotent_request(record, %{fingerprint: "x"}, opts(record)) end,
        fn ->
          Accounts.complete_idempotent_request(record, %{response_status: 201}, opts(record))
        end,
        fn -> Accounts.release_idempotent_request(record, %{}, opts(record)) end
      ]
    end

    test "a status a newer release settled it with survives every later write", ctx do
      NewerReleaseRows.triggered_column!("idempotent_requests", ctx.record.id, "status")
      stored = NewerReleaseRows.stored_row("idempotent_requests", ctx.record.id)

      for write <- writes(ctx.record), do: assert_stale(write.())
      assert NewerReleaseRows.stored_row("idempotent_requests", ctx.record.id) == stored
    end

    test "one takeover of an abandoned claim wins, and restarts its 24 hours", ctx do
      same = %{fingerprint: ctx.record.fingerprint}

      assert {:ok, taken} =
               Accounts.reclaim_idempotent_request(ctx.record, same, opts(ctx.record))

      assert DateTime.diff(DateTime.utc_now(), taken.inserted_at) < 60
      for write <- writes(ctx.record), do: assert_stale(write.())

      # The one that took it over settles it.
      assert {:ok, %{status: :completed}} =
               Accounts.complete_idempotent_request(
                 taken,
                 %{response_status: 201},
                 opts(ctx.record)
               )
    end
  end

  test "an expired key runs once more, then replays again", ctx do
    # The rerun trips the slug check, so its answer differs from the first.
    body = create_body("Expired #{System.unique_integer([:positive])}", slug())
    assert req(:post, "/api/json/pages", ctx.key, body, "old").status == 201
    backdate(ledger_row("old"), DateTime.add(DateTime.utc_now(), -25, :hour))

    rerun = req(:post, "/api/json/pages", ctx.key, body, "old")
    assert get_resp_header(rerun, "idempotency-replayed") == []

    again = req(:post, "/api/json/pages", ctx.key, body, "old")
    assert get_resp_header(again, "idempotency-replayed") == ["true"]
    assert again.resp_body == rerun.resp_body
  end

  test "the hourly prune deletes an expired row of an unknown status, and no younger one", ctx do
    for {key, hours} <- [{"aged", 25}, {"young", 1}] do
      assert req(:post, "/api/json/pages", ctx.key, create_body(key, slug()), key).status == 201
      row = ledger_row(key)
      NewerReleaseRows.triggered_column!("idempotent_requests", row.id, "status")
      backdate(row, DateTime.add(DateTime.utc_now(), -hours, :hour))
    end

    assert %{failure: 0, discard: 0} =
             AshOban.schedule_and_run_triggers({IdempotentRequest, :prune},
               drain_queues?: true,
               with_recursion: true,
               with_scheduled: true
             )

    assert is_nil(ledger_row("aged"))
    assert ledger_row("young")
  end

  test "a refused request is not kept, so fixing the credential and retrying works" do
    viewer = user(:viewer)
    viewer_key = key(viewer)
    title = "Forbidden #{System.unique_integer([:positive])}"
    body = create_body(title, slug())

    assert req(:post, "/api/json/pages", viewer_key, body, "fixable").status == 403

    refute IdempotentRequest
           |> Ash.Query.filter(key == "fixable")
           |> Ash.read!(authorize?: false)
           |> Enum.any?()
  end

  test "an invalid key is a 400", ctx do
    conn = req(:post, "/api/json/pages", ctx.key, create_body("X", slug()), "has space")
    assert conn.status == 400
    assert [%{"code" => "idempotency_key_invalid"}] = Jason.decode!(conn.resp_body)["errors"]
  end

  # Two keys on one request: picking either would make the guarantee depend on
  # header order.
  test "two Idempotency-Key headers are a 400", ctx do
    conn =
      build_conn()
      |> put_req_header("accept", @accept)
      |> put_req_header("content-type", @accept)
      |> put_req_header("authorization", "Bearer #{ctx.key}")
      |> Plug.Conn.put_req_header("idempotency-key", "one")
      |> Plug.Conn.prepend_req_headers([{"idempotency-key", "two"}])
      |> dispatch(@endpoint, :post, "/api/json/pages", Jason.encode!(create_body("Y", slug())))

    assert conn.status == 400
  end

  test "GraphQL mutations honour it too", ctx do
    title = "GQL #{System.unique_integer([:positive])}"

    payload =
      Jason.encode!(%{
        query: """
        mutation ($input: CreatePageInput!) {
          createPage(input: $input) { result { id } errors { message } }
        }
        """,
        variables: %{input: %{title: title, slug: slug()}}
      })

    send_gql = fn ->
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer #{ctx.key}")
      |> put_req_header("idempotency-key", "gql-1")
      |> post("/gql", payload)
    end

    first = send_gql.()
    second = send_gql.()

    assert second.resp_body == first.resp_body
    assert get_resp_header(second, "idempotency-replayed") == ["true"]
    assert [_one] = pages_titled(title, ctx.admin)
  end
end
