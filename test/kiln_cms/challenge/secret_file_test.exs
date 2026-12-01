defmodule KilnCMS.Challenge.SecretFileTest do
  @moduledoc """
  A human-verification check with its secret in a file, when this node has no
  file descriptor or memory left to read it, is reported as that
  (`{:error, {:overloaded, :no_socket}}`), separately from a secret that is
  missing or can't be read for any other reason
  (`{:error, {:unavailable, :not_configured}}`).

  The first kind is end to end with `:emfile` only: the gate, the check and the
  read are the real ones, in a VM of their own with no descriptors left
  (`KilnCMS.Test.NoDescriptors`). `:enfile` and `:enomem` can't be had safely,
  so for them, as for every other reason, `Challenge.secret_error/1` is tested
  alone. The second kind is end to end for the files a test can make.

  `async: false`: `KilnCMS.ChallengeFixtures.enable!/1` writes node-wide
  config, and the outage window is node-wide too.
  """
  use KilnCMS.DataCase, async: false

  @moduletag timeout: 120_000
  @moduletag :capture_log

  import KilnCMS.ChallengeFixtures
  import KilnCMS.RateLimitHelpers, only: [client_ip: 0]

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.Gate
  alias KilnCMS.Keys
  alias KilnCMS.Test.NoDescriptors

  @form %{challenge: :always}

  setup_all do
    path = path()
    File.write!(path, "file-secret\n")
    on_exit(fn -> File.rm(path) end)

    peer =
      NoDescriptors.start!(
        provider: "fake",
        providers: [KilnCMS.ChallengeFake],
        site_key: "test-site-key",
        secret_key: {:file, %{"path" => path}},
        registration: :always,
        # This VM has no sites to check it against.
        verify_hostname: false
      )

    %{peer: peer, path: path}
  end

  # The directory is shared with every other run on this machine.
  defp path do
    unique = "#{System.pid()}-#{Base.url_encode64(:crypto.strong_rand_bytes(9))}"
    Path.join(System.tmp_dir!(), "kiln-secret-#{unique}")
  end

  defp context(ip),
    do: Map.merge(%{security_request: %{ip: ip, user_agent: nil}}, Challenge.context(:browser))

  describe "a secret file this node has no descriptor left to read" do
    setup %{peer: peer} do
      [{:ok, []}, {%{provider: KilnCMS.ChallengeFake}, []}] =
        NoDescriptors.run(peer, :free, [{Challenge, :clear_outage, []}, {Challenge, :config, []}])

      :ok
    end

    # Makes `calls` with none left. The read before them and the one after
    # show that there were none throughout.
    defp with_none_left(%{peer: peer, path: path}, calls) do
      read = {Keys, :fetch, [:challenge_secret]}
      unread = {{:error, {:unreadable, path, :emfile}}, []}

      assert [^unread | results] = NoDescriptors.run(peer, :full, [read | calls] ++ [read])
      assert {results, [^unread]} = Enum.split(results, -1)
      results
    end

    defp free(%{peer: peer}, calls), do: NoDescriptors.run(peer, :free, calls)

    defp outage?, do: {Challenge, :outage?, []}

    # A sign-in that needs a challenge, from an address that has failed
    # `failures`.
    defp sign_in(vm, token, failures) do
      address = "secret-#{System.unique_integer([:positive])}@example.com"
      ip = client_ip()
      threshold = Challenge.threshold(:account)

      free(
        vm,
        List.duplicate({AccountThrottle, :spend_free_attempt, [address, threshold]}, threshold)
      )

      free(vm, List.duplicate({Gate, :record_sign_in_failure, [context(ip)]}, failures))
      {Gate, :sign_in, [context(ip), address, token]}
    end

    defp register(token), do: {Gate, :registration, [context(client_ip()), token]}

    # What is reported besides what is logged.
    defp decided(reports), do: Enum.reject(reports, &match?({:logged, _text}, &1))

    # With twenty of its sixty seconds left: a failure extends it.
    defp open_window(vm) do
      [{now, _}] = free(vm, [{System, :monotonic_time, [:millisecond]}])
      until = now + 20_000
      key = {Challenge, :outage_until}
      free(vm, [{:persistent_term, :put, [key, until]}])
      {{:persistent_term, :get, [key]}, until}
    end

    test "refuses a sign-in whatever its address has failed, and opens nothing", vm do
      closed_after = Challenge.threshold(:ip_closed_after)

      for failures <- [0, closed_after - 1, closed_after] do
        attempt = sign_in(vm, "pass", failures)

        assert [{{:refuse, :unavailable}, reports}, {false, []}] =
                 with_none_left(vm, [attempt, outage?()])

        assert decided(reports) == [checked: :no_socket, decided: :overloaded]
      end
    end

    test "refuses a registration, and opens nothing", vm do
      assert [{{:refuse, :unavailable}, reports}, {false, []}] =
               with_none_left(vm, [register("pass"), outage?()])

      assert decided(reports) == [checked: :no_socket, decided: :overloaded]
    end

    test "holds a form submission, and opens nothing", vm do
      assert [{{:accept, :unavailable}, reports}, {false, []}] =
               with_none_left(vm, [{Gate, :form, [@form, "pass"]}, outage?()])

      assert decided(reports) == [checked: :no_socket, decided: :unavailable]
    end

    test "with the window open: decided like no token, and never extends it", vm do
      closed_after = Challenge.threshold(:ip_closed_after)

      for {failures, verdict, decision} <- [
            {closed_after - 1, :ok, :fail_open},
            {closed_after, {:refuse, :unavailable}, :fail_closed}
          ] do
        tokenless = sign_in(vm, nil, failures)
        attempt = sign_in(vm, "pass", failures)
        {window_end, until} = open_window(vm)

        assert [{^verdict, without}, {^verdict, with_token}, {^until, []}] =
                 with_none_left(vm, [tokenless, attempt, window_end])

        assert decided(without) == [checked: :missing, decided: decision]
        assert decided(with_token) == [checked: :no_socket, decided: decision]
      end

      {window_end, until} = open_window(vm)

      assert [{:ok, reports}, {{:accept, :unavailable}, _held}, {^until, []}] =
               with_none_left(vm, [register("pass"), {Gate, :form, [@form, "pass"]}, window_end])

      assert decided(reports) == [checked: :no_socket, decided: :fail_open]
    end

    test "is logged as that, with nothing of the secret, its file or the attempt", vm do
      for logged <- [:challenge_overloaded_logged, :challenge_secret_refused_logged] do
        free(vm, [{KilnCMS.Accounts.ThrottleStore.Local, :set, [logged, :timer.minutes(1), 0]}])
      end

      assert [{_verdict, reports}] = with_none_left(vm, [register("pass")])
      assert [text] = for({:logged, text} <- reports, do: text)

      assert text =~ "could not run on this node (no_socket)"
      assert text =~ "or to read the secret key's file"
      refute text =~ "could not use its secret key"

      for private <- [vm.path, Path.basename(vm.path), "file-secret", "emfile", "\"pass\""],
          do: refute(text =~ private)
    end

    test "needs nothing cleared once there are descriptors again", vm do
      assert [{{:refuse, :unavailable}, _reports}] = with_none_left(vm, [register("pass")])
      attempt = sign_in(vm, "pass", 0)

      assert [{:ok, registered}, {:ok, signed_in}, {{:refuse, :failed}, _}] =
               free(vm, [register("pass"), attempt, register("fail")])

      assert decided(registered) == [checked: :passed, decided: :passed]
      assert decided(signed_in) == [checked: :passed, decided: :passed]
    end

    # The same VM and calls, and the other kind of error.
    test "and one that isn't there, for comparison: it still opens the window", vm do
      [{config, _}] = free(vm, [{Application, :get_env, [:kiln_cms, Challenge]}])
      missing = Keyword.put(config, :secret_key, {:file, %{"path" => vm.path <> "-missing"}})
      configure = &{Application, :put_env, [:kiln_cms, Challenge, &1]}

      assert [{:ok, _}, {:ok, reports}, {true, _}, {:ok, _}] =
               free(vm, [configure.(missing), register("pass"), outage?(), configure.(config)])

      assert decided(reports) == [checked: :not_configured, decided: :fail_open]
    end
  end

  describe "a secret file that can't be used for any other reason" do
    setup do
      pin_windows!([:account, :ip, :registration])
      path = path()
      on_exit(fn -> File.rm_rf(path) end)
      %{made: path}
    end

    for {what, error} <- [
          {"is missing", {:unreadable, :enoent}},
          {"is a directory", {:unreadable, :eisdir}},
          {"is in something that is no directory", {:unreadable, :enotdir}},
          {"is empty", :empty}
        ] do
      test "because it #{what}: still opens the window", %{made: path} do
        file = make(unquote(error), path)
        assert_read(unquote(error), file)

        for attempt <- [&attempt_sign_in/0, &attempt_registration/0] do
          enable!(registration: :always, secret_key: {:file, %{"path" => file}})

          assert Challenge.verify(Challenge.config(), "pass", :form) ==
                   {:error, {:unavailable, :not_configured}}

          refute Challenge.outage?()
          assert attempt.() == :ok
          assert Challenge.outage?()
          refute_received {:challenge_verify, _token, _opts}
        end
      end
    end

    defp make({:unreadable, :enoent}, path), do: path

    defp make({:unreadable, :eisdir}, path) do
      File.mkdir!(path)
      path
    end

    defp make({:unreadable, :enotdir}, path) do
      File.write!(path, "file-secret")
      Path.join(path, "secret")
    end

    defp make(:empty, path) do
      File.write!(path, " \n")
      path
    end

    defp assert_read({:unreadable, posix}, file),
      do:
        assert(
          Keys.Providers.File.fetch(%{"path" => file}) == {:error, {:unreadable, file, posix}}
        )

    defp assert_read(:empty, file),
      do: assert(Keys.Providers.File.fetch(%{"path" => file}) == {:ok, " \n"})

    defp attempt_sign_in do
      address = "secret-#{System.unique_integer([:positive])}@example.com"
      threshold = Challenge.threshold(:account)
      for _ <- 1..threshold, do: AccountThrottle.spend_free_attempt(address, threshold)
      Gate.sign_in(context(client_ip()), address, "pass")
    end

    defp attempt_registration, do: Gate.registration(context(client_ip()), "pass")
  end

  describe "why a secret couldn't be read" do
    for posix <- [:emfile, :enfile, :enomem] do
      test "#{inspect(posix)} is this node having nothing left" do
        assert Challenge.secret_error({:unreadable, "/run/secrets/key", unquote(posix)}) ==
                 {:error, {:overloaded, :no_socket}}
      end
    end

    test "any other reason is about the secret" do
      reasons =
        for posix <- [
              :enoent,
              :eacces,
              :eisdir,
              :eio,
              :enotdir,
              :eperm,
              :eloop,
              :enametoolong,
              :estale,
              # Reasons a connection has for this node having nothing left.
              :system_limit,
              :enobufs,
              :eaddrnotavail,
              {:shutdown, :emfile},
              "emfile"
            ],
            do: {:unreadable, "/run/secrets/key", posix}

      others = [
        :no_key,
        :no_path_configured,
        :not_configured,
        {:env_var_unset, "CHALLENGE_SECRET_KEY"},
        {:invalid_key_source, {:database, %{}}},
        # The same reasons anywhere else.
        :emfile,
        {:unreadable, "emfile", :enoent},
        {:unreadable, :emfile},
        {:unreadable, :emfile, :enoent},
        {:invalid_key_source, :emfile},
        {:other, "/run/secrets/key", :emfile}
      ]

      for reason <- reasons ++ others do
        assert {reason, Challenge.secret_error(reason)} ==
                 {reason, {:error, {:unavailable, :not_configured}}}
      end
    end
  end
end
