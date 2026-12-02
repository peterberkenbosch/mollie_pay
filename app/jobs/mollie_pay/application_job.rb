module MolliePay
  class ApplicationJob < ActiveJob::Base
    MAX_SYNC_ATTEMPTS = 3

    private

      def with_stale_sync_retry(max_attempts: MAX_SYNC_ATTEMPTS)
        attempts = 0

        MolliePay::ApplicationRecord.uncached do
          begin
            attempts += 1
            yield
          rescue MolliePay::StaleSyncError
            if attempts < max_attempts
              retry
            else
              raise
            end
          end
        end
      end
  end
end
