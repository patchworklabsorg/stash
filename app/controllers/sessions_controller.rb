# The sign-in page, the Weave OIDC flow and sign-out.
#
# GET /sign_in starts Weave sign-in at once, so a person who is signed in to Weave goes
# straight in. The manual page at /sign_in?manual=1 stays for sign-out, a failed sign-in,
# dev mode and missing Weave setup. See weave-sign-in.md in internal-docs.
class SessionsController < ApplicationController
  allow_unauthenticated_access
  layout "focus"

  def new
    if current_user&.reader?
      session.delete(:return_to)
      return redirect_to archives_path
    end
    return if manual_sign_in?

    # Flash messages do not follow the person to Weave and back. A fresh sign-in needs
    # no old message, such as the expired session alert.
    flash.discard
    start_weave_sign_in
  end

  # POST /auth/weave: starts the Authorization Code flow with PKCE.
  def create
    start_weave_sign_in
  end

  # GET /auth/callback: Weave sends the user back here with a code.
  def callback
    oidc = session.delete(:oidc)
    raise Weave::AuthError, params[:error].to_s if params[:error].present?
    raise Weave::AuthError, "no sign-in in progress" unless oidc.is_a?(Hash)
    unless ActiveSupport::SecurityUtils.secure_compare(params[:state].to_s, oidc["state"].to_s)
      raise Weave::AuthError, "state does not match"
    end

    identity = Weave::OidcClient.new.exchange_code(
      code: params[:code].to_s, code_verifier: oidc["code_verifier"], redirect_uri: auth_callback_url,
      nonce: oidc["nonce"]
    )
    start_session(sub: identity.sub, name: identity.name, email: identity.email, roles: identity.roles)
  rescue Weave::Error => e
    sign_in_failed(e)
  end

  def destroy
    reset_session
    redirect_to sign_in_path(manual: 1), notice: "You are signed out."
  end

  private

  # The manual page shows the button. It stops loops after sign-out and after a failure.
  def manual_sign_in?
    params[:manual].present? || Stash::AuthMode.dev? || !Weave::Config.configured?
  end

  def start_weave_sign_in
    state = Weave::OidcClient.random_token
    nonce = Weave::OidcClient.random_token
    code_verifier = Weave::OidcClient.random_token
    session[:oidc] = { "state" => state, "nonce" => nonce, "code_verifier" => code_verifier }

    url = Weave::OidcClient.new.authorization_url(
      state: state, nonce: nonce, code_verifier: code_verifier, redirect_uri: auth_callback_url
    )
    redirect_to url, allow_other_host: true
  rescue Weave::ConfigurationError, Weave::UnavailableError => e
    sign_in_failed(e)
  end

  def sign_in_failed(error)
    Rails.logger.warn("Weave sign-in failed: #{error.class}: #{error.message}")
    return_to = local_return_path(session[:return_to])
    reset_session
    session[:return_to] = return_to if return_to
    redirect_to sign_in_path(manual: 1), alert: "Sign-in with Weave failed. Try again."
  end
end
