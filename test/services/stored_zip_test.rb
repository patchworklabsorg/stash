require "test_helper"
require "support/repository_zip"

class StoredZipTest < ActiveSupport::TestCase
  include RepositoryZip

  test "reads one entry with ranged reads, without the rest of the zip" do
    noise = Random.new(1).bytes(3.megabytes)
    zip = stored_zip("a.txt" => "first", "noise.bin" => noise, "z.txt" => "last")

    read = 0
    count = ->(event) { read += event.payload[:range].size }
    ActiveSupport::Notifications.subscribed(count, "service_download_chunk.active_storage") do
      assert_equal "last", read_entry(zip, "z.txt")
    end
    assert_operator read, :<, 200.kilobytes
    assert_equal noise, read_entry(zip, "noise.bin")
  end

  test "reads a stored entry and an empty one" do
    data = Zip::OutputStream.write_buffer do |out|
      out.put_next_entry("#{ROOT}/raw.txt", nil, nil, Zip::Entry::STORED)
      out.write("stored")
      out.put_next_entry("#{ROOT}/empty.txt")
    end.string
    zip = StoredZip.new(blob(data))

    assert_equal "stored", read_entry(zip, "raw.txt")
    assert_equal "", read_entry(zip, "empty.txt")
  end

  test "a name that is not in the zip finds nothing" do
    zip = stored_zip("a.txt" => "first")

    [ "a.txt", "#{ROOT}/../a.txt", "#{ROOT}/A.txt", "../../etc/passwd", "" ].each { |name| assert_nil zip.find(name), name }
  end

  test "a name with .. in it is only a name" do
    assert_equal "inside", read_entry(stored_zip("../../etc/passwd" => "inside"), "../../etc/passwd")
  end

  test "finds a name in the form of files.txt" do
    zip = stored_zip("new\nline.txt" => "escaped", "caf\u00e9.txt" => "utf-8", "bad\xFF.txt".b => "bytes")

    assert_equal "escaped", zip.read(zip.find("\"#{ROOT}/new\\nline.txt\""), limit: 100)
    assert_equal "utf-8", read_entry(zip, "caf\u00e9.txt")
    assert_equal "bytes", zip.read(zip.find("\"#{ROOT}/bad\\xFF.txt\""), limit: 100)
  end

  test "two names that are not UTF-8 stay different, and two entries with one name are refused" do
    zip = stored_zip("a\xFE.js".b => "one", "a\xFF.js".b => "two", "a\\b" => "three", "a/b" => "four")

    assert_equal "one", zip.read(zip.find("\"#{ROOT}/a\\xFE.js\""), limit: 100)
    assert_equal "two", zip.read(zip.find("\"#{ROOT}/a\\xFF.js\""), limit: 100)
    error = assert_raises(StoredZip::Unreadable) { zip.find("#{ROOT}/a/b") }
    assert_match(/Two files/, error.message)
  end

  test "refuses an entry past the limit" do
    zip = stored_zip("a.txt" => "x" * 101)

    assert_raises(StoredZip::TooLarge) { read_entry(zip, "a.txt", limit: 100) }
    assert_equal 101, read_entry(zip, "a.txt", limit: 101).bytesize
  end

  test "the limit counts the bytes that come out, not the size in the header" do
    zip = StoredZip.new(blob(zip_of("bomb.txt" => "\0" * 20.megabytes)))
    entry = zip.find("#{ROOT}/bomb.txt").with(size: 10)

    assert_raises(StoredZip::TooLarge) { zip.read(entry, limit: 1.megabyte) }
  end

  test "an entry that does not match its checksum is unreadable" do
    zip = stored_zip("a.txt" => "first")

    error = assert_raises(StoredZip::Unreadable) { zip.read(zip.find("#{ROOT}/a.txt").with(crc: 1), limit: 100) }
    assert_match(/checksum/, error.message)
  end

  test "a file that is not a zip, a cut zip and an offset outside the zip are unreadable" do
    assert_raises(StoredZip::Unreadable) { StoredZip.new(blob("not a zip")).find("a") }
    assert_raises(StoredZip::Unreadable) { StoredZip.new(blob(zip_of("a.txt" => "first")[0...-30])).find("a") }

    zip = stored_zip("a.txt" => "first")
    assert_raises(StoredZip::Unreadable) { zip.read(zip.find("#{ROOT}/a.txt").with(offset: 10.gigabytes), limit: 100) }
  end

  test "reads the sizes and the offset from the zip64 field" do
    data = zip_of("a.txt" => "first", "b.txt" => "second").b
    plain = StoredZip.new(blob(data)).find("#{ROOT}/b.txt")
    at = data.rindex("PK\x01\x02".b)
    ending = data.rindex("PK\x05\x06".b)
    header = data.byteslice(at, 46)
    name = data.byteslice(at + 46, header.unpack1("v", offset: 28))
    header[20, 8] = [ 0xFFFFFFFF, 0xFFFFFFFF ].pack("VV")
    header[42, 4] = [ 0xFFFFFFFF ].pack("V")
    extra = [ 1, 24, plain.size, plain.compressed_size, plain.offset ].pack("vvQ<Q<Q<")
    header[30, 2] = [ extra.bytesize ].pack("v")
    start = data.unpack1("V", offset: ending + 16)
    directory = data.byteslice(start...at) + header + name + extra
    record = "PK\x06\x06".b + [ 44, 45, 45, 0, 0, 2, 2, directory.bytesize, start ].pack("Q<vvVVQ<Q<Q<Q<")
    locator = "PK\x06\x07".b + [ 0, start + directory.bytesize, 1 ].pack("VQ<V")
    end_record = "PK\x05\x06".b + [ 0, 0, 0xFFFF, 0xFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0 ].pack("vvvvVVv")
    zip = StoredZip.new(blob(data.byteslice(0, start) + directory + record + locator + end_record))

    assert_equal plain, zip.find("#{ROOT}/b.txt")
    assert_equal "second", read_entry(zip, "b.txt")
  end

  private

  def stored_zip(files) = StoredZip.new(blob(zip_of(files)))

  def blob(data)
    ActiveStorage::Blob.create_and_upload!(io: StringIO.new(data), filename: "source.zip", identify: false)
  end

  def read_entry(zip, path, limit: 10.megabytes)
    zip.read(zip.find("#{ROOT}/#{path}"), limit: limit)
  end
end
