require "test_helper"

module MolliePay
  class DeleteMollieCustomerJobTest < ActiveJob::TestCase
    test "deletes the customer at Mollie" do
      deleted = []

      Mollie::Customer.stub(:delete, ->(id) { deleted << id }) do
        DeleteMollieCustomerJob.perform_now("cst_orphan")
      end

      assert_equal [ "cst_orphan" ], deleted
    end

    test "a delete that fails is retried by this job" do
      Mollie::Customer.stub(:delete, ->(_id) { raise Mollie::RequestError, "Mollie unavailable" }) do
        assert_enqueued_with job: DeleteMollieCustomerJob, args: [ "cst_orphan" ] do
          DeleteMollieCustomerJob.perform_now("cst_orphan")
        end
      end
    end

    test "a customer Mollie no longer has is not retried" do
      Mollie::Customer.stub(:delete, ->(_id) { raise Mollie::ResourceNotFoundError.new({}) }) do
        assert_no_enqueued_jobs do
          DeleteMollieCustomerJob.perform_now("cst_orphan")
        end
      end
    end
  end
end
