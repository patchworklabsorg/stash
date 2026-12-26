require "active_support/core_ext/integer/time"

Rails.application.configure do
  # Settings specified here will take precedence over those in config/application.rb.

  config.enable_reloading = false

  # Eager load code on boot for better performance and memory savings (ignored by Rake tasks).
  config.eager_load = true

  config.consider_all_requests_local = false

  config.action_controller.perform_caching = true

  # Cache assets for far-future expiry since they are all digest stamped.
  config.public_file_server.headers = { "cache-control" => "public, max-age=#{1.year.to_i}" }

  # Assume all access to the app is happening through a SSL-terminating reverse proxy.
  config.assume_ssl = true

  # Force all access to the app over SSL, use Strict-Transport-Security, and use secure cookies.
  config.force_ssl = true

  # Skip http-to-https redirect for the health check: the proxy on the host asks it over plain HTTP.
  config.ssl_options = { redirect: { exclude: ->(request) { request.path == "/up" } } }

  # Log to STDOUT with the current request id as a default log tag.
  config.log_tags = [ :request_id ]
  config.logger   = ActiveSupport::TaggedLogging.logger(STDOUT)

  # Change to "debug" to log everything (including potentially personally-identifiable information!).
  config.log_level = ENV.fetch("RAILS_LOG_LEVEL", "info")

  # Prevent health checks from clogging up the logs.
  config.silence_healthcheck_path = "/up"

  config.active_support.report_deprecations = false

  # Weave introspection answers are cached in each process. Nothing else needs a shared cache.
  config.cache_store = :memory_store, { size: 32.megabytes }

  # Artifacts go to the S3-compatible bucket (config/storage.yml), unless STASH_STORAGE_SERVICE says otherwise.
  config.active_storage.service = ENV.fetch("STASH_STORAGE_SERVICE", "s3").to_sym

  # Enable locale fallbacks for I18n (makes lookups for any locale fall back to
  # the I18n.default_locale when a translation cannot be found).
  config.i18n.fallbacks = true

  config.active_record.dump_schema_after_migration = false

  config.active_record.attributes_for_inspect = [ :id ]

  # The proxy on the host sets the Host header. Allow the deployed names and the health check.
  config.hosts = ENV.fetch("STASH_HOSTS", "").split(",").map(&:strip).reject(&:empty?)
  config.host_authorization = { exclude: ->(request) { request.path == "/up" } }
end
