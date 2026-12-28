# Sign-in state for every controller.
#
# The session holds a SessionUser: the Weave sub, name, roles and the sign-in time.
# A session older than config.x.session_lifetime (8 hours) is cleared, and the user must sign in again.
# A user with no Stash role never gets a session (see #start_session).
# A protected page stores its path in session[:return_to], so sign-in returns there.
module Authentication
  extend ActiveSupport::Concern

  class Forbidden < StandardError; end

  # Sign-in paths never count as a return path. A return there would loop or sign out.
  BLOCKED_RETURN_PATHS = %w[/sign_in /sign_out /auth /dev].freeze

  included do
    before_action :require_reader
    helper_method :current_user, :signed_in?
    rescue_from Forbidden, with: :render_forbidden
  end

  class_methods do
    def allow_unauthenticated_access(**options)
      skip_before_action :require_reader, **options
    end
  end

  private

  def current_user
    return @current_user if defined?(@current_user)

    user = SessionUser.from_session(session[:user])
    @current_user = user && !user.expired? ? user : nil
  end

  def signed_in?
    current_user.present?
  end

  def require_reader
    if current_user.nil?
      expired = session[:user].present?
      return_to = local_return_path(request.fullpath) if request.get? && request.format.html?
      reset_session
      session[:return_to] = return_to if return_to
      redirect_to sign_in_path, alert: expired ? "Your session expired. Sign in again." : nil
    elsif !current_user.reader?
      raise Forbidden
    end
  end

  # Starts a session for a user with at least one Stash role. Without a role, the user gets
  # a 403 page and no session. reset_session first, so an old session id is never reused.
  def start_session(sub:, name:, email:, roles:)
    return_to = local_return_path(session[:return_to])
    reset_session
    session[:return_to] = return_to if return_to
    user = SessionUser.new(sub: sub, name: name, email: email, roles: Weave::Roles.from_claim(roles),
      signed_in_at: Time.current)
    raise Forbidden unless user.reader?

    session.delete(:return_to)
    session[:user] = user.to_session
    @current_user = user
    redirect_to return_to || archives_path
  end

  # Returns the path when it is a safe local path, else nil. The checks run on store and
  # again on use, so a bad session value cannot send a person to another site.
  def local_return_path(path)
    return nil unless path.is_a?(String) && path.start_with?("/") && !path.start_with?("//")
    return nil if path.match?(/[\s\\\x00-\x1f\x7f]/)

    decoded = decoded_path(path)
    return nil if decoded.nil? || decoded.start_with?("//")
    return nil if decoded.match?(/[\s\\\x00-\x1f\x7f]/)
    return nil if decoded.split("/").any? { |segment| segment == "." || segment == ".." }
    return nil if BLOCKED_RETURN_PATHS.any? { |blocked| decoded == blocked || decoded.start_with?("#{blocked}/") }

    path
  end

  # Decodes the path part, without the query, until it stops changing. Encoded slashes
  # and backslashes must not hide a protocol-relative or blocked path.
  def decoded_path(path)
    decoded = path.split("?", 2).first
    3.times do
      unescaped = URI::DEFAULT_PARSER.unescape(decoded)
      break if unescaped == decoded

      decoded = unescaped
    end
    decoded
  rescue ArgumentError
    nil
  end

  def render_forbidden
    # The member layout, whichever controller raised: the sign-in controllers use the focus
    # layout, and the page is a card with the top bar, not a patch.
    render "errors/forbidden", status: :forbidden, layout: "application"
  end
end
