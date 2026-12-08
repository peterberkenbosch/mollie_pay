# Releasing New Versions

This document describes the release process for `mollie_pay`.

## Overview

We follow [Semantic Versioning](https://semver.org/):
- **MAJOR** (X.0.0): Breaking changes requiring host app modifications
- **MINOR** (0.X.0): New features, backward compatible
- **PATCH** (0.0.X): Bug fixes, backward compatible

## Pre-Release Checklist

Before cutting a release, ensure:

1. **All tests pass**: `bin/rails test`
2. **Linting passes**: `bundle exec rubocop`
3. **CHANGELOG.md updated** with all changes since last release
4. **Version bumped** in `lib/mollie_pay/version.rb`
5. **`Gemfile.lock` refreshed** to the new version (run `bundle install` after the bump)
6. **Migration notes added** to CHANGELOG if schema changes
7. **README.md updated** with any new features or API changes

## Step-by-Step Release Process

### 1. Update CHANGELOG.md

Add a new section at the top following [Keep a Changelog](https://keepachangelog.com/) format:

```markdown
## [X.Y.Z] - YYYY-MM-DD

### Added
- New features

### Changed
- Changes to existing functionality

### Deprecated
- Soon-to-be removed features

### Removed
- Now removed features

### Fixed
- Bug fixes

### Security
- Security improvements
```

**Important:** If the release requires database migrations, add a "Migration Required" section:

```markdown
### Migration Required
- Run `bin/rails mollie_pay:install:migrations db:migrate` for the new index on `mollie_pay_subscriptions.name`
```

### 2. Bump Version

Edit `lib/mollie_pay/version.rb`:

```ruby
module MolliePay
  VERSION = "X.Y.Z"
end
```

Then refresh the lockfile so it pins the new version:

```bash
bundle install
```

`mollie_pay` is a path gem, so `Gemfile.lock` records `mollie_pay (X.Y.Z)`. CI runs
bundler in **frozen mode**, which fails if the gemspec version and the lockfile disagree.
Skipping this step turns CI red on the release commit. Confirm `Gemfile.lock` now shows the
new version (`grep 'mollie_pay (' Gemfile.lock`).

### 3. Create Release Commit

Commit the version, changelog, and lockfile with a conventional commit message:

```bash
git add lib/mollie_pay/version.rb CHANGELOG.md Gemfile.lock
git commit -m "chore: Bump version to X.Y.Z"
```

### 4. Tag the Release

Create an annotated tag matching the version:

```bash
git tag -a vX.Y.Z -m "Release vX.Y.Z"
```

### 5. Push to GitHub

```bash
git push origin master
git push origin vX.Y.Z
```

### 6. Create GitHub Release

Navigate to [GitHub Releases](https://github.com/peterberkenbosch/mollie_pay/releases) and click "Draft a new release".

**Release details:**
- **Tag version**: `vX.Y.Z` (select existing tag)
- **Release title**: `vX.Y.Z`
- **Description**: Copy the relevant CHANGELOG section (without the version header)

Example release body:

```markdown
### Added
- Named subscriptions: `name` column on subscriptions (default: `"default"`)
  enables multiple concurrent subscriptions per customer
- `name:` keyword argument on `mollie_subscribe`, `mollie_cancel_subscription`,
  `mollie_subscribed?`, and `mollie_subscription` (default: `"default"`)

### Migration Required
- Run `bin/rails mollie_pay:install:migrations db:migrate` for the
  `name` column and partial unique index on subscriptions
```

### 7. Publish to RubyGems.org

The gem is published to [RubyGems.org](https://rubygems.org/gems/mollie_pay). Build it from the tagged commit, push it, and remove the local `.gem` file:

```bash
gem build mollie_pay.gemspec
gem push mollie_pay-X.Y.Z.gem
rm mollie_pay-X.Y.Z.gem
```

## Post-Release

1. Verify the GitHub release is public and the new version appears on [RubyGems.org](https://rubygems.org/gems/mollie_pay) (`gem search '^mollie_pay$' -r -a`)
2. Test installation from RubyGems: `gem "mollie_pay", "~> X.Y"`
3. Update any deployment documentation referencing the new version

## Version History

| Version | Date | Key Changes |
|---------|------|-------------|
| v0.11.0 | 2026-12-08 | Refund cancellation (`mollie_cancel_refund`), global read-only list operations (`MolliePay.payments`, `refunds`, `chargebacks`, `subscriptions`), caller-supplied `idempotency_key:` and replay-safe persistence for sales invoice creation, fix `MolliePay.sales_invoices` HAL `_embedded.invoices` lookup |
| v0.10.0 | 2026-12-04 | First RubyGems.org release; request signing, async `NotifyBillableJob` hooks, `Syncable` stale-response protection, `SalesInvoice` next-gen webhook sync, `Payment#mandate` + `mollie_subscribe(mandate:)`, `Payment#created_at_mollie`, zero-amount first payments, scheduled `SyncSubscriptionsJob` |
| v0.9.0 | 2026-11-19 | Billink (BNPL) manual capture & release authorization, Pay by Bank first payments |
| v0.8.0 | 2026-11-19 | `decimal(15,4)` money columns (ADR 006), half-up `MolliePay.mollie_amount` rounding |
| v0.7.0 | 2026-07-14 | UUIDv7 string primary keys, Ruby 3.3+ requirement |
| v0.6.0 | 2026-07-13 | `BigDecimal` amounts across public API and storage |
| v0.5.0 | 2026-03-27 | Sales Invoices API, mandate create/revoke, customer GDPR delete, next-gen webhooks |
| v0.4.0 | 2026-03-17 | Drop WebhookEvent, 37signals-style webhook simplification |
| v0.3.0 | 2026-03-17 | Named subscriptions support |
| v0.2.0 | 2026-03-17 | Through associations, idempotency guards, metadata |
| v0.1.0 | 2026-03-01 | Initial release |

## Questions?

See the [GitHub repository](https://github.com/peterberkenbosch/mollie_pay) for issues and discussions.
