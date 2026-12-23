require 'set'

class Admin::CustomersController < Admin::ApplicationController
  include LocationData
  include ConfigurablePagination
  include Admin::TableExport
  before_action :set_customer, only: [:show, :edit, :update, :destroy, :toggle_status, :policy_chart, :trace_commission, :product_selection, :generate_password]
  skip_before_action :ensure_admin, only: [:search_sub_agents]
  skip_before_action :authenticate_user!, only: [:search_sub_agents]
  skip_load_and_authorize_resource only: [:search_sub_agents]

  # GET /admin/customers
  def index
    # Every customer, once, with just the columns the page shows. Feeds the
    # customer filter dropdown and both subscribed / not-subscribed lists (which
    # used to be three separate full-table loads). Started async so it overlaps
    # with the count queries below.
    @customer_filter_options = Customer
      .select(:id, :first_name, :middle_name, :last_name, :mobile, :email)
      .select("EXISTS (SELECT 1 FROM milk_subscriptions ms WHERE ms.customer_id = customers.id AND ms.status = 'active' AND ms.is_active = TRUE) AS subscribed")
      .order(:first_name, :last_name)
      .load_async
    @filter_delivery_people = DeliveryPerson.active.order(:first_name, :last_name).load_async

    # Check if search is active first
    search_active = params[:search].present? && params[:search].strip.length >= 4

    if search_active
      # When search is active, use simpler query without select optimization to avoid pg_search conflicts
      @customers = Customer.all
    else
      # Use standard query and rely on counter cache for policy counts
      @customers = Customer.all
    end

    # Search functionality - only search if 4+ characters or empty
    if params[:search].present?
      search_term = params[:search].strip
      if search_term.length >= 4
        @customers = @customers.search_customers(search_term)
      elsif search_term.length > 0
        # Return empty result if search term is too short
        @customers = @customers.none
      end
    end

    # Filter by customer type - removed (column doesn't exist in customers table)

    # Filter by status - removed (status column doesn't exist in customers table)
    # All customers are considered active since there's no status field

    # Order and paginate using configurable pagination
    @customers = paginate_records(@customers.order(created_at: :desc))
    # Total count before pagination for display purposes (paginate_records already counted it)
    @total_filtered_count = @total_record_count

    # Calculate statistics
    # Create a separate scope for statistics to avoid pg_search GROUP BY issues
    stats_scope = Customer.all

    # Apply filters but handle search differently for stats
    if params[:search].present? && params[:search].strip.length >= 4
      # For statistics, use a simple where clause instead of pg_search to avoid GROUP BY issues
      search_term = params[:search].strip
      stats_scope = stats_scope.where(
        "first_name ILIKE ? OR last_name ILIKE ? OR company_name ILIKE ? OR email ILIKE ? OR mobile ILIKE ? OR pan_number ILIKE ?",
        "%#{search_term}%", "%#{search_term}%", "%#{search_term}%", "%#{search_term}%", "%#{search_term}%", "%#{search_term}%"
      )
    end

    # Apply Select2 filters
    if params[:customer_id].present?
      @customers = @customers.where(id: params[:customer_id])
      stats_scope = stats_scope.where(id: params[:customer_id])
    end

    # Status filtering
    case params[:status]
    when 'active'
      if Customer.column_names.include?('status')
        @customers = @customers.where(status: true)
        stats_scope = stats_scope.where(status: true)
      end
    when 'inactive'
      if Customer.column_names.include?('status')
        @customers = @customers.where(status: false)
        stats_scope = stats_scope.where(status: false)
      end
    end

    # Delivery person filtering - check subscriptions and delivery tasks
    if params[:delivery_person_id].present? && defined?(DeliveryPerson)
      delivery_person_id = params[:delivery_person_id].to_i
      @selected_delivery_person = DeliveryPerson.find_by(id: delivery_person_id)
      customer_ids = Set.new

      # Check milk_subscriptions
      if ActiveRecord::Base.connection.schema_cache.data_source_exists?('milk_subscriptions')
        subscription_customer_ids = ActiveRecord::Base.connection.execute(
          "SELECT DISTINCT customer_id FROM milk_subscriptions WHERE delivery_person_id = #{delivery_person_id}"
        ).map { |row| row['customer_id'] }.compact
        customer_ids.merge(subscription_customer_ids)
      end

      # Check subscription_templates
      if ActiveRecord::Base.connection.schema_cache.data_source_exists?('subscription_templates')
        template_customer_ids = ActiveRecord::Base.connection.execute(
          "SELECT DISTINCT customer_id FROM subscription_templates WHERE delivery_person_id = #{delivery_person_id}"
        ).map { |row| row['customer_id'] }.compact
        customer_ids.merge(template_customer_ids)
      end

      # Check milk_delivery_tasks
      if ActiveRecord::Base.connection.schema_cache.data_source_exists?('milk_delivery_tasks')
        task_customer_ids = ActiveRecord::Base.connection.execute(
          "SELECT DISTINCT customer_id FROM milk_delivery_tasks WHERE delivery_person_id = #{delivery_person_id}"
        ).map { |row| row['customer_id'] }.compact
        customer_ids.merge(task_customer_ids)
      end

      # Check bookings
      if ActiveRecord::Base.connection.schema_cache.data_source_exists?('bookings')
        booking_customer_ids = ActiveRecord::Base.connection.execute(
          "SELECT DISTINCT customer_id FROM bookings WHERE delivery_person_id = #{delivery_person_id}"
        ).map { |row| row['customer_id'] }.compact
        customer_ids.merge(booking_customer_ids)
      end

      if customer_ids.any?
        @customers = @customers.where(id: customer_ids.to_a)
        stats_scope = stats_scope.where(id: customer_ids.to_a)
      else
        # No customers found for this delivery person
        @customers = @customers.none
        stats_scope = stats_scope.none
      end
    end

    # Customers with an active subscription, as a subquery (no id list round trip).
    # NULL customer_ids are excluded so the NOT IN below behaves like the old .compact.
    subscribed_customer_ids = MilkSubscription.where(status: 'active', is_active: true)
                                              .where.not(customer_id: nil)
                                              .select(:customer_id)

    # All filters are applied, so the page rows can load while the stats run.
    @customers = @customers.load_async

    # Calculate filtered stats (all six counts in one round trip)
    @stats = BatchCount.call(
      total_customers: stats_scope,
      active_customers: stats_scope.where(status: true),
      new_this_month: stats_scope.where(created_at: Time.current.beginning_of_month..Time.current.end_of_month),
      customers_with_orders: stats_scope.joins(:orders).distinct,
      subscribed_customers: stats_scope.where(id: subscribed_customer_ids),
      not_subscribed_customers: stats_scope.where.not(id: subscribed_customer_ids)
    )

    @total_customers = @stats[:total_customers]
    @active_customers = @stats[:active_customers]
    @new_this_month = @stats[:new_this_month]
    @customers_with_orders = @stats[:customers_with_orders]
    @subscribed_count = @stats[:subscribed_customers]
    @not_subscribed_count = @stats[:not_subscribed_customers]

    # Same scope as the "New This Month" count, so the popup list matches the card.
    @new_this_month_list = stats_scope
      .where(created_at: Time.current.beginning_of_month..Time.current.end_of_month)
      .select(:id, :first_name, :middle_name, :last_name, :mobile, :created_at)
      .select("EXISTS (SELECT 1 FROM milk_subscriptions ms WHERE ms.customer_id = customers.id AND ms.status = 'active' AND ms.is_active = TRUE) AS subscribed")
      .reorder(created_at: :desc)
      .load_async

    @subscribed_customers_list, @not_subscribed_customers_list =
      @customer_filter_options.to_a.partition { |customer| customer.read_attribute(:subscribed) }

    # Handle AJAX requests
    respond_to do |format|
      format.html # Regular HTML request
      format.json { render json: { customers: @customers, stats: @stats } }
    end
  end

  # GET /admin/customers/1
  def show
    # Simple customer show page without insurance dependencies
    @all_policies = []
    @policies = []
    @family_members = []
    @uploaded_documents = []

    # Started async so these overlap with the counts below.
    @recent_bookings = @customer.bookings.order(created_at: :desc).limit(5).load_async
    login_user_candidates = login_user_candidates_for(@customer)&.load_async

    counts = BatchCount.call(
      bookings: @customer.bookings,
      orders: @customer.orders,
      booking_schedules: @customer.booking_schedules
    )
    @customer_bookings_count = counts[:bookings]
    @customer_orders_count = counts[:orders]
    @customer_booking_schedules_count = counts[:booking_schedules]

    @login_user = pick_login_user(@customer, login_user_candidates&.to_a || [])
  end

  # GET /admin/customers/:id/policy_chart
  def policy_chart
    # Get all policy types and their status for this customer
    @policy_status = {
      'Health Insurance' => {
        exists: HealthInsurance.exists?(customer_id: @customer.id),
        count: HealthInsurance.where(customer_id: @customer.id).count,
        icon: 'bi-heart-pulse',
        color: 'info',
        policies: HealthInsurance.where(customer_id: @customer.id).includes(:customer)
      },
      'Life Insurance' => {
        exists: LifeInsurance.exists?(customer_id: @customer.id),
        count: LifeInsurance.where(customer_id: @customer.id).count,
        icon: 'bi-shield-check',
        color: 'primary',
        policies: LifeInsurance.where(customer_id: @customer.id).includes(:customer)
      },
      'Motor Insurance' => {
        exists: MotorInsurance.exists?(customer_id: @customer.id),
        count: MotorInsurance.where(customer_id: @customer.id).count,
        icon: 'bi-car-front',
        color: 'warning',
        policies: MotorInsurance.where(customer_id: @customer.id).includes(:customer)
      },
      'Other Insurance' => {
        exists: defined?(OtherInsurance) && OtherInsurance.exists?(customer_id: @customer.id),
        count: defined?(OtherInsurance) ? OtherInsurance.where(customer_id: @customer.id).count : 0,
        icon: 'bi-grid-3x3',
        color: 'secondary',
        policies: defined?(OtherInsurance) ? OtherInsurance.where(customer_id: @customer.id).includes(:customer) : []
      }
    }

    # Calculate totals
    @total_policies = @policy_status.values.sum { |policy| policy[:count] }
    @policy_types_with_coverage = @policy_status.count { |_, policy| policy[:exists] }
    @coverage_percentage = @policy_types_with_coverage > 0 ? (@policy_types_with_coverage.to_f / @policy_status.keys.count * 100).round(1) : 0
  end

  # GET /admin/customers/:id/trace_commission
  def trace_commission
    # Get all policy types and their status for this customer
    @policy_status = {
      'Health Insurance' => {
        opted: HealthInsurance.exists?(customer_id: @customer.id),
        count: HealthInsurance.where(customer_id: @customer.id).count,
        icon: 'bi-heart-pulse',
        color: 'success',
        policies: HealthInsurance.where(customer_id: @customer.id),
        total_premium: HealthInsurance.where(customer_id: @customer.id).sum(:total_premium) || 0,
        latest_policy: HealthInsurance.where(customer_id: @customer.id).order(:created_at).last
      },
      'Life Insurance' => {
        opted: LifeInsurance.exists?(customer_id: @customer.id),
        count: LifeInsurance.where(customer_id: @customer.id).count,
        icon: 'bi-shield-check',
        color: 'primary',
        policies: LifeInsurance.where(customer_id: @customer.id),
        total_premium: LifeInsurance.where(customer_id: @customer.id).sum(:total_premium) || 0,
        latest_policy: LifeInsurance.where(customer_id: @customer.id).order(:created_at).last
      },
      'Motor Insurance' => {
        opted: MotorInsurance.exists?(customer_id: @customer.id),
        count: MotorInsurance.where(customer_id: @customer.id).count,
        icon: 'bi-car-front',
        color: 'warning',
        policies: MotorInsurance.where(customer_id: @customer.id),
        total_premium: MotorInsurance.where(customer_id: @customer.id).sum(:total_premium) || 0,
        latest_policy: MotorInsurance.where(customer_id: @customer.id).order(:created_at).last
      }
    }

    # Get comprehensive product status (handling cases where tables might not exist yet)
    @product_status = {}

    # Insurance Products
    @product_status['Life'] = @policy_status['Life Insurance'][:opted]
    @product_status['Health'] = @policy_status['Health Insurance'][:opted]
    @product_status['Motor'] = @policy_status['Motor Insurance'][:opted]
    @product_status['General'] = false # Placeholder for General Insurance
    @product_status['Travel Insurance'] = false # Placeholder for Travel Insurance

    # Investment Products (check if tables exist)
    begin
      @product_status['Mutual Fund'] = @customer.respond_to?(:investments) ?
        @customer.investments.where(investment_type: 'Mutual Fund').exists? : false
      @product_status['Gold'] = @customer.respond_to?(:investments) ?
        @customer.investments.where(investment_type: 'Gold').exists? : false
      @product_status['NPS'] = @customer.respond_to?(:investments) ?
        @customer.investments.where(investment_type: 'NPS').exists? : false
      @product_status['Bonds'] = @customer.respond_to?(:investments) ?
        @customer.investments.where(investment_type: 'Bonds').exists? : false
    rescue
      @product_status['Mutual Fund'] = false
      @product_status['Gold'] = false
      @product_status['NPS'] = false
      @product_status['Bonds'] = false
    end

    # Loan Products
    begin
      @product_status['Personal'] = @customer.respond_to?(:loans) ?
        @customer.loans.where(loan_type: 'Personal').exists? : false
      @product_status['Home'] = @customer.respond_to?(:loans) ?
        @customer.loans.where(loan_type: 'Home').exists? : false
      @product_status['Business'] = @customer.respond_to?(:loans) ?
        @customer.loans.where(loan_type: 'Business').exists? : false
    rescue
      @product_status['Personal'] = false
      @product_status['Home'] = false
      @product_status['Business'] = false
    end

    # Tax Services
    begin
      @product_status['ITR'] = @customer.respond_to?(:tax_services) ?
        @customer.tax_services.where(service_type: 'ITR Filing').exists? : false
    rescue
      @product_status['ITR'] = false
    end

    # Travel Services
    begin
      @product_status['Domestic'] = @customer.respond_to?(:travel_packages) ?
        @customer.travel_packages.where(travel_type: 'Domestic').exists? : false
      @product_status['International'] = @customer.respond_to?(:travel_packages) ?
        @customer.travel_packages.where(travel_type: 'International').exists? : false
    rescue
      @product_status['Domestic'] = false
      @product_status['International'] = false
    end

    # Additional placeholder products for future expansion
    @product_status['Additional 1'] = false
    @product_status['Additional 2'] = false

    # Calculate comprehensive commission data based on all 17 products
    total_policies = 0
    total_premium = 0
    opted_count = @product_status.values.count(true)

    # Count actual policies and premiums from existing insurance types
    total_policies += @policy_status.values.sum { |policy| policy[:count] }
    total_premium += @policy_status.values.sum { |policy| policy[:total_premium] }

    # Add counts from other product types (when they have data)
    begin
      if @customer.respond_to?(:investments)
        total_policies += @customer.investments.count
        total_premium += @customer.investments.sum(:investment_amount) || 0
      end

      if @customer.respond_to?(:loans)
        total_policies += @customer.loans.count
        total_premium += @customer.loans.sum(:loan_amount) || 0
      end

      if @customer.respond_to?(:tax_services)
        total_policies += @customer.tax_services.count
        total_premium += @customer.tax_services.sum(:amount) || 0
      end

      if @customer.respond_to?(:travel_packages)
        total_policies += @customer.travel_packages.count
        total_premium += @customer.travel_packages.sum(:package_amount) || 0
      end
    rescue
      # Handle cases where tables don't exist yet
    end

    @commission_summary = {
      total_premium: total_premium,
      total_policies: total_policies,
      opted_count: opted_count,
      total_products: 17, # Total number of product types available
      coverage_percentage: (opted_count.to_f / 17 * 100).round(1)
    }

    # Get commission payouts for this customer's policies
    @commission_payouts = CommissionPayout.joins(
      "LEFT JOIN health_insurances ON commission_payouts.policy_type = 'health' AND commission_payouts.policy_id = health_insurances.id
       LEFT JOIN life_insurances ON commission_payouts.policy_type = 'life' AND commission_payouts.policy_id = life_insurances.id
       LEFT JOIN motor_insurances ON commission_payouts.policy_type = 'motor' AND commission_payouts.policy_id = motor_insurances.id"
    ).where(
      "(commission_payouts.policy_type = 'health' AND health_insurances.customer_id = ?) OR
       (commission_payouts.policy_type = 'life' AND life_insurances.customer_id = ?) OR
       (commission_payouts.policy_type = 'motor' AND motor_insurances.customer_id = ?)",
      @customer.id, @customer.id, @customer.id
    ).includes(:payout_audit_logs)
  end

  # GET /admin/customers/new
  def new
    @customer = Customer.new
    # status field removed - column doesn't exist in customers table
    @sub_agents = SubAgent.active.order(:first_name, :last_name)

    # If lead_id is provided, populate customer with lead data
    if params[:lead_id].present?
      @lead = Lead.find(params[:lead_id])

      # Basic information mapping
      # customer_type assignment removed - field doesn't exist in customers table
      @customer.email = @lead.email
      @customer.mobile = @lead.contact_number
      # address, city, state columns don't exist in customers table

      # Individual customer mapping
      if @lead.individual?
        @customer.first_name = @lead.first_name
        @customer.middle_name = @lead.middle_name
        @customer.last_name = @lead.last_name
        # Most other columns don't exist in customers table
      # Corporate customer mapping
      elsif @lead.corporate?
        # company_name column doesn't exist in customers table
        # Most other columns don't exist either
      else
        # Fallback for legacy data
        @customer.first_name = extract_first_name(@lead.name)
        @customer.last_name = extract_last_name(@lead.name)
      end

      # Most fields don't exist in customers table - removed assignments
    end
  end

  # GET /admin/customers/1/edit
  def edit
  end

  # POST /admin/customers
  def create
    # Extract password params separately before creating customer
    password = params[:customer][:password]
    password_confirmation = params[:customer][:password_confirmation]
    user_enter_password = params[:customer][:user_enter_password]

    @customer = Customer.new(customer_params)

    # Set the password attributes manually
    @customer.password = password
    @customer.password_confirmation = password_confirmation

    begin
      ActiveRecord::Base.transaction do
        if @customer.save
          # Update lead if customer was created from a lead (commented out until lead_id column exists)
          # if @customer.lead_id.present?
          #   lead = Lead.find_by(lead_id: @customer.lead_id)
          #   if lead
          #     lead.update!(
          #       current_stage: 'converted',
          #       converted_customer_id: @customer.id,
          #       stage_updated_at: Time.current
          #     )
          #   end
          # end

          # Always create User account for mobile API login
          # Use mobile-based default email if customer has none
          effective_email = @customer.email.presence || "#{@customer.mobile}@noemail.local"

          if password.present? && password_confirmation.present?
            if password == password_confirmation
              generated_password = password
            else
              @customer.destroy
              @customer.errors.add(:password_confirmation, "doesn't match Password")
              @sub_agents = SubAgent.active.order(:first_name, :last_name)
              render :new, status: :unprocessable_entity
              return
            end
          else
            generated_password = generate_secure_password
          end

          User.create!(
            first_name: @customer.first_name,
            last_name: @customer.last_name,
            middle_name: @customer.middle_name,
            email: effective_email,
            mobile: @customer.mobile,
            password: generated_password,
            password_confirmation: generated_password,
            user_type: 'customer',
            address: @customer.address,
            city: params[:customer][:city] || 'Unknown',
            state: params[:customer][:state] || 'Unknown',
            pincode: params[:customer][:pincode] || '000000',
            country: 'India',
            status: true,
            is_active: true,
            is_verified: false
          )

          flash[:generated_password] = generated_password unless password.present?
          redirect_to admin_customer_path(@customer),
                     notice: password.present? ? 'Customer and login account created successfully.' :
                             "Customer created successfully. Auto-generated password: #{generated_password}"
        else
          @sub_agents = SubAgent.active.order(:first_name, :last_name)
          render :new, status: :unprocessable_entity
        end
      end
    rescue => e
      @customer.errors.add(:base, "Failed to create login account: #{e.message}")
      @sub_agents = SubAgent.active.order(:first_name, :last_name)
      render :new, status: :unprocessable_entity
    end
  end

  # PATCH/PUT /admin/customers/1
  def update
    if @customer.update(customer_params)
      redirect_to admin_customer_path(@customer), notice: 'Customer was successfully updated.'
    else
      render :edit, status: :unprocessable_entity
    end
  end

  # DELETE /admin/customers/1
  def destroy
    customer_name = @customer.display_name

    begin
      ActiveRecord::Base.transaction do
        # Delete associated records in proper order to avoid foreign key constraints
        deleted_items = []

        # 0a. Delete invoice items (child of invoices and milk_delivery_tasks)
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('invoice_items')
          invoice_items_count = ActiveRecord::Base.connection.execute(<<~SQL).first['count'].to_i
            SELECT COUNT(*) FROM invoice_items
            WHERE invoice_id IN (SELECT id FROM invoices WHERE customer_id = #{@customer.id})
               OR milk_delivery_task_id IN (SELECT id FROM milk_delivery_tasks WHERE customer_id = #{@customer.id})
          SQL
          if invoice_items_count > 0
            ActiveRecord::Base.connection.execute(<<~SQL)
              DELETE FROM invoice_items
              WHERE invoice_id IN (SELECT id FROM invoices WHERE customer_id = #{@customer.id})
                 OR milk_delivery_task_id IN (SELECT id FROM milk_delivery_tasks WHERE customer_id = #{@customer.id})
            SQL
            deleted_items << "#{invoice_items_count} invoice item(s)"
          end
        end

        # 0b. Delete sale items (child of bookings)
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('sale_items')
          sale_items_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM sale_items WHERE booking_id IN (SELECT id FROM bookings WHERE customer_id = #{@customer.id})").first['count'].to_i
          if sale_items_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM sale_items WHERE booking_id IN (SELECT id FROM bookings WHERE customer_id = #{@customer.id})")
            deleted_items << "#{sale_items_count} sale item(s)"
          end
        end

        # 0c. Delete wallet transactions (child of customer_wallets)
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('wallet_transactions')
          wallet_txn_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM wallet_transactions WHERE customer_wallet_id IN (SELECT id FROM customer_wallets WHERE customer_id = #{@customer.id})").first['count'].to_i
          if wallet_txn_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM wallet_transactions WHERE customer_wallet_id IN (SELECT id FROM customer_wallets WHERE customer_id = #{@customer.id})")
            deleted_items << "#{wallet_txn_count} wallet transaction(s)"
          end
        end

        # 1. Delete milk delivery tasks (child of milk_subscriptions; invoice_items no longer reference them)
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('milk_delivery_tasks')
          tasks_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM milk_delivery_tasks WHERE customer_id = #{@customer.id}").first['count'].to_i
          if tasks_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM milk_delivery_tasks WHERE customer_id = #{@customer.id}")
            deleted_items << "#{tasks_count} delivery task(s)"
          end
        end

        # 3. Delete booking invoices
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('booking_invoices')
          booking_invoices_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM booking_invoices WHERE customer_id = #{@customer.id}").first['count'].to_i
          if booking_invoices_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM booking_invoices WHERE customer_id = #{@customer.id}")
            deleted_items << "#{booking_invoices_count} booking invoice(s)"
          end
        end

        # 4. Delete bookings (sale_items already cleared above)
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('bookings')
          bookings_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM bookings WHERE customer_id = #{@customer.id}").first['count'].to_i
          if bookings_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM bookings WHERE customer_id = #{@customer.id}")
            deleted_items << "#{bookings_count} booking(s)"
          end
        end

        # 2. Delete booking schedules (must run after bookings, since bookings reference booking_schedule_id)
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('booking_schedules')
          schedules_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM booking_schedules WHERE customer_id = #{@customer.id}").first['count'].to_i
          if schedules_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM booking_schedules WHERE customer_id = #{@customer.id}")
            deleted_items << "#{schedules_count} booking schedule(s)"
          end
        end

        # 5. Delete orders
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('orders')
          orders_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM orders WHERE customer_id = #{@customer.id}").first['count'].to_i
          if orders_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM orders WHERE customer_id = #{@customer.id}")
            deleted_items << "#{orders_count} order(s)"
          end
        end

        # 6. Delete subscription templates
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('subscription_templates')
          templates_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM subscription_templates WHERE customer_id = #{@customer.id}").first['count'].to_i
          if templates_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM subscription_templates WHERE customer_id = #{@customer.id}")
            deleted_items << "#{templates_count} subscription template(s)"
          end
        end

        # 7. Delete customer formats
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('customer_formats')
          formats_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM customer_formats WHERE customer_id = #{@customer.id}").first['count'].to_i
          if formats_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM customer_formats WHERE customer_id = #{@customer.id}")
            deleted_items << "#{formats_count} customer format(s)"
          end
        end

        # 8. Delete milk subscriptions
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('milk_subscriptions')
          subscriptions_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM milk_subscriptions WHERE customer_id = #{@customer.id}").first['count'].to_i
          if subscriptions_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM milk_subscriptions WHERE customer_id = #{@customer.id}")
            deleted_items << "#{subscriptions_count} subscription(s)"
          end
        end

        # 9. Delete product reviews
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('product_reviews')
          reviews_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM product_reviews WHERE customer_id = #{@customer.id}").first['count'].to_i
          if reviews_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM product_reviews WHERE customer_id = #{@customer.id}")
            deleted_items << "#{reviews_count} product review(s)"
          end
        end

        # 10. Delete invoices
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('invoices')
          invoices_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM invoices WHERE customer_id = #{@customer.id}").first['count'].to_i
          if invoices_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM invoices WHERE customer_id = #{@customer.id}")
            deleted_items << "#{invoices_count} invoice(s)"
          end
        end

        # 11. Delete customer addresses
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('customer_addresses')
          addresses_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM customer_addresses WHERE customer_id = #{@customer.id}").first['count'].to_i
          if addresses_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM customer_addresses WHERE customer_id = #{@customer.id}")
            deleted_items << "#{addresses_count} address(es)"
          end
        end

        # 12. Delete wishlists
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('wishlists')
          wishlists_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM wishlists WHERE customer_id = #{@customer.id}").first['count'].to_i
          if wishlists_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM wishlists WHERE customer_id = #{@customer.id}")
            deleted_items << "#{wishlists_count} wishlist item(s)"
          end
        end

        # 15. Delete carts if exists
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('carts')
          carts_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM carts WHERE customer_id = #{@customer.id}").first['count'].to_i
          if carts_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM carts WHERE customer_id = #{@customer.id}")
            deleted_items << "#{carts_count} cart(s)"
          end
        end

        # 13. Delete client requests
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('client_requests')
          client_requests_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM client_requests WHERE customer_id = #{@customer.id}").first['count'].to_i
          if client_requests_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM client_requests WHERE customer_id = #{@customer.id}")
            deleted_items << "#{client_requests_count} client request(s)"
          end
        end

        # 14. Delete customer wallet
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('customer_wallets')
          wallets_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM customer_wallets WHERE customer_id = #{@customer.id}").first['count'].to_i
          if wallets_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM customer_wallets WHERE customer_id = #{@customer.id}")
            deleted_items << "wallet"
          end
        end

        # 14b. Delete device tokens
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('device_tokens')
          device_tokens_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM device_tokens WHERE customer_id = #{@customer.id}").first['count'].to_i
          if device_tokens_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM device_tokens WHERE customer_id = #{@customer.id}")
            deleted_items << "#{device_tokens_count} device token(s)"
          end
        end

        # 14c. Delete notifications
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('notifications')
          notifications_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM notifications WHERE customer_id = #{@customer.id}").first['count'].to_i
          if notifications_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM notifications WHERE customer_id = #{@customer.id}")
            deleted_items << "#{notifications_count} notification(s)"
          end
        end

        # 14d. Delete pending amounts
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('pending_amounts')
          pending_amounts_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM pending_amounts WHERE customer_id = #{@customer.id}").first['count'].to_i
          if pending_amounts_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM pending_amounts WHERE customer_id = #{@customer.id}")
            deleted_items << "#{pending_amounts_count} pending amount(s)"
          end
        end

        # 14e. Delete product ratings
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('product_ratings')
          product_ratings_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM product_ratings WHERE customer_id = #{@customer.id}").first['count'].to_i
          if product_ratings_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM product_ratings WHERE customer_id = #{@customer.id}")
            deleted_items << "#{product_ratings_count} product rating(s)"
          end
        end

        # 14f. Delete referrals (both as referred customer and as referring customer)
        if ActiveRecord::Base.connection.schema_cache.data_source_exists?('referrals')
          referrals_count = ActiveRecord::Base.connection.execute("SELECT COUNT(*) FROM referrals WHERE customer_id = #{@customer.id} OR referring_customer_id = #{@customer.id}").first['count'].to_i
          if referrals_count > 0
            ActiveRecord::Base.connection.execute("DELETE FROM referrals WHERE customer_id = #{@customer.id} OR referring_customer_id = #{@customer.id}")
            deleted_items << "#{referrals_count} referral(s)"
          end
        end

        # 16. Delete associated User account if exists
        if @customer.email.present?
          user = User.find_by(email: @customer.email, user_type: 'customer')
          if user
            ActiveRecord::Base.connection.execute("DELETE FROM users WHERE id = #{user.id}")
            deleted_items << "user account"
          end
        end

        # 17. Delete Active Storage attachments if any
        if @customer.profile_image_attachment.present?
          @customer.profile_image_attachment.purge
          deleted_items << "profile images"
        end

        # 18. Finally hard delete the customer using raw SQL to bypass all callbacks and associations
        ActiveRecord::Base.connection.execute("DELETE FROM customers WHERE id = #{@customer.id}")

        success_message = "✅ Customer '#{customer_name}' has been permanently deleted!"
        if deleted_items.any?
          success_message += " Also removed: #{deleted_items.join(', ')}."
        end
        success_message += " This action cannot be undone."

        respond_to do |format|
          format.html { redirect_to admin_customers_path, notice: success_message }
          format.json { render json: { success: true, message: success_message } }
        end
      end
    rescue => e
      error_message = "❌ Failed to delete customer '#{customer_name}': #{e.message}"
      respond_to do |format|
        format.html { redirect_to admin_customers_path, alert: error_message }
        format.json { render json: { success: false, message: error_message } }
      end
    end
  end

  # PATCH /admin/customers/1/toggle_status
  def toggle_status
    # Check if status column exists or use virtual attribute
    if @customer.respond_to?(:status)
      current_status = @customer.status.nil? ? true : @customer.status
      @customer.update(status: !current_status)
      status_text = @customer.status ? 'enabled' : 'disabled'

      respond_to do |format|
        format.html { redirect_back(fallback_location: edit_admin_customer_path(@customer), notice: "Customer has been #{status_text}.") }
        format.json { render json: { status: @customer.status, message: "Customer #{status_text}" } }
        format.js {
          render inline: "window.location.reload();"
        }
      end
    else
      redirect_to admin_customers_path, alert: "Status functionality requires database migration."
    end
  end

  # GET /admin/customers/export
  # GET /admin/customers/export(.csv|.pdf) - every customer matching the index filters
  def export
    customers = Customer.all

    search_term = params[:search].to_s.strip
    if search_term.length >= 4
      customers = customers.search_customers(search_term)
    elsif search_term.present?
      customers = customers.none # index shows nothing for 1-3 characters too
    end

    customers = customers.where(id: params[:customer_id]) if params[:customer_id].present?

    case params[:status]
    when 'active' then customers = customers.active
    when 'inactive' then customers = customers.inactive
    end

    if params[:delivery_person_id].present?
      delivery_person = DeliveryPerson.find_by(id: params[:delivery_person_id])
      customers = customers.where("customers.id IN (#{customer_ids_for_delivery_person_sql(params[:delivery_person_id].to_i)})")
    end

    customers = customers
      .select('customers.*')
      .select("EXISTS (SELECT 1 FROM milk_subscriptions ms WHERE ms.customer_id = customers.id AND ms.status = 'active' AND ms.is_active = TRUE) AS subscribed")
      .reorder(created_at: :desc)

    rows = customers.map do |customer|
      [
        customer.row_number || customer.id,
        customer.full_name,
        customer.mobile,
        customer.whatsapp_number,
        customer.email,
        customer.address.to_s.squish.presence,
        customer.pincode,
        customer.read_attribute(:subscribed) ? 'Yes' : 'No',
        customer.status ? 'Active' : 'Inactive',
        customer.created_at&.strftime('%d-%m-%Y')
      ]
    end

    subtitle = export_filter_summary(search: 'Search', status: 'Status', customer_id: 'Customer ID')
    subtitle = "#{subtitle} · Delivery person: #{delivery_person.display_name}" if delivery_person

    render_table_export(
      title: 'Customers',
      filename: 'customers',
      subtitle: subtitle,
      headers: ['#', 'Name', 'Mobile', 'WhatsApp', 'Email', 'Address', 'Pincode', 'Subscribed', 'Status', 'Joined'],
      rows: rows
    )
  end

  # GET /admin/customers/:id/product_selection
  def product_selection
    # Available products for selection
    @products = [
      { name: 'Health Insurance', path: new_admin_health_insurance_path(customer_id: @customer.id), icon: 'heart-pulse', description: 'Medical coverage and health protection' },
      { name: 'Life Insurance', path: new_admin_life_insurance_path(customer_id: @customer.id), icon: 'shield-heart', description: 'Life coverage and financial security' },
      { name: 'Motor Insurance', path: new_admin_motor_insurance_path(customer_id: @customer.id), icon: 'car-front', description: 'Vehicle insurance coverage' },
      { name: 'Investment', path: '#', icon: 'graph-up', description: 'Investment opportunities and plans' },
      { name: 'Loans', path: '#', icon: 'cash-coin', description: 'Personal and business loan options' },
      { name: 'Tax Services', path: '#', icon: 'receipt', description: 'Tax planning and consultation' },
      { name: 'Travel Packages', path: '#', icon: 'airplane', description: 'Travel insurance and packages' }
    ]
  end

  # POST /admin/customers/:id/generate_password
  def generate_password
    begin
      ActiveRecord::Base.transaction do
        # Generate password
        generated_password = "atma@123"

        # Store password in customer record
        @customer.update!(auto_generated_password: generated_password)

        # Use mobile-based default email if customer has none
        effective_email = @customer.email.presence || "#{@customer.mobile}@noemail.local"

        # Find or create User account (search by mobile too for email-less customers)
        user = User.find_by(email: effective_email, user_type: 'customer') ||
               User.find_by(mobile: @customer.mobile, user_type: 'customer')

        if user
          # Update existing user password
          user.update!(
            password: generated_password,
            password_confirmation: generated_password
          )
          message = "Password generated and updated for existing user account."
        else
          User.create!(
            first_name: @customer.first_name,
            last_name: @customer.last_name,
            middle_name: @customer.middle_name,
            email: effective_email,
            mobile: @customer.mobile,
            password: generated_password,
            password_confirmation: generated_password,
            user_type: 'customer',
            address: @customer.address,
            city: 'Unknown',
            state: 'Unknown',
            pincode: '000000',
            country: 'India',
            status: true,
            is_active: true,
            is_verified: false
          )
          message = "User account created with generated password."
        end

        respond_to do |format|
          format.html {
            redirect_to admin_customer_path(@customer),
            notice: "#{message} Password: #{generated_password}"
          }
          format.json {
            render json: {
              success: true,
              message: message,
              password: generated_password
            }
          }
        end
      end
    rescue => e
      respond_to do |format|
        format.html {
          redirect_to admin_customer_path(@customer),
          alert: "Failed to generate password: #{e.message}"
        }
        format.json {
          render json: {
            success: false,
            message: "Failed to generate password: #{e.message}"
          }
        }
      end
    end
  end

  # API endpoint for cities
  def cities
    state = params[:state]
    query = params[:query]

    # Return all cities for the selected state
    cities = LocationData.cities_for_state(state)

    render json: { cities: cities }
  end

  # API endpoint for searching sub agents (affiliates)
  def search_sub_agents
    query = params[:q] || params[:query]
    limit = params[:limit]&.to_i || 20
    affiliates = []

    if query.present? && query.strip.length >= 2
      # Search with query
      affiliates = SubAgent.active
                          .where("LOWER(first_name || ' ' || last_name) ILIKE ?", "%#{query.downcase}%")
                          .limit(limit)
                          .map { |agent| { id: agent.id, text: agent.display_name } }
    elsif query.blank? || query.strip.empty?
      # Return default affiliates when no search query (show recently active or all)
      affiliates = SubAgent.active
                          .order(:first_name, :last_name)
                          .limit([limit, 10].min) # Show max 10 when no search
                          .map { |agent| { id: agent.id, text: agent.display_name } }
    end

    render json: { results: affiliates }
  end

  private

  # Customers linked to a delivery person through subscriptions, subscription templates,
  # delivery tasks or bookings - the same sources the index filter checks - as one SQL
  # subquery (no id list round trip).
  def customer_ids_for_delivery_person_sql(delivery_person_id)
    tables = %w[milk_subscriptions subscription_templates milk_delivery_tasks bookings].select do |table|
      ActiveRecord::Base.connection.schema_cache.data_source_exists?(table)
    end
    return 'SELECT NULL::bigint WHERE FALSE' if tables.empty?

    union = tables.map do |table|
      "SELECT customer_id FROM #{table} WHERE delivery_person_id = #{delivery_person_id.to_i}"
    end.join(' UNION ')
    "SELECT customer_id FROM (#{union}) dp_customers WHERE customer_id IS NOT NULL"
  end

  # Default password for auto-created customer logins
  def generate_secure_password
    "atma@123"
  end

  def set_customer
    @customer = Customer.find(params[:id])
  end

  # The customer's login User can be stored under their email, a
  # "<mobile>@noemail.local" placeholder email, or their mobile. All three are
  # fetched in one query; pick_login_user applies the lookup preference order.
  def login_user_candidates_for(customer)
    scopes = []
    scopes << User.where(email: customer.email) if customer.email.present?
    if customer.mobile.present?
      scopes << User.where(email: "#{customer.mobile}@noemail.local", user_type: 'customer')
      scopes << User.where(mobile: customer.mobile, user_type: 'customer')
    end
    scopes.reduce { |combined, scope| combined.or(scope) }
  end

  def pick_login_user(customer, candidates)
    (customer.email.present? && candidates.find { |u| u.email == customer.email }) ||
      (customer.mobile.present? && (candidates.find { |u| u.email == "#{customer.mobile}@noemail.local" && u.user_type == 'customer' } ||
                                    candidates.find { |u| u.mobile == customer.mobile && u.user_type == 'customer' })) || nil
  end

  def customer_params
    # Only permit fields that actually exist in the customers table
    params.require(:customer).permit(
      :first_name, :last_name, :middle_name, :email, :mobile,
      :longitude, :latitude, :whatsapp_number, :auto_generated_password,
      :location_obtained_at, :location_accuracy, :password, :password_confirmation,
      :birth_date, :gender, :marital_status, :pan_no, :gst_no,
      :company_name, :occupation, :annual_income,
      :emergency_contact_name, :emergency_contact_number, :blood_group,
      :nationality, :preferred_language, :notes, :address, :status,
      :personal_image, :house_image, profile_image: []
    )
  end

  def generate_customers_xlsx(customers)
    require 'rubyXL'

    workbook = RubyXL::Workbook.new
    worksheet = workbook[0]
    worksheet.sheet_name = 'Customers'

    # Headers
    headers = %w[
      ID CustomerType FirstName LastName CompanyName Email Mobile
      Address State City Pincode BirthDate Gender Height Weight
      Education MaritalStatus Occupation JobName TypeOfDuty AnnualIncome
      PANNumber GSTNumber BirthPlace NomineeName NomineeRelation
      NomineeDOB Status AddedBy CreatedAt
    ]

    headers.each_with_index do |header, index|
      worksheet.add_cell(0, index, header)
      worksheet.sheet_data[0][index].change_font_bold(true)
    end

    # Data rows
    customers.each_with_index do |customer, row_index|
      row = row_index + 1
      data = [
        customer.id,
        customer.first_name,
        customer.last_name,
        customer.company_name,
        customer.email,
        customer.mobile,
        customer.address,
        customer.state,
        customer.city,
        customer.pincode,
        customer.birth_date,
        customer.gender&.humanize,
        customer.height,
        customer.weight,
        customer.education,
        customer.marital_status&.humanize,
        customer.occupation,
        customer.job_name,
        customer.type_of_duty,
        customer.annual_income,
        customer.pan_number,
        customer.gst_number,
        customer.birth_place,
        customer.nominee_name,
        customer.nominee_relation,
        customer.nominee_date_of_birth,
        customer.status? ? 'Active' : 'Inactive',
        customer.added_by&.humanize,
        customer.created_at.strftime('%Y-%m-%d %H:%M:%S')
      ]

      data.each_with_index do |value, col_index|
        worksheet.add_cell(row, col_index, value)
      end
    end

    workbook.stream.string
  end

  def extract_first_name(full_name)
    full_name.to_s.split(' ').first || 'Unknown'
  end

  def extract_last_name(full_name)
    names = full_name.to_s.split(' ')
    names.length > 1 ? names[1..-1].join(' ') : 'Unknown'
  end

  # Calculate age from birth date with detailed format (years and days)
  def calculate_age(birth_date)
    return '' unless birth_date

    today = Date.current

    # Calculate years
    years = today.year - birth_date.year

    # Calculate if birthday hasn't occurred this year yet
    if today.month < birth_date.month || (today.month == birth_date.month && today.day < birth_date.day)
      years -= 1
    end

    if years == 0
      # If less than a year old, calculate days from birth
      days = (today - birth_date).to_i
      "#{days} days"
    else
      # Calculate days since last birthday
      last_birthday = Date.new(today.year, birth_date.month, birth_date.day)
      if last_birthday > today
        last_birthday = Date.new(today.year - 1, birth_date.month, birth_date.day)
      end

      days = (today - last_birthday).to_i

      if days == 0
        "#{years} years"
      else
        "#{years} years, #{days} days"
      end
    end
  end
end