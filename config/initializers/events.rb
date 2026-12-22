# Says at boot which event endpoints (Events::Endpoints) have wrong settings. It names the
# variables, never a value. Those apps get no events; everything else works.
Rails.application.config.after_initialize do
  Events::Endpoints.problems.each { |problem| Rails.logger.error("Events: #{problem}") }
end
