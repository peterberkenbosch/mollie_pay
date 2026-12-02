require "test_helper"

module MolliePay
  class SyncableTest < ActiveSupport::TestCase
    class DummyJob < ApplicationJob
      def run_with_retry(&block)
        with_stale_sync_retry(&block)
      end
    end

    test "sync_version defaults to 0 on versioned tables" do
      assert_equal 0, Payment.new.sync_version
      assert_equal 0, Subscription.new.sync_version
      assert_equal 0, SalesInvoice.new.sync_version

      assert_not Refund.column_names.include?("sync_version")
      assert_not Mandate.column_names.include?("sync_version")
      assert_not Chargeback.column_names.include?("sync_version")
    end

    test "UNTRACKED sentinel is distinct from nil" do
      assert_not_nil Syncable::UNTRACKED
      assert_not Syncable::UNTRACKED.equal?(nil)
      assert Syncable::UNTRACKED.frozen?
    end

    test "strictly_stale? identifies disallowed status transitions" do
      model = Class.new(ApplicationRecord) do
        self.table_name = "mollie_pay_refunds"
        include Syncable

        const_set(:ALLOWED_FROM, {
          "queued"     => [],
          "pending"    => %w[ queued ],
          "processing" => %w[ queued pending ],
          "refunded"   => %w[ queued pending processing ]
        }.freeze)
      end

      assert_not model.strictly_stale?("queued", "queued")
      assert_not model.strictly_stale?("queued", "refunded")
      assert_not model.strictly_stale?("processing", "refunded")
      assert model.strictly_stale?("refunded", "queued")
      assert model.strictly_stale?("refunded", "processing")
      assert model.strictly_stale?("processing", "pending")
    end

    test "Syncable keeps internal sync helpers private" do
      assert_not Payment.respond_to?(:build_sync_update_sql)
      assert_not Payment.respond_to?(:sync_existing_record)
      assert_not Payment.respond_to?(:guard_mid_flight_deletion!)
      assert Payment.respond_to?(:sync_from_mollie)
    end

    test "build_sync_update_sql omits nil coalesce columns and includes version bump when enabled" do
      versioned_model = Class.new(ApplicationRecord) do
        self.table_name = "mollie_pay_payments"
        include Syncable
      end

      now = Time.current.change(usec: 123456)
      sql_array = versioned_model.send(
        :build_sync_update_sql,
        attributes: { status: "paid", amount: BigDecimal("10.00") },
        coalesce_attributes: { paid_at: now, failed_at: nil },
        increment_version: true,
        now: now
      )

      sql = sql_array.first
      assert_includes sql, "COALESCE("
      assert_includes sql, "paid_at"
      assert_not_includes sql, "failed_at"
      assert_includes sql, "sync_version = sync_version + 1"
      assert_includes sql, "updated_at = ?"
      assert_equal [ "paid", BigDecimal("10.00"), now, now ], sql_array[1..]
    end

    test "build_sync_update_sql omits sync_version bump when increment_version is false" do
      unversioned_model = Class.new(ApplicationRecord) do
        self.table_name = "mollie_pay_refunds"
        include Syncable
      end

      now = Time.current.change(usec: 0)
      sql_array = unversioned_model.send(
        :build_sync_update_sql,
        attributes: { status: "refunded" },
        coalesce_attributes: { refunded_at: now },
        increment_version: false,
        now: now
      )

      assert_not_includes sql_array.first, "sync_version"
    end

    test "build_sync_update_sql casts ISO8601 datetime strings to Time values" do
      invoice_model = Class.new(ApplicationRecord) do
        self.table_name = "mollie_pay_sales_invoices"
        include Syncable
      end

      sql_array = invoice_model.send(
        :build_sync_update_sql,
        attributes: { due_at: "2026-03-31T12:00:00+00:00" },
        increment_version: false
      )

      assert_kind_of Time, sql_array[1]
      assert_equal Time.utc(2026, 3, 31, 12, 0, 0), sql_array[1]
    end

    test "with_stale_sync_retry succeeds on attempt 1 with zero retries" do
      attempts = 0
      result = DummyJob.new.run_with_retry do
        attempts += 1
        :ok
      end

      assert_equal :ok, result
      assert_equal 1, attempts
    end

    test "with_stale_sync_retry retries StaleSyncError up to 3 total attempts" do
      attempts = 0
      result = DummyJob.new.run_with_retry do
        attempts += 1
        raise StaleSyncError, "conflict" if attempts < 3
        :recovered
      end

      assert_equal :recovered, result
      assert_equal 3, attempts
    end

    test "with_stale_sync_retry re-raises StaleSyncError after 3 failed attempts" do
      attempts = 0

      assert_raises(StaleSyncError) do
        DummyJob.new.run_with_retry do
          attempts += 1
          raise StaleSyncError, "still conflicting"
        end
      end

      assert_equal 3, attempts
    end

    test "with_stale_sync_retry does not retry unrelated exceptions" do
      attempts = 0

      assert_raises(Mollie::RequestError) do
        DummyJob.new.run_with_retry do
          attempts += 1
          raise Mollie::RequestError.new({})
        end
      end

      assert_equal 1, attempts
    end

    test "with_stale_sync_retry runs uncached so QueryCache does not replay stale reads" do
      payment = mollie_pay_payments(:acme_oneoff)
      seen_versions = []

      ActiveRecord::Base.cache do
        DummyJob.new.run_with_retry do
          version = Payment.where(mollie_id: payment.mollie_id).pick(:sync_version)
          seen_versions << version

          if seen_versions.size == 1
            Payment.where(id: payment.id).update_all("sync_version = sync_version + 1")
            raise StaleSyncError, "retry"
          end
        end
      end

      assert_equal [ 0, 1 ], seen_versions
    end
  end
end
