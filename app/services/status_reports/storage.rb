module StatusReports
  # The bytes, files and archives that Stash holds: in total, added in GROWTH_DAYS, for each kind,
  # for each app and for the follows that hold the most. Every attempt's files count.
  module Storage
    GROWTH_DAYS = 30
    LARGEST = 10

    def self.call(now: Time.current)
      since = now - GROWTH_DAYS.days
      {
        total: totals(Artifact.all, Archive.all),
        added: totals(Artifact.where(created_at: since..), Archive.where(created_at: since..)),
        kinds: grouped(:kind),
        # No client_id: a person or a follow of Stash made the archive.
        apps: grouped(:client_id),
        follows: largest_follows
      }
    end

    def self.totals(files, archives)
      { bytes: files.sum(:byte_size).to_i, files: files.count, archives: archives.count }
    end

    # One row for each value of an archives column, the largest first.
    def self.grouped(column)
      files = files_by("archives.#{column}")
      Archive.group(column).count.map { |value, archives|
        bytes, count = files.fetch(value, [ 0, 0 ])
        { name: value, bytes: bytes, files: count, archives: archives }
      }.sort_by { |row| -row[:bytes] }
    end

    def self.largest_follows
      files = files_by("archives.follow_id", Artifact.where.not(archives: { follow_id: nil }).order(Arel.sql("SUM(artifacts.byte_size) DESC")).limit(LARGEST))
      follows = Follow.where(id: files.keys).index_by(&:id)
      archives = Archive.where(follow_id: files.keys).group(:follow_id).count
      files.filter_map do |id, (bytes, count)|
        follow = follows[id]
        { id: follow.public_id, url: follow.url, bytes: bytes, files: count, archives: archives[id] } if follow
      end
    end

    # { value => [bytes, files] }
    def self.files_by(column, files = Artifact.all)
      files.joins(capture: :archive).group(column)
        .pluck(Arel.sql(column), Arel.sql("SUM(artifacts.byte_size)"), Arel.sql("COUNT(*)"))
        .to_h { |value, bytes, count| [ value, [ bytes.to_i, count ] ] }
    end
    private_class_method :totals, :grouped, :largest_follows, :files_by
  end
end
