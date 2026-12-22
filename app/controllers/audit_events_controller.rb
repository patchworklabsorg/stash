# The audit log, newest first, for admins. Read-only.
class AuditEventsController < ApplicationController
  def index
    authorize AuditEvent
    # "event", because Rails has its own params[:action].
    @event = read(:event)
    @actor = read(:actor)
    events = policy_scope(AuditEvent).recent
    events = events.where(action: @event) if @event
    events = events.where(actor_sub: @actor) if @actor
    # Without a count, which would read every row for each page.
    @events = events.page(params[:page]).without_count
  end

  private

  def read(name)
    value = params[name]
    value.delete("\0").strip.presence if value.is_a?(String)
  end
end
