require "test_helper"
require "support/event_endpoints"

class Events::EndpointsTest < ActiveSupport::TestCase
  include EventEndpoints

  test "with no settings there is no endpoint and no problem" do
    assert_nil Events::Endpoints.for("krater")
    assert_nil Events::Endpoints.for(nil)
    assert_empty Events::Endpoints.problems
  end

  test "a client_id gets its own endpoint only" do
    two = events_env.merge("EVENTS_CLIENTS" => " krater, other_app ", "EVENTS_OTHER_APP_CLIENT_ID" => "other",
      "EVENTS_OTHER_APP_URL" => "http://other.example/events", "EVENTS_OTHER_APP_SECRET" => "o" * 32)
    with_env(two) do
      assert_equal EVENTS_URL, Events::Endpoints.for("krater").url
      assert_equal "http://other.example/events", Events::Endpoints.for("other").url
      assert_nil Events::Endpoints.for("unknown-app")
      assert_empty Events::Endpoints.problems
    end
  end

  test "a wrong entry gives no endpoint, and the problem names the variable and never a value" do
    {
      { client_id: "" } => "EVENTS_KRATER_CLIENT_ID",
      { client_id: "unknown" } => "EVENTS_KRATER_CLIENT_ID",
      { client_id: "stash" } => "EVENTS_KRATER_CLIENT_ID",
      { url: "" } => "EVENTS_KRATER_URL",
      { url: "ftp://krater.example/x" } => "EVENTS_KRATER_URL",
      { url: "mailto:krater" } => "EVENTS_KRATER_URL",
      { url: "https://user:hunter2@krater.example/x" } => "EVENTS_KRATER_URL",
      { url: "https://krater.example/x y" } => "EVENTS_KRATER_URL",
      { secret: "hunter2" } => "EVENTS_KRATER_SECRET"
    }.each do |settings, variable|
      with_event_endpoint(**settings) do
        assert_nil Events::Endpoints.for(settings.fetch(:client_id, "krater")), settings
        assert_equal 1, Events::Endpoints.problems.size, settings
        assert_includes Events::Endpoints.problems.first, variable
        assert_not_includes Events::Endpoints.problems.first, "hunter2"
      end
    end
  end

  test "two apps cannot share a client_id, and a strange name is refused" do
    env = events_env.merge("EVENTS_CLIENTS" => "krater,again,a-b", "EVENTS_AGAIN_CLIENT_ID" => "krater",
      "EVENTS_AGAIN_URL" => "https://again.example/", "EVENTS_AGAIN_SECRET" => "a" * 32)
    with_env(env) do
      assert_equal EVENTS_URL, Events::Endpoints.for("krater").url
      assert_equal 2, Events::Endpoints.problems.size
    end
  end

  test "an endpoint never shows its secret" do
    with_event_endpoint do
      endpoint = Events::Endpoints.for("krater")
      [ endpoint.inspect, endpoint.to_s, endpoint.pretty_inspect ].each { |text| assert_not_includes text, EVENTS_SECRET }
    end
  end
end
