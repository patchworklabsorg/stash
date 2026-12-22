module Events
  # Where one patch app gets its events, and the secret that signs them.
  Endpoint = Data.define(:client_id, :url, :secret) do
    # HMAC-SHA256 of "<timestamp>.<body>", hex, in the format that Weave's webhooks use.
    def sign(timestamp, body)
      "sha256=#{OpenSSL::HMAC.hexdigest("SHA256", secret, "#{timestamp}.#{body}")}"
    end

    # Never shows the secret, for example in an exception message or a console.
    def inspect
      "#<Events::Endpoint client_id=#{client_id.inspect}>"
    end
    alias_method :to_s, :inspect

    def pretty_print(printer)
      printer.text(inspect)
    end
  end
end
