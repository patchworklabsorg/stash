require "net/http"
require "digest"

module Capturers
  # Downloads Git LFS objects with the LFS batch API, in Ruby, so every request goes through
  # NetworkGuard (Download.start) and not through git-lfs's own HTTP client. The endpoint is
  # always the one of the clone URL: a .lfsconfig in the archived repository cannot move it. A
  # server that keeps LFS somewhere else gets no LFS files, and the pointers stay.
  #
  # The LFS server is untrusted. Its answer must have the shape of the spec, each object must
  # match its SHA-256, a header with a line break is dropped, and the whole step ends at the
  # capture's deadline.
  class GitLfs
    BATCH_SIZE = 100
    MEDIA_TYPE = "application/vnd.git-lfs+json".freeze
    MAX_BATCH_ANSWER_BYTES = 10.megabytes

    # `clone_url` is the repository's URL. `dir` is where the objects go. `log` takes a line.
    # `deadline` is a Time.
    def initialize(clone_url, dir, log:, deadline:)
      @endpoint = endpoint_for(clone_url)
      @dir = dir
      @log = log
      @deadline = deadline
    end

    # Downloads the objects in `wanted` ({ oid => size }), up to `max_bytes` in all. Returns
    # { oid => path } for the ones that came and matched their hash. Raises ToolFailed when the
    # batch API fails and Timeout at the deadline.
    def fetch(wanted, max_bytes:)
      found = {}
      budget = max_bytes
      wanted.each_slice(BATCH_SIZE) do |slice|
        batch(slice).each do |object|
          oid = object["oid"].to_s
          size = wanted[oid]
          actions = object["actions"]
          action = actions.is_a?(Hash) ? actions["download"] : nil
          next unless size && action.is_a?(Hash) && object["error"].nil?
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

    # The objects of one batch request, each a Hash.
    def batch(slice)
      Download.check_deadline!(@deadline)
      uri = URI("#{@endpoint}/objects/batch")
      request = Net::HTTP::Post.new(uri)
      request["Accept"] = MEDIA_TYPE
      request["Content-Type"] = MEDIA_TYPE
      request["User-Agent"] = Download::USER_AGENT
      # A private repository on GitHub needs the token. Any other LFS server gets no credential.
      GithubToken.headers_for(uri).each { |name, value| request[name] = value }
      request.body = JSON.generate(operation: "download", transfers: [ "basic" ],
                                   objects: slice.map { |oid, size| { oid: oid, size: size } })
      @log.call("POST #{uri.host}#{uri.path} (#{slice.size} objects)")
      body = Download.start(uri, deadline: @deadline) do |http|
        http.request(request) do |response|
          raise ToolFailed, "the LFS server answered #{response.code}" unless response.is_a?(Net::HTTPSuccess)

          break Download.read_capped(response, max_bytes: MAX_BATCH_ANSWER_BYTES, deadline: @deadline)
        end
      end
      answer = JSON.parse(body.to_s)
      objects = answer.is_a?(Hash) ? answer["objects"] : nil
      raise ToolFailed, "the LFS server answered without a list of objects" unless objects.is_a?(Array)

      objects.grep(Hash)
    rescue JSON::ParserError
      raise ToolFailed, "the LFS server answered with malformed JSON"
    rescue *Download::NETWORK_ERRORS => e
      raise ToolFailed, "could not reach the LFS server: #{e.class}"
    end

    # Downloads one object to <dir>/<oid>. Returns the path, or nil when it failed or its hash
    # did not match.
    def download(oid, action, budget)
      path = ::File.join(@dir, oid)
      Download.fetch(action["href"].to_s, to: path, headers: safe_headers(action["header"]), max_bytes: budget,
                     deadline: @deadline)
      return path if Digest::SHA256.file(path).hexdigest == oid

      @log.call("git: LFS object #{oid.first(12)} did not match its hash, so it stays a pointer")
      FileUtils.rm_f(path)
      nil
    rescue Timeout
      FileUtils.rm_f(path)
      raise
    rescue Error, URI::InvalidURIError => e
      @log.call("git: LFS object #{oid.first(12)} could not be downloaded (#{e.message}), so it stays a pointer")
      FileUtils.rm_f(path)
      nil
    end

    # The headers the batch answer names for a download, without any that has a line break or
    # a control character in its name or value.
    def safe_headers(header)
      return {} unless header.is_a?(Hash)

      header.to_h { |name, value| [ name.to_s, value.to_s ] }
            .reject { |name, value| "#{name}#{value}".match?(/[[:cntrl:]]/) || !name.match?(/\A[!#$%&'*+.^_`|~0-9A-Za-z-]+\z/) }
    end
  end
end
