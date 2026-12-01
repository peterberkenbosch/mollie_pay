source "https://rubygems.org"

# Specify your gem's dependencies in mollie_pay.gemspec.
gemspec

gem "puma"

gem "sqlite3"

# Omakase Ruby styling [https://github.com/rails/rubocop-rails-omakase/]
gem "rubocop-rails-omakase", require: false

# Minitest 6 drops minitest/mock, which railties 8.1 loads and the tests use
# for Model.stub. Stay on 5 until Rails supports 6.
gem "minitest", "~> 5.25"
gem "webmock"

# Start debugger with binding.b [https://github.com/ruby/debug]
# gem "debug", ">= 1.0.0"

gem "mollie-api-ruby", github: "mollie/mollie-api-ruby"
