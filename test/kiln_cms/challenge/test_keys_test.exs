defmodule KilnCMS.Challenge.TestKeysTest do
  @moduledoc """
  Cloudflare's published Turnstile test keys on a development machine
  (#2499): accepted only under `test_keys: true` in a `:dev` or `:test` build,
  with the built-in Turnstile provider and both test keys — and refused, as
  in production, whenever any of that does not hold.

  The network is a `Req.Test` stub that answers as Cloudflare documents its
  test secrets: a pass solved on `example.com` with no action.

  `async: false`: `KilnCMS.ChallengeFixtures.enable!/1` and the
  `:compile_env` changes here write node-wide application env.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import KilnCMS.ChallengeFixtures

  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.Providers.Turnstile

  @moduletag :capture_log

  @site_key "1x00000000000000000000AA"
  @passes "1x0000000000000000000000000000000AA"
  @fails "2x0000000000000000000000000000000AA"
  @spent "3x0000000000000000000000000000000AA"

  setup do
    compile_env = Application.fetch_env(:kiln_cms, :compile_env)

    on_exit(fn ->
      case compile_env do
        {:ok, env} -> Application.put_env(:kiln_cms, :compile_env, env)
        :error -> Application.delete_env(:kiln_cms, :compile_env)
      end
    end)

    test_keys!()
    cloudflare()
    :ok
  end

  # Turnstile with Cloudflare's always-passing test keys and the flag on,
  # merged over `enable!/1`'s defaults; `secret` replaces the test secret.
  defp test_keys!(opts \\ [], secret \\ @passes) do
    enable!(
      Keyword.merge(
        [provider: "turnstile", providers: [], site_key: @site_key, test_keys: true],
        opts
      )
    )

    System.put_env(secret_var(), secret)
  end

  # Siteverify as Cloudflare answers its test secrets: the always-passing one
  # reports `example.com` and no action, the always-failing one refuses the
  # token, the third calls it spent. Any other secret is answered like the first.
  defp cloudflare do
    Req.Test.stub(Challenge, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      answer =
        case URI.decode_query(body)["secret"] do
          @passes -> %{"success" => true, "hostname" => "example.com", "error-codes" => []}
          @fails -> %{"success" => false, "error-codes" => ["invalid-input-response"]}
          @spent -> %{"success" => false, "error-codes" => ["timeout-or-duplicate"]}
          _other -> %{"success" => true, "hostname" => "example.com"}
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(answer))
    end)
  end

  # Siteverify answering `answer` whatever the secret.
  defp answer(answer) do
    Req.Test.stub(Challenge, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(answer))
    end)
  end

  # What `KilnCMS.Challenge.Gate` passes: this deployment's hosts.
  defp verify(action \\ :sign_in, token \\ "XXXX.DUMMY.TOKEN.XXXX") do
    Challenge.verify(Challenge.config(), token, action, hostname?: &Challenge.hostname_allowed?/1)
  end

  describe "with the flag, the built-in Turnstile and both test keys" do
    test "a test-key pass is accepted for every action" do
      for action <- [:sign_in, :register, :form] do
        assert verify(action) == :ok, "#{action}"
      end
    end

    test "says so once per node, at the first such verification" do
      first = capture_log(fn -> assert verify() == :ok end)
      assert first =~ "using Cloudflare's test keys"

      refute capture_log(fn -> assert verify() == :ok end) =~ "test keys"
    end

    test "the always-failing and the spent-token secrets still refuse" do
      test_keys!([], @fails)
      assert verify() == {:error, :invalid}

      test_keys!([], @spent)
      assert verify() == {:error, :expired}
    end

    test "an answer naming a different action is still refused" do
      # Cloudflare's test secret never names one; the core's comparison still
      # stands for an answer that does.
      answer(%{"success" => true, "hostname" => "example.com", "action" => "register"})

      assert verify(:sign_in) == {:error, :action_mismatch}
      assert verify(:register) == :ok
    end

    test "only example.com stands in for this deployment's hosts" do
      answer(%{"success" => true, "hostname" => "localhost"})

      assert verify() == {:error, :hostname_mismatch}
    end
  end

  describe "refused as in production" do
    test "a :prod build ignores the flag" do
      Application.put_env(:kiln_cms, :compile_env, :prod)
      assert verify() == {:error, :action_mismatch}

      # With an action, the hostname must be this deployment's again.
      answer(%{"success" => true, "hostname" => "example.com", "action" => "sign_in"})
      assert verify() == {:error, :hostname_mismatch}
    end

    test "a build that never recorded its env ignores the flag" do
      Application.delete_env(:kiln_cms, :compile_env)
      assert verify() == {:error, :action_mismatch}
    end

    test "a site key that is not a test key" do
      test_keys!(site_key: "0x4AAAAAAAreal-site-key")
      assert verify() == {:error, :action_mismatch}
    end

    test "the test site key with a secret that is not a test secret" do
      test_keys!([], "a-real-secret")
      assert verify() == {:error, :action_mismatch}
    end

    test "a flag that is not the boolean true" do
      for flag <- ["true", 1, :yes, false] do
        test_keys!(test_keys: flag)
        assert verify() == {:error, :action_mismatch}, inspect(flag)
      end
    end

    test "without the flag" do
      test_keys!(test_keys: nil)
      assert verify() == {:error, :action_mismatch}
    end

    test "another provider with the test keys is never told" do
      enable!(providers: [KilnCMS.ChallengeFake], site_key: @site_key, test_keys: true)
      System.put_env(secret_var(), @passes)

      assert Challenge.verify(Challenge.config(), "host:example.com", :sign_in,
               hostname?: &Challenge.hostname_allowed?/1
             ) == {:error, :hostname_mismatch}

      assert_received {:challenge_verify, "host:example.com", opts}
      refute Keyword.has_key?(opts, :test_keys)
    end
  end

  describe "Turnstile's test-key predicates" do
    test "know Cloudflare's published keys and nothing else" do
      for key <- ~w(1x00000000000000000000AA 2x00000000000000000000AB 1x00000000000000000000BB
                    2x00000000000000000000BB 3x00000000000000000000FF) do
        assert Turnstile.test_site_key?(key), key
      end

      for secret <- [@passes, @fails, @spent], do: assert(Turnstile.test_secret?(secret))

      for other <- [nil, "", "0x4AAAAAAA", @passes <> " ", String.downcase(@site_key), @passes] do
        refute Turnstile.test_site_key?(other), inspect(other)
      end

      refute Turnstile.test_secret?(@site_key)
      refute Turnstile.test_secret?(nil)
    end
  end

  describe "the boot warning" do
    test "a :prod build with the flag set says it is ignored" do
      Application.put_env(:kiln_cms, :compile_env, :prod)
      assert Challenge.test_keys_boot_warning() =~ "is ignored"

      test_keys!(test_keys: "true")
      assert Challenge.test_keys_boot_warning() =~ "is ignored"
    end

    test "nothing in :dev or :test, or without the flag" do
      for env <- [:dev, :test] do
        Application.put_env(:kiln_cms, :compile_env, env)
        assert Challenge.test_keys_boot_warning() == nil
      end

      Application.put_env(:kiln_cms, :compile_env, :prod)
      test_keys!(test_keys: nil)
      assert Challenge.test_keys_boot_warning() == nil
    end
  end

  test "only config/dev.exs sets the flag" do
    root = Path.expand("../../..", __DIR__)

    setting =
      [
        "config/**/*.exs",
        "projects/*/project.exs",
        "projects/*/config/**/*.exs"
      ]
      |> Enum.flat_map(&Path.wildcard(Path.join(root, &1)))
      |> Enum.filter(&(File.read!(&1) =~ "test_keys"))
      |> Enum.map(&Path.relative_to(&1, root))

    assert setting == ["config/dev.exs"]
  end
end
