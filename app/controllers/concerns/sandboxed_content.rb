# Serves content that someone else wrote (an archived page, a file of an archived repository) from
# Stash's own host. It is hostile, so every such response carries a policy that runs nothing.
module SandboxedContent
  # What the content may do. Styles and the inlined resources (data URLs) render; scripts, fetches,
  # forms, frames and every network request do not, so the site under review never learns that
  # someone opened the copy. A font or an image the copy lacks falls back; the screenshot shows the
  # page as it looked. `sandbox` without `allow-same-origin` keeps it off Stash's origin and its cookies.
  FRAME_CSP = [
    "default-src 'none'",
    "img-src data:",
    "media-src data:",
    "font-src data:",
    "style-src 'unsafe-inline' data:",
    "form-action 'none'",
    "base-uri *",
    "sandbox allow-popups allow-popups-to-escape-sandbox"
  ].join("; ").freeze

  private

  def sandbox_response
    response.headers["Content-Security-Policy"] = FRAME_CSP
    response.headers["X-Frame-Options"] = "SAMEORIGIN"
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Referrer-Policy"] = "no-referrer"
    response.headers["Cache-Control"] = "private, max-age=600"
  end
end
