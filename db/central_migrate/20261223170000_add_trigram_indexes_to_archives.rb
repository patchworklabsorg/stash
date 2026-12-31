# The free-text search on the archive list (Archive.matching) read every row: 480 ms on 200,000
# archives for a term with few matches, because the ordered scan on created_at had to walk the
# whole table before it could stop. Trigram indexes answer the ILIKE of each searched field.
#
# In production and staging this migration does NOT create pg_trgm. Stash's role has CONNECT on
# patchwork-central and nothing more (modules/central-db in patchworklabsorg/infra: "GRANT CONNECT
# ON DATABASE"), and CREATE EXTENSION needs CREATE on the database, trusted extension or not. The
# central database host creates it in the "stash" schema, which the role's search_path names, so
# gin_trgm_ops resolves unqualified and no other app's schema gets a new object. Deploy that host
# BEFORE this migration: it stops with the message below when the extension is missing, because an
# index that is quietly left out would leave the search reading every row (docs/deploy.md).
#
# The reference index is on the whole JSON text, not on one key: jsonb_each_text cannot use an
# index, so Archive.matching narrows the rows by the JSON text first and the exact check still
# decides which ones match. See the comment there.
class AddTrigramIndexesToArchives < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  MISSING = <<~MESSAGE
    The gin_trgm_ops operator class is not on this connection's search path.

    Stash cannot add it: its role has CONNECT on patchwork-central and nothing more. The central
    database host creates pg_trgm in the "stash" schema, which the role's search_path names.

    An extension lives in one schema, and one in another schema does not count: the search would
    fail with 'operator class "gin_trgm_ops" does not exist'. When pg_trgm is already in "public",
    check that no other app uses it there, then move it:

      ALTER EXTENSION pg_trgm SET SCHEMA stash;

    See docs/deploy.md, "What the infra module must provide".
  MESSAGE

  INDEXES = {
    "index_archives_on_url_trgm" => :url,
    "index_archives_on_host_trgm" => :host,
    "index_archives_on_note_trgm" => :note,
    "index_archives_on_reference_trgm" => "(reference::text) gin_trgm_ops"
  }.freeze

  def up
    # The local role is a superuser, and nothing else adds the extension to a database that a
    # developer already has.
    enable_extension "pg_trgm" if Rails.env.local? && !trigram_ops?
    raise StandardError, MISSING unless trigram_ops?

    # A CREATE INDEX CONCURRENTLY that fails leaves the index behind with indisvalid = false, and
    # Postgres never uses such an index. With if_not_exists the next run would skip it, report
    # success and leave the search reading every row for good. The deploy makes that likely: the
    # lock timeout is 10 seconds and systemd restarts the container, so no person sees the first
    # failure. So drop a half-built index before building it again.
    invalid_indexes.each do |name|
      say "dropping #{name}, which an earlier run left invalid"
      remove_index :archives, name: name, algorithm: :concurrently, if_exists: true
    end

    INDEXES.each do |name, column|
      options = { name: name, algorithm: :concurrently, if_not_exists: true, using: :gin }
      options[:opclass] = :gin_trgm_ops if column.is_a?(Symbol)
      add_index :archives, column, **options
    end

    still_invalid = invalid_indexes
    raise StandardError, "these indexes are not valid after the build: #{still_invalid.join(", ")}" if still_invalid.any?
  end

  def down
    INDEXES.each_key { |name| remove_index :archives, name: name, algorithm: :concurrently, if_exists: true }
    # pg_trgm stays: another index in the schema may use it, and dropping an extension is not safe
    # to do while the old code still runs. Stash's role could not drop it anyway.
  end

  private

  # True when gin_trgm_ops is usable on this connection, which is what the indexes need. The name
  # of the extension is not enough: extension_enabled? reads pg_available_extensions, which says
  # nothing about the schema the extension went into or whether the search_path names it.
  def trigram_ops?
    select_value(<<~SQL.squish).present?
      SELECT 1 FROM pg_opclass o
      JOIN pg_am a ON a.oid = o.opcmethod
      WHERE o.opcname = 'gin_trgm_ops' AND a.amname = 'gin' AND pg_opclass_is_visible(o.oid)
    SQL
  end

  # The names of this migration's indexes that exist but that Postgres will not use.
  def invalid_indexes
    select_values(<<~SQL.squish)
      SELECT c.relname FROM pg_index i
      JOIN pg_class c ON c.oid = i.indexrelid
      WHERE NOT i.indisvalid AND c.relname IN (#{INDEXES.keys.map { |name| quote(name) }.join(", ")})
    SQL
  end
end
