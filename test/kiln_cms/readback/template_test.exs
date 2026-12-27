defmodule KilnCMS.Readback.TemplateTest do
  use ExUnit.Case, async: true

  alias KilnCMS.Readback.Template

  test "takes an https address with its placeholders in the path" do
    for good <- [
          "https://www.example.com/{slug}",
          "https://www.example.com/{locale}/blog/{slug}",
          "https://www.example.com:443/p/{id}.html"
        ],
        do: assert(Template.validate(good) == :ok, good)
  end

  test "refuses anything that could send the request elsewhere" do
    for {bad, message} <- [
          {"http://www.example.com/{slug}", "https://"},
          {"www.example.com/{slug}", "https://"},
          {"https:///{slug}", "host name"},
          {"https://{slug}.example.com/{slug}", "placeholder in the host"},
          {"https://{slug}/{id}", "placeholder in the host"},
          {"https://user:pw@www.example.com/{slug}", "user name"},
          {"https://www.example.com:8443/{slug}", "port"},
          {"https://www.example.com/{slug}?draft=1", "query"},
          {"https://www.example.com/{slug}#top", "fragment"},
          {"https://www.example.com/{title}/{slug}", "valid web address"},
          {"https://www.example.com/a b/{slug}", "valid web address"},
          {"https://www.example.com\\@evil.test/{slug}", "valid web address"},
          {"https://www.example.com/blog", "{slug} or {id}"}
        ] do
      assert {:error, text} = Template.validate(bad), bad
      assert text =~ message, "#{bad}: #{text}"
    end
  end

  test "fills the placeholders in, percent-encoded" do
    values = %{slug: "a/../b?x=1#y", locale: "pt-BR", id: "abc"}

    assert Template.expand("https://e.test/{locale}/{slug}/{id}", values) ==
             {:ok, "https://e.test/pt-BR/a%2F..%2Fb%3Fx%3D1%23y/abc"}

    # A value is not a template.
    assert Template.expand("https://e.test/{slug}", %{slug: "{id}", id: "abc"}) ==
             {:ok, "https://e.test/%7Bid%7D"}
  end

  test "a value that is missing, or would climb out of the path, is no address" do
    for slug <- [nil, "", ".", "..", %Ash.NotLoaded{}],
        do: assert(Template.expand("https://e.test/a/{slug}", %{slug: slug}) == :error)

    # Only what the template asks for has to be there.
    assert Template.expand("https://e.test/{id}", %{id: "abc", slug: nil}) ==
             {:ok, "https://e.test/abc"}
  end
end
