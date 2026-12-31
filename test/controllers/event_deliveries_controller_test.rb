require "test_helper"
require "support/event_endpoints"

class EventDeliveriesControllerTest < ActionDispatch::IntegrationTest
  include EventEndpoints

  test "an admin sees the state and the last answer of each event" do
    delivery = create_delivery
    delivery.record_attempt!(code: 503)
    sign_in_as(:admin)

    get event_deliveries_path

    assert_response :success
    [ delivery.public_id, "follow.stopped", "krater", "pending", "503", "fol_1" ].each { |text| assert_includes response.body, text }
  end

  test "an admin sees wrong settings, without the values" do
    sign_in_as(:admin)

    with_event_endpoint(secret: "hunter2") { get event_deliveries_path }

    assert_includes response.body, "EVENTS_KRATER_SECRET"
    assert_not_includes response.body, "hunter2"
    assert_includes response.body, "No events yet"
  end

  test "nobody else sees the log" do
    get event_deliveries_path
    assert_redirected_to sign_in_path

    %i[viewer archivist].each do |role|
      sign_in_as(role)
      get event_deliveries_path
      assert_response :forbidden
      get archives_path
      assert_not_includes response.body, event_deliveries_path
    end
  end

  test "a page past the end says so, and offers the first page" do
    create_delivery
    sign_in_as(:admin)

    get event_deliveries_path(page: 3)

    assert_response :success
    assert_includes response.body, "Nothing on this page"
    assert_not_includes response.body, "No events yet"
  end

  test "a page number too large for the database does not answer 500" do
    create_delivery
    sign_in_as(:admin)

    get event_deliveries_path(page: "99999999999999999999")

    assert_response :success
  end
end
