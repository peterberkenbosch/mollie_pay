# Building a SaaS billing app with MolliePay

This tutorial walks you through building a complete billing system for a SaaS
application using MolliePay and vanilla Rails. You'll implement one-off payments,
monthly subscriptions, and yearly subscriptions — all with real Mollie checkout
pages and webhook processing.

**What you'll build:**

- Account signup and login
- One-off payments with Mollie checkout
- Monthly subscription (€25/month)
- Yearly subscription (€250/year)
- Billing dashboard with payment history
- Cancel and resubscribe flows

**Prerequisites:**

- Ruby 3.2+ and Rails 8.1+
- A [Mollie account](https://my.mollie.com/dashboard/signup/7878281?lang=nl) (free to create)
- A Mollie **test** API key (starts with `test_`)
- [cloudflared](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/) or [ngrok](https://ngrok.com) for webhook tunneling

**Time:** About 45 minutes.

---

## Part 1: Project setup

### Create the Rails app

```sh
rails new acme_saas --css=tailwind
cd acme_saas
```

The `--css=tailwind` flag sets up Tailwind CSS via the `tailwindcss-rails` gem.

### Add MolliePay

Add to your `Gemfile`:

```ruby
gem "mollie_pay", github: "peterberkenbosch/mollie_pay"
```

Install MolliePay:

```sh
bundle install
bin/rails generate mollie_pay:install
```

This creates the initializer at `config/initializers/mollie_pay.rb`, copies the
migrations, and runs them. Open the generated initializer and review the
defaults — we'll set the environment variables later when we start the server.

### Mount the engine

Add the engine route to `config/routes.rb`:

```ruby
Rails.application.routes.draw do
  mount MolliePay::Engine => "/mollie_pay"
end
```

The generated initializer looks like this:

```ruby
MolliePay.configure do |config|
  config.api_key               = ENV["MOLLIE_API_KEY"]
  config.host                  = ENV["MOLLIE_HOST"] # e.g. "https://yourapp.com"
  config.default_redirect_path = "/payments/:id"
  config.currency              = "EUR"
end
```

The `host` is used to build the webhook URL automatically from the engine's
mount path. The `default_redirect_path` is combined with `host` to form the
full redirect URL — `:id` is replaced with the local payment record's ID, so
Mollie redirects the customer to the right payment page after checkout.

### Add authentication

Rails 8 includes a built-in authentication generator. First, uncomment the
bcrypt gem in your `Gemfile` — the auth generator requires it for
`has_secure_password`:

```ruby
# Gemfile — uncomment this line:
gem "bcrypt", "~> 3.1.7"
```

```sh
bundle install
bin/rails generate authentication
```

This creates `User`, `Session`, and `Current` models, plus a `SessionsController`
for login. It does **not** create a signup flow — we'll add that next.

Run the generated migration:

```sh
bin/rails db:migrate
```

### Add signup

Create a registrations controller:

```ruby
# app/controllers/registrations_controller.rb
class RegistrationsController < ApplicationController
  allow_unauthenticated_access only: [ :new, :create ]

  def new
    @user = User.new
  end

  def create
    @user = User.new(user_params)

    if @user.save
      start_new_session_for @user
      redirect_to root_path, notice: "Account created successfully."
    else
      render :new, status: :unprocessable_entity
    end
  end

  private

  def user_params
    params.expect(user: [ :email_address, :password, :password_confirmation ])
  end
end
```

Create the signup view at `app/views/registrations/new.html.erb`:

```erb
<div class="max-w-md mx-auto mt-16">
  <h1 class="text-2xl font-bold mb-6">Sign up</h1>

  <% if @user.errors.any? %>
    <div class="bg-red-50 border border-red-200 text-red-700 rounded-lg p-4 mb-6">
      <h2 class="font-semibold mb-2"><%= pluralize(@user.errors.count, "error") %> prevented signup:</h2>
      <ul class="list-disc list-inside text-sm">
        <% @user.errors.full_messages.each do |message| %>
          <li><%= message %></li>
        <% end %>
      </ul>
    </div>
  <% end %>

  <%= form_with model: @user, url: registration_path, class: "space-y-4" do |form| %>
    <div>
      <%= form.label :email_address, class: "block text-sm font-medium text-gray-700 mb-1" %>
      <%= form.email_field :email_address, required: true,
            class: "w-full rounded-lg border-gray-300 shadow-sm focus:border-indigo-500 focus:ring-indigo-500" %>
    </div>

    <div>
      <%= form.label :password, class: "block text-sm font-medium text-gray-700 mb-1" %>
      <%= form.password_field :password, required: true,
            class: "w-full rounded-lg border-gray-300 shadow-sm focus:border-indigo-500 focus:ring-indigo-500" %>
    </div>

    <div>
      <%= form.label :password_confirmation, class: "block text-sm font-medium text-gray-700 mb-1" %>
      <%= form.password_field :password_confirmation, required: true,
            class: "w-full rounded-lg border-gray-300 shadow-sm focus:border-indigo-500 focus:ring-indigo-500" %>
    </div>

    <div>
      <%= form.submit "Sign up",
            class: "w-full bg-indigo-600 text-white font-medium py-2 px-4 rounded-lg hover:bg-indigo-700 cursor-pointer" %>
    </div>
  <% end %>

  <p class="mt-4 text-sm text-gray-600">
    Already have an account? <%= link_to "Log in", new_session_path, class: "text-indigo-600 hover:underline" %>
  </p>
</div>
```

Add the routes in `config/routes.rb`. The authentication generator already added
a `resource :session` line — keep that and add the registration and root routes:

```ruby
Rails.application.routes.draw do
  mount MolliePay::Engine => "/mollie_pay"

  resource :registration, only: [ :new, :create ]
  resource :session, only: [ :new, :create, :destroy ]

  root "dashboard#show"
end
```

### Make User billable

Add `MolliePay::Billable` to your `User` model:

```ruby
# app/models/user.rb
class User < ApplicationRecord
  include MolliePay::Billable

  has_secure_password
  has_many :sessions, dependent: :destroy

  normalizes :email_address, with: -> (e) { e.strip.downcase }

  validates :email_address, presence: true, uniqueness: true

  # Rails 8 auth uses email_address; Mollie expects email
  alias_attribute :email, :email_address
end
```

> **Note:** MolliePay uses a polymorphic association, so it works with any model
> name — `User`, `Account`, `Organization`, `Team`, etc.
>
> **Why `alias_attribute`?** The Rails 8 auth generator creates an
> `email_address` column, but `Billable#create_mollie_customer_on_mollie` checks
> for `email`. Without the alias, Mollie customers are created without an email
> address, which degrades identification in the Mollie dashboard.

### Create the dashboard

```ruby
# app/controllers/dashboard_controller.rb
class DashboardController < ApplicationController
  def show
  end
end
```

Create `app/views/dashboard/show.html.erb`:

```erb
<div class="max-w-2xl mx-auto mt-16">
  <h1 class="text-2xl font-bold mb-2">Dashboard</h1>
  <p class="text-gray-600 mb-8">Welcome, <%= Current.user.email_address %>!</p>

  <div class="grid grid-cols-1 sm:grid-cols-3 gap-4">
    <%= link_to new_payment_path,
          class: "block p-6 bg-white rounded-lg border border-gray-200 shadow-sm hover:shadow-md transition" do %>
      <h2 class="font-semibold text-gray-900">Make a payment</h2>
      <p class="text-sm text-gray-500 mt-1">One-off payment via Mollie</p>
    <% end %>

    <%= link_to pricing_path,
          class: "block p-6 bg-white rounded-lg border border-gray-200 shadow-sm hover:shadow-md transition" do %>
      <h2 class="font-semibold text-gray-900">Subscriptions</h2>
      <p class="text-sm text-gray-500 mt-1">Monthly or yearly plans</p>
    <% end %>

    <%= link_to billing_path,
          class: "block p-6 bg-white rounded-lg border border-gray-200 shadow-sm hover:shadow-md transition" do %>
      <h2 class="font-semibold text-gray-900">Billing</h2>
      <p class="text-sm text-gray-500 mt-1">Payment history & subscription</p>
    <% end %>
  </div>
</div>
```

Don't worry about the missing routes — we'll add them in the next parts.

### Add flash messages and navigation

The controllers use flash messages (`notice:`, `alert:`) on redirects, but the
default application layout doesn't render them. Let's add a flash partial and a
navigation bar.

Create `app/views/layouts/_flash.html.erb`:

```erb
<% if notice %>
  <div class="max-w-2xl mx-auto mt-4 px-4">
    <div class="bg-green-50 border border-green-200 rounded-lg p-4 text-sm text-green-800">
      <%= notice %>
    </div>
  </div>
<% end %>

<% if alert %>
  <div class="max-w-2xl mx-auto mt-4 px-4">
    <div class="bg-red-50 border border-red-200 rounded-lg p-4 text-sm text-red-800">
      <%= alert %>
    </div>
  </div>
<% end %>
```

Create `app/views/shared/_navbar.html.erb`:

```erb
<nav class="bg-white border-b border-gray-200">
  <div class="max-w-4xl mx-auto px-4 py-3 flex items-center justify-between">
    <div class="flex items-center gap-6">
      <%= link_to "Acme SaaS", root_path, class: "font-bold text-gray-900" %>
      <% if authenticated? %>
        <%= link_to "Dashboard", root_path, class: "text-sm text-gray-600 hover:text-gray-900" %>
        <%= link_to "Pricing", pricing_path, class: "text-sm text-gray-600 hover:text-gray-900" %>
        <%= link_to "Billing", billing_path, class: "text-sm text-gray-600 hover:text-gray-900" %>
      <% else %>
        <%= link_to "Pricing", pricing_path, class: "text-sm text-gray-600 hover:text-gray-900" %>
      <% end %>
    </div>

    <div>
      <% if authenticated? %>
        <span class="text-sm text-gray-500 mr-3"><%= Current.user.email_address %></span>
        <%= button_to "Log out", session_path, method: :delete,
              class: "text-sm text-gray-600 hover:text-gray-900 cursor-pointer" %>
      <% else %>
        <%= link_to "Log in", new_session_path, class: "text-sm text-gray-600 hover:text-gray-900 mr-3" %>
        <%= link_to "Sign up", new_registration_path,
              class: "text-sm bg-indigo-600 text-white px-3 py-1.5 rounded-lg hover:bg-indigo-700" %>
      <% end %>
    </div>
  </div>
</nav>
```

Now include both in your application layout. Open
`app/views/layouts/application.html.erb` and update the `<body>`:

```erb
<body>
  <%= render "shared/navbar" %>
  <%= render "layouts/flash" %>
  <%= yield %>
</body>
```

> **Login page styling:** The auth generator creates a basic
> `sessions/new.html.erb` view. It works as-is, but if you want it to match the
> Tailwind styling of the signup page, copy the structure from
> `registrations/new.html.erb` and adjust the form fields.

---

## Part 2: One-off payments

This is the simplest Mollie flow: create a payment, redirect the customer to
Mollie's checkout page, and handle the return.

> **Turbo Drive and external redirects:** Rails 8 includes Turbo Drive by
> default, which intercepts form submissions via `fetch()`. Cross-origin
> redirects (like Mollie's checkout URL) are silently blocked by the browser.
> Add `data: { turbo: false }` to every form that redirects to Mollie. You'll
> see this in the payment form and pricing page buttons below.

### Create the payments controller

```ruby
# app/controllers/payments_controller.rb
class PaymentsController < ApplicationController
  def new
  end

  def create
    amount      = params.expect(:amount).to_d
    description = params.expect(:description)

    payment = Current.user.mollie_pay_once(
      amount:      amount,
      description: description
    )

    redirect_to payment.checkout_url, allow_other_host: true
  rescue Mollie::RequestError, MolliePay::ConfigurationError => e
    Rails.logger.error("Mollie API error: #{e.message}")
    redirect_to new_payment_path, alert: "Payment service unavailable. Please try again."
  end

  def show
    @payment = Current.user.mollie_payments.find(params[:id])
  end
end
```

> **What's happening:** `mollie_pay_once` creates a payment on Mollie's API,
> stores the local record, and returns it with the `checkout_url` populated.
> We redirect the user to Mollie's hosted payment page. After they complete (or
> abandon) payment, Mollie redirects them back to the `default_redirect_path`.

### Add the views

`app/views/payments/new.html.erb`:

```erb
<div class="max-w-md mx-auto mt-16">
  <h1 class="text-2xl font-bold mb-6">Make a payment</h1>

  <%= form_with url: payments_path, method: :post, data: { turbo: false }, class: "space-y-4" do |form| %>
    <div>
      <%= form.label :amount, "Amount (EUR)",
            class: "block text-sm font-medium text-gray-700 mb-1" %>
      <%= form.number_field :amount, value: 10.00, min: 1, step: 0.01,
            class: "w-full rounded-lg border-gray-300 shadow-sm focus:border-indigo-500 focus:ring-indigo-500" %>
      <p class="text-xs text-gray-500 mt-1">e.g. 1000 = €10.00</p>
    </div>

    <div>
      <%= form.label :description,
            class: "block text-sm font-medium text-gray-700 mb-1" %>
      <%= form.text_field :description, value: "Test payment",
            class: "w-full rounded-lg border-gray-300 shadow-sm focus:border-indigo-500 focus:ring-indigo-500" %>
    </div>

    <div>
      <%= form.submit "Pay with Mollie",
            class: "w-full bg-indigo-600 text-white font-medium py-2 px-4 rounded-lg hover:bg-indigo-700 cursor-pointer" %>
    </div>
  <% end %>
</div>
```

`app/views/payments/show.html.erb`:

```erb
<div class="max-w-lg mx-auto mt-16">
  <h1 class="text-2xl font-bold mb-6">Payment <%= @payment.mollie_id %></h1>

  <div class="bg-white rounded-lg border border-gray-200 shadow-sm p-6 space-y-3">
    <div class="flex justify-between">
      <span class="text-sm text-gray-500">Status</span>
      <span class="font-medium"><%= @payment.status %></span>
    </div>
    <div class="flex justify-between">
      <span class="text-sm text-gray-500">Amount</span>
      <span class="font-medium">€<%= format("%.2f", @payment.amount) %></span>
    </div>
    <div class="flex justify-between">
      <span class="text-sm text-gray-500">Created</span>
      <span class="font-medium"><%= @payment.created_at.strftime("%d %b %Y %H:%M") %></span>
    </div>
    <% if @payment.paid_at %>
      <div class="flex justify-between">
        <span class="text-sm text-gray-500">Paid at</span>
        <span class="font-medium"><%= @payment.paid_at.strftime("%d %b %Y %H:%M") %></span>
      </div>
    <% end %>
  </div>

  <div class="mt-6">
    <% if @payment.status == "open" %>
      <div class="bg-yellow-50 border border-yellow-200 rounded-lg p-4 text-sm text-yellow-800">
        Waiting for payment confirmation from Mollie...
        <%= link_to "Refresh", payment_path(@payment), class: "underline font-medium" %>
      </div>
    <% elsif @payment.paid? %>
      <div class="bg-green-50 border border-green-200 rounded-lg p-4 text-sm text-green-800 font-medium">
        Payment successful!
      </div>
    <% else %>
      <div class="bg-gray-50 border border-gray-200 rounded-lg p-4 text-sm text-gray-700">
        Payment status: <%= @payment.status %>
      </div>
    <% end %>
  </div>

  <p class="mt-6">
    <%= link_to "← Back to dashboard", root_path, class: "text-sm text-indigo-600 hover:underline" %>
  </p>
</div>
```

### Add routes

Update `config/routes.rb`:

```ruby
Rails.application.routes.draw do
  mount MolliePay::Engine => "/mollie_pay"

  resource :registration, only: [ :new, :create ]
  resource :session, only: [ :new, :create, :destroy ]

  resources :payments, only: [ :new, :create, :show ]

  root "dashboard#show"
end
```

> **How the redirect works:** When the customer completes (or abandons) payment,
> Mollie redirects them back to the `default_redirect_path` you configured —
> `/payments/:id`. MolliePay replaces `:id` with the local payment record's ID,
> so the customer lands directly on the payment show page.
>
> **Why the status might still be "open":** Mollie redirects the customer back
> *before* the webhook fires. The customer returns to your app, but the payment
> status update arrives asynchronously via the webhook. This is by design — the
> webhook is the source of truth, not the redirect.

---

## Part 3: Subscriptions

> **Payment method prerequisites for mandates**
>
> Recurring billing requires a **mandate** — permission to charge the customer's
> payment method in the future. Not all payment methods support mandate creation.
> Activate at least one of these in your Mollie dashboard (Settings → Website
> profiles → Payment methods):
>
> | Method | Mandate type |
> |---|---|
> | **Credit card** | Card mandate (supports zero-amount first payments) |
> | **iDEAL** | SEPA Direct Debit mandate |
> | **Bancontact** | SEPA Direct Debit mandate |
> | **PayPal** | PayPal billing agreement (supports zero-amount first payments) |
>
> One-off payments (`mollie_pay_once`) work with any enabled method. First
> payments (`mollie_pay_first`) require a mandate-capable method — if none are
> active, the Mollie API returns `422 No suitable payment methods found`.

Mollie recurring billing works in two steps:

1. **First payment** — establishes a *mandate* (permission to charge the
   customer's payment method in the future)
2. **Subscription** — uses the mandate to charge automatically on a schedule

You cannot create a subscription without a valid mandate. The mandate is created
automatically when the first payment is completed.

### Add plan columns to User

We need to track what plan the user selected so we know what to subscribe them
to after the mandate is established:

```sh
bin/rails generate migration AddPlanToUsers plan:string
bin/rails db:migrate
```

### Create the pricing page

```ruby
# app/controllers/pricing_controller.rb
class PricingController < ApplicationController
  allow_unauthenticated_access only: :show

  PLANS = {
    "monthly" => { amount: BigDecimal("25.00"),  interval: "1 month",   label: "Monthly",  price: "€25/month" },
    "yearly"  => { amount: BigDecimal("250.00"), interval: "12 months", label: "Yearly",   price: "€250/year (save €50)" }
  }.freeze

  def show
    @plans = PLANS
  end
end
```

`app/views/pricing/show.html.erb`:

```erb
<div class="max-w-2xl mx-auto mt-16">
  <h1 class="text-2xl font-bold mb-6">Choose your plan</h1>

  <% if Current.user&.mollie_subscribed? %>
    <div class="bg-green-50 border border-green-200 rounded-lg p-6">
      <p class="text-green-800">
        You're currently subscribed to the <strong><%= Current.user.plan %></strong> plan.
      </p>
      <p class="mt-2">
        <%= link_to "Manage subscription", billing_path,
              class: "text-green-700 font-medium hover:underline" %>
      </p>
    </div>
  <% else %>
    <div class="grid grid-cols-1 sm:grid-cols-2 gap-6">
      <% @plans.each do |key, plan| %>
        <div class="bg-white rounded-lg border border-gray-200 shadow-sm p-6 flex flex-col">
          <h2 class="text-lg font-semibold text-gray-900"><%= plan[:label] %></h2>
          <p class="text-2xl font-bold text-gray-900 mt-2"><%= plan[:price] %></p>

          <div class="mt-auto pt-6">
            <% if Current.user&.mollie_mandated? %>
              <%= button_to "Subscribe",
                    subscriptions_path,
                    params: { plan: key },
                    method: :post,
                    class: "w-full bg-indigo-600 text-white font-medium py-2 px-4 rounded-lg hover:bg-indigo-700 cursor-pointer" %>
            <% elsif authenticated? %>
              <%= button_to "Get started",
                    subscription_setup_path,
                    params: { plan: key },
                    method: :post,
                    form: { data: { turbo: false } },
                    class: "w-full bg-indigo-600 text-white font-medium py-2 px-4 rounded-lg hover:bg-indigo-700 cursor-pointer" %>
            <% else %>
              <%= link_to "Sign up to get started",
                    new_registration_path,
                    class: "block w-full text-center bg-indigo-600 text-white font-medium py-2 px-4 rounded-lg hover:bg-indigo-700" %>
            <% end %>
          </div>
        </div>
      <% end %>
    </div>

    <% if authenticated? && !Current.user.mollie_mandated? %>
      <p class="mt-6 text-sm text-gray-500">
        A small first payment (€0.01) establishes your payment method.
        Your subscription starts after this payment is confirmed.
      </p>
    <% end %>
  <% end %>
</div>
```

> **Two buttons:** If the user already has a mandate (from a previous payment),
> they can subscribe directly. If not, they go through the first payment flow.

### Subscription setup (first payment for mandate)

```ruby
# app/controllers/subscription_setups_controller.rb
class SubscriptionSetupsController < ApplicationController
  def create
    plan = params[:plan]
    unless PricingController::PLANS.key?(plan)
      redirect_to pricing_path, alert: "Invalid plan."
      return
    end

    # Store the chosen plan so we can subscribe after the mandate is established
    Current.user.update!(plan: plan)

    # Create a first payment to establish the mandate
    # Using €0.01 — the minimum amount Mollie accepts
    payment = Current.user.mollie_pay_first(
      amount:      BigDecimal("0.01"),
      description: "Payment method setup for #{PricingController::PLANS[plan][:label]} plan"
    )

    redirect_to payment.checkout_url, allow_other_host: true
  rescue Mollie::RequestError, MolliePay::ConfigurationError => e
    Rails.logger.error("Mollie API error: #{e.message}")
    redirect_to pricing_path, alert: "Payment service unavailable. Please try again."
  end
end
```

> **Why €0.01?** The first payment's purpose is to create a mandate — permission
> to charge the customer's payment method in the future. The amount can be
> anything. We use the minimum so the customer isn't surprised by a charge.

### Subscriptions controller

```ruby
# app/controllers/subscriptions_controller.rb
class SubscriptionsController < ApplicationController
  def create
    plan_key = params[:plan] || Current.user.plan
    plan = PricingController::PLANS[plan_key]

    unless plan
      redirect_to pricing_path, alert: "Invalid plan."
      return
    end

    unless Current.user.mollie_mandated?
      redirect_to pricing_path, alert: "Please complete a first payment to set up your payment method."
      return
    end

    Current.user.update!(plan: plan_key)

    Current.user.mollie_subscribe(
      amount:      plan[:amount],
      interval:    plan[:interval],
      description: "Acme SaaS #{plan[:label]} subscription"
    )

    redirect_to billing_path, notice: "Subscription activated!"
  rescue Mollie::RequestError, MolliePay::ConfigurationError => e
    Rails.logger.error("Mollie API error: #{e.message}")
    redirect_to pricing_path, alert: "Subscription could not be created. Please try again."
  end

  def destroy
    Current.user.mollie_cancel_subscription
    redirect_to billing_path, notice: "Subscription canceled."
  rescue MolliePay::SubscriptionNotFound
    redirect_to billing_path, alert: "No active subscription to cancel."
  end
end
```

### Add routes

Update `config/routes.rb` with all the new routes:

```ruby
Rails.application.routes.draw do
  mount MolliePay::Engine => "/mollie_pay"

  resource  :registration, only: [ :new, :create ]
  resource  :session, only: [ :new, :create, :destroy ]

  resources :payments, only: [ :new, :create, :show ]

  resource  :pricing, only: :show, controller: "pricing"
  resource  :subscription_setup, only: :create
  resource  :subscription, only: [ :create, :destroy ]
  resource  :billing, only: :show

  root "dashboard#show"
end
```

### Auto-subscribe after first payment

When the first payment completes, Mollie fires a webhook. MolliePay processes it,
stores the mandate the payment created, and calls `on_mollie_mandate_created` on
your model once that mandate is valid. Without this hook, users would pay €0.01,
get a mandate, and then need to manually navigate back to the pricing page and
click "Subscribe" — a confusing experience.

Subscribe from `on_mollie_mandate_created`, not from
`on_mollie_first_payment_paid`. With iDEAL, Mollie can report the payment paid
a few seconds before the mandate is valid. `on_mollie_first_payment_paid` then
runs while `mollie_mandated?` is still false, and `mollie_subscribe` would raise
`MolliePay::MandateRequired`. MolliePay keeps re-fetching a pending mandate in
the background and calls `on_mollie_mandate_created` when it turns valid.

Add the auto-subscribe hook to your `User` model:

```ruby
# app/models/user.rb — add this method to the User class
def on_mollie_mandate_created(mandate)
  return if mollie_subscribed?   # idempotency guard — prevents duplicate subscriptions on webhook retry
  return unless plan.present?

  plan_details = PricingController::PLANS[plan]
  return unless plan_details

  mollie_subscribe(
    amount:      plan_details[:amount],
    interval:    plan_details[:interval],
    description: "Acme SaaS #{plan_details[:label]} subscription",
    mandate:     mandate
  )
end
```

> **Important:** This hook runs in a background job (via Active Job), not in the
> user's HTTP request. That's why we stored the plan on the User model earlier —
> the hook needs to know which plan was chosen.

---

## Part 4: Billing dashboard

Create a billing page where users can see their subscription status, payment
history, and manage their subscription.

```ruby
# app/controllers/billings_controller.rb
class BillingsController < ApplicationController
  def show
    @subscription = Current.user.mollie_subscription
    @mandate      = Current.user.mollie_mandate
    @payments     = Current.user.mollie_payments.order(created_at: :desc).limit(10) # real has_many :through association
  end
end
```

`app/views/billings/show.html.erb`:

```erb
<div class="max-w-3xl mx-auto mt-16">
  <h1 class="text-2xl font-bold mb-8">Billing</h1>

  <%# ── Subscription ── %>
  <section class="mb-8">
    <h2 class="text-lg font-semibold text-gray-900 mb-3">Subscription</h2>

    <% if @subscription&.active? %>
      <div class="bg-white rounded-lg border border-gray-200 shadow-sm p-6">
        <div class="space-y-3">
          <div class="flex justify-between">
            <span class="text-sm text-gray-500">Plan</span>
            <span class="font-medium"><%= Current.user.plan&.capitalize || "Active" %></span>
          </div>
          <div class="flex justify-between">
            <span class="text-sm text-gray-500">Status</span>
            <span class="inline-flex items-center px-2 py-0.5 rounded-full text-xs font-medium bg-green-100 text-green-800">
              <%= @subscription.status %>
            </span>
          </div>
          <div class="flex justify-between">
            <span class="text-sm text-gray-500">Amount</span>
            <span class="font-medium">€<%= format("%.2f", @subscription.amount) %> / <%= @subscription.interval %></span>
          </div>
        </div>

        <div class="mt-6 pt-4 border-t border-gray-100">
          <%= button_to "Cancel subscription", subscription_path, method: :delete,
                data: { turbo_confirm: "Are you sure you want to cancel?" },
                class: "text-sm text-red-600 hover:text-red-800 font-medium cursor-pointer" %>
        </div>
      </div>
    <% else %>
      <div class="bg-gray-50 rounded-lg border border-gray-200 p-6 text-gray-500">
        No active subscription.
        <%= link_to "View plans", pricing_path, class: "text-indigo-600 hover:underline font-medium" %>
      </div>
    <% end %>
  </section>

  <%# ── Payment method ── %>
  <section class="mb-8">
    <h2 class="text-lg font-semibold text-gray-900 mb-3">Payment method</h2>

    <% if @mandate %>
      <div class="bg-white rounded-lg border border-gray-200 shadow-sm p-6">
        <div class="space-y-3">
          <div class="flex justify-between">
            <span class="text-sm text-gray-500">Method</span>
            <span class="font-medium"><%= @mandate.method %></span>
          </div>
          <div class="flex justify-between">
            <span class="text-sm text-gray-500">Status</span>
            <span class="font-medium"><%= @mandate.status %></span>
          </div>
        </div>
      </div>
    <% else %>
      <div class="bg-gray-50 rounded-lg border border-gray-200 p-6 text-gray-500">
        No payment method on file.
      </div>
    <% end %>
  </section>

  <%# ── Payment history ── %>
  <section>
    <h2 class="text-lg font-semibold text-gray-900 mb-3">Payment history</h2>

    <% if @payments.any? %>
      <div class="bg-white rounded-lg border border-gray-200 shadow-sm overflow-hidden">
        <table class="min-w-full divide-y divide-gray-200">
          <thead class="bg-gray-50">
            <tr>
              <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 uppercase tracking-wider">Date</th>
              <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 uppercase tracking-wider">Payment ID</th>
              <th class="px-6 py-3 text-right text-xs font-medium text-gray-500 uppercase tracking-wider">Amount</th>
              <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 uppercase tracking-wider">Status</th>
              <th class="px-6 py-3"></th>
            </tr>
          </thead>
          <tbody class="divide-y divide-gray-200">
            <% @payments.each do |payment| %>
              <tr>
                <td class="px-6 py-4 text-sm text-gray-700"><%= payment.created_at.strftime("%d %b %Y") %></td>
                <td class="px-6 py-4 text-sm font-mono text-gray-500"><%= payment.mollie_id %></td>
                <td class="px-6 py-4 text-sm text-gray-700 text-right">€<%= format("%.2f", payment.amount) %></td>
                <td class="px-6 py-4 text-sm"><%= payment.status %></td>
                <td class="px-6 py-4 text-sm text-right">
                  <%= link_to "View", payment_path(payment), class: "text-indigo-600 hover:underline" %>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>
    <% else %>
      <div class="bg-gray-50 rounded-lg border border-gray-200 p-6 text-gray-500">
        No payments yet.
      </div>
    <% end %>
  </section>

  <p class="mt-8">
    <%= link_to "← Back to dashboard", root_path, class: "text-sm text-indigo-600 hover:underline" %>
  </p>
</div>
```

---

## Part 5: Running it locally

### Start a tunnel

Mollie needs to reach your local server to send webhooks. Open a new terminal
and start a tunnel:

**Using cloudflared (no account needed):**

```sh
cloudflared tunnel --url localhost:3000
```

This gives you a URL like `https://random-words.trycloudflare.com`.

**Using ngrok:**

```sh
ngrok http 3000
```

This gives you a URL like `https://xxxx.ngrok-free.app`.

### Allow the tunnel host

Add the tunnel hostname to `config/environments/development.rb`:

```ruby
# For cloudflared:
config.hosts << /.*\.trycloudflare\.com/

# Or for ngrok:
# config.hosts << /.*\.ngrok-free\.app/
```

### Set environment variables

Get your test API key from the [Mollie Dashboard](https://my.mollie.com/dashboard/signup/7878281?lang=nl)
under Developers → API keys.

```sh
export MOLLIE_API_KEY="test_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
export MOLLIE_HOST="https://your-tunnel-url.trycloudflare.com"
```

> **Replace** `your-tunnel-url.trycloudflare.com` with your actual tunnel URL.
> The webhook URL and redirect URL are derived automatically from the host.

### Start the server

```sh
bin/dev
```

> **Note:** Use `bin/dev` instead of `bin/rails server` — this starts both the
> Rails server and the Tailwind CSS watcher via Foreman.

### Test the flow

1. **Sign up** at `http://localhost:3000/registration/new`

2. **Make a one-off payment:**
   - Click "Make a payment" on the dashboard
   - Enter an amount (e.g., 1000 for €10.00) and a description
   - Click "Pay with Mollie"
   - You'll be redirected to Mollie's **test checkout** page
   - Select a payment method and status (click "Paid")
   - You'll be redirected back to your app

3. **Subscribe to a plan:**
   - Click "Subscriptions" on the dashboard
   - Choose Monthly (€25/month) or Yearly (€250/year)
   - Click "Get started" — this creates a €0.01 first payment
   - Complete the payment on Mollie's test checkout (click "Paid")
   - Return to your app and go to the pricing page
   - Your mandate is now established — click "Subscribe"

4. **Check the billing dashboard:**
   - Click "Billing" to see your subscription and payment history

5. **Cancel subscription:**
   - On the billing page, click "Cancel subscription"

### Understanding test mode

In Mollie test mode:
- Payments don't actually charge anything
- The checkout page shows status buttons (Paid, Failed, Canceled, Expired)
  instead of real payment forms
- You manually choose the outcome to test different scenarios
- Webhooks fire just like in production

### Checking webhook processing

Watch your Rails server logs. When Mollie sends a webhook, you'll see:

```
Started POST "/mollie_pay/webhooks" for 127.0.0.1
Processing by MolliePay::WebhooksController#create as */*
  Parameters: {"id"=>"tr_xxxxxxxx"}
[ActiveJob] Enqueued MolliePay::ProcessWebhookJob
```

And when the job processes:

```
[ActiveJob] Performing MolliePay::ProcessWebhookJob
[ActiveJob] Performed MolliePay::ProcessWebhookJob
```

---

## Complete routes file

Here's the final `config/routes.rb` for reference:

```ruby
Rails.application.routes.draw do
  mount MolliePay::Engine => "/mollie_pay"

  resource  :registration, only: [ :new, :create ]
  resource  :session, only: [ :new, :create, :destroy ]

  resources :payments, only: [ :new, :create, :show ]

  resource  :pricing, only: :show, controller: "pricing"
  resource  :subscription_setup, only: :create
  resource  :subscription, only: [ :create, :destroy ]
  resource  :billing, only: :show

  root "dashboard#show"
end
```

---

## Part 6: Payment method selection

Different payment methods create different mandate types and have different
first-payment flows. Understanding this is important for a good user experience.

### Payment method comparison

| Payment Method | Mollie `method` | First Payment | Mandate Type | Recurring Via | Subscription Start |
|---|---|---|---|---|---|
| iDEAL | `"ideal"` | €0.01 | SEPA Direct Debit | SEPA DD | Immediate |
| Credit Card | `"creditcard"` | Full plan amount | Credit Card | Credit Card | Next period |
| SEPA Direct Debit | `"ideal"` (via iDEAL) | €0.01 | SEPA Direct Debit | SEPA DD | Immediate |

### Why credit card charges the full amount

Credit card mandates support charging the full plan amount as the first payment.
This IS the first subscription charge. The subscription then starts at the next
period using `start_date:` to avoid double-charging.

### Why SEPA DD uses iDEAL

SEPA Direct Debit mandates are created through iDEAL — this is standard Mollie
practice. The €0.01 payment establishes the mandate, then SEPA DD handles
recurring charges.

### Adding payment method selection

Update your pricing view to include method radio buttons:

```erb
<%# app/views/pricing/show.html.erb — inside each plan card %>
<%= form_with url: subscription_setup_path, data: { turbo: false } do |f| %>
  <%= f.hidden_field :plan, value: plan_key %>

  <div class="space-y-2 mt-4">
    <label class="flex items-center gap-2">
      <%= f.radio_button :method, "ideal", checked: true, class: "accent-blue-600" %>
      iDEAL (€0.01 setup)
    </label>
    <label class="flex items-center gap-2">
      <%= f.radio_button :method, "creditcard", class: "accent-blue-600" %>
      Credit Card (first charge is full amount)
    </label>
  </div>

  <%= f.submit "Subscribe", class: "mt-4 w-full bg-blue-600 text-white py-2 rounded" %>
<% end %>
```

> **Important:** The `data: { turbo: false }` attribute is essential. Rails 8
> includes Turbo Drive by default, which intercepts form submissions via
> `fetch()`. Cross-origin redirects (to Mollie's checkout) are silently blocked
> by the browser. This attribute disables Turbo for this form.

### Updating the controller

```ruby
# app/controllers/subscription_setups_controller.rb
class SubscriptionSetupsController < ApplicationController
  ALLOWED_METHODS = %w[ideal creditcard].freeze

  def create
    method = params[:method]
    method = nil unless ALLOWED_METHODS.include?(method)

    plan = PricingController::PLANS[params[:plan]]
    return redirect_to pricing_path, alert: "Invalid plan" unless plan

    # Credit card: charge full amount as first payment
    # Other methods: charge €0.01 to establish mandate
    amount = method == "creditcard" ? plan[:amount] : 1

    Current.user.update!(plan: params[:plan])
    payment = Current.user.mollie_pay_first(
      amount:       amount,
      description:  "Acme SaaS — #{plan[:label]} setup",
      redirect_url: billing_url,
      method:       method
    )
    redirect_to payment.checkout_url, allow_other_host: true
  end
end
```

### Handling the webhook callback

Update `on_mollie_mandate_created` to detect full-amount first payments and
pass `start_date:` to avoid double-charging:

```ruby
# app/models/user.rb
def on_mollie_mandate_created(mandate)
  return if mollie_subscribed?
  return unless plan.present?

  plan_details = PricingController::PLANS[plan]
  return unless plan_details

  # If first payment covered the full amount (credit card flow),
  # start subscription at next period to avoid double-charging
  first_payment = mandate.payments.first_payments.paid.order(:paid_at).last
  start_date = if first_payment && first_payment.amount >= plan_details[:amount]
    Date.today + plan_details[:interval_duration]
  end

  mollie_subscribe(
    amount:      plan_details[:amount],
    interval:    plan_details[:interval],
    description: "Acme SaaS #{plan_details[:label]} subscription",
    start_date:  start_date,
    mandate:     mandate
  )
end
```

You will need a helper method to compute the next period start date. Add to your
`PricingController::PLANS` hash:

```ruby
PLANS = {
  "monthly" => { label: "Monthly", amount: BigDecimal("25.00"), interval: "1 month", interval_duration: 1.month },
  "yearly"  => { label: "Yearly",  amount: BigDecimal("250.00"), interval: "12 months", interval_duration: 1.year }
}.freeze
```

---

## Part 7: Using through associations

MolliePay provides `has_many :through` associations that give your billable model
direct access to payments, subscriptions, and mandates without navigating through
the customer.

### Before and after

```ruby
# Before (v0.1) — safe navigation required
user.mollie_customer&.subscriptions&.active&.exists?
user.mollie_customer&.payments || MolliePay::Payment.none

# After (v0.2) — through associations, nil-safe
user.mollie_subscriptions.active.exists?
user.mollie_payments  # real association, works even without a customer
```

### Billing dashboard with real associations

Since `mollie_payments` is a real ActiveRecord association, it supports full
chaining:

```ruby
# app/controllers/billings_controller.rb
@payments = Current.user.mollie_payments.order(created_at: :desc).limit(10)
```

### Eager loading for admin views

When displaying multiple users with their subscription status, use `includes`
to avoid N+1 queries:

```ruby
# app/controllers/admin/users_controller.rb
@users = User.includes(mollie_customer: :subscriptions).page(params[:page])

# In the view — no extra query per user
@users.each do |user|
  user.mollie_subscriptions.active.exists?  # uses preloaded data
end
```

### Available scopes

All scopes can be chained on the through associations:

| Association | Scopes |
|---|---|
| `mollie_subscriptions` | `.active`, `.pending`, `.canceled`, `.suspended`, `.completed` |
| `mollie_payments` | `.paid`, `.failed`, `.open`, `.recurring`, `.first_payments` |
| `mollie_mandates` | `.valid_status`, `.pending` |

---

## Part 8: Production hardening

Before going live, implement these patterns to handle real-world edge cases.

### Idempotency guard on the mandate callback

MolliePay runs each hook in its own job (`NotifyBillableJob`), which retries the
hook up to 5 times with polynomial backoff when it raises. Without a guard, a
retry after partial success creates a duplicate Mollie subscription — meaning
the customer gets charged twice on a recurring basis.

```ruby
def on_mollie_mandate_created(mandate)
  return if mollie_subscribed?   # essential — prevents duplicate subscriptions
  # ... rest of subscription creation
end
```

Additionally, `mollie_subscribe` itself has a built-in idempotency guard — it
returns the existing subscription if one is pending or active. This provides
defense-in-depth.

### Webhook processing

MolliePay has no event model. The controller validates the Mollie ID format and
enqueues a job directly. The job fetches from the Mollie API and delegates to
domain models. Idempotency lives at the model layer:

```ruby
# Controller — validate and enqueue, nothing else
ProcessWebhookJob.perform_later(mollie_id)
head :ok

# Job — fetch and delegate by ID prefix
Payment.record_from_mollie(Mollie::Payment.get(mollie_id))

# Model — idempotent upsert, hooks enqueued only on status transitions
payment = find_or_initialize_by(mollie_id: mp.id)
previous_status = payment.status
payment.update!(...)
payment.notify_billable if payment.status != previous_status

# NotifyBillableJob — calls the hook, retries it when it raises
billable.public_send(hook, record)
```

This follows the 37signals principle: domain models own their state, ActiveJob
owns retry/failure tracking. No mutable event records, no intermediate state.

### Syncing subscriptions on a schedule

Mollie does not send webhooks when a subscription's own status changes — when
Mollie cancels a subscription after failed payment retries, suspends it on an
invalid mandate, or completes it after `times` charges, no `sub_` webhook
arrives. Without a scheduled sync, `mollie_subscribed?` stays `true` and
`on_mollie_subscription_canceled`, `on_mollie_subscription_suspended`, and
`on_mollie_subscription_completed` never fire.

Schedule `MolliePay::SyncSubscriptionsJob` in your recurring job configuration
(for example, Solid Queue's `config/recurring.yml`, or cron / Sidekiq-Cron /
GoodJob):

```yaml
# config/recurring.yml
production:
  mollie_pay_sync_subscriptions:
    class: MolliePay::SyncSubscriptionsJob
    schedule: every day at 3am
```

`SyncSubscriptionsJob` walks every local subscription in
`MolliePay::Subscription::ACTIVE_STATUSES` (`pending` and `active`) and enqueues
an isolated `MolliePay::SyncSubscriptionJob` per subscription on the sweep job's
queue. High-volume apps can schedule the sweep on a dedicated queue (such as
`queue: low`) so nightly sync traffic never delays live `:default` webhooks.
Each job reconciles missed subscription payments first, updates the subscription
status so hooks fire, and cancels the subscription locally (firing
`on_mollie_subscription_canceled`) if Mollie answers `404 Not Found` for the
subscription.

- **Never run the sync with a mismatched `test_`/`live_` API key.** Mollie
  returns `404` when a `test_` key queries `live_` subscriptions (for example in
  a staging environment loaded from a production backup), which cancels those
  subscriptions locally and enqueues `on_mollie_subscription_canceled`.
- **Suspended subscriptions are not re-polled automatically.** Re-check one on
  demand with `MolliePay::SyncSubscriptionJob.perform_later(subscription)` or
  `subscription.sync_with_mollie`.
- **First run on imported subscriptions:** If existing subscriptions were loaded
  without their historical `MolliePay::Payment` rows, the first sync records
  them and enqueues their payment hooks — ensure your hooks are idempotent.

### Error handling in controllers

Add a rescue pattern for all controllers that call the Mollie API:

```ruby
rescue Mollie::RequestError, MolliePay::ConfigurationError => e
  Rails.logger.error("Mollie API error: #{e.message}")
  redirect_to pricing_path, alert: "Payment service unavailable. Please try again."
end
```

### Turbo Drive and external redirects

Rails 8 includes Turbo Drive by default. Turbo intercepts form submissions via
`fetch()`. Cross-origin redirects (to Mollie's checkout page) are silently
blocked by the browser.

**Fix:** Add `data: { turbo: false }` on every form that redirects to Mollie:

```erb
<%= form_with url: subscription_setup_path, data: { turbo: false } do |f| %>
  <%# ... %>
<% end %>
```

This applies to subscription setup forms, one-off payment forms, and any form
that ultimately redirects to `payment.checkout_url`.

Also use `allow_other_host: true` in your controller redirects:

```ruby
redirect_to payment.checkout_url, allow_other_host: true
```

### Production deployment checklist

1. Switch to a `live_` API key
2. Set `host` to your real domain with HTTPS (e.g. `https://yourapp.com`)
3. Configure a proper queue backend (Solid Queue, Sidekiq, etc.)
4. Schedule `MolliePay::SyncSubscriptionsJob` (e.g. nightly in `config/recurring.yml`)
5. Add rate limiting to the webhook endpoint (see README)
6. Set up monitoring for failed webhook and sync jobs
7. Test each payment method in Mollie's test mode before going live
