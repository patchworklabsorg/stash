module HelpHelper
  # The bookmarklet runs on any page and only opens the form in a new tab. The person still
  # presses Archive there. void keeps the page: a javascript: URL that returns a value replaces it.
  def bookmarklet_href
    "javascript:void window.open('#{new_archive_url}?url='+encodeURIComponent(location.href),'_blank','noopener')"
  end
end
