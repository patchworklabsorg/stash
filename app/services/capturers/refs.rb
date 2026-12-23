require "digest"

module Capturers
  # The branches and tags of a repository with their commits, read from the output of
  # `git ls-remote` (GitRemote#refs) or from the refs.txt of a git capture (Capturers::Git).
  # Follows::Fingerprint takes a digest of them, and the timeline compares two of them.
  #
  # Only branches and tags count. Pull requests (refs/pull/*) and every other kind of ref stay
  # out, and so do the branches in IGNORED_BRANCHES, which a bot or a build writes. A default branch
  # with such a name counts: refs.txt names it, and ls-remote gives its commit as HEAD.
  class Refs
    # "*" matches any text, "/" too.
    IGNORED_BRANCHES = %w[gh-pages dependabot/* renovate/*].freeze
    # "<sha> <ref>" in refs.txt, "<sha>\t<ref>" from ls-remote.
    LINE = %r{\A(\h{40,64})[ \t](?:(HEAD)|refs/(heads|tags)/(.+))\z}
    # The most branches and tags that one repository may name. The refs of a repository come from
    # whoever made it, and every one of them stays in memory, so this bounds what a follow can ask
    # for. Real repositories stay far below it: the largest public ones have tens of thousands.
    MAX_REFS = 100_000

    # What changed between two Refs. The values of the *_moved hashes are [from, to].
    Changes = Data.define(:branches_added, :branches_moved, :branches_removed, :tags_added, :tags_moved, :tags_removed) do
      def none?
        to_h.values.all?(&:empty?)
      end
    end

    # The commit of HEAD (nil in a refs.txt), the name of the default branch (nil from ls-remote),
    # and { name => sha }. A tag with a message has the sha of its tag object.
    attr_reader :head, :default, :tags

    def self.parse(text)
      collector = Collector.new
      text.each_line(chomp: true) { |line| collector << line }
      collector.refs
    end

    # Reads the lines of `git ls-remote` or of a refs.txt one at a time, so a repository with many
    # refs needs no copy of the whole output. GitRemote#refs streams into it, because the output of
    # a command stops at Subprocess::OUTPUT_CAP and a part of the refs must not look like all of
    # them (#102). `limit` bounds the memory a repository can ask for; past it the collector is
    # `full?` and keeps no more.
    class Collector
      attr_reader :count

      def initialize(limit: MAX_REFS)
        @limit = limit
        @count = 0
        @head = nil
        @default = nil
        @branches = {}
        @tags = {}
      end

      def <<(line)
        if (default = line[%r{\AHEAD -> refs/heads/(.+)\z}, 1])
          @default = default
          return self
        end

        sha, head_ref, kind, name = line.match(LINE)&.captures
        if sha.nil? then nil
        elsif head_ref then @head = sha
        elsif full? then @count += 1
        elsif kind == "heads" then store(@branches, name, sha)
        # ls-remote adds a "<tag>^{}" line with the commit behind the tag object.
        elsif !name.end_with?("^{}") then store(@tags, name, sha)
        end
        self
      end

      # True once the repository has named more refs than the limit. The refs collected so far are
      # then a part of the refs, so GitRemote#refs gives no fingerprint.
      def full?
        @count >= @limit
      end

      def refs
        Refs.new(head: @head, default: @default, branches: @branches, tags: @tags)
      end

      private

      def store(into, name, sha)
        @count += 1 unless into.key?(name)
        into[name] = sha
      end
    end

    def self.ignored?(branch)
      IGNORED_BRANCHES.any? { |pattern| ::File.fnmatch(pattern, branch) }
    end

    def initialize(head:, branches:, tags:, default: nil)
      @head = head
      @default = default
      @branches = branches
      @tags = tags
    end

    # The branches that count. `keep` names branches that count although their name is ignored.
    def branches(keep: [ default ])
      @branches.select { |name, _sha| keep.include?(name) || !self.class.ignored?(name) }
    end

    def empty?
      head.nil? && branches.empty? && tags.empty?
    end

    # The same for the same refs in any order. HEAD is in it, so a repository whose default
    # branch has an ignored name still shows a push to that branch.
    def digest
      lines = [ "HEAD #{head}" ] + branches.map { |name, sha| "refs/heads/#{name} #{sha}" } + tags.map { |name, sha| "refs/tags/#{name} #{sha}" }
      Digest::SHA256.hexdigest(lines.sort.join("\n"))
    end

    def changes_since(before)
      # The same names on both sides, so a new default branch does not make an old one look removed.
      keep = [ before.default, default ]
      branches_added, branches_moved, branches_removed = compare(before.branches(keep: keep), branches(keep: keep))
      tags_added, tags_moved, tags_removed = compare(before.tags, tags)
      Changes.new(branches_added:, branches_moved:, branches_removed:, tags_added:, tags_moved:, tags_removed:)
    end

    private

    def compare(before, after)
      moved = after.filter_map { |name, sha| [ name, [ before[name], sha ] ] if before.key?(name) && before[name] != sha }.to_h
      [ after.except(*before.keys), moved, before.except(*after.keys) ]
    end
  end
end
