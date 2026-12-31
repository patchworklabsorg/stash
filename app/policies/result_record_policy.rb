# The results that a patch app keeps for its staff. Admins only: a viewer and an archivist cannot see
# that a record exists. The app itself writes its own records through the API.
class ResultRecordPolicy < ApplicationPolicy
  def index?
    user&.admin? == true
  end

  def show?
    index?
  end

  class Scope < ApplicationPolicy::Scope
    def resolve
      user&.admin? ? scope.all : scope.none
    end
  end
end
