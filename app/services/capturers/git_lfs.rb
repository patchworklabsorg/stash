require "net/http"
require "digest"

module Capturers
  # Downloads Git LFS objects with the LFS batch API, in Ruby, so every request goes through
  # NetworkGuard (Download.start) and not through git-lfs's own HTTP client. The endpoint is
  # always the one of the clone URL: a .lfsconfig in the archived repository cannot move it.
  # Each object is checked against its SHA-256 before it is used.
  class GitLfs
    BATCH_SIZE = 100
    MEDIA_TYPE = "application/vnd.git-lfs+json".freeze

    # `clone_url` is the repository's URL. `dir` is where the objects go. `log` takes a line.
    def initialize(clone_url, dir, log:)
      @endpoint = endpoint_for(clone_url)
      @dir = dir
      @log = log
    end

    # Downloads the objects in `wanted` ({ oid => size }), up to `max_bytes` in all. Returns
    # { oid => path } for the ones that came and matched their hash.
    def fetch(wanted, max_bytes:)
      found = {}
      budget = max_bytes
      wanted.each_slice(BATCH_SIZE) do |slice|
        batch(slice).each do |object|
          oid = object["oid"].to_s
          size = wanted[oid]
          action = object.dig("actions", "download")
          next unless size && action && object["error"].nil?
          next @log.call("git: LFS object #{oid.first(12)} is past the size limit, so it stays a pointer") if size > budget

          path = download(oid, action, budget)
          next unless path

          budget -= ::File.size(path)
          found[oid] = path
        end
      end
      found
    end

    private

    # LFS lives at <repo>.git/info/lfs, as git-lfs works it out from a remote URL.
    def endpoint_for(clone_url)
      base = clone_url.chomp("/")
      base += ".git" unless base.end_with?(".git")
      "#{base}/info/lfs"
    end

    # The objects of one batch request: [{ "oid", "actions" => { "download" => { "href", "header" } } }].
    def batch(slice)
      uri = URI("#{@endpoint}/objects/batch")
      request = Net::HTTP::Post.new(uri)
      request["Accept"] = MEDIA_TYPE
      request["Content-Type"] = MEDIA_TYPE
      request["User-Agent"] = Download::USER_AGENT
      request.body = JSON.generate(operation: "download", transfers: [ "basic" ],
                                   objects: slice.map { |oid, size| { oid: oid, size: size } })
      @log.call("POST #{uri.host}#{uri.path} (#{slice.size} objects)")
      response = Download.start(uri) { |http| http.request(request) }
      raise ToolFailed, "the LFS server answered #{response.code}" unless response.is_a?(Net::HTTPSuccess)

      Array(JSON.parse(response.body)["objects"])
    rescue JSON::ParserError
      raise ToolFailed, "the LFS server answered with malformed JSON"
    rescue SocketError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout, OpenSSL::SSL::SSLError => e
      raise ToolFailed, "could not reach the LFS server: #{e.class}"
    end

    # Downloads one object to <dir>/<oid>. Returns the path, or nil when it failed or its hash
    # did not match.
    def download(oid, action, budget)
      path = ::File.join(@dir, oid)
      headers = action["header"].is_a?(Hash) ? action["header"].transform_values(&:to_s) : {}
      Download.fetch(action["href"].to_s, to: path, headers: headers, max_bytes: budget)
      return path if Digest::SHA256.file(path).hexdigest == oid

      @log.call("git: LFS object #{oid.first(12)} did not match its hash, so it stays a pointer")
      FileUtils.rm_f(path)
      nil
    rescue Error, URI::InvalidURIError => e
      @log.call("git: LFS object #{oid.first(12)} could not be downloaded (#{e.message}), so it stays a pointer")
      FileUtils.rm_f(path)
      nil
    end
  end
end
