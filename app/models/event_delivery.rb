# One event sent to one patch app (Events), and the log of its delivery. EventDeliveryJob sends it.
#
# States:
#   pending    not delivered yet; the job tries again at next_attempt_at
#   delivered  the patch app answered 2xx
#   failed     the last try failed, about a day after the change
#   cancelled  the environment has no endpoint for the client_id any more
#
# The row names the client_id and never the endpoint, so the sender always takes the URL and the
# secret from the environment. `body` is the exact JSON that is sent, so every try has the same
# bytes. It holds ids and states only.
class EventDelivery < CentralRecord
  # The event id that the patch app sees, the same on every try.
  include EncodedIds::UuidIdentifiable
  set_public_id_prefix "evt"

  EVENTS = %w[archive.finished follow.archived follow.stopped].freeze
  STATES = %w[pending delivered failed cancelled].freeze
  # The wait after each failed try: 9 tries in about 23 hours.
  WAITS = [ 1.minute, 5.minutes, 15.minutes, 1.hour, 2.hours, 4.hours, 8.hours, 8.hours ].freeze
  GIVE_UP_AFTER = 1.day

  validates :client_id, :body, presence: true
  validates :event, inclusion: { in: EVENTS }
  validates :state, inclusion: { in: STATES }

  scope :recent, -> { order(created_at: :desc) }

  # `data` is a flat hash of public ids and states.
  def self.build_for(client_id:, event:, data:, now: Time.current)
    delivery = new(id: SecureRandom.uuid, client_id: client_id, event: event, created_at: now)
    delivery.body = JSON.generate(id: delivery.public_id, type: event, created_at: now.iso8601, data: data)
    delivery
  end

  def pending?
    state == "pending"
  end

  # The ids and states in the body, for the page.
  def data
    JSON.parse(body).fetch("data")
  end

  # Records a try. `code` is the answer's status, or nil when there was none; then `error` says
  # why. Afterwards next_attempt_at is the time of the next try, or nil when there is none.
  def record_attempt!(code:, error: nil, now: Time.current)
    self.attempts += 1
    delivered = code&.between?(200, 299)
    retry_at = delivered ? nil : next_try(now)
    update!(last_code: code, last_error: error, last_attempt_at: now, next_attempt_at: retry_at,
      state: if delivered then "delivered" elsif retry_at then "pending" else "failed" end)
  end

  private

  def next_try(now)
    wait = WAITS[attempts - 1]
    wait && now + wait <= created_at + GIVE_UP_AFTER ? now + wait : nil
  end
end
