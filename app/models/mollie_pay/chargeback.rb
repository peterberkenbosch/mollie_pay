module MolliePay
  class Chargeback < ApplicationRecord
    belongs_to :payment

    validates :mollie_id, presence: true, uniqueness: true
    validates :amount,    presence: true, numericality: { greater_than: 0 }
    validate  :amount_within_precision
    validates :currency,  presence: true

    def self.sync_for_payment(payment)
      mollie_chargebacks = payment.mollie_record.chargebacks
      return if mollie_chargebacks.blank?

      billable = payment.customer.owner
      events = []

      mollie_chargebacks.each do |mc|
        event = sync_chargeback(payment, mc)
        events << event if event
      end

      events.each do |type, chargeback|
        case type
        when :received then NotifyBillableJob.perform_later(billable, :on_mollie_chargeback_received, chargeback)
        when :reversed then NotifyBillableJob.perform_later(billable, :on_mollie_chargeback_reversed, chargeback)
        end
      end
    end

    def reversed?
      reversed_at.present?
    end

    def mollie_record
      Mollie::Payment::Chargeback.get(mollie_id, payment_id: payment.mollie_id)
    end

    def mollie_amount
      MolliePay.mollie_amount(amount, currency: currency)
    end

    private_class_method def self.sync_chargeback(payment, mc)
      chargeback = find_or_initialize_by(mollie_id: mc.id)
      attrs = {
        payment_id:        payment.id,
        amount:            mollie_value_to_decimal(mc.amount),
        currency:          mc.amount.currency,
        reason:            extract_reason(mc),
        created_at_mollie: type_for_attribute("created_at_mollie").cast(mc.created_at)
      }
      reversed_at = type_for_attribute("reversed_at").cast(mc.reversed_at)

      if chargeback.new_record?
        chargeback.assign_attributes(attrs.merge(payment: payment, reversed_at: reversed_at))
        chargeback, insert_result = save_new_chargeback(chargeback)

        if insert_result == :inserted
          [ :received, chargeback ]
        else
          update_existing_chargeback(chargeback, payment: payment, attrs: attrs, reversed_at: reversed_at)
        end
      else
        update_existing_chargeback(chargeback, payment: payment, attrs: attrs, reversed_at: reversed_at)
      end
    end

    private_class_method def self.save_new_chargeback(chargeback)
      chargeback.save!
      [ chargeback, :inserted ]
    rescue ActiveRecord::RecordNotUnique
      existing = find_by(mollie_id: chargeback.mollie_id)
      if existing
        [ existing, :conflict ]
      else
        raise
      end
    rescue ActiveRecord::RecordInvalid => error
      if mollie_id_taken_error?(error)
        existing = find_by(mollie_id: chargeback.mollie_id)
        if existing
          [ existing, :conflict ]
        else
          raise
        end
      else
        raise
      end
    end

    private_class_method def self.mollie_id_taken_error?(error)
      errors = error.record.errors
      errors.attribute_names == [ :mollie_id ] && errors.of_kind?(:mollie_id, :taken)
    end

    private_class_method def self.update_existing_chargeback(chargeback, payment:, attrs:, reversed_at:)
      chargeback.assign_attributes(
        attrs.merge(
          payment:     payment,
          reversed_at: reversed_at.nil? ? chargeback.reversed_at : reversed_at
        )
      )
      chargeback.validate!

      update_attrs = attrs.merge(updated_at: Time.current)

      if reversed_at.present?
        rows = where(id: chargeback.id, reversed_at: nil).update_all(update_attrs.merge(reversed_at: reversed_at))
        if rows == 1
          chargeback.reload
          [ :reversed, chargeback ]
        else
          where(id: chargeback.id).update_all(update_attrs)
          chargeback.reload
          nil
        end
      else
        where(id: chargeback.id).update_all(update_attrs)
        chargeback.reload
        nil
      end
    end

    # The Mollie API returns reason as an object: {"code": "AM04", "description": "Insufficient funds"}
    # The mollie-api-ruby SDK does not expose this via attr_accessor. Access
    # via the raw attributes hash instead.
    private_class_method def self.extract_reason(mollie_chargeback)
      reason = (mollie_chargeback.try(:attributes) || {})["reason"]
      return nil if reason.nil?

      if reason.is_a?(Hash)
        description = reason["description"]
        code        = reason["code"]
        code ? "#{description} (#{code})" : description
      else
        reason.to_s
      end
    end
  end
end
