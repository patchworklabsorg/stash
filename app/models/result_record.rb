# The results that a patch app keeps of one completed project, for staff only. Stash holds metadata:
# the project, the list of files with sizes and SHA-256, and the link to the app's page. The files stay
# in the app's storage, and the app checks who opens its page.
#
# It is not an Archive, on purpose. Every reader can open every archive, and the archive API answers
# any patch app. A table of its own keeps these rows out of each of those queries. ResultRecordPolicy
# shows them to admins only.
#
# One per app and project. The app replaces it (Api::V1::ResultsController) or removes it.
class ResultRecord < CentralRecord
  # The prefix "res" is registered in internal-docs (encoded-id-prefixes.md).
  include EncodedIds::UuidIdentifiable
  set_public_id_prefix "res"

  MAX_FILES = 20_000
  MAX_FILE_NAME = 1024
  FILE_KEYS = %w[name size_bytes sha256].freeze
  # The largest size that the sum of MAX_FILES sizes can have in a bigint column.
  MAX_FILE_BYTES = (2**63 - 1) / MAX_FILES
  MAX_REFERENCE_KEYS = 30
  MAX_REFERENCE_VALUE = 2048
  # The query of a URL, which can hold the signature of a storage URL, and a signature without the URL,
  # as in the name of a file that wget saved. `%3F`, `%26` and `%3D` are `?`, `&` and `=`.
  SIGNATURE = %r{(https?://[^\s?]*)\?\S*|(?:[?&]|%3F|%26)(?:X-Amz-|X-Goog-|(?:Signature|sig)(?:=|%3D))\S*}i

  validates :client_id, :project, :url, presence: true
  validates :project, length: { maximum: Project::MAX_ID }, format: { without: SIGNATURE }
  validates :url, length: { maximum: 2048 }
  validate :url_is_a_plain_page
  validate :reference_is_flat
  validate :files_are_complete

  before_validation :normalize

  scope :recent, -> { order(created_at: :desc, id: :desc) }
  # The list of files can be megabytes, and a list of records does not show it.
  scope :without_files, -> { select(column_names - [ "files" ]) }
  # Records whose project, app page or any reference value has the term. A blank term matches all.
  scope :matching, lambda { |term|
    term = term.to_s.delete("\0").strip.first(200)
    next all if term.empty?

    where(<<~SQL.squish, p: "%#{sanitize_sql_like(term)}%")
      result_records.project ILIKE :p OR result_records.url ILIKE :p
      OR EXISTS (SELECT 1 FROM jsonb_each_text(result_records.reference) AS ref(key, value) WHERE ref.value ILIKE :p)
    SQL
  }

  # Makes the app's record of the project, or replaces what it says. Returns [record, created?].
  # Raises ActiveRecord::RecordInvalid for bad values, and then changes nothing.
  def self.store!(client_id:, project:, url:, reference:, files:)
    key = { client_id: client_id, project: project }
    transaction(requires_new: true) do
      # On the locked row, so two requests at the same time never leave a mix of both.
      record = lock.find_by(key) || new(key)
      created = record.new_record?
      record.update!(url: url, reference: reference, files: files)
      [ record, created ]
    end
  rescue ActiveRecord::RecordNotUnique
    retry # Another request made it first: replace that one.
  end

  def title
    reference["project_title"].presence || project
  end

  private

  def normalize
    self.url = url.to_s.strip
    self.reference = reference.merge("project" => project).to_h { |key, value| [ unsigned(key), unsigned(value) ] } if reference.is_a?(Hash)
    return unless files_valid?

    self.files = files.map { |file| file.slice(*FILE_KEYS).merge("name" => unsigned(file["name"])) }
    self.files_count = files.size
    self.total_bytes = files.sum { |file| file["size_bytes"] }
  end

  # Stash never holds a signed URL, wherever an app puts it. The text is cut and not refused, so one
  # file with such a name does not cost the project its record. A cut never makes a text longer.
  def unsigned(text)
    text.is_a?(String) ? text.gsub(SIGNATURE, '\1?') : text
  end

  # `project` does not count: Stash sets it.
  def reference_is_flat
    flat = reference.is_a?(Hash) && reference.except("project").size <= MAX_REFERENCE_KEYS && reference.all? do |key, value|
      [ key, value ].all? { |text| storable?(text, MAX_REFERENCE_VALUE) }
    end
    errors.add(:reference, "must be a flat object of at most #{MAX_REFERENCE_KEYS} strings") unless flat
  end

  # A signed storage URL carries its signature in the query, so a link with a query is refused: anyone
  # who sees such a link can download the file.
  def url_is_a_plain_page
    uri = URI.parse(url.to_s)
    return errors.add(:url, "must be an http or https URL") unless uri.is_a?(URI::HTTP) && uri.host.present?

    errors.add(:url, "must be a page, without a query, a fragment or a password") if uri.query || uri.fragment || uri.userinfo || url.match?(SIGNATURE)
  rescue URI::Error
    errors.add(:url, "is not a valid URL")
  end

  def files_are_complete
    return if files_valid?

    errors.add(:files, "must be a list of at most #{MAX_FILES} objects with a name, size_bytes and sha256")
  end

  def files_valid?
    files.is_a?(Array) && files.size <= MAX_FILES && files.all? { |file| file_valid?(file) }
  end

  def file_valid?(file)
    return false unless file.is_a?(Hash)

    name, size, sha256 = file.values_at(*FILE_KEYS)
    name.present? && storable?(name, MAX_FILE_NAME) && storable?(sha256, 64) && sha256.match?(/\A\h{64}\z/) &&
      size.is_a?(Integer) && size.between?(0, MAX_FILE_BYTES)
  end

  # Postgres refuses a null byte.
  def storable?(text, max)
    text.is_a?(String) && text.length <= max && text.exclude?("\0")
  end
end
