require "test_helper"
require "support/event_endpoints"

class EventDeliveryJobTest < ActiveJob::TestCase
  include EventEndpoints

  test "a 2xx answer delivers the event, and it is not sent again" do
    stub_request(:post, EVENTS_URL).to_return(status: 202)
    delivery = create_delivery

    with_event_endpoint { 2.times { EventDeliveryJob.perform_now(delivery) } }

    delivery.reload
    assert_equal [ "delivered", 202, 1, nil ], [ delivery.state, delivery.last_code, delivery.attempts, delivery.next_attempt_at ]
    assert_requested :post, EVENTS_URL, times: 1
    assert_no_enqueued_jobs
  end

  test "a 500 is tried again with the same body, and then delivered" do
    bodies = []
    stub_request(:post, EVENTS_URL).with { |r| bodies << r.body }.to_return({ status: 500 }, { status: 200 })
    delivery = create_delivery

    with_event_endpoint do
      freeze_time do
        assert_enqueued_with(job: EventDeliveryJob, at: 1.minute.from_now, queue: "events") { EventDeliveryJob.perform_now(delivery) }
        assert_equal [ "pending", 500, 1.minute.from_now ], [ delivery.state, delivery.last_code, delivery.next_attempt_at ]
      end
      perform_enqueued_jobs
    end

    assert_equal [ "delivered", 200, 2 ], delivery.reload.then { |d| [ d.state, d.last_code, d.attempts ] }
    assert_equal 1, bodies.uniq.size
  end

  test "it gives up after a day" do
    stub_request(:post, EVENTS_URL).to_return(status: 503)
    delivery = create_delivery
    started = Time.current

    with_event_endpoint do
      while delivery.pending?
        travel_to(delivery.next_attempt_at || started)
        EventDeliveryJob.perform_now(delivery)
      end
    end

    assert_equal "failed", delivery.reload.state
    assert_equal 9, delivery.attempts
    assert_nil delivery.next_attempt_at
    assert_in_delta 1.day, delivery.last_attempt_at - started, 1.hour
  end

  test "a job that waited past the day gets one try" do
    stub_request(:post, EVENTS_URL).to_return(status: 503)
    delivery = create_delivery(now: 2.days.ago)

    with_event_endpoint { assert_no_enqueued_jobs { EventDeliveryJob.perform_now(delivery) } }

    assert_equal "failed", delivery.reload.state
  end

  test "a network error, a refused address and an unexpected error are failed tries, with the reason" do
    { Errno::ECONNREFUSED => "Errno::ECONNREFUSED", Timeout::Error => "Timeout::Error", ArgumentError => "ArgumentError" }.each do |error, text|
      stub_request(:post, EVENTS_URL).to_raise(error)
      delivery = create_delivery
      with_event_endpoint { assert_enqueued_jobs(1) { EventDeliveryJob.perform_now(delivery) } }
      assert_equal [ "pending", nil, text ], [ delivery.state, delivery.last_code, delivery.last_error ]
      clear_enqueued_jobs
    end

    delivery = create_delivery
    with_event_endpoint(url: "https://metadata.example/") { EventDeliveryJob.perform_now(delivery) }
    assert_includes delivery.last_error, "169.254.169.254"
  end

  test "an event of an app whose endpoint is gone is not sent, and waits for a corrected setting" do
    stub_request(:post, EVENTS_URL).to_return(status: 200)
    delivery = create_delivery

    assert_enqueued_jobs(1) { EventDeliveryJob.perform_now(delivery) }
    assert_equal "pending", delivery.reload.state
    assert_not_requested :post, EVENTS_URL

    with_event_endpoint { perform_enqueued_jobs }
    assert_equal "delivered", delivery.reload.state
  end

  test "a database error after the answer tries again" do
    stub_request(:post, EVENTS_URL).to_return(status: 500)
    delivery = create_delivery
    delivery.define_singleton_method(:record_attempt!) { |**| raise ActiveRecord::ConnectionFailed }

    with_event_endpoint { assert_enqueued_jobs(1, only: EventDeliveryJob) { EventDeliveryJob.perform_now(delivery) } }
  end

  test "a database error while the delivery loads tries again" do
    job = EventDeliveryJob.new(create_delivery)
    data = job.serialize

    stub_method(GlobalID::Locator, :locate, ->(*) { raise ActiveRecord::ConnectionFailed }) do
      assert_enqueued_jobs(1, only: EventDeliveryJob) { ActiveJob::Base.execute(data) }
    end
  end
end
