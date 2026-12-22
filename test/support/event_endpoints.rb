# The settings of one patch app that gets events. The host answers a public address (FakeDns).
module EventEndpoints
  EVENTS_URL = "https://krater.example/stash/events".freeze
  EVENTS_SECRET = ("s" * 32).freeze

  def events_env(client_id: "krater", url: EVENTS_URL, secret: EVENTS_SECRET)
    { "EVENTS_CLIENTS" => "krater", "EVENTS_KRATER_CLIENT_ID" => client_id, "EVENTS_KRATER_URL" => url,
      "EVENTS_KRATER_SECRET" => secret }
  end

  def with_event_endpoint(**settings, &)
    with_env(events_env(**settings), &)
  end

  def create_delivery(client_id: "krater", now: Time.current)
    EventDelivery.build_for(client_id: client_id, event: "follow.stopped", data: { follow: "fol_1", state: "ended" }, now: now).tap(&:save!)
  end
end
