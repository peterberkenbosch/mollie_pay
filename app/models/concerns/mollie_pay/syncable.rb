module MolliePay
  module Syncable
    extend ActiveSupport::Concern

    # Distinguishes untracked direct callers from a tracked webhook job that
    # found no local row before fetching from Mollie (expected_version: nil).
    UNTRACKED = Object.new.freeze

    class_methods do
      def strictly_stale?(current_status, target_status)
        current_status != target_status && !self::ALLOWED_FROM.fetch(target_status).include?(current_status)
      end

      def sync_versioned?
        column_names.include?("sync_version")
      end

      def guard_mid_flight_deletion!(expected_version)
        if expected_version.is_a?(Integer)
          raise ActiveRecord::RecordNotFound, "#{name} was deleted during sync"
        end
      end

      def save_new_mollie_record(record)
        record.save!
        [ record, :inserted ]
      rescue ActiveRecord::RecordNotUnique
        existing = find_by(mollie_id: record.mollie_id)
        if existing
          [ existing, :conflict ]
        else
          raise
        end
      rescue ActiveRecord::RecordInvalid => error
        if mollie_id_taken_error?(error)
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

      def sync_existing_record(record, target_status:, attributes:, coalesce_attributes: {}, expected_version: UNTRACKED, transition_groups: nil, compare_attributes: nil)
        tracked = !expected_version.equal?(UNTRACKED)
        comparable = compare_attributes || attributes

        if tracked && expected_version.nil?
          return resolve_sync_miss(record, target_status: target_status, compare_attributes: comparable, tracked: true)
        end

        base_scope = where(id: record.id)
        base_scope = base_scope.where(sync_version: expected_version) if tracked

        groups = transition_groups || [ { from: self::ALLOWED_FROM.fetch(target_status), outcome: :transitioned } ]

        groups.each do |group|
          next if group[:from].empty?

          sql = build_sync_update_sql(
            attributes: attributes.merge(status: target_status),
            coalesce_attributes: coalesce_attributes
          )
          if base_scope.where(status: group[:from]).update_all(sql) == 1
            record.reload
            return group[:outcome]
          end
        end

        same_status_sql = build_sync_update_sql(
          attributes: attributes,
          coalesce_attributes: coalesce_attributes
        )
        if base_scope.where(status: target_status).update_all(same_status_sql) == 1
          record.reload
          return :updated
        end

        resolve_sync_miss(record, target_status: target_status, compare_attributes: comparable, tracked: tracked)
      end

      def build_sync_update_sql(attributes:, coalesce_attributes: {}, increment_version: sync_versioned?, now: Time.current)
        assignments = []
        values = []

        attributes.each do |column, value|
          assignments << "#{connection.quote_column_name(column)} = ?"
          values << cast_sync_value(column, value)
        end

        coalesce_attributes.each do |column, value|
          cast_value = cast_sync_value(column, value)
          next if cast_value.nil?

          quoted = connection.quote_column_name(column)
          assignments << "#{quoted} = COALESCE(#{quoted}, ?)"
          values << cast_value
        end

        assignments << "sync_version = sync_version + 1" if increment_version
        assignments << "updated_at = ?"
        values << now

        [ assignments.join(", "), *values ]
      end

      private

        def mollie_id_taken_error?(error)
          errors = error.record.errors
          errors.attribute_names == [ :mollie_id ] && errors.of_kind?(:mollie_id, :taken)
        end

        def resolve_sync_miss(record, target_status:, compare_attributes:, tracked:)
          record.reload

          if strictly_stale?(record.status, target_status)
            :stale
          elsif record.status == target_status && attributes_match?(record, compare_attributes)
            :converged
          elsif tracked
            raise MolliePay::StaleSyncError, "Concurrent update detected on #{name}##{record.id}"
          else
            :stale
          end
        end

        def attributes_match?(record, compare_attributes)
          compare_attributes.all? do |column, expected|
            record.read_attribute(column) == cast_sync_value(column, expected)
          end
        end

        def cast_sync_value(column, value)
          type_for_attribute(column.to_s).cast(value)
        end
    end
  end
end
