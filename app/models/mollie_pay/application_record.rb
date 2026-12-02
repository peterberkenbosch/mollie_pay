module MolliePay
  class ApplicationRecord < ActiveRecord::Base
    self.abstract_class = true

    include MolliePay::HasUuid

    # Mollie sends amounts as { currency:, value: "10.00" } (a decimal string).
    # Parse straight to exact BigDecimal; never through cents or Float.
    def self.mollie_value_to_decimal(mollie_amount)
      BigDecimal(mollie_amount.value)
    end

    def self.save_new_mollie_record(record)
      record.save!
      [ record, :inserted ]
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid => error
      if error.is_a?(ActiveRecord::RecordNotUnique) || mollie_id_taken_error?(error)
        existing = find_by(mollie_id: record.mollie_id)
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

    private
      # The column would round a fifth decimal away on write. Refuse it
      # instead, by looking at the amount as it was given.
      def amount_within_precision
        given = BigDecimal(amount_before_type_cast.to_s, exception: false)

        if given && !MolliePay.amount_within_precision?(given)
          errors.add(:amount, "must be at most #{MolliePay::MAX_AMOUNT.to_i} with at most #{MolliePay::MONEY_SCALE} decimal places")
        end
      end
  end
end
