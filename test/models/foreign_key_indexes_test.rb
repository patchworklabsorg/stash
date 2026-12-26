require "test_helper"

# Each *_id column needs an index that starts with it. For a polymorphic pair, the index can start
# with the *_type column and then the *_id column. A partial index counts only when its condition is
# that the column is not null, because any other condition leaves out rows.
class ForeignKeyIndexesTest < ActiveSupport::TestCase
  # Columns with no index today. A new column gets an index, not a place in this list.
  WITHOUT_INDEX = [
    "archives.client_id", # both indexes are partial, so the app filter of ArchiveFilter has none
    "event_deliveries.client_id", # a Weave client id, and no query looks rows up by it
    "follows.last_archive_id",
    "good_jobs.retried_good_job_id" # good_job ignores this column
  ].freeze

  test "every *_id column has an index that starts with it" do
    assert_equal WITHOUT_INDEX.sort, columns_without_index.sort
  end

  test "a column with no index is found, and an index that starts with another column does not count" do
    connection.create_table(:index_samples, id: :uuid) do |t|
      t.uuid :bare_id
      t.uuid :second_id
      t.uuid :first_id
      t.string :owner_type
      t.uuid :owner_id
      t.uuid :partial_id
      t.uuid :present_id
      t.index :partial_id, where: "owner_type = 'Archive'"
      t.index :present_id, where: "present_id IS NOT NULL"
      t.index [ :first_id, :second_id ]
      t.index [ :owner_type, :owner_id ]
    end

    connection.create_table(:key_samples, primary_key: [ :left_id, :right_id ]) do |t|
      t.uuid :left_id
      t.uuid :right_id
    end

    assert_equal %w[index_samples.bare_id index_samples.partial_id index_samples.second_id key_samples.right_id], (columns_without_index - WITHOUT_INDEX).sort
  end

  private

  def connection = CentralRecord.connection

  def columns_without_index
    connection.tables.flat_map do |table|
      ids = connection.columns(table).map(&:name).select { |name| name.end_with?("_id") }
      indexes = connection.indexes(table)
      ids.reject { |id| connection.primary_keys(table).first == id || indexes.any? { |index| covers?(index, id) } }
        .map { |id| "#{table}.#{id}" }
    end
  end

  def covers?(index, id)
    return false unless index.where.nil? || index.where == "(#{id} IS NOT NULL)"

    first, second = first_columns(index)
    first == id || (second == id && type_of?(first, id))
  end

  # subject_type is the type of subject_id, and of subject_public_id.
  def type_of?(column, id)
    column.end_with?("_type") && id.start_with?(column.delete_suffix("type"))
  end

  # An index with an expression gives its columns as one string.
  def first_columns(index)
    columns = index.columns
    columns = columns.split(",").map { |column| column[/\w+/] } if columns.is_a?(String)
    columns.first(2)
  end
end
