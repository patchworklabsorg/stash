# Who can start and stop follows on the Stash pages. The user is a SessionUser, or nil.
#   archivist  start a follow (from the archive form, an archive's page or the timeline), and stop a follow that Stash owns (one an archivist started)
#   admin      also stop a patch app's follow, with a reason (an AuditEvent)
class FollowPolicy < ApplicationPolicy
  def create?
    user&.archivist? == true
  end

  def destroy?
    return false unless record.is_a?(Follow) && record.active?

    user&.admin? == true || (record.owner == Follow::STASH_OWNER && create?)
  end

  # Stopping a patch app's follow is an admin change: it needs a reason and writes an AuditEvent.
  def needs_reason?
    record.owner != Follow::STASH_OWNER
  end
end
