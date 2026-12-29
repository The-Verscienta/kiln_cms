defmodule KilnCMS.FetchErrorTest do
  use ExUnit.Case, async: true

  alias KilnCMS.FetchError
  alias KilnCMS.LoopbackReceiver

  doctest FetchError

  @sentinel "S3NTINEL"

  describe "a transport error" do
    test "reads as its inspect/1 when its reason is an atom or a TLS alert" do
      for module <- [Req.TransportError, Mint.TransportError],
          reason <- [
            :timeout,
            :closed,
            :nxdomain,
            {:shutdown, :closed},
            {:tls_alert, {:unknown_ca, ~c"TLS client: In state certify ... Unknown CA\n"}}
          ] do
        error = struct(module, reason: reason)
        assert FetchError.describe(error) == inspect(error)
        assert FetchError.strip(error) == error
      end
    end

    test "loses any other reason but its tag" do
      assert FetchError.strip(%Req.TransportError{reason: {:other, @sentinel}}) ==
               %Req.TransportError{reason: :other}

      assert FetchError.strip(%Req.TransportError{reason: @sentinel}) ==
               %Req.TransportError{reason: :unnamed_error}
    end
  end

  describe "a request the client refuses" do
    # The client's own errors, not copies of them: a later version may word
    # them otherwise.
    test "is named without its path, query or header" do
      url = LoopbackReceiver.start()

      refused = [
        [url: url <> "/hook/#{@sentinel} x"],
        [url: url <> "/hook/#{@sentinel}/é"],
        [url: url <> "/hook/#{@sentinel}|x"],
        [url: url <> "/hook/%zz#{@sentinel}"],
        [url: url <> "/hook?token={#{@sentinel}}"],
        [url: url <> "/", headers: [{"authorization", "Bearer #{@sentinel}\n"}]],
        [url: url <> "/", headers: [{"authorization", "Bearer #{@sentinel}\r"}]],
        [url: url <> "/", headers: [{"x #{@sentinel}", "a"}]]
      ]

      for options <- refused do
        assert {:error, %Req.HTTPError{} = error} =
                 Req.request([retry: false] ++ options)

        assert String.downcase(inspect(error)) =~ String.downcase(@sentinel)

        for text <- [
              FetchError.describe(error),
              FetchError.message(error),
              inspect(FetchError.strip(error)),
              Exception.message(FetchError.strip(error))
            ] do
          refute String.downcase(text) =~ String.downcase(@sentinel)
          assert text =~ "invalid_"
        end
      end

      refute_received {:received, _request}
    end

    test "as Finch and Mint word it" do
      for reason <- [
            {:invalid_request_target, @sentinel},
            {:invalid_header_value, "authorization", @sentinel}
          ],
          error <- [
            %Finch.HTTPError{module: Mint.HTTP1, reason: reason},
            %Mint.HTTPError{module: Mint.HTTP2, reason: reason},
            %Finch.Error{reason: reason}
          ] do
        assert FetchError.describe(error) =~ "invalid_"
        assert is_binary(FetchError.message(error))
        refute FetchError.describe(error) =~ @sentinel
        refute FetchError.message(error) =~ @sentinel
      end
    end
  end

  test "anything else is a tag, a status or a module" do
    assert FetchError.strip(:witness_dir_not_configured) == :witness_dir_not_configured
    assert FetchError.strip({:http_status, 402, %{"m" => @sentinel}}) == {:http_status, 402}
    assert FetchError.strip({:http_error, 403, %{body: @sentinel}}) == {:http_error, 403}
    assert FetchError.strip({:not_created, 202}) == {:not_created, 202}
    assert FetchError.strip({:not_created, @sentinel}) == :not_created
    assert FetchError.strip({:wrong_size, 7}) == {:wrong_size, 7}

    assert FetchError.strip({:unconfirmed_copy, {:wrong_size, 7}}) ==
             {:unconfirmed_copy, {:wrong_size, 7}}

    assert FetchError.strip({:rate_limited, 7}) == {:rate_limited, 7}
    assert FetchError.strip({:quota, 7}) == :quota
    assert FetchError.strip({:tag, @sentinel}) == :tag
    assert FetchError.strip(@sentinel) == :unnamed_error
    assert FetchError.strip([@sentinel]) == :unnamed_error
    assert FetchError.strip(%{a: @sentinel}) == :unnamed_error
    assert FetchError.strip({}) == :unnamed_error
    assert FetchError.strip(%ArgumentError{message: @sentinel}) == ArgumentError

    assert FetchError.strip(%File.Error{reason: :enospc, path: @sentinel}) ==
             {File.Error, :enospc}
  end

  test "a tagged reason keeps what is kept of the reason" do
    for {reason, kept} <- [
          {{:site_storage, :unavailable}, {:site_storage, :unavailable}},
          {{:store_failed, {:http_error, 503, %{body: @sentinel}}},
           {:store_failed, {:http_error, 503}}},
          {{:error, {:invalid_request_target, @sentinel}}, {:error, :invalid_request_target}},
          {{:part_crashed, {%ArgumentError{message: @sentinel}, [{@sentinel, :f, 1, []}]}},
           {:part_crashed, ArgumentError}},
          {{:timeout, {GenServer, :call, [@sentinel]}}, {:timeout, GenServer}},
          {{:tag, [@sentinel]}, :tag},
          {{:tag, %{a: @sentinel}}, :tag},
          {{@sentinel, :tag}, :unnamed_error}
        ] do
      assert FetchError.strip(reason) == kept
      refute FetchError.describe(reason) =~ @sentinel
    end
  end

  test "crash/2 names what was raised, thrown or exited with" do
    client = %Req.HTTPError{protocol: :http1, reason: {:invalid_header_value, "a", @sentinel}}

    assert FetchError.crash(:error, client) =~ "invalid_header_value"
    assert FetchError.crash(:error, %RuntimeError{message: @sentinel}) == "RuntimeError"
    assert FetchError.crash(:error, {:badmatch, @sentinel}) == "MatchError"
    assert FetchError.crash(:exit, :gone) == "exit: :gone"
    assert FetchError.crash(:exit, {client, [{@sentinel, :f, 1, []}]}) =~ "exit: %Req.HTTPError{"
    assert FetchError.crash(:throw, {:no, @sentinel}) == "throw: :no"

    for kind <- [:error, :exit, :throw],
        reason <- [client, {client, []}, @sentinel, {:no, @sentinel}, [@sentinel]] do
      refute FetchError.crash(kind, reason) =~ @sentinel
    end
  end

  test "crash_message/2 quotes an exception on one short line" do
    assert FetchError.crash_message(:error, %RuntimeError{message: "a\n  b"}) == "a b"
    assert FetchError.crash_message(:exit, :gone) == "exit: :gone"
    assert FetchError.crash_message(:throw, {:no, "why"}) == ~s(throw: {:no, "why"})

    long = FetchError.crash_message(:error, %RuntimeError{message: String.duplicate("a", 5_000)})
    assert String.length(long) == 300
    assert String.ends_with?(long, "…")
  end

  test "crash_message/2 never quotes a client's error, nor what holds one" do
    client = %Req.HTTPError{protocol: :http1, reason: {:invalid_request_target, @sentinel}}

    for kind <- [:error, :exit, :throw],
        reason <- [
          client,
          {client, []},
          {:badmatch, {:error, client}},
          %MatchError{term: {:error, client}},
          %{answers: [{:a, 1} | client]}
        ] do
      said = FetchError.crash_message(kind, reason)
      refute said =~ @sentinel
      assert said == FetchError.crash(kind, reason)
    end
  end

  test "strip_client/1 leaves an error that is not a client's alone" do
    assert FetchError.strip_client({:tag, "text"}) == {:tag, "text"}
    assert FetchError.strip_client(%ArgumentError{message: "m"}) == %ArgumentError{message: "m"}

    assert FetchError.strip_client(%Req.HTTPError{protocol: :http1, reason: {:a, @sentinel}}) ==
             %Req.HTTPError{protocol: :http1, reason: :a}
  end

  test "strip_result/1 leaves a success alone" do
    assert FetchError.strip_result({:ok, @sentinel}) == {:ok, @sentinel}
    assert FetchError.strip_result({:error, {:a, @sentinel}}) == {:error, :a}
  end
end
