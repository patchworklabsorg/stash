require "net/http"

module Capturers
  # One HTTP GET to a file, with redirects, a size cap and a timeout. Used by the document and file
  # capturers and by the probe. Never sends a cookie or a credential.
  module Download
    MAX_REDIRECTS = 5
    OPEN_TIMEOUT = 15
    READ_TIMEOUT = 60
    USER_AGENT = "Stash/1.0 (+https://stash.patchworklabs.org; archive)".freeze

    Fetched = Data.define(:uri, :content_type, :filename, :path, :byte_size)
    # What a server can send that Net::HTTP does not wrap: a bad status line, a bad header, a
    # connection closed early, a header value with a line break.
    NETWORK_ERRORS = [
      SocketError, SystemCallError, IO::TimeoutError, Net::OpenTimeout, Net::ReadTimeout, OpenSSL::SSL::SSLError,
      EOFError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, ArgumentError, URI::InvalidURIError
    ].freeze

    # Downloads the URL into `to`. Returns a Fetched. Raises TooLarge past the cap, and on an HTTP
    # error the class for its status (Capturers.http_error): NotPublic, Blocked, NotFound or
    # ToolFailed. `headers` go with the request to the first host only, never to a redirect
    # target on another host. `deadline` (a Time) ends the download with Timeout, between reads
    # too, so a server that sends one byte a minute cannot hold the worker.
    def self.fetch(url, to:, max_bytes: Capturers.max_bytes, headers: {}, deadline: nil)
      uri = URI.parse(url)
      first_host = uri.host
      MAX_REDIRECTS.times do
        raise ToolFailed, "#{uri} is not an http or https URL" unless uri.is_a?(URI::HTTP) && uri.host.present?

        check_deadline!(deadline)

        request = Net::HTTP::Get.new(uri)
        headers.each { |name, value| request[name] = value } if uri.host == first_host
        request["User-Agent"] = USER_AGENT
        request["Accept"] = "*/*"
        result = nil
        start(uri, deadline: deadline) do |http|
          http.request(request) do |response|
            case response
            when Net::HTTPRedirection
              uri = redirect_target(uri, response)
              next
            when Net::HTTPSuccess
              length = response["content-length"].to_i
              raise TooLarge, "the server says #{length} bytes; the limit is #{max_bytes}" if length > max_bytes

              size = 0
              ::File.open(to, "wb") do |file|
                response.read_body do |chunk|
                  size += chunk.bytesize
                  raise TooLarge, "the download passed #{max_bytes} bytes" if size > max_bytes

                  check_deadline!(deadline)
                  file.write(chunk)
                end
              end
              result = Fetched.new(uri: uri, content_type: content_type_of(response), filename: filename_of(response, uri),
                path: to, byte_size: size)
            else
              raise Capturers.http_error(response.code, "GET #{uri.host} answered #{response.code}")
            end
          end
        end
        return result if result
      end
      raise ToolFailed, "too many redirects"
    rescue *NETWORK_ERRORS => e
      raise ToolFailed, "could not fetch #{uri&.host}: #{e.class}"
    end

    # The body of a response, up to `max_bytes`, read in chunks. Raises ToolFailed past the cap
    # and Timeout past the deadline.
    def self.read_capped(response, max_bytes:, deadline: nil)
      body = +"".b
      response.read_body do |chunk|
        body << chunk
        raise ToolFailed, "the answer passed #{max_bytes} bytes" if body.bytesize > max_bytes

        check_deadline!(deadline)
      end
      body
    end

    def self.check_deadline!(deadline)
      raise Timeout, "the download ran out of the capture's time" if deadline && Time.current > deadline
    end

    def self.redirect_target(uri, response)
      location = response["location"].to_s
      raise ToolFailed, "#{uri.host} answered #{response.code} with no Location" if location.blank?

      URI.join(uri, location)
    end

    # The Content-Type a HEAD request answers with, or nil when the server does not answer or
    # answers an error: an error page says nothing about the source.
    def self.content_type(url)
      response, = head(url)
      response.is_a?(Net::HTTPSuccess) ? content_type_of(response) : nil
    rescue StandardError
      nil
    end

    # The answer to a HEAD request after the redirects, and the URI that gave it. Some servers
    # refuse HEAD; those get a GET for the headers only. With `confirm_errors`, so does every other
    # error but 429, because some servers answer HEAD with a 404 for a page that is there.
    def self.head(url, confirm_errors: false)
      uri = URI.parse(url)
      MAX_REDIRECTS.times do
        response = start(uri) do |http|
          head = Net::HTTP::Head.new(uri)
          head["User-Agent"] = USER_AGENT
          answer = http.request(head)
          code = answer.code.to_i
          if [ 405, 501 ].include?(code) || (confirm_errors && code >= 400 && code != 429)
            get = Net::HTTP::Get.new(uri)
            get["User-Agent"] = USER_AGENT
            get["Range"] = "bytes=0-0"
            answer = http.request(get) { |r| break r }
          end
          answer
        end
        return [ response, uri ] unless response.is_a?(Net::HTTPRedirection)

        uri = redirect_target(uri, response)
      end
      raise ToolFailed, "too many redirects"
    end

    # Opens a connection to an address NetworkGuard checked, so a DNS answer cannot change
    # between the check and the connection. The addresses are tried in order. TLS still checks
    # the certificate against the host name. Raises PrivateAddress for a private or internal
    # host, on every redirect too. With a deadline, the read timeout is never past it.
    def self.start(uri, deadline: nil, &)
      raise ToolFailed, "#{uri} is not an http or https URL" unless uri.is_a?(URI::HTTP) && uri.host.present?

      addresses = begin
        NetworkGuard.addresses_for!(uri.host)
      rescue NetworkGuard::PrivateAddress => e
        raise PrivateAddress, e.message
      end
      read_timeout = deadline ? (deadline - Time.current).clamp(1, READ_TIMEOUT) : READ_TIMEOUT
      addresses.each_with_index do |address, index|
        http = Net::HTTP.new(uri.host, uri.port)
        http.ipaddr = address
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = OPEN_TIMEOUT
        http.read_timeout = read_timeout
        begin
          http.start
        rescue SystemCallError, Net::OpenTimeout, IO::TimeoutError
          raise if index == addresses.size - 1

          next
        end
        begin
          return yield(http)
        ensure
          http.finish if http.started?
        end
      end
    end

    def self.content_type_of(response)
      response["content-type"].to_s.split(";").first.to_s.strip.downcase.presence || "application/octet-stream"
    end

    def self.filename_of(response, uri)
      disposition = response["content-disposition"].to_s
      if (match = disposition.match(/filename\*=(?:UTF-8'')?"?([^";]+)"?/i) || disposition.match(/filename="?([^";]+)"?/i))
        return sanitize(CGI.unescape(match[1]))
      end

      sanitize(::File.basename(uri.path).presence || "download")
    end

    def self.sanitize(name)
      name.gsub(/[^\w.\- ]+/, "_").squeeze("_").first(200).presence || "download"
    end
  end
end
