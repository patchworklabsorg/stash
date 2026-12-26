module Capturers
  # A post with photos or a carousel, through gallery-dl: every file of the post and gallery-dl's
  # per-file metadata sidecars in one ZIP (original), plus a normalized post record (metadata).
  class Gallery < Base
    def call
      FileUtils.mkdir_p(path("post"))
      command = [ "gallery-dl", "--write-metadata", "--directory", path("post"), "--quiet" ]
      command += [ "--cookies", ENV["YTDLP_COOKIES_FILE"] ] if ENV["YTDLP_COOKIES_FILE"].present?
      # YTDLP_PROXY is an outside proxy for hosts that block data centers. Without it, the tool
      # goes through the egress proxy, which refuses private addresses.
      command += [ "--proxy", ENV["YTDLP_PROXY"].presence || EgressProxy.url ]
      command << "--" << url
      classify_tool_failure("gallery-dl",
        not_public: [ /login required/i, /AuthenticationError/i, /AuthorizationError/i, /account is private/i, /private account/i ],
        not_found: [ /NotFoundError/i, /HttpError.*404/i, /HttpError.*410/i ]) do
        run!(*command, env: { "HOME" => workdir })
      end

      files = Dir.glob(path("post/**/*")).select { |f| ::File.file?(f) }.sort
      raise ToolFailed, "gallery-dl downloaded nothing" if files.empty?

      media = files.reject { |f| f.end_with?(".json") }
      sidecars = files.select { |f| f.end_with?(".json") }
      total = files.sum { |f| ::File.size(f) }
      raise TooLarge, "the post is #{total} bytes; the limit is #{Capturers.max_bytes}" if total > Capturers.max_bytes

      write_json("post.json", normalize(media, sidecars))
      Zip::File.open(path("post.zip"), create: true) do |zip|
        files.each { |f| zip.add(f.delete_prefix(path("post") + "/"), f) }
      end
      FileUtils.rm_rf(path("post"))

      [
        output("original", "post.zip", content_type: "application/zip"),
        output("metadata", "post.json", content_type: "application/json")
      ]
    end

    private

    # The fields that every gallery-dl extractor fills in, from the first sidecar, plus the files.
    def normalize(media, sidecars)
      first = sidecars.first ? JSON.parse(::File.read(sidecars.first)) : {}
      # Reddit gives the author as a name, other sites as a record.
      author = first["author"]
      author = author["name"] if author.is_a?(Hash)
      {
        "url" => url,
        "captured_at" => Time.current.iso8601,
        "author" => first["username"] || author || first["uploader"] || first["owner"],
        "caption" => first["description"] || first["content"] || first["title"] || first["caption"],
        "posted_at" => first["date"],
        "likes" => first["likes"] || first["favorite_count"] || first["like_count"],
        "files" => media.map { |f| f.delete_prefix(path("post") + "/") }
      }
    rescue JSON::ParserError
      { "url" => url, "files" => media.map { |f| f.delete_prefix(path("post") + "/") } }
    end
  end
end
