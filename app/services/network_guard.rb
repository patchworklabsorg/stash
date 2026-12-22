require "ipaddr"
require "socket"

# Keeps the archiver off private and internal networks. Stash fetches URLs that people send, so
# without this a URL like http://10.0.0.5/ or http://169.254.169.254/ (a cloud metadata service)
# would make the worker read a host on its own network and store the answer as an archive.
#
# Every connection the worker makes for a capture passes through here:
#   - Ruby HTTP (Capturers::Download, the GitHub API) resolves with #address_for! and connects
#     to the address it checked, so a DNS answer cannot change between the check and the use.
#   - The tools (git, yt-dlp, gallery-dl, Chromium) reach the network through
#     Capturers::EgressProxy, which checks each host the same way.
#   - Archive validates the URL with #private_host?, so a person gets the error at once.
#
# One sender goes to the private network on purpose: Events::Sender, which posts signed events to
# the patch apps that the environment names. It has its own, narrower address check, and nothing
# that a person or a page sends reaches it.
#
# A host is refused when any of its addresses is not public. The list below is the IANA special
# purpose registries for IPv4 and IPv6, plus the ranges that carry an IPv4 address inside IPv6.
module NetworkGuard
  # The host resolves to an address that is not on the public internet.
  class PrivateAddress < StandardError; end

  BLOCKED_RANGES = %w[
    0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24
    192.0.2.0/24 192.31.196.0/24 192.52.193.0/24 192.88.99.0/24 192.168.0.0/16 192.175.48.0/24
    198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 240.0.0.0/4
    ::/128 ::1/128 ::ffff:0:0/96 64:ff9b::/96 64:ff9b:1::/48 100::/64 2001::/23 2001:db8::/32
    2002::/16 3fff::/20 5f00::/16 fc00::/7 fe80::/10 fec0::/10 ff00::/8
  ].map { |range| IPAddr.new(range) }.freeze
  LOOKUP_TIMEOUT = 5

  module_function

  # True when `ip` (an IPAddr or a string) is on the public internet.
  def public_address?(ip)
    ip = IPAddr.new(ip.to_s) unless ip.is_a?(IPAddr)
    ip = ip.native if ip.ipv4_mapped? || ip.ipv4_compat?
    BLOCKED_RANGES.none? { |range| range.family == ip.family && range.include?(ip) }
  rescue IPAddr::Error
    false
  end

  # The addresses of `host`, as strings. An IP literal is its own address. Raises SocketError
  # when the name does not resolve.
  def addresses(host)
    host = host.to_s.delete_prefix("[").delete_suffix("]")
    return [ IPAddr.new(host).to_s ] if ip_literal?(host)

    lookup(host)
  end

  # The resolver. The tests swap it (stub_method), so no test asks DNS.
  def lookup(host)
    Addrinfo.getaddrinfo(host, nil, nil, :STREAM, nil, 0, timeout: LOOKUP_TIMEOUT).map(&:ip_address).uniq
  end

  # The addresses to connect to for `host`, in order, after every one of them is checked.
  # Raises PrivateAddress for a private one, and SocketError when the name does not resolve.
  def addresses_for!(host)
    list = addresses(host)
    raise SocketError, "#{host} has no address" if list.empty?

    blocked = list.find { |ip| !public_address?(ip) }
    raise PrivateAddress, "#{host} resolves to #{blocked}, a private or internal address" if blocked

    list
  end

  def address_for!(host)
    addresses_for!(host).first
  end

  # True when the host of `url` is, or resolves to, a private address. A name that does not
  # resolve, or a lookup that times out, is not private here: the capture checks again on every
  # connection and reports it as not found.
  def private_host?(url)
    host = URI.parse(url.to_s).host
    return false if host.blank?

    address_for!(host)
    false
  rescue PrivateAddress
    true
  rescue SocketError, SystemCallError, IO::TimeoutError, URI::InvalidURIError
    false
  end

  def ip_literal?(host)
    IPAddr.new(host)
    true
  rescue IPAddr::Error
    false
  end
end
