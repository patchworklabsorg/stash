# The audit log. Admins read it, and nobody changes it: AuditEvent is append-only.
class AuditEventPolicy < ApplicationPolicy
  def index?
    user&.admin? == true
  end

  class Scope < ApplicationPolicy::Scope
    def resolve
      user&.admin? ? scope.all : scope.none
    end
  end
end
