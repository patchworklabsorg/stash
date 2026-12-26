require "test_helper"

# Each *_id column needs an index that starts with it. For a polymorphic pair, the index can start
# with the *_type column and then the *_id column.
class ForeignKeyIndexesTest < ActiveSupport::TestCase
  # Columns with no index today. A new column gets an index, not a place in this list.
  WITHOUT_INDEX = %w[event_deliveries.client_id follows.last_archive_id good_jobs.retried_good_job_id].freeze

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
      t.index [ :first_id, :second_id ]
      t.index [ :owner_type, :owner_id ]
    end

    assert_equal %w[index_samples.bare_id index_samples.second_id], (columns_without_index - WITHOUT_INDEX).sort
  end

  private

  def connection = CentralRecord.connection

  def columns_without_index
    connection.tables.flat_map do |table|
      ids = connection.columns(table).map(&:name).select { |name| name.end_with?("_id") }
      starts = connection.indexes(table).map { |index| first_columns(index) }
      ids.reject { |id| starts.any? { |first, second| first == id || (second == id && type_of?(first, id)) } }
        .map { |id| "#{table}.#{id}" }
    end
  end

  # subject_type is the type of subject_id, and of subject_public_id.
  def type_of?(column, id)
    column.end_with?("_type") && id.start_with?(column.delete_suffix("type"))
  end

  # An index with an expression gives its columns as one string.
  def first_columns(index)
    columns = index.columns
    columns = columns.split(",").map(&:strip) if columns.is_a?(String)
    columns.first(2)
  end
end
