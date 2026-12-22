# Sends one EventDelivery to its patch app, and tries again with a growing wait until the app
# answers 2xx or a day has passed (EventDelivery::WAITS). A patch app can get an event twice, when
# the worker stops between the answer and the update, so it drops an event id that it knows.
#
# The queue has its own thread in the worker (config/initializers/good_job.rb): a patch app that
# does not answer never holds a capture thread, and a long capture never holds an event.
class EventDeliveryJob < ApplicationJob
  queue_as :events
  # A database error outside #attempt must not leave the event pending with no job. Active Job
  # wraps one that happens while it loads the delivery in a DeserializationError.
  retry_on ActiveJob::DeserializationError, ActiveRecord::ActiveRecordError, wait: 1.minute, attempts: 10

  def perform(delivery)
    return unless delivery.pending?

    code, error = attempt(delivery)
    EventDelivery.transaction do
      delivery.record_attempt!(code: code, error: error)
      retry_job(wait_until: delivery.next_attempt_at) if delivery.pending?
    end
  end

  private

  # Any error is a failed try. So is an endpoint that is gone: a wrong setting that is corrected
  # within the day loses no event.
  def attempt(delivery)
    endpoint = Events::Endpoints.for(delivery.client_id)
    return [ nil, "no endpoint is configured for this client_id" ] unless endpoint

    [ Events::Sender.post(endpoint, delivery), nil ]
  rescue Events::Sender::Refused => e
    [ nil, e.message ]
  rescue StandardError => e
    Rails.logger.warn("Event #{delivery.public_id}: #{e.class}")
    [ nil, e.class.name ]
  end
end
