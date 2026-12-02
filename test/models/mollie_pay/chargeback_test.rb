require "test_helper"

module MolliePay
  class ChargebackTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    test "reversed? reflects reversed_at" do
      chargeback = mollie_pay_chargebacks(:acme_chargeback)
      assert_not chargeback.reversed?

      chargeback.reversed_at = Time.current
      assert chargeback.reversed?
    end

    test "requires positive amount" do
      chargeback = mollie_pay_chargebacks(:acme_chargeback)
      chargeback.amount = 0
      assert_not chargeback.valid?
    end

    test "requires mollie_id" do
      chargeback = mollie_pay_chargebacks(:acme_chargeback)
      chargeback.mollie_id = nil
      assert_not chargeback.valid?
    end

    test "requires unique mollie_id" do
      existing = mollie_pay_chargebacks(:acme_chargeback)
      duplicate = Chargeback.new(
        payment: existing.payment,
        mollie_id: existing.mollie_id,
        amount: BigDecimal("5.00"),
        currency: "EUR"
      )
      assert_not duplicate.valid?
    end

    test "belongs to payment" do
      chargeback = mollie_pay_chargebacks(:acme_chargeback)
      assert_equal mollie_pay_payments(:acme_first), chargeback.payment
    end

    test "sync_for_payment creates new chargeback from Mollie data" do
      payment = mollie_pay_payments(:acme_oneoff)
      mollie_chargebacks = [
        stub_mollie_chargeback(id: "chb_new123", amount_value: "10.00", amount_currency: "EUR")
      ]

      mollie_payment_record = OpenStruct.new(chargebacks: mollie_chargebacks)
      payment.stub(:mollie_record, mollie_payment_record) do
        Chargeback.sync_for_payment(payment)
      end

      chargeback = Chargeback.find_by(mollie_id: "chb_new123")
      assert_not_nil chargeback
      assert_equal BigDecimal("10.00"), chargeback.amount
      assert_equal "EUR", chargeback.currency
      assert_equal payment, chargeback.payment
    end

    test "sync_for_payment is idempotent" do
      payment = mollie_pay_payments(:acme_oneoff)
      mollie_chargebacks = [
        stub_mollie_chargeback(id: "chb_idem123", amount_value: "5.00", amount_currency: "EUR")
      ]

      mollie_payment_record = OpenStruct.new(chargebacks: mollie_chargebacks)

      payment.stub(:mollie_record, mollie_payment_record) do
        Chargeback.sync_for_payment(payment)
        assert_equal 1, Chargeback.where(mollie_id: "chb_idem123").count

        Chargeback.sync_for_payment(payment)
        assert_equal 1, Chargeback.where(mollie_id: "chb_idem123").count
      end
    end

    test "sync_for_payment fires on_mollie_chargeback_received for new chargebacks" do
      payment = mollie_pay_payments(:acme_oneoff)
      mollie_chargebacks = [
        stub_mollie_chargeback(id: "chb_hook123", amount_value: "10.00", amount_currency: "EUR")
      ]

      mollie_payment_record = OpenStruct.new(chargebacks: mollie_chargebacks)

      payment.stub(:mollie_record, mollie_payment_record) do
        Chargeback.sync_for_payment(payment)
      end

      chargeback = Chargeback.find_by!(mollie_id: "chb_hook123")
      assert_enqueued_with job: NotifyBillableJob, args: [ payment.customer.owner, :on_mollie_chargeback_received, chargeback ]
    end

    test "sync_for_payment does not fire hook for already processed chargebacks" do
      payment = mollie_pay_payments(:acme_oneoff)
      mollie_chargebacks = [
        stub_mollie_chargeback(id: "chb_nodup123", amount_value: "10.00", amount_currency: "EUR")
      ]

      mollie_payment_record = OpenStruct.new(chargebacks: mollie_chargebacks)

      payment.stub(:mollie_record, mollie_payment_record) do
        Chargeback.sync_for_payment(payment)
        Chargeback.sync_for_payment(payment)
      end

      assert_enqueued_jobs 1, only: NotifyBillableJob
    end

    test "sync_for_payment fires on_mollie_chargeback_reversed when reversed_at is set" do
      payment = mollie_pay_payments(:acme_oneoff)

      # First sync: create chargeback without reversal
      mollie_chargebacks_initial = [
        stub_mollie_chargeback(id: "chb_rev123", amount_value: "10.00", amount_currency: "EUR")
      ]

      mollie_payment_record = OpenStruct.new(chargebacks: mollie_chargebacks_initial)
      payment.stub(:mollie_record, mollie_payment_record) do
        Chargeback.sync_for_payment(payment)
      end

      # Second sync: chargeback now has reversed_at
      reversed_time = Time.current
      mollie_chargebacks_reversed = [
        stub_mollie_chargeback(id: "chb_rev123", amount_value: "10.00", amount_currency: "EUR", reversed_at: reversed_time)
      ]

      mollie_payment_record_reversed = OpenStruct.new(chargebacks: mollie_chargebacks_reversed)
      payment.stub(:mollie_record, mollie_payment_record_reversed) do
        Chargeback.sync_for_payment(payment)
      end

      chargeback = Chargeback.find_by!(mollie_id: "chb_rev123")
      assert chargeback.reversed?
      assert_enqueued_with job: NotifyBillableJob, args: [ payment.customer.owner, :on_mollie_chargeback_reversed, chargeback ]
    end

    test "sync_for_payment handles multiple chargebacks" do
      payment = mollie_pay_payments(:acme_oneoff)
      mollie_chargebacks = [
        stub_mollie_chargeback(id: "chb_multi1", amount_value: "5.00", amount_currency: "EUR"),
        stub_mollie_chargeback(id: "chb_multi2", amount_value: "10.00", amount_currency: "EUR")
      ]

      mollie_payment_record = OpenStruct.new(chargebacks: mollie_chargebacks)
      payment.stub(:mollie_record, mollie_payment_record) do
        Chargeback.sync_for_payment(payment)
      end

      assert Chargeback.exists?(mollie_id: "chb_multi1")
      assert Chargeback.exists?(mollie_id: "chb_multi2")
    end

    test "sync_for_payment does nothing when no chargebacks" do
      payment = mollie_pay_payments(:acme_oneoff)
      mollie_payment_record = OpenStruct.new(chargebacks: [])

      payment.stub(:mollie_record, mollie_payment_record) do
        assert_nothing_raised { Chargeback.sync_for_payment(payment) }
      end
    end

    test "sync_for_payment works with real Mollie SDK objects via WebMock" do
      customer = mollie_pay_customers(:acme)
      payment = mollie_pay_payments(:acme_oneoff)

      webmock_mollie_payment_get_with_chargebacks(payment.mollie_id, customer_id: customer.mollie_id) do
        # Simulate what happens when Payment.record_from_mollie detects a chargeback
        mollie_payment = Mollie::Payment.get(payment.mollie_id)
        Chargeback.sync_for_payment(payment)
      end

      chargeback = Chargeback.find_by(mollie_id: "chb_ls7ahg")
      assert_not_nil chargeback
      assert_equal BigDecimal("10.00"), chargeback.amount
      assert_equal "EUR", chargeback.currency
      assert_equal payment, chargeback.payment
      assert_not_nil chargeback.created_at_mollie
      assert_equal "Insufficient funds (AM04)", chargeback.reason
      assert_enqueued_with job: NotifyBillableJob, args: [ payment.customer.owner, :on_mollie_chargeback_received, chargeback ]
    end

    test "mollie_amount returns correct hash" do
      chargeback = mollie_pay_chargebacks(:acme_chargeback)
      expected = { currency: "EUR", value: "5.00" }
      assert_equal expected, chargeback.mollie_amount
    end

    test "sync_for_payment preserves persisted reversed_at when stale response has nil reversed_at" do
      chargeback = mollie_pay_chargebacks(:acme_chargeback)
      payment = chargeback.payment
      reversed_at = 2.hours.ago.change(usec: 0)
      chargeback.update!(reversed_at: reversed_at)

      stale_mc = stub_mollie_chargeback(
        id: chargeback.mollie_id, amount_value: "5.00", amount_currency: "EUR",
        created_at: chargeback.created_at_mollie, reversed_at: nil
      )
      mollie_payment_record = OpenStruct.new(chargebacks: [ stale_mc ])

      payment.stub(:mollie_record, mollie_payment_record) do
        Chargeback.sync_for_payment(payment)
      end

      assert_equal reversed_at, chargeback.reload.reversed_at
      assert_no_enqueued_jobs only: NotifyBillableJob
    end

    test "sync_for_payment fires on_mollie_chargeback_reversed once under concurrent duplicate reversal" do
      chargeback = mollie_pay_chargebacks(:acme_chargeback)
      payment = chargeback.payment
      stale = Chargeback.find_by!(mollie_id: chargeback.mollie_id)
      reversed_time = Time.current.change(usec: 0)

      reversed_mc = stub_mollie_chargeback(
        id: chargeback.mollie_id, amount_value: "5.00", amount_currency: "EUR",
        created_at: chargeback.created_at_mollie, reversed_at: reversed_time
      )
      mollie_payment_record = OpenStruct.new(chargebacks: [ reversed_mc ])

      payment.stub(:mollie_record, mollie_payment_record) do
        Chargeback.sync_for_payment(payment)
        Chargeback.stub(:find_or_initialize_by, stale) do
          Chargeback.sync_for_payment(payment)
        end
      end

      assert_equal reversed_time, chargeback.reload.reversed_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ payment.customer.owner, :on_mollie_chargeback_reversed, chargeback ]
    end

    test "sync_for_payment recovers from mollie_id uniqueness validation race and records reversal" do
      payment = mollie_pay_payments(:acme_oneoff)
      winner = Chargeback.create!(
        payment: payment, mollie_id: "chb_race_taken",
        amount: BigDecimal("10.00"), currency: "EUR"
      )
      reversed_time = Time.current.change(usec: 0)
      reversed_mc = stub_mollie_chargeback(
        id: winner.mollie_id, amount_value: "10.00", amount_currency: "EUR",
        created_at: 1.hour.ago.change(usec: 0).iso8601,
        reversed_at: reversed_time.iso8601
      )
      mollie_payment_record = OpenStruct.new(chargebacks: [ reversed_mc ])

      payment.stub(:mollie_record, mollie_payment_record) do
        Chargeback.stub(:find_or_initialize_by, ->(_) { Chargeback.new(mollie_id: winner.mollie_id) }) do
          Chargeback.sync_for_payment(payment)
        end
      end

      assert_equal reversed_time, winner.reload.reversed_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ payment.customer.owner, :on_mollie_chargeback_reversed, winner ]
    end

    test "sync_for_payment recovers from database RecordNotUnique insert race and records reversal" do
      payment = mollie_pay_payments(:acme_oneoff)
      winner = Chargeback.create!(
        payment: payment, mollie_id: "chb_race_db_unique",
        amount: BigDecimal("10.00"), currency: "EUR"
      )
      reversed_time = Time.current.change(usec: 0)
      reversed_mc = stub_mollie_chargeback(
        id: winner.mollie_id, amount_value: "10.00", amount_currency: "EUR",
        created_at: 1.hour.ago.change(usec: 0).iso8601,
        reversed_at: reversed_time.iso8601
      )
      mollie_payment_record = OpenStruct.new(chargebacks: [ reversed_mc ])

      new_unvalidated = ->(_) do
        record = Chargeback.new(mollie_id: winner.mollie_id)
        record.define_singleton_method(:valid?) { |*| true }
        record
      end

      payment.stub(:mollie_record, mollie_payment_record) do
        Chargeback.stub(:find_or_initialize_by, new_unvalidated) do
          Chargeback.sync_for_payment(payment)
        end
      end

      assert_equal reversed_time, winner.reload.reversed_at
      assert_enqueued_jobs 1, only: NotifyBillableJob
      assert_enqueued_with job: NotifyBillableJob, args: [ payment.customer.owner, :on_mollie_chargeback_reversed, winner ]
    end

    test "sync_for_payment validates amount on existing rows" do
      chargeback = mollie_pay_chargebacks(:acme_chargeback)
      payment = chargeback.payment
      zero_mc = stub_mollie_chargeback(
        id: chargeback.mollie_id, amount_value: "0.00", amount_currency: "EUR"
      )
      five_decimal_mc = stub_mollie_chargeback(
        id: chargeback.mollie_id, amount_value: "5.12345", amount_currency: "EUR"
      )

      payment.stub(:mollie_record, OpenStruct.new(chargebacks: [ zero_mc ])) do
        assert_raises(ActiveRecord::RecordInvalid) { Chargeback.sync_for_payment(payment) }
      end

      payment.stub(:mollie_record, OpenStruct.new(chargebacks: [ five_decimal_mc ])) do
        assert_raises(ActiveRecord::RecordInvalid) { Chargeback.sync_for_payment(payment) }
      end

      assert_equal BigDecimal("5.00"), chargeback.reload.amount
    end

    private

      def stub_mollie_chargeback(id:, amount_value:, amount_currency:, created_at: nil, reversed_at: nil)
        amount = OpenStruct.new(value: amount_value, currency: amount_currency)
        OpenStruct.new(
          id:          id,
          amount:      amount,
          created_at:  created_at,
          reversed_at: reversed_at
        )
      end
  end
end
