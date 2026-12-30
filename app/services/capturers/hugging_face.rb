module Capturers
  # A model, a dataset or a Space on Hugging Face: what the Hub's API says about it, in
  # huggingface.json (metadata), and each large file (weights, Parquet shards) as its own original.
  #
  # The Hub keeps large files outside git, and git has a pointer for each one. The git capture of
  # the same archive keeps the history, the small files and the pointers; this one keeps the bytes
  # behind the pointers at the head of the default branch. huggingface.json lists the path, the
  # size and the SHA-256 of every file, so the repository can be put together again.
  #
  # Every large file is kept, or the capture fails: a copy without some of its weights must not
  # look complete. The size of the whole repository is checked before the first download.
  # Repositories are larger than other sources, so the limits are its own (HUGGINGFACE_MAX_BYTES,
  # HUGGINGFACE_TIMEOUT).
  #
  # A file that an earlier archive of the same URL holds is stored once: the new artifact shares
  # its blob. The Hub's answer is untrusted, so only the same URL counts. Another repository could
  # name the hash of a file that it never had.
  #
  # It sends no token, so a private or gated repository fails with NotPublic.
  class HuggingFace < Base
    HOST = "https://huggingface.co".freeze
    MAX_INFO_BYTES = 20.megabytes
    # Each file is a row on the archive page and in the API.
    MAX_FILES = 1000
    # A long download can lose its connection, and the Hub can have a bad minute.
    TRIES = 3

    # The tests swap this (stub_method).
    def self.max_files = MAX_FILES
    def self.pause(seconds) = sleep(seconds)

    def call
      type, @id = Router.hugging_face(url)
      raise Skip, "not a Hugging Face repository URL" unless type

      @deadline = Time.current + Capturers.hugging_face_timeout
      info = read_info(type)
      files = large_files(info)
      check_limits!(files)
      write_json("huggingface.json", { "captured_at" => Time.current.iso8601, "type" => type, "repository" => info })

      base = "#{HOST}/#{"#{type}/" unless type == "models"}#{@id}/resolve/#{info["sha"]}"
      files.map { |file| stored(file) || download(base, file) } <<
        output("metadata", "huggingface.json", content_type: "application/json")
    end

    private

    # The Hub's record of the repository, with every file. A renamed repository redirects.
    def read_info(type)
      address = "#{HOST}/api/#{type}/#{@id}?blobs=true"
      log("GET #{address}")
      with_tries { Download.fetch(address, to: path("info.json"), max_bytes: MAX_INFO_BYTES, deadline: @deadline) }
      info = JSON.parse(::File.read(path("info.json")))
      raise ToolFailed, "Hugging Face answered without a list of files" unless info.is_a?(Hash) && info["siblings"].is_a?(Array)
      if info["gated"]
        raise NotPublic, "the repository is gated: Hugging Face gives its files only to accounts that the owner accepts. " \
                         "Ask the owner to turn the gate off, then run the archive again."
      end
      # A repository with no commits has no files.
      raise ToolFailed, "Hugging Face answered without a commit" unless info["sha"].to_s.match?(/\A\h{40,64}\z/) || info["siblings"].empty?

      info
    rescue JSON::ParserError
      raise ToolFailed, "Hugging Face answered with malformed JSON"
    end

    # [{ path:, sha256:, size: }] for the files that git has only a pointer for, one for each
    # content. An entry that does not have the right shape fails the capture: it is a file that
    # would be missing. So does one without a size: the Hub then left the details out, and nothing
    # says which files are large.
    def large_files(info)
      entries = info["siblings"].select { |entry| !entry.is_a?(Hash) || entry["lfs"] || !entry["size"].is_a?(Integer) }
      files = entries.map do |entry|
        lfs = entry["lfs"] if entry.is_a?(Hash)
        name, sha256, size = entry["rfilename"], lfs["sha256"], lfs["size"] if lfs.is_a?(Hash)
        unless name.is_a?(String) && name.present? && sha256.to_s.match?(/\A\h{64}\z/) && size.is_a?(Integer) && size >= 0
          raise ToolFailed, "Hugging Face answered with a file that Stash cannot read"
        end

        { path: name, sha256: sha256.downcase, size: size }
      end
      files.uniq { |file| file[:sha256] }
    end

    def check_limits!(files)
      total = files.sum { |file| file[:size] }
      log("huggingface: #{files.size} large files, #{total} bytes")
      if total > Capturers.hugging_face_max_bytes
        raise TooLarge, "the large files are #{total} bytes together; the limit is #{Capturers.hugging_face_max_bytes}"
      end
      return if files.size <= self.class.max_files

      raise TooLarge, "the repository has #{files.size} large files; the limit is #{self.class.max_files}"
    end

    # The output for a file that an earlier archive of this URL holds, or nil.
    def stored(file)
      artifact = Artifact.joins(capture: :archive)
        .where(sha256: file[:sha256], byte_size: file[:size], role: "original", captures: { method_name: "huggingface" })
        .where(archives: { normalized_url: capture.archive.normalized_url }).order(created_at: :desc).first
      blob = artifact&.file&.blob
      return unless blob&.service&.exist?(blob.key)

      log("huggingface: #{filename(file)} is in storage already (#{artifact.public_id})")
      large_file(file, blob: blob)
    end

    def download(base, file)
      address = "#{base}/#{file[:path].split("/").map { |segment| ERB::Util.url_encode(segment) }.join("/")}"
      target = path(file[:sha256])
      log("GET #{address}")
      with_tries do
        Download.fetch(address, to: target, max_bytes: file[:size], deadline: @deadline)
        raise ToolFailed, "#{filename(file)} did not match its hash" unless Digest::SHA256.file(target).hexdigest == file[:sha256]
      rescue TooLarge
        # Not a limit of Stash: the server sent more than the Hub's record says, so it is another file.
        raise ToolFailed, "#{filename(file)} is larger than its record says"
      end
      large_file(file, path: target)
    end

    def with_tries
      tries = 0
      begin
        tries += 1
        yield
      rescue ToolFailed => e
        raise if tries >= TRIES

        log("huggingface: #{e.message}; trying again")
        self.class.pause(5 * tries)
        retry
      end
    end

    def large_file(file, path: nil, blob: nil)
      Output.new(role: "original", path: path, filename: filename(file), content_type: "application/octet-stream", blob: blob,
                 sha256: file[:sha256])
    end

    # The path in the repository, as an artifact can hold it: one line, and its end when it is long.
    def filename(file)
      file[:path].gsub(/[[:cntrl:]]/, "_").last(255)
    end
  end
end
