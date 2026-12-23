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
    # The most branches and tags that one repository may name, and the most bytes of the names and
    # commit ids that the collector keeps. The refs of a repository come from whoever made it, and every one of them stays in
    # memory, so these bound what a follow can ask for. A count alone does not: git puts no limit
    # on the length of a ref name, so 99,999 names of 20 KB each would be 2 GB. Real repositories
    # stay far below both: the largest public ones have tens of thousands of short names.
    MAX_REFS = 100_000
    MAX_REF_BYTES = 8.megabytes
    # The characters that no valid ref name holds, replaced in a name before it is used.
    CONTROL = "\u0000-\u001F\u007F"

    # What changed between two Refs. The values of the *_moved hashes are [from, to].
    Changes = Data.define(:branches_added, :branches_moved, :branches_removed, :tags_added, :tags_moved, :tags_removed) do
      def none?
        to_h.values.all?(&:empty?)
      end
    end

    # The commit of HEAD (nil in a refs.txt), the name of the default branch (nil from ls-remote),
    # and { name => sha }. A tag with a message has the sha of its tag object.
    attr_reader :head, :default, :tags

    # No limit: the caller already holds the whole text in memory, and a part of it must never
    # pass as the whole. ArchivesController caps the bytes it reads from a refs.txt.
    def self.parse(text)
      collector = Collector.new(limit: nil, byte_limit: nil)
      text.each_line(chomp: true) { |line| collector << line }
      collector.refs
    end

    # Reads the lines of `git ls-remote` or of a refs.txt one at a time, so a repository with many
    # refs needs no copy of the whole output. GitRemote#refs streams into it, because the output of
    # a command stops at Subprocess::OUTPUT_CAP and a part of the refs must not look like all of
    # them (#102). `limit` and `byte_limit` bound the memory a repository can ask
    # for; past either the collector is `full?` and keeps no more. Both take nil for no limit.
    class Collector
      attr_reader :count, :bytes

      def initialize(limit: MAX_REFS, byte_limit: MAX_REF_BYTES)
        @limit = limit
        @byte_limit = byte_limit
        @count = 0
        @bytes = 0
        @head = nil
        @default = nil
        @branches = {}
        @tags = {}
      end

      def <<(line)
        # A ref name is bytes: git takes any byte above 0x7F, so a branch name saved in latin-1 is
        # not valid UTF-8 and a regexp on it would raise. GitRemote reads the lines in the reader
        # thread of Subprocess, where a raise would stop the drain of git's pipe and hang the call
        # to its timeout (#102). scrub answers the same bytes as the scrub of the whole output that
        # GitRemote::ls_remote did before, so no stored digest changes.
        line = line.scrub
        if (default = line[%r{\AHEAD -> refs/heads/(.+)\z}, 1])
          @default = default
          return self
        end

        sha, head_ref, kind, name = line.match(LINE)&.captures
        # git's check-ref-format refuses a control character, but a hostile host can still send
        # one, and File.fnmatch in `ignored?` raises on a NUL. That raise would leave the reader
        # thread, like the one above. Marking it keeps the ref, so a change to it is still seen.
        name = name.tr(CONTROL, "\uFFFD") if name
        if sha.nil? then nil
        elsif head_ref then @head = sha
        elsif full? then @count += 1
        elsif kind == "heads" then store(@branches, name, sha)
        # ls-remote adds a "<tag>^{}" line with the commit behind the tag object.
        elsif !name.end_with?("^{}") then store(@tags, name, sha)
        end
        self
      end

      # True once the repository has named more refs than the limit, or more bytes of names and
      # commit ids than the byte limit. The refs collected so far are then a part of the refs, so
      # GitRemote#refs gives no fingerprint. Exactly the limit is not full: nothing was dropped.
      def full?
        (@limit && @count > @limit) || (@byte_limit && @bytes > @byte_limit) || false
      end

      def refs
        Refs.new(head: @head, default: @default, branches: @branches, tags: @tags)
      end

      private

      # Counts what is kept, not what was read: the name and its sha. A peel line, a duplicate name
      # or a git warning is read and dropped, so it costs no budget.
      def store(into, name, sha)
        unless into.key?(name)
          @count += 1
          @bytes += name.bytesize + sha.bytesize
        end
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
