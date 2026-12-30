# Downloads one artifact. The file comes from Active Storage through a short-lived signed URL,
# so the storage service is never public. Inline for images and PDFs, a download for the rest.
#
# A `view` artifact (the page as one HTML file) also has a viewer: `view` is the Stash page
# around it, `frame` the document itself, served from Stash with a policy that lets it run
# nothing. The frame carries the archived page's own HTML, so it is treated as hostile: no
# scripts, no same-origin rights, no network except the data URLs the file holds.
class ArtifactsController < ApplicationController
  include SandboxedContent

  def show
    artifact = Artifact.includes(:capture).find_by_public_param!(params[:id])
    authorize artifact.archive, :show?
    disposition = artifact.image? || artifact.pdf? ? :inline : :attachment
    # The name of the artifact, not of the blob: an artifact with another name can share the blob.
    redirect_to artifact.file.url(expires_in: 10.minutes, disposition: disposition,
      filename: ActiveStorage::Filename.new(artifact.filename)), allow_other_host: true
  end

  def view
    @artifact = viewable_artifact
    @archive = @artifact.archive
  end

  def frame
    artifact = viewable_artifact
    sandbox_response
    send_data artifact.file.download, type: "text/html; charset=utf-8", disposition: "inline"
  end

  private

  def viewable_artifact
    artifact = Artifact.includes(capture: :archive).find_by_public_param!(params[:id])
    authorize artifact.archive, :show?
    raise ActiveRecord::RecordNotFound unless artifact.view?

    artifact
  end
end
