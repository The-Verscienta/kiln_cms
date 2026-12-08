defmodule KilnCMS.Mail.SendTimeSuppressionTest do
  @moduledoc """
  `KilnCMS.Mail.DeliveryWorker` checks the suppression lists when it sends,
  not only when the mail is queued (#3446).

  `Mail.enqueue!/2` drops a suppressed recipient, but a hard bounce can be
  recorded while a job waits or retries. Each test queues mail the real way,
  suppresses the address afterwards, and drains the queue:

    * a suppressed address is not mailed, and the job completes (not a
      delivery failure on /editor/mail) with its recipient and message gone;
    * the site's own list counts for that site's mail only, the instance-wide
      one for all mail;
    * no account mail is exempt, as none is at enqueue: a password reset to a
      suppressed address is not sent;
    * a list that cannot be read fails the job, which retries, and nothing is
      sent; on the last attempt the message is dropped.
  """
  use KilnCMS.DataCase, async: true
  use Oban.Testing, repo: KilnCMS.Repo

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias KilnCMS.Accounts.User
  alias KilnCMS.Accounts.User.Senders
  alias KilnCMS.Mail

  @worker "KilnCMS.Mail.DeliveryWorker"

  defp unique, do: System.unique_integer([:positive])

  defp address, do: "send-time-#{unique()}@example.com"

  defp user do
    Ash.Seed.seed!(User, %{
      email: address(),
      name: "Person #{unique()}",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :viewer
    })
  end

  defp mail(to) do
    Swoosh.Email.new()
    |> Swoosh.Email.from({"Kiln", "noreply@example.com"})
    |> Swoosh.Email.to(to)
    |> Swoosh.Email.subject("Hello")
    |> Swoosh.Email.html_body("<p>Hello</p>")
  end

  defp drain, do: KilnCMS.DataCase.drain_oban()

  defp emails do
    Stream.repeatedly(fn ->
      receive do
        {:email, email} -> email
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(&(&1 != nil))
  end

  defp sent_to(address),
    do: Enum.filter(emails(), fn email -> Enum.any?(email.to, &(elem(&1, 1) == address)) end)

  defp job_to!(address) do
    [job] =
      Repo.all(from(j in Oban.Job, where: j.worker == @worker, order_by: j.id))
      |> Enum.filter(&(&1.args["to"] == ["", address]))

    job
  end

  defp row(id), do: Repo.one!(from(j in Oban.Job, where: j.id == ^id))

  defp message_gone?(args),
    do: Enum.all?(~w(to sealed subject html_body text_body), &(not Map.has_key?(args, &1)))

  defp suppress!(address),
    do: {:ok, _} = Mail.suppress_recipient(%{email: address}, actor: Mail.system())

  defp suppress_on_site!(address, org),
    do:
      {:ok, _} =
        Mail.suppress_site_recipient(%{email: address}, tenant: org.id, actor: Mail.system())

  describe "an address suppressed after the job was queued" do
    test "is not mailed; the job completes without its recipient or message" do
      to = address()
      :ok = Mail.enqueue!(mail(to))
      job = job_to!(to)

      suppress!(to)
      drain()

      assert sent_to(to) == []
      done = row(job.id)
      assert done.state == "completed"
      assert message_gone?(done.args)
    end

    test "account mail is skipped the same way" do
      person = user()
      to = to_string(person.email)
      :ok = Mail.enqueue!(mail(to), user_id: person.id)
      job = job_to!(to)

      suppress!(to)
      drain()

      assert sent_to(to) == []
      assert row(job.id).state == "completed"
      assert message_gone?(row(job.id).args)
    end

    test "no account mail is exempt: a password reset is not sent either" do
      person = user()
      to = to_string(person.email)
      Senders.SendPasswordResetEmail.send(person, "tok", [])
      job = job_to!(to)

      suppress!(to)
      drain()

      assert sent_to(to) == []
      assert row(job.id).state == "completed"
    end

    test "is checked case-insensitively" do
      to = address()
      :ok = Mail.enqueue!(mail(to))
      job = job_to!(to)

      suppress!(String.upcase(to))
      drain()

      assert sent_to(to) == []
      assert row(job.id).state == "completed"
    end
  end

  describe "whose list" do
    setup do
      %{site_a: KilnCMS.OrgFixtures.org("sts-a"), site_b: KilnCMS.OrgFixtures.org("sts-b")}
    end

    test "a site's list stops that site's mail, not another site's",
         %{site_a: a, site_b: b} do
      to = address()
      :ok = Mail.enqueue!(mail(to), org_id: a.id)
      :ok = Mail.enqueue!(mail(to), org_id: b.id)

      jobs =
        Repo.all(from(j in Oban.Job, where: j.worker == @worker))
        |> Enum.filter(&(&1.args["to"] == ["", to]))

      job_a = Enum.find(jobs, &(&1.args["org_id"] == a.id))
      job_b = Enum.find(jobs, &(&1.args["org_id"] == b.id))

      suppress_on_site!(to, a)
      drain()

      assert [_one] = sent_to(to)
      assert row(job_a.id).state == "completed"
      assert message_gone?(row(job_a.id).args)
      assert row(job_b.id).state == "completed"
    end

    test "a site's list does not stop account mail", %{site_a: a} do
      to = address()
      :ok = Mail.enqueue!(mail(to))

      suppress_on_site!(to, a)
      drain()

      assert [_one] = sent_to(to)
    end

    test "the instance-wide list stops a site's mail", %{site_a: a} do
      to = address()
      :ok = Mail.enqueue!(mail(to), org_id: a.id)
      job = job_to!(to)

      suppress!(to)
      drain()

      assert sent_to(to) == []
      assert row(job.id).state == "completed"
    end
  end

  test "an address not suppressed is delivered" do
    to = address()
    suppress!(address())
    :ok = Mail.enqueue!(mail(to))
    job = job_to!(to)

    drain()

    assert [_one] = sent_to(to)
    assert row(job.id).state == "completed"
  end

  describe "a list that cannot be read" do
    test "fails the job, which retries, and sends nothing" do
      to = address()
      :ok = Mail.enqueue!(mail(to))
      job = job_to!(to)

      capture_log(fn -> Mail.with_actor(nil, fn -> drain() end) end)

      assert sent_to(to) == []
      failed = row(job.id)
      assert failed.state == "retryable"
      assert [%{"error" => error}] = failed.errors
      assert error =~ "Forbidden"
      # Kept for the retry.
      assert failed.args["to"] == ["", to]
      assert is_binary(failed.args["sealed"])
    end

    test "on the last attempt drops the message as it fails" do
      to = address()
      :ok = Mail.enqueue!(mail(to))
      job = job_to!(to)

      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
        set: [attempt: job.max_attempts - 1]
      )

      capture_log(fn -> Mail.with_actor(nil, fn -> drain() end) end)

      assert sent_to(to) == []
      failed = row(job.id)
      assert failed.state == "discarded"
      assert message_gone?(failed.args)
    end
  end
end

defmodule KilnCMS.Mail.SendTimeSuppressionLogTest do
  @moduledoc """
  The log line of a send-time suppression skip (#3446): the job and the
  reason, never the address.

  `async: false`: the skip logs at info, below the suite's `:warning`, and
  the logger level this test raises is VM-global.
  """
  use KilnCMS.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias KilnCMS.Mail

  test "names the job and the reason, not the address" do
    to = "send-time-log-#{System.unique_integer([:positive])}@example.com"

    :ok =
      Swoosh.Email.new()
      |> Swoosh.Email.from({"Kiln", "noreply@example.com"})
      |> Swoosh.Email.to(to)
      |> Swoosh.Email.subject("Hello")
      |> Swoosh.Email.html_body("<p>Hello</p>")
      |> Mail.enqueue!()

    [job] =
      Repo.all(from(j in Oban.Job, where: j.worker == "KilnCMS.Mail.DeliveryWorker"))
      |> Enum.filter(&(&1.args["to"] == ["", to]))

    {:ok, _} = Mail.suppress_recipient(%{email: to}, actor: Mail.system())

    previous_level = Logger.level()
    Logger.configure(level: :info)

    log =
      try do
        capture_log(fn -> KilnCMS.DataCase.drain_oban() end)
      after
        Logger.configure(level: previous_level)
      end

    # The worker's own line; Oban's job:start/stop lines carry the args.
    assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "not sent"))
    assert line =~ "Mail job #{job.id} not sent: suppressed"
    refute line =~ to
  end
end
