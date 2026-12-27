defmodule KilnCMS.Forms.UploadBudget do
  @moduledoc """
  How many bytes of files a form submission may bring for checking (#2263).

  The `:form` rate bucket counts requests: 20 a minute from one address, each
  with up to 8 MB of files, is 160 MB a minute for the malware scanner and
  the metadata tools to read, and to store. So the bytes have budgets of
  their own, in `KilnCMSWeb.RateLimit`:

    * `:form_upload_bytes`: per client address, 40 MB a minute;
    * `:form_upload_form_bytes`: per form, 2 GB in ten minutes, whoever sends
      them. It bounds what a crowd of addresses can make one form store, and
      is five times what one address can send in that time, so one sender
      can't use it up for the others.

  Only bytes that could be a file are charged: `KilnCMS.Forms.Uploads.candidate/1`
  has already refused what is too large or, by its first bytes, no accepted
  type.

  Both are flood ceilings counted on this node, like `:form`: a cluster admits
  that much per node. `charge/3` is called with the files' real sizes, after
  every cheap refusal and the human check, and before anything reads a file.
  `KilnCMS.AntiVirus`'s own cap on scans at once still applies.
  """

  alias KilnCMSWeb.RateLimit

  @doc """
  Charges `bytes` to the address `client_key` (from
  `KilnCMSWeb.RateLimit.client_key/1`; `nil` is the one budget every unknown
  sender shares) and to the form: `:ok`, or `:over` when either has no room.
  A charge the form refuses still counts against the address.
  """
  @spec charge(String.t() | nil, Ash.UUID.t(), pos_integer()) :: :ok | :over
  def charge(client_key, form_id, bytes)
      when is_binary(form_id) and is_integer(bytes) and bytes > 0 do
    with :allow <-
           RateLimit.check(:form_upload_bytes, client_key || RateLimit.client_key(nil), bytes),
         :allow <- RateLimit.check(:form_upload_form_bytes, form_id, bytes) do
      :ok
    else
      {:deny, _retry_after_ms} -> :over
    end
  end
end
