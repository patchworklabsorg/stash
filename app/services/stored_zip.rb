# Reads one entry of a zip in storage without downloading the zip. A zip has its directory at the
# end, so a few ranged reads are enough: the end record, the directory, then the bytes of the one
# entry. ActiveStorage::Blob#download_chunk gives the ranges, on disk and on S3.
#
# The names and the sizes in the zip come from an archived repository, so they are only claims:
#   - An entry is found by an exact match of its name. No name ever becomes a path on this host.
#   - The directory is read in pieces and never kept, up to MAX_DIRECTORY_BYTES.
#   - #read has a byte limit that counts the bytes that come out, not the size in the header.
#   - An entry that does not match its checksum is an error.
class StoredZip
  # The zip or the entry cannot be read. The message is for a person.
  class Unreadable < StandardError; end
  # The entry is past the limit of the read.
  class TooLarge < StandardError; end

  Entry = Data.define(:name, :size, :compressed_size, :compression, :crc, :offset, :symlink) do
    alias_method :symlink?, :symlink
  end

  END_RECORD = "PK\x05\x06".b.freeze
  END_RECORD_BYTES = 22
  ZIP64_LOCATOR = "PK\x06\x07".b.freeze
  ZIP64_LOCATOR_BYTES = 20
  ZIP64_RECORD = "PK\x06\x06".b.freeze
  ZIP64_RECORD_BYTES = 56
  DIRECTORY_HEADER = "PK\x01\x02".b.freeze
  DIRECTORY_HEADER_BYTES = 46
  LOCAL_HEADER = "PK\x03\x04".b.freeze
  LOCAL_HEADER_BYTES = 30
  MAX_COMMENT_BYTES = 65_535
  # A field with this value has its real value in the zip64 extra field.
  IN_ZIP64 = 0xFFFFFFFF

  STORED = 0
  DEFLATED = 8

  # 200,000 entries (Capturers::Git::MAX_ZIP_ENTRIES) with names of 200 bytes fit.
  MAX_DIRECTORY_BYTES = 64.megabytes
  DIRECTORY_CHUNK = 2.megabytes
  DATA_CHUNK = 1.megabyte

  def initialize(blob)
    @blob = blob
  end

  # The entry that files.txt lists as `name`, or nil. Two entries can have one name (a\b and a/b).
  # Showing the first would hide the second, so that is Unreadable.
  def find(name)
    wanted = name.b
    found = nil
    each_directory_entry do |raw_name, header, extra|
      next unless self.class.listed_name(raw_name).b == wanted
      raise Unreadable, "Two files in the zip have this name." if found

      found = entry_from(name, header, extra)
    end
    found
  end

  # The bytes of an entry. Raises TooLarge past `limit` bytes.
  def read(entry, limit:)
    raise TooLarge if entry.size > limit

    header = bytes(entry.offset, LOCAL_HEADER_BYTES)
    raise Unreadable, "The zip has no file where its directory says." unless header.start_with?(LOCAL_HEADER)

    name_bytes, extra_bytes = header.unpack("@26vv")
    start = entry.offset + LOCAL_HEADER_BYTES + name_bytes + extra_bytes
    content = entry.compression == STORED ? stored(entry, start, limit) : inflated(entry, start, limit)
    raise Unreadable, "The file does not match its checksum in the zip." unless Zlib.crc32(content) == entry.crc

    content
  rescue Zlib::Error
    raise Unreadable, "The compressed file is damaged."
  end

  # The name of an entry as files.txt lists it (Capturers::Git#write_file_list): rubyzip turns a
  # backslash into a slash, and a name with a control character is escaped.
  def self.listed_name(raw)
    raw = raw.b
    raw = Capturers::Git.one_line(raw.tr("\\", "/")) if raw.match?(/[[:cntrl:]\\]/n)
    printable_name(raw)
  end

  # A name in files.txt as valid UTF-8, so it can go in a page and in a URL. files.txt has the bytes
  # of a name that is not UTF-8. They are escaped, not replaced, so two such names stay different.
  def self.printable_name(raw)
    name = raw.dup.force_encoding(Encoding::UTF_8)
    name.valid_encoding? ? name : raw.b.dump.force_encoding(Encoding::UTF_8)
  end

  private

  # Yields the raw name, the header and the extra field of each entry in the directory.
  def each_directory_entry
    offset, left = directory_range
    buffer = "".b
    at = 0
    loop do
      needed = DIRECTORY_HEADER_BYTES
      if buffer.bytesize - at >= needed
        raise Unreadable, "The directory of the zip is damaged." unless buffer.byteslice(at, 4) == DIRECTORY_HEADER

        name_bytes, extra_bytes, comment_bytes = buffer.unpack("vvv", offset: at + 28)
        needed += name_bytes + extra_bytes + comment_bytes
        if buffer.bytesize - at >= needed
          yield buffer.byteslice(at + DIRECTORY_HEADER_BYTES, name_bytes),
                buffer.byteslice(at, DIRECTORY_HEADER_BYTES),
                buffer.byteslice(at + DIRECTORY_HEADER_BYTES + name_bytes, extra_bytes)
          at += needed
          next
        end
      end
      return if left.zero?

      size = [ left, DIRECTORY_CHUNK ].min
      buffer = buffer.byteslice(at..) << bytes(offset, size)
      at = 0
      offset += size
      left -= size
    end
  end

  # Where the directory starts and how long it is, from the record at the end of the zip.
  def directory_range
    tail_bytes = [ @blob.byte_size, MAX_COMMENT_BYTES + END_RECORD_BYTES + ZIP64_LOCATOR_BYTES ].min
    tail = bytes(@blob.byte_size - tail_bytes, tail_bytes)
    at = tail.rindex(END_RECORD)
    raise Unreadable, "The zip has no directory." unless at && tail.bytesize - at >= END_RECORD_BYTES

    count, size, offset = tail.unpack("vVV", offset: at + 10)
    size, offset = zip64_directory_range(tail, at) if count == 0xFFFF || size == IN_ZIP64 || offset == IN_ZIP64
    raise Unreadable, "The repository has too many files to read here." if size > MAX_DIRECTORY_BYTES

    [ offset, size ]
  end

  def zip64_directory_range(tail, end_record_at)
    locator_at = end_record_at - ZIP64_LOCATOR_BYTES
    # Exactly 65,535 entries need no zip64 record.
    return tail.unpack("VV", offset: end_record_at + 12) unless locator_at >= 0 && tail.byteslice(locator_at, 4) == ZIP64_LOCATOR

    record = bytes(tail.unpack1("Q<", offset: locator_at + 8), ZIP64_RECORD_BYTES)
    raise Unreadable, "The directory of the zip is damaged." unless record.start_with?(ZIP64_RECORD)

    record.unpack("Q<Q<", offset: 40)
  end

  def entry_from(name, header, extra)
    flags, compression = header.unpack("vv", offset: 8)
    crc, compressed_size, size = header.unpack("VVV", offset: 16)
    offset = header.unpack1("V", offset: 42)
    # Made on Unix (3), with the type bits of a symbolic link in the mode.
    symlink = header.getbyte(5) == 3 && header.unpack1("V", offset: 38) >> 28 == 0o12
    raise Unreadable, "The file is encrypted." if flags.anybits?(1)
    raise Unreadable, "The file is compressed in a way Stash cannot read." unless [ STORED, DEFLATED ].include?(compression)

    if [ size, compressed_size, offset ].include?(IN_ZIP64)
      # The zip64 field has only the values that did not fit, in this order.
      values = zip64_values(extra)
      size, compressed_size, offset = [ size, compressed_size, offset ].map { |value| value == IN_ZIP64 ? values.shift || value : value }
    end
    Entry.new(name:, size:, compressed_size:, compression:, crc:, offset:, symlink:)
  end

  def zip64_values(extra)
    at = 0
    while at + 4 <= extra.bytesize
      id, length = extra.unpack("vv", offset: at)
      return extra.byteslice(at + 4, length).unpack("Q<*").compact if id == 1

      at += 4 + length
    end
    []
  end

  def stored(entry, start, limit)
    raise TooLarge if entry.compressed_size > limit
    return "".b if entry.compressed_size.zero?

    bytes(start, entry.compressed_size)
  end

  # Inflates piece by piece, and stops at the first piece past the limit: a few kilobytes in a zip
  # can hold gigabytes.
  def inflated(entry, start, limit)
    content = "".b
    inflater = Zlib::Inflate.new(-Zlib::MAX_WBITS)
    left = entry.compressed_size
    while left.positive? && !inflater.finished?
      size = [ left, DATA_CHUNK ].min
      inflater.inflate(bytes(start, size)) do |piece|
        raise TooLarge if content.bytesize + piece.bytesize > limit

        content << piece
      end
      start += size
      left -= size
    end
    content
  ensure
    inflater&.close
  end

  # `size` bytes of the zip from `offset`. The offsets come from the zip, so they are checked.
  def bytes(offset, size)
    raise Unreadable, "The zip is damaged." if offset.negative? || size <= 0 || offset + size > @blob.byte_size

    data = @blob.download_chunk(offset...(offset + size))
    raise Unreadable, "The zip in storage is cut short." unless data && data.bytesize == size

    data.b
  rescue ActiveStorage::FileNotFoundError
    raise Unreadable, "The zip is not in storage."
  end
end
