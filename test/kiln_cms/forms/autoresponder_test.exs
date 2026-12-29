defmodule KilnCMS.Forms.AutoresponderTest do
  @moduledoc """
  The submitter confirmation email (#468): eligibility, token rendering, and
  the escaped-subject-vs-plain-body split. End-to-end wiring through
  `KilnCMS.Forms.submit/3` is covered in `KilnCMS.FormsTest`.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.CMS.FormField
  alias KilnCMS.Forms.Autoresponder

  defp email_field(name \\ "email"), do: %FormField{name: name, field_type: :email}
  defp text_field(name), do: %FormField{name: name, field_type: :string}

  defp select_field(name, options),
    do: %FormField{name: name, field_type: :select, options: options}

  describe "eligible?/3" do
    test "false when the autoresponder is off, regardless of fields/data" do
      form = %{autoresponder_enabled: false}
      refute Autoresponder.eligible?(form, %{"email" => "a@b.com"}, [email_field()])
    end

    test "false when the form declares no email field" do
      form = %{autoresponder_enabled: true}
      refute Autoresponder.eligible?(form, %{"message" => "hi"}, [text_field("message")])
    end

    test "false when the email field was left blank" do
      form = %{autoresponder_enabled: true}
      refute Autoresponder.eligible?(form, %{"email" => ""}, [email_field()])
      refute Autoresponder.eligible?(form, %{}, [email_field()])
    end

    test "true with the submitted address when everything lines up" do
      form = %{autoresponder_enabled: true}

      assert {true, "visitor@example.com"} =
               Autoresponder.eligible?(form, %{"email" => "visitor@example.com"}, [
                 text_field("message"),
                 email_field()
               ])
    end

    test "false when the first filled email field holds no address, without trying the next" do
      # The field was another type when the submission was stored.
      form = %{autoresponder_enabled: true}
      fields = [email_field("first"), email_field("second")]

      for value <- ["words <a@example.com>", "just words", ["a@example.com"], 5] do
        data = %{"first" => value, "second" => "second@example.com"}
        refute Autoresponder.eligible?(form, data, fields)
      end

      for blank <- [nil, "", "  "] do
        data = %{"first" => blank, "second" => "second@example.com"}
        assert {true, "second@example.com"} = Autoresponder.eligible?(form, data, fields)
      end
    end

    test "with multiple email fields, the first (by the caller's own field order) wins" do
      # `eligible?/3` doesn't re-sort `fields` — it trusts the order the caller
      # already fetched them in (`Form.fields`'s `position, name` sort, or
      # `FormField.for_form`'s matching sort), so this only documents that
      # `Enum.find/2` picks the first match rather than, say, erroring or
      # picking a "primary" field some other way.
      form = %{autoresponder_enabled: true}

      assert {true, "first@example.com"} =
               Autoresponder.eligible?(
                 form,
                 %{"first" => "first@example.com", "second" => "second@example.com"},
                 [email_field("first"), email_field("second")]
               )
    end
  end

  describe "definitions/3" do
    test "one token per field whose value may be repeated, plus [form-name]" do
      fields = [select_field("topic", ["a"]), text_field("message"), email_field()]

      assert fields |> Autoresponder.definitions("Contact", false) |> Kiln.Tokens.names() ==
               ["form-name", "field:topic", "field:email"]
    end

    test "escape?: false resolves raw values" do
      [name_def] =
        Enum.filter(Autoresponder.definitions([], "A & B", false), &(&1.match == "form-name"))

      assert name_def.resolve.("form-name", %{}) == "A & B"
    end

    test "escape?: true HTML-escapes resolved values" do
      [name_def] =
        Enum.filter(Autoresponder.definitions([], "A & B", true), &(&1.match == "form-name"))

      assert name_def.resolve.("form-name", %{}) == "A &amp; B"
    end
  end

  describe "render/3" do
    # `value` as the subject and body of a mail to `email` render it.
    defp rendered(field, value, more \\ []) do
      form = %{
        name: "Contact",
        autoresponder_subject: "[field:#{field.name}]",
        autoresponder_body: "[field:#{field.name}]"
      }

      data = %{"email" => "visitor@example.com", field.name => value}
      fields = Keyword.get(more, :fields, [email_field(), field])
      {subject, body} = Autoresponder.render(form, fields, data)
      assert body == subject |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
      subject
    end

    test "expands the subject unescaped and the body escaped" do
      form = %{
        name: "Contact <Us>",
        autoresponder_subject: "Thanks, [field:who]!",
        autoresponder_body: "<p>Hi [field:who], from [form-name].</p>"
      }

      {subject, body} =
        Autoresponder.render(form, [select_field("who", ["A <b>"])], %{"who" => "A <b>"})

      assert subject == "Thanks, A <b>!"
      assert body == "<p>Hi A &lt;b&gt;, from Contact &lt;Us&gt;.</p>"
    end

    test "each type whose value Kiln constrains is repeated" do
      for {attrs, value, text} <- [
            {%{field_type: :select, options: ["a", "b"]}, "b", "b"},
            {%{field_type: :radio, options: ["a", "b"]}, "a", "a"},
            {%{field_type: :checkboxes, options: ["a", "<b>"]}, ["a", "<b>"], "a, <b>"},
            {%{field_type: :integer}, 42, "42"},
            {%{field_type: :number}, 2.5, "2.5"},
            {%{field_type: :rating}, 4, "4"},
            {%{field_type: :boolean}, true, "true"},
            {%{field_type: :date}, "2026-12-01", "2026-12-01"},
            {%{field_type: :time}, "14:30", "14:30"},
            {%{field_type: :datetime}, "2026-12-01T14:30", "2026-12-01T14:30"}
          ] do
        assert rendered(struct!(%FormField{name: "f"}, attrs), value) == text
      end
    end

    test "each type a visitor can type words into is empty, and so is one not known here" do
      for type <- [:string, :text, :phone, :url, :hidden, :file, :page_break, :newer] do
        assert rendered(%FormField{name: "f", field_type: type}, "words") == ""
      end
    end

    test "a stored value its field would not accept now is empty" do
      # The field was retyped, or an option removed, after the submission.
      for {attrs, value} <- [
            {%{field_type: :select, options: ["a"]}, "words"},
            {%{field_type: :radio, options: []}, "words"},
            {%{field_type: :checkboxes, options: ["a"]}, ["a", "words"]},
            {%{field_type: :integer}, "words"},
            {%{field_type: :number}, "words"},
            {%{field_type: :number, max_value: 5.0}, 6},
            {%{field_type: :rating}, 6},
            {%{field_type: :boolean}, "words"},
            {%{field_type: :date}, "words"},
            {%{field_type: :time}, "words"},
            {%{field_type: :datetime}, "words"},
            {%{field_type: :select, options: ["a"]}, %{"a" => "words"}},
            {%{field_type: :date}, ["words"]},
            {%{field_type: :date}, nil}
          ] do
        assert rendered(struct!(%FormField{name: "f"}, attrs), value) == ""
      end
    end

    test "a number too long to be an answer is empty" do
      field = %FormField{name: "f", field_type: :integer}
      assert rendered(field, 999_999_999_999_999) == "999999999999999"
      assert rendered(field, 1_000_000_000_000_000) == ""
      assert rendered(%{field | field_type: :number}, -1.0e300) == ""
    end

    test "a number written out too long is empty, however small it is" do
      field = %FormField{name: "f", field_type: :number}
      assert rendered(field, 1.0e-300) == ""
      assert rendered(field, 0.1) == "0.1"
      # 32 characters, then 33.
      assert String.length(rendered(field, 1.0e-30)) == 32
      assert rendered(field, 1.0e-31) == ""
    end

    test "an address whose mailbox holds anything but letters, digits, dots, _ and - is empty" do
      first = email_field()
      show = &rendered(first, &1, fields: [first])

      for address <- ["ada@example.com", "Ada.B_c-1@example.com"] do
        assert show.(address) == address
      end

      assert show.(String.duplicate("a", 64) <> "@example.com") != ""

      for local <- ["ada+some.words", "a/b", "a=b", "a!b", "a'b", String.duplicate("a", 65)] do
        assert show.(local <> "@example.com") == ""
      end
    end

    test "the first email field is repeated only while the mail goes to its value" do
      first = email_field()
      assert rendered(first, "visitor@example.com", fields: [first]) == "visitor@example.com"
      assert rendered(first, "not an address", fields: [first]) == ""
    end

    test "a second email field is empty, even when the first was left blank" do
      second = email_field("second")
      assert rendered(second, "words@example.com") == ""

      form = %{name: "C", autoresponder_subject: "[field:second]", autoresponder_body: "b"}

      assert {"", "b"} =
               Autoresponder.render(form, [email_field(), second], %{
                 "second" => "words@example.com"
               })
    end

    test "a line break in an option can't reach the subject header" do
      # The subject is a mail header, not HTML: escaping would not touch a raw
      # newline, so it is replaced.
      option = "Ada\r\nBcc: other@example.com"
      form = %{name: "C", autoresponder_subject: "[field:f]", autoresponder_body: "b"}

      assert {"Ada Bcc: other@example.com", "b"} =
               Autoresponder.render(form, [select_field("f", [option])], %{"f" => option})
    end
  end

  describe "charged_for?/2" do
    test "only the address the entry was stored under, whatever its case" do
      entry = %{limit_email: "ada@example.com"}
      assert Autoresponder.charged_for?(entry, "Ada@Example.com")
      refute Autoresponder.charged_for?(entry, "other@example.com")
      refute Autoresponder.charged_for?(%{limit_email: nil}, "ada@example.com")
    end
  end

  describe "withheld_tokens/2 and repeats_answers?/2" do
    test "name the tokens sent empty for their field's type, not unknown ones" do
      fields = [email_field(), text_field("message"), email_field("second")]

      form = %{
        autoresponder_subject: "[field:message] [field:email]",
        autoresponder_body: "[field:second] [field:message] [field:gone] [form-name]"
      }

      assert Autoresponder.withheld_tokens(form, fields) == ["field:message", "field:second"]
      assert Autoresponder.repeats_answers?(form, fields)

      blank = %{autoresponder_subject: nil, autoresponder_body: "[field:message]"}
      assert Autoresponder.withheld_tokens(blank, fields) == ["field:message"]
      refute Autoresponder.repeats_answers?(blank, fields)
    end
  end
end
