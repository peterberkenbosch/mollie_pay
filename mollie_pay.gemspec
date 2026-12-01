require_relative "lib/mollie_pay/version"

Gem::Specification.new do |spec|
  spec.name        = "mollie_pay"
  spec.version     = MolliePay::VERSION
  spec.authors     = [ "Peter Berkenbosch" ]
  spec.email       = [ "info@peterberkenbosch.nl" ]
  spec.homepage    = "https://github.com/peterberkenbosch/mollie_pay"
  spec.summary     = "Mollie payments engine for Rails SaaS applications"
  spec.description = "A headless Rails engine that bridges Mollie payments with SaaS billing patterns. Subscriptions, mandates, one-off payments and webhooks."
  spec.license     = "MIT"

  # UUIDv7 primary keys use SecureRandom.uuid_v7, added in Ruby 3.3 (engine-family charter).
  spec.required_ruby_version = ">= 3.3"

  # Prevent pushing this gem to RubyGems.org. To allow pushes either set the "allowed_push_host"
  # to allow pushing to a single host or delete this section to allow pushing to any host.
  spec.metadata["allowed_push_host"] = "TODO: Set to 'http://mygemserver.com'"

  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = "https://github.com/peterberkenbosch/mollie_pay"

  # The guides the README links to. Plans, solutions and RELEASING.md stay out.
  spec.files = Dir.chdir(File.expand_path(__dir__)) do
    Dir["{app,config,db,lib}/**/*", "MIT-LICENSE", "Rakefile", "README.md",
        "docs/{api,mandates,request-signing,testing,tutorial,webhooks}.md"]
  end

  spec.add_dependency "rails", ">= 8.1.2"
  spec.add_dependency "mollie-api-ruby", ">= 4.19.0"
end
