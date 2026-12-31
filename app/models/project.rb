# A project of a patch app: every archive and follow whose reference.project has one value. It is
# not a table. A project id is unique for one app only, so the app is a part of the key.
#
# `app` is the Weave client_id that the archives carry, or Follow::STASH_OWNER for the archives
# that people make with a project and no app.
class Project < Data.define(:app, :id)
  # The longest project id with a page, in characters. An index row has a size limit in Postgres,
  # and a reference can hold a value of any length. Archive::PROJECT_INDEXED has the same number.
  MAX_ID = 200

  # The project of an archive or a follow, or nil when its reference names none that can have a
  # page. The index leaves out an id that is longer than MAX_ID.
  def self.of(record)
    value = record.reference["project"]
    return nil unless value.is_a?(String) || value.is_a?(Integer)

    id = value.to_s
    app = record.is_a?(Follow) ? record.owner : record.client_id
    new(app: app.presence || Follow::STASH_OWNER, id: id) if id.present? && id.length <= MAX_ID
  end

  # The apps that a person can pick for an archive made by hand: those that sent a project before.
  def self.apps
    apps = Archive.where(Archive::PROJECT_INDEXED).distinct.pluck(:client_id)
    apps |= Follow.where.not(reference_key: "").distinct.pluck(:owner)
    (apps.compact - [ Follow::STASH_OWNER ]).sort
  end

  def archives
    # A person's archive has no client_id. See ArchivesController#create.
    client_ids = app == Follow::STASH_OWNER ? [ nil, app ] : app
    Archive.where(client_id: client_ids).where(Archive::PROJECT_INDEXED).where("archives.reference ->> 'project' = ?", id)
  end

  # What the app keeps of the project for its staff, or nothing. ResultRecordPolicy holds the rules.
  def results
    ResultRecord.where(client_id: app, project: id)
  end

  def follows
    Follow.where(owner: app).where("follows.reference ->> 'project' = ?", id)
  end
end
