# The delivery log of the events that Stash sends to patch apps. Admins only.
class EventDeliveryPolicy < ApplicationPolicy
  def index?
    user&.admin? == true
  end

  class Scope < ApplicationPolicy::Scope
    def resolve
      user&.admin? ? scope.all : scope.none
    end
  end
end
