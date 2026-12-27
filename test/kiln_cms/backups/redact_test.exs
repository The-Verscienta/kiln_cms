defmodule KilnCMS.Backups.RedactTest do
  use ExUnit.Case, async: true

  alias KilnCMS.Backups.Redact

  test "removes URL userinfo" do
    assert Redact.text("could not connect to postgres://kiln:hunter2pw@db:5432/app") ==
             "could not connect to postgres://***@db:5432/app"
  end

  test "removes key=value credentials" do
    out = Redact.text("host=db password=hunter2pw user=kiln token=abc123 keep_days=14")

    refute out =~ "hunter2pw"
    refute out =~ "abc123"
    assert out =~ "host=db"
    assert out =~ "user=kiln"
    assert out =~ "keep_days=14"
  end

  test "removes the credentials of an rclone connection-string remote" do
    remote =
      ":s3,provider=AWS,access_key_id=AKIAEXAMPLE1234,secret_access_key=wJalrXUtnFEMIk7MDENG:kiln-backups"

    out = Redact.text(remote)

    refute out =~ "AKIAEXAMPLE1234"
    refute out =~ "wJalrXUtnFEMIk7MDENG"
    assert out =~ "provider=AWS"
  end

  test "consumes a quoted value whole" do
    out = Redact.text(~s(:sftp,host=h,pass='a b,c:d':path))
    refute out =~ "a b"
    refute out =~ "c:d"
  end

  test "removes known env secrets literally, even where no pattern matches" do
    secret = "s3cr3t/with spaces&odd"
    out = Redact.text("pg_dump failed: bad #{secret} here", [{"PGPASSWORD", secret}])
    assert out == "pg_dump failed: bad *** here"
  end

  test "leaves the TLS settings a backup passes readable, by name (#2830)" do
    env = [
      {"PGSSLMODE", "require"},
      {"PGSSLROOTCERT", "/etc/kiln/ca.pem"},
      {"PGPASSWORD", "required"}
    ]

    assert Redact.text("SSL was required; root /etc/kiln/ca.pem", Enum.take(env, 2)) ==
             "SSL was required; root /etc/kiln/ca.pem"

    # The same value under a secret's name is still removed.
    assert Redact.text("SSL was required", env) == "SSL was ***"
  end

  test "skips a secret too short to redact without wrecking ordinary words" do
    assert Redact.text("pg_dump: error", [{"PGPASSWORD", "pg"}]) == "pg_dump: error"
  end

  test "text/3 cuts after redacting, so a secret cannot survive as a fragment" do
    secret = "abcdefghijkl"
    out = Redact.text("xx " <> secret, [{"PGPASSWORD", secret}], 6)
    assert out == "xx ***"
  end

  test "text/3 bounds the work on a huge, keyword-dense input" do
    hostile = String.duplicate("passkeytokensecret", 30_000)

    {micros, out} = :timer.tc(fn -> Redact.text(hostile, [], 100) end)

    assert String.length(out) <= 100
    # Quadratic backtracking over the whole 540 KB would take far longer.
    assert micros < 2_000_000
  end

  test "a non-binary is an empty string" do
    assert Redact.text(nil) == ""
  end

  describe "term/2 (#3842)" do
    test "credential pairs in Elixir's own syntax are blanked" do
      out =
        Redact.term(
          %{
            "password" => "pw-value-1",
            opts: [secret_access_key: "pw-value-2", token: ~c"pw-value-3", host: "db.internal"],
            url: "postgres://u:pw-value-4@db/kiln",
            note: "pass=\"pw-value-5\""
          },
          2_000
        )

      for n <- 1..5, do: refute(out =~ "pw-value-#{n}", out)
      assert out =~ ~S{"password" => "***"}
      assert out =~ ~S{secret_access_key: "***"}
      assert out =~ ~S{token: "***"}
      assert out =~ ~S{host: "db.internal"}
      assert out =~ "postgres://***@db/kiln"
    end

    test "an escaped quote inside the value doesn't end it early" do
      out = Redact.term([password: ~S{a\"bcdefgh-tail}], 500)
      refute out =~ "tail"
    end

    test "a credential of any type is blanked (#3852)" do
      out =
        Redact.term(
          [
            password: <<112, 119, 255, 1>>,
            secret: {:system, "PW_VARIABLE"},
            token: 918_273_645,
            api_key: [~c"part-one", "part-two"],
            auth: %{user: "someone", pin: "pin-value"},
            credentials: fn -> :x end,
            host: "db.internal"
          ],
          2_000
        )

      for leaked <- ["112", "PW_VARIABLE", "918", "part-", "someone", "pin-value", "#Function"],
          do: refute(out =~ leaked, out)

      assert out =~ ~S{password: "***"}
      assert out =~ ~S{secret: "***"}
      assert out =~ ~S{host: "db.internal"}
    end

    test "under string, charlist and tuple names, nested, and in structs (#3852)" do
      out =
        Redact.term(
          {:error,
           %{
             ~c"password" => 11_111,
             {:opts, 1} => [{"PGPASSWORD", 22_222}, {:secret, 33_333, 44_444}],
             uri: URI.parse("https://u:pw-in-uri@host.example/x"),
             error: %RuntimeError{message: "postgres://u:pw-in-msg@db/kiln"}
           }},
          2_000
        )

      for leaked <- ~w(11111 11_111 22222 22_222 33333 33_333 44444 44_444 pw-in-uri pw-in-msg),
          do: refute(out =~ leaked, out)

      assert out =~ "host.example"
    end

    test "nil and booleans under such a name stay: they say what was missing" do
      assert Redact.term([password: nil, token: true], 500) == "[password: nil, token: true]"
    end

    test "a URL whose password runs past what inspect/2 shows is still redacted" do
      out = Redact.term({:bad, "postgres://u:" <> String.duplicate("pw", 400) <> "@db/k"}, 2_000)
      refute out =~ "pwpw"
      assert out =~ "postgres://***@db/k"
      charlist = Redact.term({:bad, ~c"postgres://u:pw-value@db/k"}, 500)
      refute charlist =~ "pw-value"
    end

    test "a charlist inspect/2 prints as numbers is redacted; plain numbers are left" do
      out = Redact.term({:bad, ~c"postgres://ü:pw-value@db/k"}, 500)
      assert out == ~S|{:bad, "postgres://***@db/k"}|
      assert Redact.term([200, 300, 400], 500) == "[200, 300, 400]"
    end

    test "a command's credential option hides the argument after it" do
      out = Redact.term({"tool", ["--password", "pw-value", "--host", "db", "--token"]}, 500)
      assert out == ~S|{"tool", ["--password", "***", "--host", "db", "--token"]}|
    end

    test "an unprintable binary shows its size, not its bytes" do
      url = "postgres://u:pw@db" <> <<255>>
      assert Redact.term({:bad, url}, 500) == ~s|{:bad, "*** (19 bytes)"}|
      assert Redact.term(<<5::3>>, 500) == ~s|"*** (3 bits)"|
    end

    test "a field a struct hides from inspect/2 stays hidden" do
      client = %KilnCMS.Backups.Destination.S3.Client{endpoint: "s3.example", aws: "aws-value"}
      out = Redact.term(client, 500)
      assert out =~ "s3.example"
      refute out =~ "aws-value"
    end

    test "improper lists, deep and huge terms are all rendered, bounded" do
      assert Redact.term([1 | :tail], 500) == "[1 | :tail]"
      refute Redact.term([1 | "https://user:tail-pw@db.example/x"], 500) =~ "tail-pw"
      deep = Enum.reduce(1..100, :x, fn _, acc -> [acc] end)
      assert Redact.term(deep, 500) =~ "[["
      assert String.length(Redact.term(Enum.to_list(1..100_000), 500)) < 200
      assert Redact.term({MapSet.new([:a]), ~D[2026-12-26], 1..3, {}}, 500) =~ "~D[2026-12-26]"
    end

    test "cut to max after redacting" do
      assert String.length(Redact.term({:x, String.duplicate("y", 10_000)}, 50)) == 50
    end
  end
end
