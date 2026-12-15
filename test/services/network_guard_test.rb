require "test_helper"

# The resolver is FakeDns (test_helper): no test asks DNS.
class NetworkGuardTest < ActiveSupport::TestCase
  test "public addresses pass" do
    %w[93.184.215.14 1.1.1.1 2606:4700:4700::1111].each do |ip|
      assert NetworkGuard.public_address?(ip), ip
    end
  end

  test "private, internal and special addresses are refused" do
    %w[
      10.1.2.3 172.16.0.1 192.168.1.1 127.0.0.1 0.0.0.0 169.254.169.254 100.100.100.100 224.0.0.1
      255.255.255.255 ::1 :: fd00::1 fe80::1 ff02::1 ::ffff:10.0.0.1 ::ffff:127.0.0.1 64:ff9b::a00:1
      2002:a00:1:: 2001:db8::1 not-an-ip
    ].each do |ip|
      assert_not NetworkGuard.public_address?(ip), ip
    end
  end

  test "address_for! answers a checked address" do
    assert_equal FakeDns::PUBLIC, NetworkGuard.address_for!("example.org")
    assert_equal "1.1.1.1", NetworkGuard.address_for!("1.1.1.1")
    assert_equal "2606:4700:4700::1111", NetworkGuard.address_for!("[2606:4700:4700::1111]")
  end

  test "a host is refused when any of its addresses is private" do
    %w[localhost intranet.example metadata.example mixed.example v6-private.example 10.0.0.1 [::1]].each do |host|
      assert_raises(NetworkGuard::PrivateAddress, host) { NetworkGuard.address_for!(host) }
    end
  end

  test "a name that does not resolve is a SocketError" do
    assert_raises(SocketError) { NetworkGuard.address_for!("missing.example") }
  end

  test "private_host? reads the host of a URL" do
    assert NetworkGuard.private_host?("http://intranet.example/wiki")
    assert NetworkGuard.private_host?("http://127.0.0.1:3000/")
    assert_not NetworkGuard.private_host?("https://github.com/someone/project")
    assert_not NetworkGuard.private_host?("https://missing.example/"), "a missing name is not_found later"
  end
end
