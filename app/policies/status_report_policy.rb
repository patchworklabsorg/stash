# The admin status page: counts and checks of the whole of Stash. Admins only.
class StatusReportPolicy < ApplicationPolicy
  def show?
    user&.admin? == true
  end

  class Scope < ApplicationPolicy::Scope
    def resolve
      user&.admin? ? scope.all : scope.none
    end
  end
end
