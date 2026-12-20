module Github
  # pwlbot gets read access to a private repository through a collaborator invitation, and an
  # invitation gives access only once pwlbot accepts it. Stash accepts the invitation for one
  # repository when it needs that repository: an access check or a capture that got a 404.
  # It never accepts invitations for other repositories.
  module Invitations
    MAX_PAGES = 3

    # True when pwlbot had an invitation to owner/repo and GitHub took the acceptance.
    def self.accept(owner, repo)
      return false unless Capturers::GithubToken.value

      invitation = find(owner, repo)
      return false unless invitation

      response = Api.request(:patch, "/user/repository_invitations/#{invitation.fetch("id").to_i}")
      accepted = response.is_a?(Net::HTTPSuccess)
      Rails.logger.info("Github::Invitations: #{accepted ? "accepted" : "could not accept"} the invitation to #{owner}/#{repo}")
      accepted
    rescue Capturers::Error, *Capturers::Download::NETWORK_ERRORS, JSON::ParserError, KeyError => e
      Rails.logger.info("Github::Invitations: #{e.class}")
      false
    end

    def self.find(owner, repo)
      full_name = "#{owner}/#{repo}".downcase
      (1..MAX_PAGES).each do |page|
        response = Api.request(:get, "/user/repository_invitations?per_page=100&page=#{page}")
        return nil unless response.is_a?(Net::HTTPSuccess)

        list = JSON.parse(response.body)
        return nil unless list.is_a?(Array)

        found = list.grep(Hash).find { |invitation| invitation.dig("repository", "full_name").to_s.downcase == full_name }
        return found if found
        return nil if list.size < 100
      end
      nil
    end
    private_class_method :find
  end
end
