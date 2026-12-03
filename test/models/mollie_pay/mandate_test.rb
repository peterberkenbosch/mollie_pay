require "test_helper"

module MolliePay
  class MandateTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    test "valid_status? reflects status" do
      assert mollie_pay_mandates(:acme_mandate).valid_status?
    end

    test "valid_status scope returns valid mandates" do
      assert_includes Mandate.valid_status, mollie_pay_mandates(:acme_mandate)
    end

    test "requires valid status" do
      mandate = mollie_pay_mandates(:acme_mandate)
      mandate.status = "nonsense"
      assert_not mandate.valid?
    end

    test "requires method" do
      mandate = mollie_pay_mandates(:acme_mandate)
      mandate.method = nil
      assert_not mandate.valid?
    end

    test "record_from_mollie_mandate creates new mandate from Mollie object" do
      customer = mollie_pay_customers(:acme)
      mollie_mandate = OpenStruct.new(
        id:     "mdt_brand_new",
        status: "valid",
        method: "directdebit"
      )

      mandate = Mandate.record_from_mollie_mandate(mollie_mandate, customer)

      assert_equal "mdt_brand_new", mandate.mollie_id
      assert_equal "valid", mandate.status
      assert_equal "directdebit", mandate.method
      assert_equal customer, mandate.customer
      assert_not_nil mandate.mandated_at
    end

    test "record_from_mollie_mandate updates existing mandate" do
      existing = mollie_pay_mandates(:acme_mandate)
      customer = existing.customer
      mollie_mandate = OpenStruct.new(
        id:     existing.mollie_id,
        status: "invalid",
        method: "creditcard"
      )

      mandate = Mandate.record_from_mollie_mandate(mollie_mandate, customer)

      assert_equal existing.id, mandate.id
      assert_equal "invalid", mandate.status
      assert_equal "creditcard", mandate.method
    end

    # The refresh job and a replayed payment webhook can both have read the
    # mandate as pending before either stored Mollie's "valid".
    test "record_from_mollie_mandate fires the created hook once when two writers saw it pending" do
      customer = mollie_pay_customers(:acme)
      Mandate.create!(customer: customer, mollie_id: "mdt_race", status: "pending", method: "directdebit")
      stale = Mandate.find_by!(mollie_id: "mdt_race")
      valid = OpenStruct.new(id: "mdt_race", status: "valid", method: "directdebit")
      created = []
      Organization.define_method(:on_mollie_mandate_created) { |mandate| created << mandate.mollie_id }

      perform_enqueued_jobs(only: NotifyBillableJob) do
        Mandate.record_from_mollie_mandate(valid, customer)
        Mandate.stub(:find_or_initialize_by, stale) do
          Mandate.record_from_mollie_mandate(valid, customer)
        end
      end

      assert_equal [ "mdt_race" ], created
      assert_equal "valid", Mandate.find_by!(mollie_id: "mdt_race").status
    ensure
      Organization.remove_method(:on_mollie_mandate_created)
    end

    # A refresh that fetched the mandate while it was pending can store that
    # answer after a webhook already stored it valid.
    test "record_from_mollie_mandate keeps a valid mandate valid when a stale pending answer lands" do
      customer = mollie_pay_customers(:acme)
      Mandate.create!(customer: customer, mollie_id: "mdt_stale", status: "pending", method: "directdebit")

      Mandate.record_from_mollie_mandate(OpenStruct.new(id: "mdt_stale", status: "valid", method: "directdebit"), customer)
      Mandate.record_from_mollie_mandate(OpenStruct.new(id: "mdt_stale", status: "pending", method: "directdebit"), customer)

      mandate = Mandate.find_by!(mollie_id: "mdt_stale")
      assert_equal "valid", mandate.status
      assert_not_nil mandate.mandated_at
    end

    test "record_from_mollie_payment creates mandate from first payment" do
      payment = mollie_pay_payments(:acme_first)

      mollie_payment = OpenStruct.new(mandate_id: "mdt_new789")
      mollie_mandate = OpenStruct.new(
        id:     "mdt_new789",
        status: "valid",
        method: "creditcard"
      )

      payment.stub(:mollie_record, mollie_payment) do
        Mollie::Customer::Mandate.stub(:get, mollie_mandate) do
          mandate = Mandate.record_from_mollie_payment(payment)

          assert_equal "mdt_new789", mandate.mollie_id
          assert_equal "valid", mandate.status
          assert_equal "creditcard", mandate.method
          assert_not_nil mandate.mandated_at
        end
      end
    end

    test "record_from_mollie_payment calls mandate_created hook" do
      payment = mollie_pay_payments(:acme_first)

      mollie_payment = OpenStruct.new(mandate_id: "mdt_hook789")
      mollie_mandate = OpenStruct.new(
        id:     "mdt_hook789",
        status: "valid",
        method: "creditcard"
      )

      payment.stub(:mollie_record, mollie_payment) do
        Mollie::Customer::Mandate.stub(:get, mollie_mandate) do
          Mandate.record_from_mollie_payment(payment)
        end
      end

      mandate = Mandate.find_by!(mollie_id: "mdt_hook789")
      assert_enqueued_with job: NotifyBillableJob, args: [ payment.customer.owner, :on_mollie_mandate_created, mandate ]
    end

    test "record_from_mollie_payment returns nil without mandate_id" do
      payment = mollie_pay_payments(:acme_first)
      mollie_payment = OpenStruct.new(mandate_id: nil)

      payment.stub(:mollie_record, mollie_payment) do
        assert_nil Mandate.record_from_mollie_payment(payment)
      end
    end

    test "ALLOWED_FROM covers every status without self-edges or terminal egress" do
      assert_equal Mandate::STATUSES.sort, Mandate::ALLOWED_FROM.keys.sort

      Mandate::ALLOWED_FROM.each do |status, predecessors|
        assert_not_includes predecessors, status
        assert_empty predecessors - Mandate::STATUSES
      end

      assert_not_includes Mandate::ALLOWED_FROM.values.flatten, "invalid"
    end

    test "record_from_mollie_mandate keeps an invalid mandate invalid and preserves method when stale valid or pending lands" do
      customer = mollie_pay_customers(:acme)
      mandate = Mandate.create!(customer: customer, mollie_id: "mdt_revoked", status: "invalid", method: "directdebit")

      %w[ valid pending ].each do |stale_status|
        stale = OpenStruct.new(id: "mdt_revoked", status: stale_status, method: "creditcard")
        result = Mandate.record_from_mollie_mandate(stale, customer)

        assert_equal "invalid", result.status
        assert_equal "directdebit", result.method
        assert_not result.changed?
        assert_equal "invalid", mandate.reload.status
        assert_equal "directdebit", mandate.method
        assert_no_enqueued_jobs only: NotifyBillableJob
      end

      assert_not mandate.record_status("valid")
      assert_equal "invalid", mandate.reload.status
      assert_not mandate.record_status("pending")
      assert_equal "invalid", mandate.reload.status
    end

    test "record_from_mollie_mandate preserves method on valid mandate when stale pending lands" do
      mandate = mollie_pay_mandates(:acme_mandate)
      stale = OpenStruct.new(id: mandate.mollie_id, status: "pending", method: "creditcard")

      result = Mandate.record_from_mollie_mandate(stale, mandate.customer)

      assert_equal "valid", result.status
      assert_equal "directdebit", result.method
      assert_equal "directdebit", mandate.reload.method
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "record_from_mollie_mandate updates method on same-status valid response without re-firing created hook" do
      mandate = mollie_pay_mandates(:acme_mandate)
      original_mandated_at = mandate.mandated_at
      updated = OpenStruct.new(id: mandate.mollie_id, status: "valid", method: "creditcard")

      result = Mandate.record_from_mollie_mandate(updated, mandate.customer)

      assert_equal "valid", result.status
      assert_equal "creditcard", result.method
      assert_equal "creditcard", mandate.reload.method
      assert_equal original_mandated_at, mandate.mandated_at
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "record_from_mollie_mandate recovers from mollie_id uniqueness RecordInvalid on concurrent insert" do
      customer = mollie_pay_customers(:acme)
      winner = Mandate.create!(customer: customer, mollie_id: "mdt_insert_invalid", status: "pending", method: "directdebit")
      valid = OpenStruct.new(id: "mdt_insert_invalid", status: "valid", method: "directdebit")

      result = Mandate.stub(:find_or_initialize_by, Mandate.new(mollie_id: "mdt_insert_invalid")) do
        Mandate.record_from_mollie_mandate(valid, customer)
      end

      assert_equal winner.id, result.id
      assert_equal "valid", winner.reload.status
      assert_not_nil winner.mandated_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_mandate_created, winner ]
    end

    test "record_from_mollie_mandate recovers from database RecordNotUnique on concurrent insert" do
      customer = mollie_pay_customers(:acme)
      winner = Mandate.create!(customer: customer, mollie_id: "mdt_insert_unique", status: "pending", method: "directdebit")
      new_mandate = Mandate.new(mollie_id: "mdt_insert_unique")
      new_mandate.define_singleton_method(:valid?) { |*| true }
      valid = OpenStruct.new(id: "mdt_insert_unique", status: "valid", method: "directdebit")

      result = Mandate.stub(:find_or_initialize_by, new_mandate) do
        Mandate.record_from_mollie_mandate(valid, customer)
      end

      assert_equal winner.id, result.id
      assert_equal "valid", winner.reload.status
      assert_not_nil winner.mandated_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_mandate_created, winner ]
    end

    test "mark_invalid! transitions pending or valid mandates to invalid and keeps invalid intact" do
      customer = mollie_pay_customers(:acme)
      pending_mandate = Mandate.create!(customer: customer, mollie_id: "mdt_pending_revoke", status: "pending", method: "directdebit")
      returned = pending_mandate.mark_invalid!
      assert_same pending_mandate, returned
      assert_equal "invalid", pending_mandate.status
      assert_equal "invalid", pending_mandate.reload.status

      valid_mandate = mollie_pay_mandates(:acme_mandate)
      original_mandated_at = valid_mandate.mandated_at
      valid_mandate.mark_invalid!
      assert_equal "invalid", valid_mandate.reload.status
      assert_equal original_mandated_at, valid_mandate.mandated_at

      valid_mandate.mark_invalid!
      assert_equal "invalid", valid_mandate.reload.status
      assert_equal original_mandated_at, valid_mandate.mandated_at
    end

    test "record_status returns true only when transitioning to valid and validates status" do
      customer = mollie_pay_customers(:acme)
      mandate = Mandate.create!(customer: customer, mollie_id: "mdt_record_status_valid", status: "pending", method: "directdebit")

      assert mandate.record_status("valid")
      assert_equal "valid", mandate.reload.status
      assert_not_nil mandate.mandated_at

      original_mandated_at = mandate.mandated_at
      assert_not mandate.record_status("valid")
      assert_equal original_mandated_at, mandate.reload.mandated_at

      other_pending = Mandate.create!(customer: customer, mollie_id: "mdt_record_status_invalid", status: "pending", method: "directdebit")
      assert_not other_pending.record_status("invalid")
      assert_equal "invalid", other_pending.reload.status
      assert_nil other_pending.mandated_at

      assert_raises(ActiveRecord::RecordInvalid) { mandate.record_status("nonsense") }
      assert_equal "valid", mandate.reload.status
    end

    test "record_from_mollie_mandate raises RecordInvalid for invalid status or blank method on existing mandate" do
      existing = mollie_pay_mandates(:acme_mandate)

      invalid_status = OpenStruct.new(id: existing.mollie_id, status: "nonsense", method: "directdebit")
      assert_raises(ActiveRecord::RecordInvalid) { Mandate.record_from_mollie_mandate(invalid_status, existing.customer) }

      blank_method = OpenStruct.new(id: existing.mollie_id, status: "valid", method: nil)
      assert_raises(ActiveRecord::RecordInvalid) { Mandate.record_from_mollie_mandate(blank_method, existing.customer) }

      assert_equal "valid", existing.reload.status
      assert_equal "directdebit", existing.method
    end

    test "record_from_mollie_mandate and record_status honor won valid transition when concurrent revoke commits before reload" do
      customer = mollie_pay_customers(:acme)

      pending_for_sync = Mandate.create!(customer: customer, mollie_id: "mdt_race_sync", status: "pending", method: "directdebit")
      pending_for_sync.define_singleton_method(:reload) do |*args|
        Mandate.where(id: id).update_all(status: "invalid")
        super(*args)
      end

      valid_mm = OpenStruct.new(id: "mdt_race_sync", status: "valid", method: "directdebit")
      Mandate.stub(:find_or_initialize_by, pending_for_sync) do
        Mandate.record_from_mollie_mandate(valid_mm, customer)
      end

      assert_equal "invalid", pending_for_sync.status
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_mandate_created, pending_for_sync ]

      pending_for_status = Mandate.create!(customer: customer, mollie_id: "mdt_race_status", status: "pending", method: "directdebit")
      pending_for_status.define_singleton_method(:reload) do |*args|
        Mandate.where(id: id).update_all(status: "invalid")
        super(*args)
      end

      assert pending_for_status.record_status("valid")
      assert_equal "invalid", pending_for_status.status
    end

    test "destroying a mandate nullifies linked payments without foreign key errors" do
      customer = mollie_pay_customers(:acme)
      mandate = Mandate.create!(customer: customer, mollie_id: "mdt_destroy_nullify", status: "valid", method: "directdebit")
      payment = Payment.create!(
        customer:      customer,
        mandate:       mandate,
        mollie_id:     "tr_mandate_destroy_nullify",
        status:        "paid",
        sequence_type: "first",
        amount:        BigDecimal("10.00"),
        currency:      "EUR"
      )

      assert_equal mandate, payment.reload.mandate
      assert_includes mandate.payments, payment

      assert_nothing_raised { mandate.destroy! }
      assert_nil payment.reload.mandate_id
    end

    test "record_from_mollie_payment links payment before on_mollie_mandate_created runs" do
      customer = mollie_pay_customers(:acme)
      payment = Payment.create!(
        customer: customer, mollie_id: "tr_mandate_hook_link", status: "paid",
        sequence_type: "first", amount: BigDecimal("10.00"), currency: "EUR"
      )
      mollie_payment = OpenStruct.new(mandate_id: "mdt_hook_linked")
      mollie_mandate = OpenStruct.new(id: "mdt_hook_linked", status: "valid", method: "directdebit")

      linked_payment_ids_in_hook = nil
      Organization.define_method(:on_mollie_mandate_created) do |mandate|
        linked_payment_ids_in_hook = mandate.payments.pluck(:id)
      end

      Mollie::Customer::Mandate.stub(:get, mollie_mandate) do
        perform_enqueued_jobs(only: NotifyBillableJob) do
          Mandate.record_from_mollie_payment(payment, mollie_payment)
        end
      end

      mandate = Mandate.find_by!(mollie_id: "mdt_hook_linked")
      assert_equal mandate, payment.reload.mandate
      assert_equal [ payment.id ], linked_payment_ids_in_hook
    ensure
      Organization.remove_method(:on_mollie_mandate_created) if Organization.instance_methods(false).include?(:on_mollie_mandate_created)
    end

    test "record_from_mollie_mandate still enqueues mandate_created if payment was deleted mid-flight" do
      customer = mollie_pay_customers(:acme)
      payment = Payment.create!(
        customer: customer, mollie_id: "tr_mandate_deleted_payment", status: "paid",
        sequence_type: "first", amount: BigDecimal("10.00"), currency: "EUR"
      )
      Payment.where(id: payment.id).delete_all
      mollie_mandate = OpenStruct.new(id: "mdt_payment_deleted", status: "valid", method: "directdebit")

      mandate = Mandate.record_from_mollie_mandate(mollie_mandate, customer, payment: payment)

      assert_equal "valid", mandate.reload.status
      assert_enqueued_with job: NotifyBillableJob, args: [ customer.owner, :on_mollie_mandate_created, mandate ]
    end

    test "record_from_mollie_payment and refresh_pending_from_mollie_payment handle missing or blank mandate_id" do
      payment = mollie_pay_payments(:acme_first)
      minimal_mp = Object.new
      blank_mp = OpenStruct.new(mandate_id: "")

      assert_nil Mandate.record_from_mollie_payment(payment, minimal_mp)
      assert_nil Mandate.record_from_mollie_payment(payment, blank_mp)
      assert_nil Mandate.refresh_pending_from_mollie_payment(payment, minimal_mp)
      assert_nil Mandate.refresh_pending_from_mollie_payment(payment, blank_mp)
    end
  end
end
