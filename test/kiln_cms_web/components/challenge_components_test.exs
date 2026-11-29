defmodule KilnCMSWeb.ChallengeComponentsTest do
  @moduledoc """
  The line naming the hosts a content blocker would have to allow (#2499):
  rendered hidden beside the fallback line in both widgets, from the
  provider's own `script_src` and `frame_src`, and revealed by the hook only
  when the provider's script never loaded (`assets/test/challenge.test.mjs`).

  `async: false`: `KilnCMS.ChallengeFixtures.enable!/1` writes node-wide config.
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import KilnCMS.ChallengeFixtures
  import Phoenix.LiveViewTest

  alias KilnCMS.Challenge
  alias KilnCMSWeb.ChallengeComponents

  @hint "[data-role='challenge-blocker-hint']"

  # A provider whose frame comes from another host than its script, spelled
  # in capitals there: the hint names both, lowercased.
  defmodule SplitHostProvider do
    @moduledoc false
    use Kiln.Challenge.Provider

    @impl true
    def id, do: "split_host"

    @impl true
    def label, do: "Split host"

    @impl true
    def widget,
      do: %{
        script_url: "https://widget.test/api.js?render=explicit",
        global: "kilnSplitHost",
        render_options: %{},
        action_option: "action"
      }

    @impl true
    def csp_sources,
      do: %{
        script_src: ["https://widget.test"],
        frame_src: ["https://Frames.Widget.TEST/embed/", "https://widget.test"],
        connect_src: []
      }

    @impl true
    def verify(_token, _opts), do: {:error, :invalid}
  end

  defp sign_in_widget do
    state = %{ChallengeComponents.initial(:sign_in, %{}) | shown: true}

    render_component(&ChallengeComponents.challenge_widget/1,
      id: "sign-in",
      state: state,
      name: "user[challenge_token]",
      action: :sign_in
    )
  end

  defp form_widget do
    render_component(&ChallengeComponents.form_challenge/1,
      form: %{challenge: :always},
      id: "form-1"
    )
  end

  defp hint(html) do
    hints = html |> LazyHTML.from_fragment() |> LazyHTML.query(@hint)
    assert Enum.count(hints) == 1, "one hint line in #{html}"
    hints
  end

  defp hint_text(html), do: html |> hint() |> LazyHTML.text() |> String.trim()

  describe "the sign-in widget" do
    test "Turnstile names its one host, hidden, beside the fallback inside the hook" do
      enable!(provider: "turnstile", providers: [])
      html = sign_in_widget()

      assert hint_text(html) == "If you use a content blocker, allow challenges.cloudflare.com."
      assert html |> hint() |> LazyHTML.attribute("hidden") == [""]

      hook = html |> LazyHTML.from_fragment() |> LazyHTML.query("[phx-hook='Challenge']")

      assert hook
             |> LazyHTML.query(
               "[data-role='challenge-fallback'] ~ [data-role='challenge-blocker-hint']"
             )
             |> Enum.count() == 1
    end

    test "reCAPTCHA names both of its hosts, once each" do
      enable!(provider: "recaptcha", providers: [])

      assert hint_text(sign_in_widget()) ==
               "If you use a content blocker, allow www.recaptcha.net, www.gstatic.com."
    end

    test "another provider names its own host" do
      enable!()
      assert hint_text(sign_in_widget()) == "If you use a content blocker, allow challenge.test."
    end

    test "a frame host is named too, lowercased and once" do
      enable!(provider: "split_host", providers: [SplitHostProvider])

      assert hint_text(sign_in_widget()) ==
               "If you use a content blocker, allow widget.test, frames.widget.test."
    end

    test "the no-JavaScript line carries no hint" do
      enable!(provider: "turnstile", providers: [])

      noscript =
        sign_in_widget()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("noscript")
        |> LazyHTML.to_html()

      refute noscript =~ "content blocker"
    end

    test "is translated, keeping the hosts" do
      enable!(provider: "turnstile", providers: [])

      es = Gettext.with_locale(KilnCMSWeb.Gettext, "es", fn -> hint_text(sign_in_widget()) end)
      assert es == "Si usas un bloqueador de contenido, permite challenges.cloudflare.com."

      fr = Gettext.with_locale(KilnCMSWeb.Gettext, "fr", fn -> hint_text(sign_in_widget()) end)
      assert fr == "Si vous utilisez un bloqueur de contenu, autorisez challenges.cloudflare.com."
    end
  end

  describe "a public form's widget" do
    test "names the provider's hosts beside its fallback" do
      enable!(provider: "turnstile", providers: [])
      html = form_widget()

      assert hint_text(html) == "If you use a content blocker, allow challenges.cloudflare.com."

      assert html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("[data-kiln-challenge] [data-role='challenge-blocker-hint']")
             |> Enum.count() == 1

      refute html |> LazyHTML.from_fragment() |> LazyHTML.query("noscript") |> LazyHTML.to_html() =~
               "content blocker"
    end

    test "reCAPTCHA's form widget names both hosts" do
      enable!(provider: "recaptcha", providers: [])

      assert hint_text(form_widget()) ==
               "If you use a content blocker, allow www.recaptcha.net, www.gstatic.com."
    end
  end

  describe "the widget data" do
    test "carries the hosts for the page, never for a headless client" do
      enable!(provider: "recaptcha", providers: [])
      widget = Challenge.widget(Challenge.config(), :form)

      assert widget.blocker_hosts == ["www.recaptcha.net", "www.gstatic.com"]
      refute Map.has_key?(Challenge.headless_widget(widget), :blocker_hosts)
    end
  end
end
