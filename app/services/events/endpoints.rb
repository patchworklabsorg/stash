module Events
  # The endpoints of the patch apps, from the environment only (docs/deploy.md). EVENTS_CLIENTS
  # lists a short name for each patch app, and each name has three variables:
  #
  #   EVENTS_CLIENTS=krater
  #   EVENTS_KRATER_CLIENT_ID   the client_id of the app's token, as Weave's introspection gives it
  #   EVENTS_KRATER_URL         the http or https URL that takes the events
  #   EVENTS_KRATER_SECRET      the signing secret, at least MIN_SECRET characters
  #
  # Read each time, so tests can change them. An entry that is not complete and correct is left
  # out: its app gets no events, and `problems` says why. A mistake here never stops an archive.
  module Endpoints
    MIN_SECRET = 32
    # Not patch apps: a token without a client_id, and the owner of the archivists' follows.
    RESERVED = [ "unknown", Follow::STASH_OWNER ].freeze

    module_function

    # The Endpoint of a client_id, or nil.
    def for(client_id)
      return nil if client_id.blank?

      settings.first[client_id]
    end

    # What is wrong with the settings, as sentences that name the variables and never a value.
    def problems
      settings.last
    end

    def settings
      endpoints = {}
      problems = []
      ENV["EVENTS_CLIENTS"].to_s.split(",").map(&:strip).reject(&:empty?).uniq.each do |name|
        endpoint, problem = read(name, endpoints)
        problem ? problems << problem : endpoints[endpoint.client_id] = endpoint
      end
      [ endpoints, problems ]
    end
    private_class_method :settings

    def read(name, endpoints)
      return [ nil, "EVENTS_CLIENTS holds a name that is not letters, digits and _" ] unless name.match?(/\A[a-z][a-z0-9_]*\z/i)

      prefix = "EVENTS_#{name.upcase}"
      client_id, url, secret = %w[CLIENT_ID URL SECRET].map { |key| ENV["#{prefix}_#{key}"].to_s.strip }
      problem =
        if client_id.empty? || RESERVED.include?(client_id) then "#{prefix}_CLIENT_ID is not set, or is not a patch app's"
        elsif endpoints.key?(client_id) then "#{prefix}_CLIENT_ID is the same as another app's"
        elsif !valid_url?(url) then "#{prefix}_URL is not an http or https URL without a user name and a fragment"
        elsif secret.length < MIN_SECRET then "#{prefix}_SECRET has fewer than #{MIN_SECRET} characters"
        end
      problem ? [ nil, problem ] : [ Endpoint.new(client_id: client_id, url: url, secret: secret), nil ]
    end
    private_class_method :read

    def valid_url?(url)
      uri = URI.parse(url)
      uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil? && uri.fragment.nil?
    rescue URI::InvalidURIError
      false
    end
    private_class_method :valid_url?
  end
end
