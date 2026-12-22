class Admin::ReportsController < Admin::ApplicationController

  # Explicitly skip CanCan for this controller
  skip_authorization_check if respond_to?(:skip_authorization_check)
  skip_load_and_authorize_resource if respond_to?(:skip_load_and_authorize_resource)

  # GET /admin/reports/commission
  def commission
    @date_range = params[:date_range] || '30_days'

    case @date_range
    when '7_days'
      start_date = 7.days.ago
    when '30_days'
      start_date = 30.days.ago
    when '3_months'
      start_date = 3.months.ago
    when '6_months'
      start_date = 6.months.ago
    when '1_year'
      start_date = 1.year.ago
    else
      start_date = 30.days.ago
    end

    # Commission calculations would go here
    # This is a placeholder implementation
    @total_commission = Policy.where(created_at: start_date..Time.current).sum(:total_premium) * 0.1 rescue 0
    @commission_by_agent = User.where(user_type: ['agent', 'sub_agent'])
                               .joins(:policies)
                               .where(policies: { created_at: start_date..Time.current })
                               .group('users.first_name', 'users.last_name')
                               .sum('policies.total_premium * 0.1') rescue {}
  end

  # GET /admin/reports/expired_insurance
  def expired_insurance
    @expired_health_insurances = HealthInsurance.expired.includes(:customer).order(:policy_end_date)
    @expired_life_insurances = LifeInsurance.expired.includes(:customer).order(:policy_end_date)
    @expired_motor_insurances = MotorInsurance.expired.includes(policy: :customer).order(:policy_end_date)
    @expired_other_insurances = OtherInsurance.expired.includes(policy: :customer).order(:policy_end_date)

    @stats = {
      total_expired: @expired_health_insurances.count + @expired_life_insurances.count +
                    @expired_motor_insurances.count + @expired_other_insurances.count,
      health_expired: @expired_health_insurances.count,
      life_expired: @expired_life_insurances.count,
      motor_expired: @expired_motor_insurances.count,
      other_expired: @expired_other_insurances.count
    }
  rescue => e
    Rails.logger.error "Error in expired_insurance: #{e.message}"
    @expired_health_insurances = HealthInsurance.none
    @expired_life_insurances = LifeInsurance.none
    @expired_motor_insurances = MotorInsurance.none
    @expired_other_insurances = OtherInsurance.none
    @stats = {
      total_expired: 0,
      health_expired: 0,
      life_expired: 0,
      motor_expired: 0,
      other_expired: 0
    }
  end

  # GET /admin/reports/payment_due
  def payment_due
    # Logic for payment due reports
    @payment_due_policies = Policy.active
                                  .where('end_date > ? AND end_date <= ?', Date.current, 30.days.from_now)
                                  .includes(:customer)
                                  .order(:end_date) rescue []
  end

  # GET /admin/reports/upcoming_renewal
  def upcoming_renewal
    # Define renewal period (next 60 days)
    start_date = Date.current
    end_date = 60.days.from_now

    @renewal_health_insurances = HealthInsurance.where(policy_end_date: start_date..end_date)
                                               .includes(:customer)
                                               .order(:policy_end_date)

    @renewal_life_insurances = LifeInsurance.where(policy_end_date: start_date..end_date)
                                           .includes(:customer)
                                           .order(:policy_end_date)

    @renewal_motor_insurances = MotorInsurance.where(policy_end_date: start_date..end_date)
                                             .includes(policy: :customer)
                                             .order(:policy_end_date)

    @renewal_other_insurances = OtherInsurance.where(policy_end_date: start_date..end_date)
                                             .includes(policy: :customer)
                                             .order(:policy_end_date)

    @stats = {
      total_renewals: @renewal_health_insurances.count + @renewal_life_insurances.count +
                     @renewal_motor_insurances.count + @renewal_other_insurances.count,
      health_renewals: @renewal_health_insurances.count,
      life_renewals: @renewal_life_insurances.count,
      motor_renewals: @renewal_motor_insurances.count,
      other_renewals: @renewal_other_insurances.count
    }
  rescue => e
    Rails.logger.error "Error in upcoming_renewal: #{e.message}"
    @renewal_health_insurances = HealthInsurance.none
    @renewal_life_insurances = LifeInsurance.none
    @renewal_motor_insurances = MotorInsurance.none
    @renewal_other_insurances = OtherInsurance.none
    @stats = {
      total_renewals: 0,
      health_renewals: 0,
      life_renewals: 0,
      motor_renewals: 0,
      other_renewals: 0
    }
  end

  # GET /admin/reports/upcoming_payment
  def upcoming_payment
    @upcoming_payments = Policy.active
                               .where('end_date BETWEEN ? AND ?', Date.current, 30.days.from_now)
                               .includes(:customer)
                               .order(:end_date) rescue []
  end

  # GET /admin/reports/leads
  def leads
    @date_range = params[:date_range] || '30_days'

    case @date_range
    when '7_days'
      start_date = 7.days.ago
    when '30_days'
      start_date = 30.days.ago
    when '3_months'
      start_date = 3.months.ago
    when '6_months'
      start_date = 6.months.ago
    when '1_year'
      start_date = 1.year.ago
    else
      start_date = 30.days.ago
    end

    @leads_data = {
      total_leads: Lead.where(created_date: start_date..Time.current).count,
      conversion_rate: 0
    }

    if Lead.column_names.include?('current_stage')
      @leads_by_stage = Lead.where(created_date: start_date..Time.current)
                           .group(:current_stage)
                           .count
    else
      @leads_by_stage = {}
    end
  rescue
    @leads_data = { total_leads: 0, conversion_rate: 0 }
    @leads_by_stage = {}
  end

  # GET /admin/reports/sessions
  def sessions
    @date_range = params[:date_range] || 'today'

    # Calculate date range
    case @date_range
    when 'today'
      start_date = Date.current.beginning_of_day
      end_date = Date.current.end_of_day
    when '7_days'
      start_date = 7.days.ago.beginning_of_day
      end_date = Date.current.end_of_day
    when '30_days'
      start_date = 30.days.ago.beginning_of_day
      end_date = Date.current.end_of_day
    when '3_months'
      start_date = 3.months.ago.beginning_of_day
      end_date = Date.current.end_of_day
    else
      start_date = Date.current.beginning_of_day
      end_date = Date.current.end_of_day
    end

    # Session analytics
    @active_users = User.where(status: true).count
    @total_sessions = User.where(created_at: start_date..end_date).count
    @avg_session_time = "24m" # Placeholder for actual session tracking
    @failed_logins = 0 # Placeholder for failed login tracking

    # Sample recent sessions data
    @recent_sessions = User.where(status: true)
                          .limit(20)
                          .order(created_at: :desc)
                          .map.with_index do |user, index|
      {
        id: user.id,
        user_id: user.id,
        user_name: "#{user.first_name} #{user.last_name}".strip,
        email: user.email,
        user_type: user.user_type || 'user',
        login_time: user.created_at + rand(0..72).hours,
        last_activity: case rand(5)
                      when 0 then "Just now"
                      when 1 then "#{rand(1..10)} minutes ago"
                      when 2 then "#{rand(1..2)} hours ago"
                      else "#{rand(1..5)} hours ago"
                      end,
        duration: "#{rand(5..120)}m",
        ip_address: "192.168.1.#{rand(100..200)}",
        status: rand(10) < 7 ? 'active' : 'inactive'
      }
    end
  end

  # GET /admin/reports/products
  def products
    @date_range = params[:date_range] || '30_days'

    case @date_range
    when '7_days'
      start_date = 7.days.ago
    when '30_days'
      start_date = 30.days.ago
    when '3_months'
      start_date = 3.months.ago
    when '6_months'
      start_date = 6.months.ago
    when '1_year'
      start_date = 1.year.ago
    else
      start_date = 30.days.ago
    end

    if defined?(Product)
      @total_products = Product.count
      @active_products = Product.where(status: 'active').count rescue Product.count
      @out_of_stock = Product.where('stock <= ?', 0).count rescue 0
      @low_stock = Product.where('stock > 0 AND stock <= ?', 10).count rescue 0

      @top_products = Product.joins(:order_items)
                             .where(order_items: { created_at: start_date..Time.current })
                             .group('products.id', 'products.name')
                             .order('COUNT(order_items.id) DESC')
                             .limit(10)
                             .pluck('products.name', 'COUNT(order_items.id)') rescue []
    else
      @total_products = 0
      @active_products = 0
      @out_of_stock = 0
      @low_stock = 0
      @top_products = []
    end
  end

  # GET /admin/reports/customers
  def customers
    @date_range = params[:date_range] || '30_days'

    case @date_range
    when '7_days'
      start_date = 7.days.ago
    when '30_days'
      start_date = 30.days.ago
    when '3_months'
      start_date = 3.months.ago
    when '6_months'
      start_date = 6.months.ago
    when '1_year'
      start_date = 1.year.ago
    else
      start_date = 30.days.ago
    end

    @total_customers = Customer.count
    @new_customers = Customer.where(created_at: start_date..Time.current).count
    @active_customers = Customer.joins(:health_insurances)
                               .where(health_insurances: { created_at: start_date..Time.current })
                               .distinct.count rescue 0

    growth_start = 6.days.ago.to_date
    counts_by_date = Customer.where(created_at: growth_start.beginning_of_day..Time.current)
                              .group("DATE(created_at)")
                              .count

    @customer_growth = (0..6).map do |i|
      date = (6-i).days.ago.to_date
      { date: date.strftime('%b %d'), count: counts_by_date[date.to_s] || counts_by_date[date] || 0 }
    end
  end

  # GET /admin/reports/revenue
  def revenue
    @date_range = params[:date_range] || '30_days'

    case @date_range
    when '7_days'
      start_date = 7.days.ago
    when '30_days'
      start_date = 30.days.ago
    when '3_months'
      start_date = 3.months.ago
    when '6_months'
      start_date = 6.months.ago
    when '1_year'
      start_date = 1.year.ago
    else
      start_date = 30.days.ago
    end

    if defined?(Order)
      @total_revenue = Order.where(created_at: start_date..Time.current).sum(:total_amount)
      @total_orders = Order.where(created_at: start_date..Time.current).count
      @average_order_value = @total_orders > 0 ? (@total_revenue / @total_orders).round(2) : 0

      revenue_start = 6.days.ago.to_date
      revenue_by_date = Order.where(created_at: revenue_start.beginning_of_day..Time.current)
                              .group("DATE(created_at)")
                              .sum(:total_amount)
      @revenue_by_day = (0..6).map do |i|
        date = (6-i).days.ago.to_date
        { date: date.strftime('%b %d'), revenue: revenue_by_date[date.to_s] || revenue_by_date[date] || 0 }
      end
    elsif defined?(Booking)
      @total_revenue = Booking.where(created_at: start_date..Time.current).sum(:total_amount)
      @total_orders = Booking.where(created_at: start_date..Time.current).count
      @average_order_value = @total_orders > 0 ? (@total_revenue / @total_orders).round(2) : 0

      revenue_start = 6.days.ago.to_date
      revenue_by_date = Booking.where(created_at: revenue_start.beginning_of_day..Time.current)
                                .group("DATE(created_at)")
                                .sum(:total_amount)
      @revenue_by_day = (0..6).map do |i|
        date = (6-i).days.ago.to_date
        { date: date.strftime('%b %d'), revenue: revenue_by_date[date.to_s] || revenue_by_date[date] || 0 }
      end
    else
      @total_revenue = 0
      @total_orders = 0
      @average_order_value = 0
      @revenue_by_day = []
    end
  end

  # GET /admin/reports/inventory
  def inventory
    if defined?(Product)
      @total_products = Product.count
      @total_stock_value = Product.sum('stock * price') rescue 0
      @out_of_stock = Product.where('stock <= ?', 0).count rescue 0
      @low_stock = Product.where('stock > 0 AND stock <= ?', 10).count rescue 0

      @low_stock_products = Product.where('stock > 0 AND stock <= ?', 10)
                                   .order(:stock)
                                   .limit(20) rescue []

      @out_of_stock_products = Product.where('stock <= ?', 0)
                                      .order(:updated_at)
                                      .limit(20) rescue []

      @categories_stock = Category.joins(:products)
                                  .group('categories.name')
                                  .sum('products.stock') rescue {}
    else
      @total_products = 0
      @total_stock_value = 0
      @out_of_stock = 0
      @low_stock = 0
      @low_stock_products = []
      @out_of_stock_products = []
      @categories_stock = {}
    end
  end

  # GET /admin/reports/orders
  def orders
    @date_range = params[:date_range] || '30_days'

    case @date_range
    when '7_days'
      start_date = 7.days.ago
    when '30_days'
      start_date = 30.days.ago
    when '3_months'
      start_date = 3.months.ago
    when '6_months'
      start_date = 6.months.ago
    when '1_year'
      start_date = 1.year.ago
    else
      start_date = 30.days.ago
    end

    if defined?(Order)
      @total_orders = Order.where(created_at: start_date..Time.current).count
      @pending_orders = Order.where(created_at: start_date..Time.current, status: 'pending').count rescue 0
      @processing_orders = Order.where(created_at: start_date..Time.current, status: 'processing').count rescue 0
      @completed_orders = Order.where(created_at: start_date..Time.current, status: ['completed', 'delivered']).count rescue 0
      @cancelled_orders = Order.where(created_at: start_date..Time.current, status: 'cancelled').count rescue 0

      @recent_orders = Order.where(created_at: start_date..Time.current)
                           .includes(:customer)
                           .order(created_at: :desc)
                           .limit(20) rescue []

      @orders_by_status = Order.where(created_at: start_date..Time.current)
                               .group(:status)
                               .count rescue {}
    elsif defined?(Booking)
      @total_orders = Booking.where(created_at: start_date..Time.current).count
      @pending_orders = Booking.where(created_at: start_date..Time.current, status: 'pending').count rescue 0
      @processing_orders = Booking.where(created_at: start_date..Time.current, status: 'processing').count rescue 0
      @completed_orders = Booking.where(created_at: start_date..Time.current, status: ['completed', 'confirmed']).count rescue 0
      @cancelled_orders = Booking.where(created_at: start_date..Time.current, status: 'cancelled').count rescue 0

      @recent_orders = Booking.where(created_at: start_date..Time.current)
                             .includes(:customer)
                             .order(created_at: :desc)
                             .limit(20) rescue []

      @orders_by_status = Booking.where(created_at: start_date..Time.current)
                                .group(:status)
                                .count rescue {}
    else
      @total_orders = 0
      @pending_orders = 0
      @processing_orders = 0
      @completed_orders = 0
      @cancelled_orders = 0
      @recent_orders = []
      @orders_by_status = {}
    end
  end

  # GET /admin/reports/financial
  def financial
    @date_range = params[:date_range] || '30_days'

    case @date_range
    when '7_days'
      start_date = 7.days.ago
    when '30_days'
      start_date = 30.days.ago
    when '3_months'
      start_date = 3.months.ago
    when '6_months'
      start_date = 6.months.ago
    when '1_year'
      start_date = 1.year.ago
    else
      start_date = 30.days.ago
    end

    # Revenue calculations
    if defined?(Order)
      @total_revenue = Order.where(created_at: start_date..Time.current).sum(:total_amount)
      @total_tax = Order.where(created_at: start_date..Time.current).sum(:tax_amount)
      @total_discount = Order.where(created_at: start_date..Time.current).sum(:discount_amount)
      @net_revenue = @total_revenue - @total_tax - @total_discount
    elsif defined?(Booking)
      @total_revenue = Booking.where(created_at: start_date..Time.current).sum(:total_amount)
      @total_tax = Booking.where(created_at: start_date..Time.current).sum(:tax_amount)
      @total_discount = Booking.where(created_at: start_date..Time.current).sum(:discount_amount)
      @net_revenue = @total_revenue - @total_tax - @total_discount
    else
      @total_revenue = 0
      @total_tax = 0
      @total_discount = 0
      @net_revenue = 0
    end

    # Commission calculations
    @total_commissions = CommissionPayout.where(created_at: start_date..Time.current).sum(:payout_amount) rescue 0
    @pending_commissions = CommissionPayout.where(created_at: start_date..Time.current, status: 'pending').sum(:payout_amount) rescue 0
    @paid_commissions = CommissionPayout.where(created_at: start_date..Time.current, status: 'paid').sum(:payout_amount) rescue 0

    # Insurance premium calculations
    @health_premiums = HealthInsurance.where(created_at: start_date..Time.current).sum(:total_premium) rescue 0
    @life_premiums = LifeInsurance.where(created_at: start_date..Time.current).sum(:total_premium) rescue 0
    @motor_premiums = MotorInsurance.where(created_at: start_date..Time.current).sum(:total_premium) rescue 0
    @total_premiums = @health_premiums + @life_premiums + @motor_premiums

    # Profit calculations
    @gross_profit = @net_revenue * 0.3 rescue 0  # Assuming 30% margin
    @net_profit = @gross_profit - @total_commissions rescue 0
  end

  # GET /admin/reports/performance
  def performance
    @date_range = params[:date_range] || '30_days'

    case @date_range
    when '7_days'
      start_date = 7.days.ago
    when '30_days'
      start_date = 30.days.ago
    when '3_months'
      start_date = 3.months.ago
    when '6_months'
      start_date = 6.months.ago
    when '1_year'
      start_date = 1.year.ago
    else
      start_date = 30.days.ago
    end

    # Sales performance
    if defined?(Order)
      @total_sales = Order.where(created_at: start_date..Time.current).count
      @avg_order_value = Order.where(created_at: start_date..Time.current).average(:total_amount) || 0
      @conversion_rate = 0  # Would need visitor tracking to calculate
    elsif defined?(Booking)
      @total_sales = Booking.where(created_at: start_date..Time.current).count
      @avg_order_value = Booking.where(created_at: start_date..Time.current).average(:total_amount) || 0
      @conversion_rate = 0
    else
      @total_sales = 0
      @avg_order_value = 0
      @conversion_rate = 0
    end

    # Agent performance
    @top_agents = User.where(user_type: 'agent')
                     .joins(:life_insurances)
                     .where(life_insurances: { created_at: start_date..Time.current })
                     .group('users.id', 'users.first_name', 'users.last_name')
                     .order('COUNT(life_insurances.id) DESC')
                     .limit(10)
                     .pluck('users.first_name', 'users.last_name', 'COUNT(life_insurances.id)') rescue []

    # Product performance
    if defined?(Product)
      @top_performing_products = Product.joins(:order_items)
                                       .where(order_items: { created_at: start_date..Time.current })
                                       .group('products.id', 'products.name')
                                       .order('SUM(order_items.quantity * order_items.price) DESC')
                                       .limit(10)
                                       .pluck('products.name', 'SUM(order_items.quantity * order_items.price)') rescue []
    else
      @top_performing_products = []
    end

    # Customer metrics
    @new_customers = Customer.where(created_at: start_date..Time.current).count
    @repeat_customers = Customer.joins(:health_insurances)
                               .where(health_insurances: { created_at: start_date..Time.current })
                               .group('customers.id')
                               .having('COUNT(health_insurances.id) > 1')
                               .count.keys.count rescue 0

    @customer_retention_rate = @repeat_customers > 0 && @new_customers > 0 ?
                              ((@repeat_customers.to_f / @new_customers) * 100).round(2) : 0
  end

  # GET /admin/reports/enhanced_sales
  def enhanced_sales
    # Date range parameters
    @from_date = params[:from_date].present? ? Date.parse(params[:from_date]) : Date.current.beginning_of_month
    @to_date = params[:to_date].present? ? Date.parse(params[:to_date]) : Date.current.end_of_month

    # Handle Excel export separately
    if params[:format] == 'xlsx'
      @report_data = build_enhanced_sales_data
      send_data generate_excel(@report_data),
                filename: "enhanced_sales_report_#{@from_date.strftime('%Y%m%d')}_#{@to_date.strftime('%Y%m%d')}.xlsx",
                type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
      return
    end

    # Export format check
    respond_to do |format|
      format.html do
        @report_data = build_enhanced_sales_data
      end
      format.csv do
        @report_data = build_enhanced_sales_data
        send_data generate_csv(@report_data),
                  filename: "enhanced_sales_report_#{@from_date.strftime('%Y%m%d')}_#{@to_date.strftime('%Y%m%d')}.csv",
                  type: 'text/csv'
      end
    end
  rescue => e
    Rails.logger.error "Error in enhanced_sales: #{e.message}"
    flash[:error] = "Error generating report: #{e.message}"
    redirect_to admin_reports_enhanced_sales_path
  end

  # GET /admin/reports/product_selling
  def product_selling
    # Filter params
    @filter_type   = params[:filter_type] || 'date_range'
    @date_range    = params[:date_range]  || '30_days'
    @month         = params[:month].present? ? params[:month].to_i : Date.current.month
    @year          = params[:year].present?  ? params[:year].to_i  : Date.current.year
    @from_date     = params[:from_date].present? ? Date.parse(params[:from_date]) : Date.current.beginning_of_month
    @to_date       = params[:to_date].present?   ? Date.parse(params[:to_date])   : Date.current.end_of_month
    @category_id   = params[:category_id]
    @product_type  = params[:product_type]
    @sort_by       = params[:sort_by] || 'revenue'

    # Resolve start/end from chosen filter
    case @filter_type
    when 'quick'
      case @date_range
      when 'today'        then @from_date = Date.current;                  @to_date = Date.current
      when '7_days'       then @from_date = 7.days.ago.to_date;            @to_date = Date.current
      when '30_days'      then @from_date = 30.days.ago.to_date;           @to_date = Date.current
      when '3_months'     then @from_date = 3.months.ago.to_date;          @to_date = Date.current
      when '6_months'     then @from_date = 6.months.ago.to_date;          @to_date = Date.current
      when '1_year'       then @from_date = 1.year.ago.to_date;            @to_date = Date.current
      when 'all'          then @from_date = Date.new(2000, 1, 1);          @to_date = Date.current
      else                     @from_date = 30.days.ago.to_date;           @to_date = Date.current
      end
    when 'month'
      @from_date = Date.new(@year, @month, 1).beginning_of_month
      @to_date   = Date.new(@year, @month, 1).end_of_month
    else
      # custom date_range already parsed above
    end

    @categories = Category.order(:name) rescue []

    # Build product scope with optional filters
    product_scope = Product.all
    product_scope = product_scope.where(category_id: @category_id) if @category_id.present?
    product_scope = product_scope.where(product_type: @product_type) if @product_type.present?
    product_ids = product_scope.pluck(:id)

    # Aggregate from booking_items
    booking_data = BookingItem
      .joins(:booking)
      .where(product_id: product_ids)
      .where(bookings: { created_at: @from_date.beginning_of_day..@to_date.end_of_day })
      .group(:product_id)
      .select('product_id, SUM(quantity) AS total_qty, SUM(total) AS total_revenue, COUNT(DISTINCT booking_id) AS order_count')
      .each_with_object({}) do |row, h|
        h[row.product_id] = {
          qty: row.total_qty.to_f,
          revenue: row.total_revenue.to_f,
          orders: row.order_count.to_i
        }
      end rescue {}

    # Aggregate from invoice_items (product-linked items only). Milk-delivery-linked items
    # are excluded here because they're counted below by their scheduled delivery_date
    # instead of the invoice_date (an invoice can be raised weeks after the milk was
    # actually delivered, which would otherwise push the sale into the wrong period).
    invoice_data = InvoiceItem
      .joins(:invoice)
      .where.not(product_id: nil)
      .where(product_id: product_ids)
      .where(milk_delivery_task_id: nil)
      .where(invoices: { invoice_date: @from_date..@to_date })
      .group(:product_id)
      .select('product_id, SUM(quantity) AS total_qty, SUM(total_amount) AS total_revenue, COUNT(DISTINCT invoice_id) AS order_count')
      .each_with_object({}) do |row, h|
        h[row.product_id] = {
          qty: row.total_qty.to_f,
          revenue: row.total_revenue.to_f,
          orders: row.order_count.to_i
        }
      end rescue {}

    # Aggregate from milk delivery tasks, counted by the SCHEDULED delivery_date (not
    # completed_at, and regardless of whether it has been invoiced yet) - a delivery
    # that happened in this period counts as sold in this period.
    milk_data = MilkDeliveryTask
      .where(product_id: product_ids)
      .where(delivery_date: @from_date..@to_date)
      .where(status: ['delivered', 'completed'])
      .group(:product_id)
      .select('product_id, SUM(quantity) AS total_qty, COUNT(*) AS delivery_count')
      .each_with_object({}) do |row, h|
        h[row.product_id] = { qty: row.total_qty.to_f, orders: row.delivery_count.to_i }
      end rescue {}

    # Merge and attach product info
    all_product_ids = (booking_data.keys + invoice_data.keys + milk_data.keys).uniq
    products_map = Product.includes(:category).where(id: all_product_ids).index_by(&:id)

    @product_selling_data = all_product_ids.map do |pid|
      product  = products_map[pid]
      next unless product
      b = booking_data[pid] || { qty: 0, revenue: 0, orders: 0 }
      i = invoice_data[pid] || { qty: 0, revenue: 0, orders: 0 }
      m = milk_data[pid] || { qty: 0, orders: 0 }
      milk_unit_price = if product.gst_enabled? && product.gst_percentage.present?
        product.calculate_base_price
      else
        product.price
      end
      milk_revenue = m[:qty] * (milk_unit_price || 0)
      {
        product_id:   pid,
        name:         product.name,
        product_type: product.product_type,
        category:     product.category&.name || 'N/A',
        unit:         product.unit_type,
        qty:          b[:qty] + i[:qty] + m[:qty],
        revenue:      b[:revenue] + i[:revenue] + milk_revenue,
        orders:       b[:orders] + i[:orders] + m[:orders]
      }
    end.compact

    # Sort
    @product_selling_data = case @sort_by
    when 'qty'     then @product_selling_data.sort_by { |r| -r[:qty] }
    when 'orders'  then @product_selling_data.sort_by { |r| -r[:orders] }
    when 'name'    then @product_selling_data.sort_by { |r| r[:name] }
    else                @product_selling_data.sort_by { |r| -r[:revenue] }
    end

    @total_qty     = @product_selling_data.sum { |r| r[:qty] }
    @total_revenue = @product_selling_data.sum { |r| r[:revenue] }
    @total_orders  = @product_selling_data.sum { |r| r[:orders] }

    respond_to do |format|
      format.html
      format.csv do
        send_data product_selling_csv(@product_selling_data),
                  filename: "product_selling_report_#{@from_date.strftime('%Y%m%d')}_#{@to_date.strftime('%Y%m%d')}.csv",
                  type: 'text/csv'
      end
    end
  rescue => e
    Rails.logger.error "Error in product_selling: #{e.message}\n#{e.backtrace.first(5).join("\n")}"
    @product_selling_data = []
    @total_qty = @total_revenue = @total_orders = 0
    @categories = []
    flash.now[:alert] = "Error loading report: #{e.message}"
  end

  # GET /admin/reports/business_report
  def business_report
    # Default period matches product_selling's default (current month) so the two
    # reports agree on "today's" numbers when neither has explicit date params.
    @from_date = params[:from_date].present? ? Date.parse(params[:from_date]) : Date.current.beginning_of_month
    @to_date   = params[:to_date].present?   ? Date.parse(params[:to_date])   : Date.current.end_of_month
    @sort_by   = params[:sort_by] || 'selling_price'

    # Aggregate qty & selling price from booking_items, split by whether the booking
    # came from a recurring BookingSchedule (which stamps booking_schedule_id on every
    # booking it generates) or was booked directly at an outlet/checkout. Schedule-driven
    # bookings get folded into the subscription bucket below, alongside milk_qty_data,
    # so "Booking" here means outlet-only.
    booking_range = { created_at: @from_date.beginning_of_day..@to_date.end_of_day }
    outlet_booking_data = BookingItem
      .joins(:booking)
      .where(bookings: booking_range.merge(booking_schedule_id: nil))
      .group(:product_id)
      .select('product_id, SUM(quantity) AS total_qty, SUM(total) AS total_revenue')
      .each_with_object({}) do |row, h|
        h[row.product_id] = { qty: row.total_qty.to_f, selling_price: row.total_revenue.to_f }
      end rescue {}

    subscription_booking_data = BookingItem
      .joins(:booking)
      .where(bookings: booking_range)
      .where.not(bookings: { booking_schedule_id: nil })
      .group(:product_id)
      .select('product_id, SUM(quantity) AS total_qty, SUM(total) AS total_revenue')
      .each_with_object({}) do |row, h|
        h[row.product_id] = { qty: row.total_qty.to_f, selling_price: row.total_revenue.to_f }
      end rescue {}

    # Aggregate qty & selling price from invoice_items (product-linked items only).
    # Milk-delivery-linked items are excluded here because they're counted below by their
    # scheduled delivery_date instead of the invoice_date (an invoice can be raised weeks
    # after the milk was actually delivered, which would otherwise push the sale into the
    # wrong period or drop it if the invoice_date falls outside this range).
    invoice_data = InvoiceItem
      .joins(:invoice)
      .where.not(product_id: nil)
      .where(milk_delivery_task_id: nil)
      .where(invoices: { invoice_date: @from_date..@to_date })
      .group(:product_id)
      .select('product_id, SUM(quantity) AS total_qty, SUM(total_amount) AS total_revenue')
      .each_with_object({}) do |row, h|
        h[row.product_id] = { qty: row.total_qty.to_f, selling_price: row.total_revenue.to_f }
      end rescue {}

    # Qty sold via milk subscriptions, counted by the SCHEDULED delivery_date (not
    # completed_at, and regardless of whether it has been invoiced yet) - a delivery
    # that happened in this period counts as sold in this period.
    milk_qty_data = MilkDeliveryTask
      .where(delivery_date: @from_date..@to_date)
      .where(status: ['delivered', 'completed'])
      .group(:product_id)
      .sum(:quantity) rescue {}

    all_product_ids = (outlet_booking_data.keys + subscription_booking_data.keys +
                        invoice_data.keys + milk_qty_data.keys).uniq
    products_map = Product.includes(:product_variants).where(id: all_product_ids).index_by(&:id)

    # Booked qty per (product, variant) so multi-quantity products are costed at
    # the buying price of the pack actually sold, not a stale product-level value.
    booking_variant_qty = BookingItem
      .joins(:booking)
      .where(bookings: booking_range)
      .group(:product_id, :product_variant_id)
      .sum(:quantity) rescue {}
    variants_map = products_map.values.flat_map(&:product_variants).index_by(&:id)
    booking_cost_data = Hash.new(0.0)
    booking_variant_qty.each do |(pid, vid), q|
      product = products_map[pid]
      next unless product
      variant = variants_map[vid]
      unit_cost = variant && variant.buying_price.to_f > 0 ? variant.buying_price : product.effective_buying_price
      booking_cost_data[pid] += q.to_f * unit_cost.to_f
    end

    @business_report_data = all_product_ids.map do |pid|
      product = products_map[pid]
      next unless product
      b = outlet_booking_data[pid] || { qty: 0, selling_price: 0 }
      sb = subscription_booking_data[pid] || { qty: 0, selling_price: 0 }
      i = invoice_data[pid] || { qty: 0, selling_price: 0 }
      milk_qty = milk_qty_data[pid].to_f
      milk_unit_price = if product.gst_enabled? && product.gst_percentage.present?
        product.calculate_base_price
      else
        product.price
      end
      milk_selling_price = milk_qty * (milk_unit_price || 0)
      # Subscription bucket combines schedule-driven bookings with milk subscription
      # deliveries - both represent recurring/subscribed sales, just tracked through
      # two different subsystems (BookingSchedule vs MilkSubscription).
      subscription_qty = sb[:qty] + milk_qty
      subscription_selling_price = sb[:selling_price] + milk_selling_price
      qty = b[:qty] + subscription_qty + i[:qty]
      # Invoice and milk lines carry no variant, so they use the product's effective cost.
      buying_price = booking_cost_data[pid] +
                     (milk_qty + i[:qty]) * product.effective_buying_price.to_f
      selling_price = b[:selling_price] + subscription_selling_price + i[:selling_price]
      {
        product_id:              pid,
        name:                    product.name,
        unit:                    product.unit_type,
        qty:                     qty,
        buying_price:            buying_price,
        selling_price:           selling_price,
        profit:                  selling_price - buying_price,
        booking_qty:             b[:qty],
        booking_selling_price:   b[:selling_price],
        subscription_qty:        subscription_qty,
        subscription_selling_price: subscription_selling_price,
        invoice_qty:             i[:qty],
        invoice_selling_price:   i[:selling_price]
      }
    end.compact

    @business_report_data = case @sort_by
    when 'qty'           then @business_report_data.sort_by { |r| -r[:qty] }
    when 'buying_price'  then @business_report_data.sort_by { |r| -r[:buying_price] }
    when 'profit'        then @business_report_data.sort_by { |r| -r[:profit] }
    when 'name'          then @business_report_data.sort_by { |r| r[:name] }
    else                      @business_report_data.sort_by { |r| -r[:selling_price] }
    end

    @total_qty           = @business_report_data.sum { |r| r[:qty] }
    @total_buying_price   = @business_report_data.sum { |r| r[:buying_price] }
    @total_selling_price  = @business_report_data.sum { |r| r[:selling_price] }
    @total_profit         = @total_selling_price - @total_buying_price

    respond_to do |format|
      format.html
      format.csv do
        send_data business_report_csv(@business_report_data),
                  filename: "business_report_#{@from_date.strftime('%Y%m%d')}_#{@to_date.strftime('%Y%m%d')}.csv",
                  type: 'text/csv'
      end
    end
  rescue => e
    Rails.logger.error "Error in business_report: #{e.message}\n#{e.backtrace.first(5).join("\n")}"
    @business_report_data = []
    @total_qty = @total_buying_price = @total_selling_price = @total_profit = 0
    flash.now[:alert] = "Error loading report: #{e.message}"
  end

  PRODUCT_SALES_PERIODS = [
    ['today', 'Today'], ['last_7', 'Last 7 Days'], ['this_month', 'This Month'], ['last_month', 'Last Month'],
    ['last_30', 'Last 30 Days'], ['this_quarter', 'This Quarter'], ['this_fy', 'This Financial Year'],
    ['last_12_months', 'Last 12 Months'], ['custom', 'Custom Range']
  ].freeze

  # GET /admin/reports/product_sales
  # Product-wise sales: ranked best sellers, and (with product_id) one item's
  # full sales picture. ?download=csv exports the list or the item's orders.
  def product_sales
    today = Date.current
    @period = PRODUCT_SALES_PERIODS.map(&:first).include?(params[:period]) ? params[:period] : 'this_month'
    fy_start = Date.new(today.month >= 4 ? today.year : today.year - 1, 4, 1)
    @from_date, @to_date =
      case @period
      when 'today' then [today, today]
      when 'last_7' then [today - 6, today]
      when 'last_month' then [today.prev_month.beginning_of_month, today.prev_month.end_of_month]
      when 'last_30' then [today - 29, today]
      when 'this_quarter' then [today.beginning_of_quarter, today]
      when 'this_fy' then [fy_start, today]
      when 'last_12_months' then [(today - 11.months).beginning_of_month, today]
      when 'custom'
        f = (Date.parse(params[:from_date].to_s) rescue today.beginning_of_month)
        t = (Date.parse(params[:to_date].to_s) rescue today)
        [f, [t, f].max]
      else [today.beginning_of_month, today]
      end
    @sort = ProductSalesReport::SORTS.key?(params[:sort]) ? params[:sort] : 'qty'
    @search = params[:search].to_s.strip
    @stores = Store.order(:name)
    @categories = Category.order(:name)
    @store_id = params[:store_id].presence
    @category_id = params[:category_id].presence

    @report = ProductSalesReport.new(from_date: @from_date, to_date: @to_date, store_id: @store_id, category_id: @category_id)
    @product = Product.find_by(id: params[:product_id]) if params[:product_id].present?
    stamp = "#{@from_date.strftime('%Y%m%d')}_#{@to_date.strftime('%Y%m%d')}"

    if @product
      @summary = @report.product_summary(@product.id)
      if params[:download] == 'csv'
        return send_data product_sales_orders_csv(@report.order_lines(@product.id)),
                         filename: "product_sales_#{@product.name.parameterize}_#{stamp}.csv", type: 'text/csv', disposition: 'attachment'
      end
      @variants = @report.variant_rows(@product.id)
      @trend = @report.trend(@product.id)
      @top_customers = @report.top_customers(@product.id)
      @orders = @report.order_lines(@product.id, limit: 100)
    else
      @rows = @report.rows(sort: @sort, search: @search)
      if params[:download] == 'csv'
        return send_data product_sales_csv(@rows), filename: "product_sales_#{stamp}.csv", type: 'text/csv', disposition: 'attachment'
      end
    end
    @totals = @report.totals
    @product_options = @report.product_options
  end

  # GET /admin/reports/customer_bookings
  # Customer booking / delivery report: bookings with items, qty, customer and
  # delivery address. Filters: period (on booking or delivery date), statuses,
  # customer, delivery person, store, product, payment status, address.
  # ?download=csv exports the current view (bookings / items / customers).
  def customer_bookings
    today = Date.current
    @period = PRODUCT_SALES_PERIODS.map(&:first).include?(params[:period]) ? params[:period] : 'this_month'
    @from_date, @to_date = report_period_range(@period, today)
    @date_basis = CustomerBookingReport::DATE_BASES.key?(params[:date_basis]) ? params[:date_basis] : 'booking'
    @view = CustomerBookingReport::VIEWS.key?(params[:view]) ? params[:view] : 'bookings'
    @statuses = Array(params[:statuses]).reject(&:blank?) & CustomerBookingReport.status_labels.keys
    @filters = {
      from_date: @from_date, to_date: @to_date, date_basis: @date_basis, statuses: @statuses,
      customer: params[:customer].to_s.strip.presence, customer_id: params[:customer_id].presence,
      delivery_person_id: params[:delivery_person_id].presence, store_id: params[:store_id].presence,
      product_id: params[:product_id].presence, payment_status: params[:payment_status].presence,
      address: params[:address].to_s.strip.presence
    }
    @report = CustomerBookingReport.new(**@filters)
    # Addresses come live from the customer record; never serve a cached page.
    response.headers['Cache-Control'] = 'no-store, no-cache, must-revalidate'
    @stores = Store.order(:name)
    @delivery_persons = DeliveryPerson.order(:first_name, :last_name)
    @products = Product.order(:name).pluck(:name, :id)
    stamp = "#{@from_date.strftime('%Y%m%d')}_#{@to_date.strftime('%Y%m%d')}"

    if params[:download] == 'csv'
      return send_data customer_bookings_csv(@report, @view),
                       filename: "customer_bookings_#{@view}_#{stamp}.csv", type: 'text/csv', disposition: 'attachment'
    end

    @totals = @report.totals
    if params[:print].present?
      case @view
      when 'items' then @items = @report.items
      when 'customers' then @customer_rows = @report.customer_rows
      when 'products' then nil
      else @bookings = @report.bookings
      end
      @product_qty = @report.product_qty_rows
      return render :customer_bookings_print, layout: false
    end
    @status_counts = @report.status_counts
    @product_qty = @report.product_qty_rows.first(15)
    case @view
    when 'items' then @items = @report.items.page(params[:page]).per(100)
    when 'customers' then @customer_rows = @report.customer_rows
    when 'products' then @all_product_qty = @report.product_qty_rows
    else @bookings = @report.bookings.page(params[:page]).per(50)
    end
  end

  # GET /admin/reports/gstr1
  # GSTR-1 return in the accountant's workbook layout. Download as the full
  # Excel workbook (?download=xlsx) or one sheet as CSV (?download=csv&sheet=b2b).
  def gstr1
    @period = params[:period].presence || 'this_month'
    today = Date.current
    fy_start = Date.new(today.month >= 4 ? today.year : today.year - 1, 4, 1)
    @from_date, @to_date =
      case @period
      when 'last_month' then [today.prev_month.beginning_of_month, today.prev_month.end_of_month]
      when 'this_quarter' then [today.beginning_of_quarter, today.end_of_quarter]
      when 'last_quarter' then [(today - 3.months).beginning_of_quarter, (today - 3.months).end_of_quarter]
      when 'this_fy' then [fy_start, fy_start + 1.year - 1.day]
      when 'month'
        m = (Date.strptime(params[:month].to_s, '%Y-%m') rescue today)
        [m.beginning_of_month, m.end_of_month]
      when 'custom'
        f = (Date.parse(params[:from_date].to_s) rescue today.beginning_of_month)
        t = (Date.parse(params[:to_date].to_s) rescue today)
        [f, [t, f].max]
      else [today.beginning_of_month, today.end_of_month]
      end
    @month = params[:month].presence || @from_date.strftime('%Y-%m')
    @sheet = Gstr1Export::SHEETS.include?(params[:sheet]) ? params[:sheet] : 'gstr1'

    @report = Gstr1Report.new(from_date: @from_date, to_date: @to_date)
    @export = Gstr1Export.new(@report)
    stamp = "#{@from_date.strftime('%d%m%Y')}_#{@to_date.strftime('%d%m%Y')}"

    case params[:download]
    when 'xlsx'
      send_data @export.to_xlsx, filename: "GSTR1_#{stamp}.xlsx", disposition: 'attachment',
                type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
    when 'csv'
      send_data @export.to_csv(@sheet), filename: "GSTR1_#{@sheet.tr('()', '_')}_#{stamp}.csv".sub('_.csv', '.csv'),
                type: 'text/csv', disposition: 'attachment'
    else
      @rows = @export.rows_for(@sheet)
      @styles = @export.bold_rows[@sheet]
    end
  end

  private

  def report_period_range(period, today)
    fy_start = Date.new(today.month >= 4 ? today.year : today.year - 1, 4, 1)
    case period
    when 'today' then [today, today]
    when 'last_7' then [today - 6, today]
    when 'last_month' then [today.prev_month.beginning_of_month, today.prev_month.end_of_month]
    when 'last_30' then [today - 29, today]
    when 'this_quarter' then [today.beginning_of_quarter, today]
    when 'this_fy' then [fy_start, today]
    when 'last_12_months' then [(today - 11.months).beginning_of_month, today]
    when 'custom'
      f = (Date.parse(params[:from_date].to_s) rescue today.beginning_of_month)
      t = (Date.parse(params[:to_date].to_s) rescue today)
      [f, [t, f].max]
    else [today.beginning_of_month, today.end_of_month]
    end
  end

  def customer_bookings_csv(report, view)
    require 'csv'
    CSV.generate do |csv|
      case view
      when 'items'
        csv << ['Booking Date', 'Delivery Date', 'Booking', 'Customer', 'Phone', 'Billing Address', 'Product', 'Qty', 'Unit', 'Unit Price (Rs)',
                'Discount (Rs)', 'Amount (Rs)', 'Status', 'Delivery Person', 'Store']
        items = report.items.to_a
        items.each do |i|
          b = i.booking
          csv << [report.booking_date(b)&.strftime('%d/%m/%Y'), b.expected_delivery_date&.strftime('%d/%m/%Y'), b.booking_number,
                  report.customer_name(b), report.customer_phone(b), report.address_for(b), CustomerBookingReport.item_label(i),
                  i.quantity.to_f, CustomerBookingReport.item_unit(i), i.price.to_f, i.try(:discount_amount).to_f, i.total.to_f, CustomerBookingReport.status_label(b.status),
                  report.delivery_person_name(b), b.store&.name]
        end
        csv << ['', '', '', '', '', '', 'TOTAL', items.sum { |i| i.quantity.to_f }.round(2), '', '', '', items.sum { |i| i.total.to_f }.round(2)]
      when 'products'
        csv << ['Product', 'Pack Size', 'Unit', 'Total Qty', 'Bookings', 'Amount (Rs)']
        rows = report.product_qty_rows
        rows.each { |r| csv << [r[:name], r[:pack], r[:unit], r[:qty].round(2), r[:bookings], r[:amount]] }
        csv << ['TOTAL', '', '', rows.sum { |r| r[:qty] }.round(2), '', rows.sum { |r| r[:amount] }.round(2)]
      when 'customers'
        csv << ['Customer', 'Phone', 'Billing Address', 'Bookings', 'Delivered', 'Total Qty', 'Amount (Rs)', 'Last Booking']
        report.customer_rows.each do |r|
          csv << [r[:name], r[:phone], r[:address], r[:bookings], r[:delivered], r[:qty].round(2), r[:amount].round(2),
                  r[:last_date]&.strftime('%d/%m/%Y')]
        end
      else
        csv << ['Booking Date', 'Delivery Date', 'Booking', 'Customer', 'Phone', 'Billing Address', 'Items', 'Total Qty',
                'Amount (Rs)', 'Payment', 'Status', 'Delivery Person', 'Store']
        report.bookings.each do |b|
          items = b.booking_items.map { |i| "#{CustomerBookingReport.item_label(i)} x #{CustomerBookingReport.qty_with_unit(i)}" }.join('; ')
          csv << [report.booking_date(b)&.strftime('%d/%m/%Y'), b.expected_delivery_date&.strftime('%d/%m/%Y'), b.booking_number,
                  report.customer_name(b), report.customer_phone(b), report.address_for(b), items,
                  b.booking_items.sum { |i| i.quantity.to_f }, b.total_amount.to_f, b.payment_status.to_s.humanize,
                  CustomerBookingReport.status_label(b.status), report.delivery_person_name(b), b.store&.name]
        end
        t = report.totals
        csv << ['', '', '', "TOTAL (#{t[:bookings]} bookings)", '', '', '', t[:qty], t[:amount]]
      end
    end
  end

  def product_sales_csv(rows)
    require 'csv'
    CSV.generate do |csv|
      csv << ['Rank', 'Product', 'SKU', 'Category', 'Qty Sold', 'Unit', 'Orders', 'Customers', 'Revenue (Rs)', 'Avg Price (Rs)',
              'Share %', 'Returned Qty', 'Returned (Rs)', 'Last Sold']
      rows.each_with_index do |r, i|
        csv << [i + 1, r[:name], r[:sku], r[:category], r[:qty], r[:unit], r[:orders], r[:customers], r[:revenue], r[:avg_price],
                r[:share], r[:returned_qty], r[:returned_amount], r[:last_sold]&.strftime('%d/%m/%Y')]
      end
      csv << ['', 'TOTAL', '', '', rows.sum { |r| r[:qty] }.round(2), '', '', '', rows.sum { |r| r[:revenue] }.round(2)]
    end
  end

  def product_sales_orders_csv(lines)
    require 'csv'
    CSV.generate do |csv|
      csv << ['Date', 'Booking', 'Customer', 'Phone', 'Store', 'Pack Size', 'Qty', 'Unit Price (Rs)', 'Discount (Rs)', 'Amount (Rs)', 'Status']
      lines.each do |l|
        csv << [l[:date]&.strftime('%d/%m/%Y'), l[:number], l[:customer], l[:phone], l[:store], l[:variant], l[:qty], l[:unit_price],
                l[:discount], l[:total], l[:status]]
      end
      csv << ['', '', 'TOTAL', '', '', '', lines.sum { |l| l[:qty] }.round(2), '', '', lines.sum { |l| l[:total] }.round(2)]
    end
  end

  def business_report_csv(data)
    require 'csv'
    CSV.generate(headers: true) do |csv|
      csv << ['#', 'Product Name', 'Unit',
              'Outlet Booking Qty', 'Outlet Booking Revenue (₹)',
              'Subscription Qty', 'Subscription Revenue (₹)',
              'Invoice Qty', 'Invoice Revenue (₹)',
              'Total Qty Sold', 'Total Buying Price (₹)', 'Total Selling Price (₹)', 'Profit (₹)']
      data.each_with_index do |row, idx|
        csv << [idx + 1, row[:name], row[:unit],
                row[:booking_qty].round(2), row[:booking_selling_price].round(2),
                row[:subscription_qty].round(2), row[:subscription_selling_price].round(2),
                row[:invoice_qty].round(2), row[:invoice_selling_price].round(2),
                row[:qty].round(2), row[:buying_price].round(2), row[:selling_price].round(2), row[:profit].round(2)]
      end
      csv << ['', '', 'TOTAL', '', '', '', '', '', '', @total_qty.round(2), @total_buying_price.round(2),
              @total_selling_price.round(2), @total_profit.round(2)]
    end
  end

  def product_selling_csv(data)
    require 'csv'
    CSV.generate(headers: true) do |csv|
      csv << ['#', 'Product Name', 'Type', 'Category', 'Unit', 'Qty Sold', 'Revenue (₹)', 'Orders/Invoices']
      data.each_with_index do |row, idx|
        csv << [idx + 1, row[:name], row[:product_type], row[:category], row[:unit],
                row[:qty].round(2), row[:revenue].round(2), row[:orders]]
      end
      csv << ['', '', '', '', 'TOTAL', @total_qty.round(2), @total_revenue.round(2), @total_orders]
    end
  end

  def build_enhanced_sales_data
    # Get all invoices in the date range (both regular and booking invoices)
    regular_invoices = Invoice.includes(:customer, invoice_items: :product)
                             .where(invoice_date: @from_date..@to_date)
                             .order(:invoice_date)

    booking_invoices = BookingInvoice.includes(:customer, booking: { booking_items: :product })
                                   .where(invoice_date: @from_date..@to_date)
                                   .order(:invoice_date)

    report_rows = []
    totals = {
      total_amount: 0,
      total_gst: 0,
      cgst: 0,
      sgst: 0,
      igst: 0
    }

    # Process regular invoices
    regular_invoices.each do |invoice|
      row_data = process_invoice_data(invoice, 'Invoice')
      report_rows << row_data
      add_to_totals(totals, row_data)
    end

    # Process booking invoices
    booking_invoices.each do |invoice|
      row_data = process_invoice_data(invoice, 'BookingInvoice')
      report_rows << row_data
      add_to_totals(totals, row_data)
    end

    {
      rows: report_rows.sort_by { |row| row[:invoice_date] },
      totals: totals
    }
  end

  def process_invoice_data(invoice, invoice_type)
    customer = invoice.customer

    # Calculate GST breakdown
    gst_data = calculate_gst_breakdown(invoice, invoice_type)

    # Count assignments (invoice items)
    assignments = invoice_type == 'BookingInvoice' ?
                  (invoice.respond_to?(:booking) ? invoice.booking&.booking_items&.size || 0 : 0) :
                  invoice.invoice_items.size

    {
      customer_name: customer&.display_name || 'N/A',
      customer_number: customer&.mobile || 'N/A',
      customer_address: format_customer_address(customer),
      invoice_number: invoice.invoice_number,
      invoice_date: invoice.invoice_date || invoice.created_at.to_date,
      assignments: assignments,
      total_amount: invoice.total_amount || 0,
      total_gst: gst_data[:total_gst],
      cgst: gst_data[:cgst],
      sgst: gst_data[:sgst],
      igst: gst_data[:igst]
    }
  end

  def calculate_gst_breakdown(invoice, invoice_type)
    total_gst = 0
    cgst = 0
    sgst = 0
    igst = 0

    if invoice_type == 'BookingInvoice' && invoice.respond_to?(:booking)
      # For booking invoices, get GST from booking items
      booking = invoice.booking
      if booking&.booking_items
        booking.booking_items.each do |item|
          if item.product&.gst_enabled && item.product.gst_percentage > 0
            base_amount = item.taxable_amount
            gst_rate = item.product.gst_percentage
            item_gst = (base_amount * gst_rate / 100).round(2)

            total_gst += item_gst
            cgst += (item_gst / 2).round(2)
            sgst += (item_gst / 2).round(2)
          end
        end
      end
    else
      # For regular invoices, get GST from invoice items
      if invoice.invoice_items
        invoice.invoice_items.each do |item|
          if item.product&.gst_enabled && item.product.gst_percentage > 0
            base_amount = item.taxable_amount
            gst_rate = item.product.gst_percentage
            item_gst = (base_amount * gst_rate / 100).round(2)

            total_gst += item_gst
            cgst += (item_gst / 2).round(2)
            sgst += (item_gst / 2).round(2)
          end
        end
      end
    end

    {
      total_gst: total_gst.round(2),
      cgst: cgst.round(2),
      sgst: sgst.round(2),
      igst: igst.round(2) # IGST is 0 for intra-state transactions
    }
  end

  def format_customer_address(customer)
    return 'N/A' unless customer

    address_parts = []
    address_parts << customer.address if customer.respond_to?(:address) && customer.address.present?
    address_parts << customer.city if customer.respond_to?(:city) && customer.city.present?

    address_parts.any? ? address_parts.join(', ') : 'N/A'
  end

  def add_to_totals(totals, row_data)
    totals[:total_amount] += row_data[:total_amount]
    totals[:total_gst] += row_data[:total_gst]
    totals[:cgst] += row_data[:cgst]
    totals[:sgst] += row_data[:sgst]
    totals[:igst] += row_data[:igst]
  end

  def generate_csv(report_data)
    require 'csv'

    CSV.generate(headers: true) do |csv|
      # Header row
      csv << [
        'Customer Name',
        'Customer Number',
        'Customer Address',
        'Invoice Number',
        'Invoice Date',
        'Assignments',
        'Total Amount',
        'Total GST',
        'CGST',
        'SGST',
        'IGST'
      ]

      # Data rows
      report_data[:rows].each do |row|
        csv << [
          row[:customer_name],
          row[:customer_number],
          row[:customer_address],
          row[:invoice_number],
          row[:invoice_date].strftime('%d/%m/%Y'),
          row[:assignments],
          "₹#{row[:total_amount]&.round(2)}",
          "₹#{row[:total_gst]&.round(2)}",
          "₹#{row[:cgst]&.round(2)}",
          "₹#{row[:sgst]&.round(2)}",
          "₹#{row[:igst]&.round(2)}"
        ]
      end

      # Totals row
      totals = report_data[:totals]
      csv << [
        '',
        '',
        '',
        '',
        '',
        'TOTALS:',
        "₹#{totals[:total_amount]&.round(2)}",
        "₹#{totals[:total_gst]&.round(2)}",
        "₹#{totals[:cgst]&.round(2)}",
        "₹#{totals[:sgst]&.round(2)}",
        "₹#{totals[:igst]&.round(2)}"
      ]
    end
  end

  def generate_excel(report_data)
    require 'write_xlsx'

    # Create a temporary file
    temp_file = Tempfile.new(['enhanced_sales_report', '.xlsx'])
    temp_file.close

    begin
      workbook = WriteXLSX.new(temp_file.path)
      worksheet = workbook.add_worksheet('Enhanced Sales Report')

      # Header format
      header_format = workbook.add_format(
        bold: 1,
        bg_color: '#366092',
        color: 'white',
        border: 1
      )

      # Data format
      data_format = workbook.add_format(border: 1)
      currency_format = workbook.add_format(border: 1, num_format: '₹#,##0.00')

      # Headers
      headers = [
        'Customer Name', 'Customer Number', 'Customer Address', 'Invoice Number',
        'Invoice Date', 'Assignments', 'Total Amount', 'Total GST', 'CGST', 'SGST', 'IGST'
      ]

      headers.each_with_index do |header, col|
        worksheet.write(0, col, header, header_format)
      end

      # Data rows
      report_data[:rows].each_with_index do |row, row_idx|
        worksheet.write(row_idx + 1, 0, row[:customer_name], data_format)
        worksheet.write(row_idx + 1, 1, row[:customer_number], data_format)
        worksheet.write(row_idx + 1, 2, row[:customer_address], data_format)
        worksheet.write(row_idx + 1, 3, row[:invoice_number], data_format)
        worksheet.write(row_idx + 1, 4, row[:invoice_date].strftime('%d/%m/%Y'), data_format)
        worksheet.write(row_idx + 1, 5, row[:assignments], data_format)
        worksheet.write(row_idx + 1, 6, row[:total_amount], currency_format)
        worksheet.write(row_idx + 1, 7, row[:total_gst], currency_format)
        worksheet.write(row_idx + 1, 8, row[:cgst], currency_format)
        worksheet.write(row_idx + 1, 9, row[:sgst], currency_format)
        worksheet.write(row_idx + 1, 10, row[:igst], currency_format)
      end

      # Totals row
      totals_row = report_data[:rows].size + 1
      totals = report_data[:totals]

      worksheet.write(totals_row, 5, 'TOTALS:', header_format)
      worksheet.write(totals_row, 6, totals[:total_amount], currency_format)
      worksheet.write(totals_row, 7, totals[:total_gst], currency_format)
      worksheet.write(totals_row, 8, totals[:cgst], currency_format)
      worksheet.write(totals_row, 9, totals[:sgst], currency_format)
      worksheet.write(totals_row, 10, totals[:igst], currency_format)

      workbook.close

      # Read the file content
      content = File.binread(temp_file.path)
      content
    ensure
      temp_file.unlink if temp_file
    end
  end
end