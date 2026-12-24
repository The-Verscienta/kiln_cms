defmodule KilnCMSWeb.AuthOverrides.RegistrationClosed do
  @moduledoc """
  Listed ahead of `KilnCMSWeb.AuthOverrides` on the sign-in pages of a site
  that closed registration (`KilnCMS.CMS.SiteRegistration`
  `registration_closed`), by `KilnCMSWeb.SignInLive`.

  The password component draws the register form and the link to it only
  while `register_toggle_text` is set, so setting it to `nil` here takes both
  off the page. The first module in the list with an opinion wins. The
  registration action refuses on its own (`Changes.RefuseClosedRegistration`);
  this only stops the page offering a form that cannot work.
  """
  use AshAuthentication.Phoenix.Overrides

  override AshAuthentication.Phoenix.Components.Password do
    set :register_toggle_text, nil
  end
end
