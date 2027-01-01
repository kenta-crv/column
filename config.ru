# This file is used by Rack-based servers to start the application.

require_relative 'config/environment'

# Resume interrupted article runs in single mode (cluster mode starts it in config/puma.rb).
ArticleResumer.ensure_started if ENV["ARTICLE_RESUMER_FROM_RACKUP"] == "1"
run Rails.application
