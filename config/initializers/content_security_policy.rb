# Every Stash page may frame Stash only. The archived page and the README of an archived repository
# are shown in frames, and frame-src governs every navigation of a frame, so whatever a sanitizer
# missed, the frame cannot leave Stash. The policy is on every page, not only on the pages with a
# frame: Turbo changes the page without a new document, so the policy of the first page stays.
# A response that sets its own policy (SandboxedContent) keeps it.
Rails.application.config.content_security_policy do |policy|
  policy.frame_src :self
end
