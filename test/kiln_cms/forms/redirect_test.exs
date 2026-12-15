defmodule KilnCMS.Forms.RedirectTest do
  @moduledoc """
  The one checker a form's redirect passes on save and again before every
  redirect (#2264), as pure rules: what a redirect may look like, and what an
  allowed origin may look like. `RedirectSaveTest` and `RedirectResultTest`
  cover what it does with a site's list and its organization.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Forms.Redirect

  defp local!(value) do
    assert {:ok, {:local, path}} = Redirect.parse(value)
    path
  end

  defp absolute!(value) do
    assert {:ok, {:absolute, parts}} = Redirect.parse(value)
    parts
  end

  describe "parse/1 — local paths" do
    for path <- [
          "/",
          "/thanks",
          "/thanks/",
          "/fr/merci",
          "/thanks?from=form&x=1",
          "/thanks?next=/a/b",
          "/thanks#details",
          "/thanks?x=1#details",
          "/Thank%20you",
          "/gr%C3%A0cies",
          "/a;v=1/b,c",
          "/forms/other"
        ] do
      @path path
      test "accepts #{path} unchanged, and Phoenix will redirect to it" do
        assert local!(@path) == @path

        # `redirect/2` raises on a path it refuses: after an entry is saved,
        # that would be a 500.
        conn = Phoenix.Controller.redirect(Plug.Test.conn(:post, "/"), to: @path)
        assert Plug.Conn.get_resp_header(conn, "location") == [@path]
      end
    end

    test "trims first" do
      assert local!("  /thanks\n") == "/thanks"
    end

    test "decodes once only: a doubly encoded dot segment stays as it is" do
      assert local!("/%252e%252e/x") == "/%252e%252e/x"
      assert local!("/a%252fb") == "/a%252fb"
    end

    for {label, value} <- [
          {"a protocol-relative URL", "//evil.example"},
          {"a protocol-relative URL with a path", "//evil.example/x"},
          {"three slashes", "///evil.example"},
          {"a double slash later in the path", "/fr//evil.example"},
          {"a backslash host", "/\\evil.example"},
          {"a backslash later on", "/a\\b"},
          {"two backslashes", "\\\\evil.example"},
          {"a tab", "/\t/evil.example"},
          {"a newline", "/a\nb"},
          {"a carriage return", "/a\r\nLocation: x"},
          {"a null byte", "/a\0b"},
          {"a delete character", "/a\d"},
          {"a C1 control character", "/a\u0085b"},
          {"a space", "/a b"},
          {"a no-break space", "/a b"},
          {"a double quote", "/a\"b"},
          {"a single quote", "/a'b"},
          {"an angle bracket", "/a<b"},
          {"a closing angle bracket", "/a>b"},
          {"a letter outside ASCII", "/gràcies"},
          {"text that isn't UTF-8", <<"/a", 0xFF>>},
          {"an encoded slash", "/%2Fevil.example"},
          {"an encoded slash in lowercase", "/%2fevil.example"},
          {"an encoded slash in the query", "/x?y=%2F%2Fevil.example"},
          {"an encoded backslash", "/%5Cevil.example"},
          {"an encoded backslash in the fragment", "/x#%5c"},
          {"an encoded tab", "/%09/evil.example"},
          {"an encoded newline", "/a%0Ab"},
          {"an encoded carriage return", "/a%0d%0aX:1"},
          {"an encoded null byte", "/a%00b"},
          {"an encoded delete character", "/a%7Fb"},
          {"an encoded C1 control character", "/a%C2%85b"},
          {"a bare percent sign", "/100%"},
          {"a short escape", "/a%2"},
          {"an escape that isn't hexadecimal", "/a%zz"},
          {"an escape that isn't UTF-8", "/a%FFb"},
          {"a dot segment", "/./a"},
          {"a parent segment", "/a/../b"},
          {"a trailing parent segment", "/a/.."},
          {"an encoded dot segment", "/%2e/a"},
          {"an encoded parent segment", "/a/%2e%2E/b"},
          {"a half-encoded parent segment", "/a/.%2e/b"},
          {"the other half-encoded parent segment", "/a/%2e./b"},
          {"square brackets", "/a[0]"}
        ] do
      @value value
      test "refuses #{label}" do
        assert {:error, :invalid} = Redirect.parse(@value)
      end
    end
  end

  describe "parse/1 — what isn't a redirect" do
    for value <- [
          "",
          "   ",
          "#top",
          "thanks",
          "./thanks",
          "../thanks",
          "?x=1",
          "mailto:a@example.com",
          "tel:123",
          "javascript:alert(1)",
          "JaVaScRiPt:alert(1)",
          "data:text/html,x",
          "ftp://a.example/x",
          "ws://a.example/x",
          "wss://a.example/x",
          "a.example/x",
          "https:a.example",
          "https:/a.example",
          "https:///a.example",
          "https://"
        ] do
      @value value
      test "refuses #{inspect(value)}" do
        assert {:error, :invalid} = Redirect.parse(@value)
      end
    end

    test "refuses anything that isn't text" do
      for value <- [nil, 1, :a, [], %{}, {:local, "/"}] do
        assert {:error, :invalid} = Redirect.parse(value)
      end
    end

    test "allows 2,048 bytes and no more" do
      longest = "/" <> String.duplicate("a", 2047)
      assert local!(longest) == longest
      assert {:error, :invalid} = Redirect.parse(longest <> "a")
    end
  end

  describe "parse/1 — full addresses" do
    test "gives the exact origin, the address in one form, and its local part" do
      assert absolute!("HTTPS://Partner.Example:443/Thanks?a=B#C") == %{
               origin: "https://partner.example",
               url: "https://partner.example/Thanks?a=B#C",
               local: "/Thanks?a=B#C"
             }

      assert absolute!("https://partner.example").local == "/"
      assert absolute!("https://partner.example?x=1").local == "/?x=1"
      assert absolute!("https://partner.example#x").local == "/#x"
    end

    test "a missing port is the scheme's own, and any other port is another origin" do
      assert absolute!("https://a.example/x").origin == "https://a.example"
      assert absolute!("https://a.example:443/x").origin == "https://a.example"
      assert absolute!("https://a.example:8443/x").origin == "https://a.example:8443"
      assert absolute!("https://a.example:80/x").origin == "https://a.example:80"
      assert absolute!("http://localhost:80/x").origin == "http://localhost"
      assert absolute!("http://localhost:443/x").origin == "http://localhost:443"
    end

    test "keeps a // path in the local part, for the caller to refuse" do
      assert absolute!("https://own.example//other").local == "//other"
    end

    test "takes a canonical IPv4 address and a Punycode name" do
      assert absolute!("https://192.0.2.10/x").origin == "https://192.0.2.10"
      assert absolute!("https://xn--exmple-cua.com/x").origin == "https://xn--exmple-cua.com"
    end

    test "takes plain HTTP for the three local hosts" do
      # `allow_local_http` is on in test, as in development. `RedirectSaveTest`
      # covers it being off.
      assert absolute!("http://localhost:4000/x").origin == "http://localhost:4000"
      assert absolute!("http://127.0.0.1:4000/x").origin == "http://127.0.0.1:4000"
      assert absolute!("http://[::1]:4000/x").origin == "http://[::1]:4000"
    end

    for value <- [
          "http://a.example/x",
          "http://localhost.evil.example/x",
          "http://notlocalhost/x",
          "http://127.0.0.2/x",
          "http://127.0.0.1.evil.example/x"
        ] do
      @value value
      test "requires HTTPS: refuses #{value}" do
        assert {:error, :https_required} = Redirect.parse(@value)
      end
    end

    for {label, value} <- [
          {"a bare @", "https://@host"},
          {"a bare @ with a path", "https://@host/x"},
          {"a username", "https://user@host/x"},
          {"a username that looks like a site", "https://good.example@evil.example/x"},
          {"a username and password", "https://user:pw@host/x"},
          {"an encoded @ in the host", "https://good.example%40evil.example/x"},
          {"an empty port", "https://host:"},
          {"an empty port with a path", "https://host:/"},
          {"an empty port with a query", "https://host:?x"},
          {"port zero", "https://host:0/x"},
          {"a port past 65535", "https://host:65536/x"},
          {"a long port", "https://host:000443/x"},
          {"a port with a leading zero", "https://host:0443/x"},
          {"a port that isn't a number", "https://host:x/x"},
          {"a negative port", "https://host:-1/x"},
          {"a port with a sign", "https://host:+443/x"},
          {"two ports", "https://host:443:8443/x"},
          {"no host before the port", "https://:443/x"},
          {"a trailing dot", "https://host./x"},
          {"a trailing dot before the port", "https://a.example.:443/x"},
          {"an empty label", "https://a..example/x"},
          {"a label that starts with a hyphen", "https://-a.example/x"},
          {"a label that ends with a hyphen", "https://a-.example/x"},
          {"a label over 63 characters", "https://#{String.duplicate("a", 64)}.example/x"},
          {"a Punycode label with nothing in it", "https://xn--.example/x"},
          {"an underscore", "https://a_b.example/x"},
          {"a wildcard", "https://*.example/x"},
          {"a name outside ASCII", "https://exämple.com/x"},
          {"a full-width dot", "https://a。example/x"},
          {"an encoded host", "https://ex%61mple.com/x"},
          {"an encoded dot in the host", "https://a%2eexample/x"},
          {"a backslash after the host", "https://good.example\\@evil.example/x"},
          {"a backslash instead of slashes", "https:\\\\evil.example"},
          {"an IPv4 address with two parts", "https://127.1/x"},
          {"a hexadecimal IPv4 address", "https://0x7f.0.0.1/x"},
          {"a decimal IPv4 address", "https://2130706433/x"},
          {"an octal IPv4 address", "https://0177.0.0.1/x"},
          {"an IPv4 address out of range", "https://256.0.0.1/x"},
          {"a name whose last label is a number", "https://evil.example.1/x"},
          {"a name whose last label is hexadecimal", "https://evil.example.0x1/x"},
          {"another IPv6 address", "https://[2001:db8::1]/x"},
          {"the long form of [::1]", "http://[0:0:0:0:0:0:0:1]/x"},
          {"an IPv4-mapped IPv6 address", "https://[::ffff:127.0.0.1]/x"},
          {"an unclosed bracket", "https://[::1/x"},
          {"text after the bracket", "https://[::1]evil.example/x"},
          {"a space", "https://a.example/a b"},
          {"a newline", "https://a.example/\nx"},
          {"a quote", "https://a.example/\"x"},
          {"an encoded newline", "https://a.example/%0d%0aX"},
          {"an encoded slash", "https://a.example/%2Fx"},
          {"a parent segment", "https://a.example/../x"},
          {"an encoded parent segment", "https://a.example/a/%2e%2e/x"},
          {"javascript in it", "https://a.example/javascript:x"}
        ] do
      @value value
      test "refuses #{label}" do
        assert {:error, :invalid} = Redirect.parse(@value)
      end
    end
  end

  describe "origin/1" do
    test "takes an exact origin in one form" do
      assert Redirect.origin("HTTPS://A.Example:443") == {:ok, "https://a.example"}
      assert Redirect.origin(" https://a.example:8443 ") == {:ok, "https://a.example:8443"}
      assert Redirect.origin("http://localhost:4000") == {:ok, "http://localhost:4000"}
      assert Redirect.origin("http://127.0.0.1") == {:ok, "http://127.0.0.1"}
    end

    test "refuses everything else" do
      for value <- [
            nil,
            "",
            "*",
            "https://*.a.example",
            "https://a.example/",
            "https://a.example?x",
            "https://a.example#x",
            "https://@a.example",
            "https://a.example:",
            "https://a.example:0",
            "https://a.example:99999",
            "http://a.example",
            "ws://localhost",
            "wss://a.example",
            # `CspOrigins` takes no IPv6 host, so neither does the list.
            "http://[::1]:4000"
          ] do
        assert Redirect.origin(value) == :error, "accepted #{inspect(value)}"
      end
    end
  end

  describe "own_form?/2" do
    test "finds the form's own POST, under any supported prefix or spelling" do
      for path <- [
            "/forms/contact",
            "/forms/contact/",
            "/forms/contact?x=1",
            "/forms/contact#x",
            "/en/forms/contact",
            "/forms/%63ontact",
            "/%66orms/contact",
            "/%65n/forms/contact",
            "/api/forms/contact",
            "/en/api/forms/contact"
          ] do
        assert Redirect.own_form?(path, "contact"), "missed #{path}"
      end
    end

    test "leaves every other path alone" do
      for path <- [
            "/",
            "/forms",
            "/forms/other",
            "/forms/contact-us",
            "/forms/contact/embed",
            "/forms/contact/thanks",
            "/thanks?next=/forms/contact",
            "/thanks#/forms/contact",
            "/zz/forms/contact",
            "/forms/%2563ontact"
          ] do
        refute Redirect.own_form?(path, "contact"), "caught #{path}"
      end
    end
  end

  describe "refresh_header/1" do
    test "is the delay and the address, nothing else" do
      assert Redirect.refresh_header("https://a.example/x?y=1,2;z") ==
               {:ok, "0; url=https://a.example/x?y=1,2;z"}
    end

    test "refuses what could end the header, the address or an attribute" do
      for url <- [
            "https://a.example/\r\nSet-Cookie: x=1",
            "https://a.example/\nx",
            "https://a.example/\0",
            "https://a.example/ x",
            "https://a.example/\"x",
            "https://a.example/'x",
            "https://a.example/<x",
            "'https://a.example/'",
            "/local",
            "javascript:alert(1)",
            nil
          ] do
        assert Redirect.refresh_header(url) == :error, "accepted #{inspect(url)}"
      end
    end
  end

  # After a submission, the address already passed `after_submission/3`, so
  # this refusal is unexpected and worth a log line (#3550). Never the
  # address: it is the admin's, and the log can go anywhere.
  describe "refresh_header/2" do
    import ExUnit.CaptureLog

    test "answers as refresh_header/1 does, and logs nothing when it's used" do
      log =
        capture_log(fn ->
          assert Redirect.refresh_header("https://a.example/x", "form-1") ==
                   {:ok, "0; url=https://a.example/x"}
        end)

      # Only this module's line: capture_log also catches other async tests'
      # warnings (a provenance "stored UNSIGNED" line failed CI shard 2).
      refute log =~ "its redirect was not used"
      refute log =~ "form-1"
    end

    test "logs a refusal with the form's ID and a reason, but not the address" do
      log =
        capture_log(fn ->
          assert Redirect.refresh_header("https://secret.example/ x", "form-1") == :error
        end)

      assert log =~ "form form-1"
      assert log =~ ":not_one_form"
      refute log =~ "secret.example"
    end
  end
end
