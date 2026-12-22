# The help page: the bookmarklet that opens the "archive a URL" form with the current page's URL.
# Only for people who can use that form.
class HelpController < ApplicationController
  def show
    authorize Archive, :create?
  end
end
