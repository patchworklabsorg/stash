# The JSON shape of a result record in the API, without the list of files that the caller just sent.
class ResultRecordSerializer
  include Rails.application.routes.url_helpers

  def initialize(record)
    @record = record
  end

  def as_json(*)
    r = @record
    {
      id: r.public_id,
      project: r.project,
      url: r.url,
      reference: r.reference,
      files_count: r.files_count,
      total_bytes: r.total_bytes,
      created_at: r.created_at&.iso8601,
      updated_at: r.updated_at&.iso8601,
      page_url: result_url(r, host: Stash::Deployment.public_host || "localhost:3000")
    }
  end
end
