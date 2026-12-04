module MolliePay
  class Error                < StandardError; end
  class MandateRequired      < Error; end
  class MandatePending       < Error; end
  class SubscriptionNotFound < Error; end
  class PaymentNotCancelable < Error; end
  class RefundNotCancelable  < Error; end
  class PaymentNotAuthorized < Error; end
  class InvalidSignature     < Error; end
  class InvoiceNotUpdatable  < Error; end
  class InvalidAmount        < Error; end
  class StaleSyncError       < Error; end
end
