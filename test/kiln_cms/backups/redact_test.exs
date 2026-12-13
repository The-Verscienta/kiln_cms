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

    test "cut to max after redacting" do
      assert String.length(Redact.term({:x, String.duplicate("y", 10_000)}, 50)) == 50
    end
  end
end
