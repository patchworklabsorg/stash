# The delivery log of the events that Stash sends to patch apps (Events), for admins.
class EventDeliveriesController < ApplicationController
  def index
    authorize EventDelivery
    @deliveries = policy_scope(EventDelivery).recent.page(params[:page])
    @problems = Events::Endpoints.problems
  end
end
