module MolliePay
  # Deletes a customer at Mollie that no local customer points to: the one a
  # call created while losing the race to save this owner's customer. The
  # job's argument is the only record of that customer's id, so a failed
  # delete is retried here rather than lost.
  class DeleteMollieCustomerJob < ApplicationJob
    queue_as :default

    retry_on StandardError, wait: :polynomially_longer, attempts: 5
    discard_on Mollie::ResourceNotFoundError

    def perform(mollie_id)
      Mollie::Customer.delete(mollie_id)
    end
  end
end
