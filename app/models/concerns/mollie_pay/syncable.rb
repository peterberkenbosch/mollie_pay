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

      def sync_existing_record(record, target_status:, attributes:, coalesce_attributes: {}, expected_version: UNTRACKED, transition_groups: nil)
        tracked = !expected_version.equal?(UNTRACKED)

        if tracked && (expected_version.nil? || (sync_versioned? && record.sync_version_in_database != expected_version))
          return resolve_sync_miss(
            record,
            target_status:       target_status,
            attributes:          attributes,
            coalesce_attributes: coalesce_attributes,
            tracked:             true
          )
        end

        base_scope = where(id: record.id)
        base_scope = base_scope.where(sync_version: expected_version) if tracked

        outcome = if record.status_in_database == target_status
          apply_same_status_update(base_scope, record, target_status: target_status, attributes: attributes, coalesce_attributes: coalesce_attributes) ||
            apply_transition_update(base_scope, record, target_status: target_status, attributes: attributes, coalesce_attributes: coalesce_attributes, transition_groups: transition_groups)
        else
          apply_transition_update(base_scope, record, target_status: target_status, attributes: attributes, coalesce_attributes: coalesce_attributes, transition_groups: transition_groups) ||
            apply_same_status_update(base_scope, record, target_status: target_status, attributes: attributes, coalesce_attributes: coalesce_attributes)
        end

        outcome || resolve_sync_miss(
          record,
          target_status:       target_status,
          attributes:          attributes,
          coalesce_attributes: coalesce_attributes,
          tracked:             tracked
        )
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

        def apply_transition_update(base_scope, record, target_status:, attributes:, coalesce_attributes:, transition_groups:)
          groups = (transition_groups || [ { from: self::ALLOWED_FROM.fetch(target_status), outcome: :transitioned } ]).reject { |group| group[:from].empty? }
          return nil if groups.empty?

          sql = build_sync_update_sql(
            attributes:          attributes.merge(status: target_status),
            coalesce_attributes: coalesce_attributes
          )

          matched = groups.find { |group| base_scope.where(status: group[:from]).update_all(sql) == 1 }
          if matched
            record.reload
            matched[:outcome]
          end
        end

        def apply_same_status_update(base_scope, record, target_status:, attributes:, coalesce_attributes:)
          sql = build_sync_update_sql(
            attributes:          attributes,
            coalesce_attributes: coalesce_attributes
          )

          if base_scope.where(status: target_status).update_all(sql) == 1
            record.reload
            :updated
          end
        end

        def resolve_sync_miss(record, target_status:, attributes:, coalesce_attributes:, tracked:)
          record.reload

          if strictly_stale?(record.status, target_status)
            :stale
          elsif record.status == target_status &&
                attributes_match?(record, attributes) &&
                coalesce_attributes_settled?(record, coalesce_attributes)
            :converged
          elsif tracked
            raise MolliePay::StaleSyncError, "Concurrent update detected on #{name}##{record.id}"
          else
            :stale
          end
        end

        def attributes_match?(record, attributes)
          attributes.all? do |column, expected|
            record.read_attribute(column) == cast_sync_value(column, expected)
          end
        end

        def coalesce_attributes_settled?(record, coalesce_attributes)
          coalesce_attributes.all? do |column, expected|
            cast_sync_value(column, expected).nil? || !record.read_attribute(column).nil?
          end
        end

        def cast_sync_value(column, value)
          type_for_attribute(column.to_s).cast(value)
        end
    end

    private

      def conditional_sync_update!(from_status:, attributes:, coalesce_attributes: {}, now: Time.current)
        sql = self.class.build_sync_update_sql(
          attributes:          attributes,
          coalesce_attributes: coalesce_attributes,
          now:                 now
        )
        rows = self.class.where(id: id, status: from_status).update_all(sql)
        reload
        rows == 1
      end
  end
end
