class Admin::BookingsController < Admin::ApplicationController
  # See lib/local_ttl_cache.rb - Rails.cache is Solid Cache here (same remote Postgres
  # as the primary DB), so a Rails.cache "hit" still pays a network round trip. This
  # in-process cache turns the customer-dropdown lookup below into a plain hash read.
  FILTER_LOCAL_CACHE = LocalTtlCache.new

  before_action :authenticate_user!
  skip_before_action :authenticate_user!, only: [:invoice]
  skip_before_action :ensure_admin, only: [:invoice]
  before_action :set_booking, only: [:show, :edit, :update, :destroy, :generate_invoice, :invoice, :convert_to_order, :update_status, :cancel_order, :mark_delivered, :mark_completed, :manage_stage, :update_stage]

  def index
    scope = current_user.franchise? ? Booking.where(user_id: current_user.id) : Booking.all

    # Filters other than status. The stat cards are counted from this, so they follow
    # the active search/date/customer/source filters but still show every status.
    if params[:search].present?
      scope = scope.where(
        "booking_number LIKE ? OR customer_name LIKE ? OR customer_email LIKE ? OR customer_phone LIKE ?",
        "%#{params[:search]}%", "%#{params[:search]}%", "%#{params[:search]}%", "%#{params[:search]}%"
      )
    end

    # Booking date filter: either end may be blank; each end covers the whole day in app time zone.
    @date_from = (Date.parse(params[:date_from]) rescue nil) if params[:date_from].present?
    @date_to   = (Date.parse(params[:date_to]) rescue nil) if params[:date_to].present?
    if @date_from || @date_to
      from = @date_from&.in_time_zone&.beginning_of_day
      to   = @date_to&.in_time_zone&.end_of_day
      scope = scope.where(created_at: from..to)
    end

    if params[:customer_id].present? && params[:customer_id].strip != ''
      scope = scope.where(customer_id: params[:customer_id])
    end

    if params[:booked_by].present? && params[:booked_by].strip != ''
      scope = scope.where(booked_by: params[:booked_by])
    end

    # Pre-compute stats with a single GROUP BY — replaces 6 separate COUNT queries
    stats_counts = scope.group(:status).count
    @booking_stats = {
      draft: stats_counts['draft'].to_i,
      pending: stats_counts['ordered_and_delivery_pending'].to_i,
      processing: stats_counts.values_at('confirmed', 'processing', 'packed').compact.sum,
      shipped: stats_counts.values_at('shipped', 'out_for_delivery').compact.sum,
      completed: stats_counts['completed'].to_i,
      issues: stats_counts.values_at('cancelled', 'returned').compact.sum
    }

    @bookings = scope.recent
    if params[:status].present? && params[:status].strip != ''
      @bookings = @bookings.where(status: params[:status])
    end

    # Get pagination settings from system settings
    @per_page = SystemSetting.default_pagination_per_page

    # Paginate the filtered results, eager-loading only what the page being displayed needs.
    # booking_items dropped: the view calls booking.booking_items.size, which now reads
    # the booking_items_count counter cache instead of preloading every item row.
    # booking_invoices IS included: has_invoice?/invoice_link_path/display_invoice_number
    # call booking_invoices.any?, which queries per row unless the association is preloaded.
    # eager_load (not includes) so customer/user/franchise/delivery_person/booking_invoices
    # come back via LEFT JOINs instead of one separate round trip per association — the DB
    # is remote, so cutting round trips matters more than query size for this tiny table.
    # Verified this still pages correctly: because booking_invoices is has_many, Rails
    # automatically runs a 2-query strategy here (collect the correct N booking ids first,
    # then fetch the joined data for those ids) rather than letting LIMIT clip mid-join.
    @bookings = @bookings.eager_load(:customer, { user: :franchise }, :delivery_person, :booking_invoices, :store)
                         .page(params[:page]).per(@per_page)

    # Batch-preload associated_invoice for the bookings on this page, replacing what would
    # otherwise be 1-2 queries per row (has_invoice?/invoice_link_path/display_invoice_number).
    preload_associated_invoices(@bookings)

    # Load customers for filter dropdown - cached, since this page does a full reload on
    # every filter change and loaded the entire customers table uncached on every request.
    @customers = FILTER_LOCAL_CACHE.fetch('admin_bookings_filter_customers', 10.minutes) do
      Customer.select(:id, :first_name, :middle_name, :last_name, :email, :mobile)
              .order(:first_name, :last_name)
              .to_a
    end
  end

  def new
    @booking = Booking.new
    @booking.booking_items.build

    # Eager load all necessary associations and precompute stock data.
    # stock_batches is intentionally NOT included here: Product#cached_total_batch_stock
    # (and out_of_stock?/low_stock?, used throughout the view) reads the cached_stock
    # column computed by the SQL aggregate below, so preloading every batch row would
    # just be extra query time and memory with nothing in the view to use it.
    @products = Product.active
                       .includes(
                         :category,
                         :product_variants,
                         image_attachment: :blob,
                         additional_images_attachments: :blob
                       )
                       .joins("LEFT JOIN stock_batches ON stock_batches.product_id = products.id AND stock_batches.status = 'active' AND stock_batches.quantity_remaining > 0")
                       .select(
                         "products.*,
                          COALESCE(SUM(stock_batches.quantity_remaining), 0) as cached_stock,
                          MIN(stock_batches.batch_date) as first_batch_date,
                          (SELECT quantity_purchased FROM stock_batches sb2 WHERE sb2.product_id = products.id ORDER BY sb2.batch_date ASC, sb2.created_at ASC LIMIT 1) as initial_stock_value"
                       )
                       .group("products.id")
                       .order(:name)
                       .load_async

    @customers = Customer.select(:id, :first_name, :middle_name, :last_name, :email, :mobile)
                        .order(:first_name, :last_name)
                        .load_async
  end

  def create
    @booking = Booking.new(booking_params)
    @booking.user = current_user

    # Auto-set franchise_id for franchise users
    if current_user.franchise?
      @booking.franchise_id = current_user.franchise&.id
      @booking.booked_by = 'franchise'
    else
      @booking.booked_by = 'admin'
    end

    # Only set booking_date to current time if not provided in params
    @booking.booking_date = @booking.booking_date.present? ? @booking.booking_date : Time.current

    # Clean and validate discount amount
    discount_value = params[:booking][:discount_amount] if params[:booking]
    Rails.logger.info "Processing discount value: #{discount_value.inspect}"

    if discount_value.present?
      # Clean the discount value - remove all whitespace, newlines, etc.
      cleaned_discount = discount_value.to_s.gsub(/\s+/, '').strip
      discount_amount = cleaned_discount.to_f
      @booking.discount_amount = discount_amount > 0 ? discount_amount : 0
      Rails.logger.info "Applied discount: #{@booking.discount_amount}"
    else
      @booking.discount_amount = 0
    end

    # Store payment status value for after save (to avoid enum conflicts during validation)
    @payment_status_from_form = params[:booking][:payment_status]

    # Walk-in customers are quick sales: no customer details required, paid and invoiced immediately
    if params[:walk_in] == '1' && @booking.customer_id.blank?
      @booking.customer_name = 'Walk-in Customer' if @booking.customer_name.blank?
      @payment_status_from_form = 'paid'
    end
    Rails.logger.info "Payment status from form: #{@payment_status_from_form}"

    # Validate stock availability before saving
    unless validate_stock_availability(@booking)
      @products = Product.active.includes(:category, image_attachment: :blob, additional_images_attachments: :blob)
      @customers = Customer.all.order(:first_name, :last_name)
      @stores = Store.where(status: true)
      render :new, status: :unprocessable_entity
      return
    end

    if @booking.save
      # Calculate totals after saving
      @booking.calculate_totals

      # Set payment status after initial save (to avoid enum conflicts)
      if @payment_status_from_form == 'paid'
        @booking.payment_status = :paid
      else
        @booking.payment_status = :unpaid
      end

      # Save again to persist the calculated totals and payment status
      @booking.save!

      # Log the calculated totals for debugging
      Rails.logger.info "Booking totals - Subtotal: #{@booking.subtotal}, Tax: #{@booking.tax_amount}, Discount: #{@booking.discount_amount}, Total: #{@booking.total_amount}"
      Rails.logger.info "Final payment status after save: #{@booking.payment_status}"

      # Generate invoice immediately if payment is received
      invoice_notice = ""
      if @booking.payment_status_paid?
        begin
          invoice = generate_immediate_invoice_for_booking(@booking)
          if invoice
            invoice_notice = " Invoice ##{invoice.invoice_number} generated with paid status."
          end
        rescue => e
          Rails.logger.error "Failed to generate immediate invoice for booking ##{@booking.id}: #{e.message}"
          invoice_notice = " Note: Invoice generation failed, will be handled via consolidated system."
        end
      else
        Rails.logger.info "Booking ##{@booking.id} created successfully. Invoice will be generated via consolidated system when payment is received."
      end

      # Convert to order if payment is received
      if @booking.payment_status_paid? && params[:create_order] == '1'
        @booking.convert_to_order!
      end

      redirect_to admin_booking_path(@booking), notice: "Booking created successfully!#{invoice_notice}"
    else
      Rails.logger.error "Booking creation failed: #{@booking.errors.full_messages.join(', ')}"
      Rails.logger.error "Booking items errors: #{@booking.booking_items.map(&:errors).map(&:full_messages).flatten.join(', ')}"

      @products = Product.active.includes(:category, image_attachment: :blob, additional_images_attachments: :blob)
      @customers = Customer.all.order(:first_name, :last_name)
      @stores = Store.where(status: true)
      flash.now[:alert] = @booking.errors.full_messages.join(', ')
      render :new, status: :unprocessable_entity
    end
  end

  def show
    # Preload onto @booking itself: the view walks both @booking_items and
    # @booking.booking_items (tax summary), which used to load the items and
    # their products twice.
    ActiveRecord::Associations::Preloader.new(
      records: [@booking],
      associations: [:user, :store, { booking_items: { product: [:category, { image_attachment: :blob, additional_images_attachments: :blob }] } }]
    ).call
    @booking_items = @booking.booking_items
  end

  def edit
    @products = Product.active.includes(:category, image_attachment: :blob, additional_images_attachments: :blob)
    @customers = Customer.all.order(:first_name, :last_name)
  end

  # PATCH /admin/bookings/:id
  # Besides the edit form, this accepts a stage change with its stage details in one call, e.g.
  #   { "booking": { "status": "shipped", "payment_status": "paid",
  #                  "courier_service": "DTDC", "tracking_number": "TRK123",
  #                  "transition_notes": "Shipped from admin app" } }
  # Any stage can be set (admin override, no next-stage check). A stage change is added to
  # stage_history like the manage-stage screen does. Send Accept: application/json for a JSON reply.
  def update
    # Only re-check stock when items are being edited; a stage/payment-only update doesn't touch stock.
    if params.dig(:booking, :booking_items_attributes).present? && !validate_stock_availability(@booking, is_update: true)
      respond_to do |format|
        format.html do
          @products = Product.active.includes(:category, image_attachment: :blob, additional_images_attachments: :blob)
          @customers = Customer.all.order(:first_name, :last_name)
          render :edit, status: :unprocessable_entity
        end
        format.json { render json: { success: false, errors: @booking.errors.full_messages }, status: :unprocessable_entity }
      end
      return
    end

    @booking.assign_attributes(booking_params)
    record_stage_change(@booking) if @booking.status_changed?

    if @booking.save
      respond_to do |format|
        format.html { redirect_to admin_booking_path(@booking), notice: 'Booking updated successfully!' }
        format.json { render json: { success: true, message: 'Booking updated successfully', booking: booking_stage_json(@booking) } }
      end
    else
      respond_to do |format|
        format.html do
          @products = Product.active.includes(:category, image_attachment: :blob, additional_images_attachments: :blob)
          @customers = Customer.all.order(:first_name, :last_name)
          render :edit
        end
        format.json { render json: { success: false, errors: @booking.errors.full_messages }, status: :unprocessable_entity }
      end
    end
  end

  def destroy
    begin
      # Check for associated orders (if enabled)
      if @booking.respond_to?(:order) && @booking.order.present?
        redirect_to admin_bookings_path, alert: 'Cannot delete booking with associated order.'
        return
      end

      # Store booking info for confirmation message
      booking_number = @booking.booking_number
      customer_name = @booking.customer&.display_name || 'Unknown'

      # Log the deletion for audit purposes
      Rails.logger.info "Deleting booking #{booking_number} (ID: #{@booking.id}) for customer #{customer_name} by user #{current_user&.email || 'Unknown'}"

      # Also clean up any regular Invoice records that might reference this booking
      if defined?(Invoice)
        related_invoices = Invoice.where("invoice_items.description LIKE ?", "%#{booking_number}%")
                                  .joins(:invoice_items)
        if related_invoices.any?
          Rails.logger.info "Found #{related_invoices.count} invoice(s) with items referencing booking #{booking_number}"
          related_invoices.each do |invoice|
            # Only delete invoice items that reference this booking
            invoice.invoice_items.where("description LIKE ?", "%#{booking_number}%").destroy_all
            # Delete the entire invoice if it has no items left
            if invoice.invoice_items.count == 0
              Rails.logger.info "Deleting empty invoice #{invoice.invoice_number} after removing booking items"
              invoice.destroy
            end
          end
        end
      end

      # Delete the booking (will cascade delete all associated records due to dependent: :destroy)
      @booking.destroy!

      # Log successful deletion
      Rails.logger.info "Successfully deleted booking #{booking_number} and all associated records"

      redirect_to admin_bookings_path, notice: "Booking #{booking_number} for #{customer_name} has been permanently deleted along with all associated records."
    rescue => e
      # Log the error
      Rails.logger.error "Failed to delete booking #{@booking.booking_number} (ID: #{@booking.id}): #{e.message}"
      Rails.logger.error e.backtrace.join("\n")

      # Provide user-friendly error message
      redirect_to admin_bookings_path, alert: "Failed to delete booking: #{e.message}. Please try again or contact support if the issue persists."
    end
  end

  def generate_invoice
    @booking.generate_invoice_number
    redirect_to invoice_admin_booking_path(@booking)
  end

  def invoice
    respond_to do |format|
      format.html { render template: 'admin/bookings/invoice', layout: 'invoice' }
      format.pdf do
        pdf = WickedPdf.new.pdf_from_string(
          render_to_string('admin/bookings/invoice', layout: 'invoice_pdf'),
          page_size: 'A4',
          margin: {
            top: '0.75in',
            bottom: '0.75in',
            left: '0.75in',
            right: '0.75in'
          },
          dpi: 300,
          encoding: 'UTF-8',
          disable_smart_shrinking: true,
          print_media_type: true,
          orientation: 'Portrait',
          header: {
            html: {
              template: 'shared/pdf_header'
            }
          },
          footer: {
            html: {
              template: 'shared/pdf_footer'
            }
          }
        )

        invoice_filename = "invoice-#{@booking.invoice_number || @booking.booking_number}-#{Date.current.strftime('%Y%m%d')}.pdf"

        send_data pdf,
                  filename: invoice_filename,
                  type: 'application/pdf',
                  disposition: 'attachment'
      end
    end
  end

  def convert_to_order
    if @booking.order.present?
      redirect_to admin_order_path(@booking.order), notice: 'Order already exists for this booking.'
    else
      order = @booking.convert_to_order!
      redirect_to admin_order_path(order), notice: 'Order created successfully!'
    end
  end

  # Status management actions
  def update_status
    new_status = params[:status]

    if @booking.next_possible_statuses.include?(new_status)
      case new_status
      when 'ordered_and_delivery_pending'
        @booking.update!(status: :ordered_and_delivery_pending)
        message = 'Booking moved to Ordered & Delivery Pending!'
      when 'confirmed'
        @booking.mark_as_confirmed!
        message = 'Booking confirmed successfully!'
      when 'processing'
        @booking.mark_as_processing!
        message = 'Order marked as processing!'
      when 'packed'
        @booking.mark_as_packed!
        message = 'Order packed successfully!'
      when 'shipped'
        @booking.mark_as_shipped!(params[:tracking_number])
        message = 'Order shipped successfully!'
      when 'out_for_delivery'
        @booking.mark_as_out_for_delivery!
        message = 'Order is out for delivery!'
      when 'delivered'
        @booking.mark_as_delivered!
        message = 'Order delivered and completed successfully!'
      when 'completed'
        @booking.mark_as_completed!
        message = 'Order completed!'
      else
        @booking.update!(status: new_status)
        message = "Status updated to #{new_status.humanize}!"
      end

      respond_to do |format|
        format.html { redirect_to admin_booking_path(@booking), notice: message }
        format.json { render json: { success: true, message: message, new_status: @booking.status } }
      end
    else
      respond_to do |format|
        format.html { redirect_to admin_booking_path(@booking), alert: 'Invalid status transition!' }
        format.json { render json: { success: false, error: 'Invalid status transition!' } }
      end
    end
  end

  def cancel_order
    reason = params[:reason]
    @booking.cancel_order!(reason)
    redirect_to admin_booking_path(@booking), notice: 'Booking cancelled successfully!'
  end

  def mark_delivered
    @booking.mark_as_delivered!
    redirect_to admin_booking_path(@booking), notice: 'Order marked as delivered!'
  end

  def mark_completed
    @booking.mark_as_completed!
    redirect_to admin_booking_path(@booking), notice: 'Order marked as completed!'
  end

  def stage_transition
    @target_stage = params[:target_stage]

    unless @target_stage.present?
      redirect_to admin_booking_path(@booking), alert: 'Target stage not specified'
      return
    end

    unless @booking.next_possible_statuses.include?(@target_stage) ||
           (@booking.can_return? && @target_stage == 'returned')
      redirect_to admin_booking_path(@booking), alert: 'Invalid stage transition'
      return
    end

    # Load delivery people for shipped stage
    @delivery_people = DeliveryPerson.where(status: true).order(:first_name, :last_name) if @target_stage == 'shipped'
  end

  def process_stage_transition
    @target_stage = params[:target_stage]

    unless @target_stage.present?
      redirect_to admin_booking_path(@booking), alert: 'Target stage not specified'
      return
    end

    # Build stage transition data
    transition_data = build_transition_data

    # Update booking with stage-specific fields and transition history
    update_booking_with_transition(transition_data)

    case @target_stage
    when 'confirmed'
      process_confirmed_transition
    when 'processing'
      process_processing_transition
    when 'packed'
      process_packed_transition
    when 'shipped'
      process_shipped_transition
    when 'out_for_delivery'
      process_out_for_delivery_transition
    when 'delivered'
      process_delivered_transition
    when 'cancelled'
      process_cancelled_transition
    when 'returned'
      process_returned_transition
    else
      process_general_transition
    end
  end

  # Real-time data endpoint — polled every 30s from admin/bookings#index
  def realtime_data
    base_scope = Booking.all

    # Single GROUP BY replaces 7 separate COUNT queries
    status_counts = base_scope.group(:status).count

    stats = {
      draft: status_counts['draft'].to_i,
      pending: status_counts['ordered_and_delivery_pending'].to_i,
      processing: status_counts.values_at('confirmed', 'processing', 'packed').compact.sum,
      shipped: status_counts.values_at('shipped', 'out_for_delivery').compact.sum,
      delivered: status_counts.values_at('delivered', 'completed').compact.sum,
      issues: status_counts.values_at('cancelled', 'returned').compact.sum,
      total: status_counts.values.sum,
      today_bookings: base_scope.where(created_at: Date.current.all_day).count,
      total_revenue: base_scope.where(status: [:completed, :delivered]).sum(:total_amount),
      last_updated: Time.current.strftime('%I:%M:%S %p')
    }

    # Get recent bookings (last 5) — booking_items_count counter cache avoids
    # a per-row COUNT query just to display an item count
    recent_bookings = base_scope.recent.limit(5).includes(:customer).map do |booking|
      {
        id: booking.id,
        booking_number: booking.booking_number,
        customer_name: booking.customer&.display_name || booking.customer_name,
        status: booking.status,
        status_color: booking.status_color,
        status_icon: booking.status_icon,
        total_amount: booking.total_amount,
        created_at: booking.created_at.strftime('%d %b %Y %I:%M %p'),
        items_count: booking.booking_items_count
      }
    end

    render json: {
      success: true,
      stats: stats,
      recent_bookings: recent_bookings
    }
  rescue => e
    render json: {
      success: false,
      error: e.message
    }
  end

  # AJAX endpoints
  def search_products
    # cached_stock is the same sum Product#total_batch_stock would run per product
    # (stock_batches.active), computed in this one query instead.
    @products = Product.active
                       .where("name ILIKE ? OR sku ILIKE ?", "%#{params[:q]}%", "%#{params[:q]}%")
                       .select("products.*, COALESCE((SELECT SUM(sb.quantity_remaining) FROM stock_batches sb WHERE sb.product_id = products.id AND sb.status = 'active' AND sb.quantity_remaining > 0), 0) AS cached_stock")
                       .includes(image_attachment: :blob)
                       .limit(10)

    render json: @products.map { |p|
      {
        id: p.id,
        text: "#{p.name} - #{p.formatted_selling_price}",
        name: p.name,
        price: p.selling_price,
        stock: p.total_batch_stock, # Use batch stock for accuracy
        stock_status: p.stock_status_enhanced,
        stock_status_text: p.stock_status_text_enhanced,
        out_of_stock: p.out_of_stock?,
        low_stock: p.low_stock?,
        minimum_threshold: p.minimum_stock_threshold,
        image_url: p.main_image ? url_for(p.main_image) : nil
      }
    }
  end

  def search_customers
    @customers = Customer.where(
      "first_name ILIKE ? OR last_name ILIKE ? OR email ILIKE ? OR mobile ILIKE ?",
      "%#{params[:q]}%", "%#{params[:q]}%", "%#{params[:q]}%", "%#{params[:q]}%"
    ).limit(10)

    render json: @customers.map { |c|
      {
        id: c.id,
        text: "#{c.display_name} - #{c.mobile}",
        name: c.display_name,
        email: c.email,
        phone: c.mobile,
        address: c.address
      }
    }
  end

  def manage_stage
    # This will render the manage_stage.html.erb view
    @available_statuses = Booking.statuses.keys.map { |status| [status.humanize, status] }
    @next_stages = @booking.next_possible_statuses
  end

  def update_stage
    @target_stage = params[:target_stage] || params[:booking][:status]

    unless @target_stage.present?
      redirect_to manage_stage_admin_booking_path(@booking), alert: "Please select a target stage."
      return
    end

    begin
      # Build transition data
      transition_data = build_stage_transition_data

      # Update booking with new status and transition data
      if update_booking_with_stage_transition(transition_data)
        redirect_to admin_bookings_path, notice: "Booking stage updated to #{@target_stage.humanize} successfully."
      else
        redirect_to manage_stage_admin_booking_path(@booking), alert: "Failed to update stage: #{@booking.errors.full_messages.join(', ')}"
      end
    rescue => e
      Rails.logger.error "Error in update_stage: #{e.message}"
      Rails.logger.error e.backtrace.join("\n")
      redirect_to manage_stage_admin_booking_path(@booking), alert: "Failed to update stage: #{e.message}"
    end
  end

  private

  def set_booking
    @booking = Booking.find(params[:id])
  end

  # Batch version of Booking#associated_invoice — mirrors its two-step lookup
  # (by invoice_number, then by booking_number LIKE match) but resolves it for
  # a whole page of bookings in 2 queries instead of up to 2 queries per booking.
  def preload_associated_invoices(bookings)
    bookings = bookings.to_a
    return if bookings.empty?

    invoice_numbers = bookings.filter_map(&:invoice_number)
    invoices_by_number = invoice_numbers.any? ? Invoice.where(invoice_number: invoice_numbers).index_by(&:invoice_number) : {}

    bookings.each do |b|
      found = invoices_by_number[b.invoice_number]
      b.instance_variable_set(:@associated_invoice, found) if found
    end

    unmatched = bookings.reject { |b| b.instance_variable_defined?(:@associated_invoice) }
    return if unmatched.empty?

    numbers = unmatched.map(&:booking_number)
    like_clauses = numbers.map { "invoice_items.description LIKE ?" }.join(" OR ")
    matched_items = InvoiceItem.joins(:invoice).where(like_clauses, *numbers.map { |n| "%#{n}%" })

    invoice_by_booking_number = {}
    matched_items.each do |item|
      numbers.each { |bn| invoice_by_booking_number[bn] ||= item.invoice if item.description.include?(bn) }
    end

    unmatched.each do |b|
      b.instance_variable_set(:@associated_invoice, invoice_by_booking_number[b.booking_number])
    end
  end

  # Build transition data from form parameters
  def build_transition_data
    transition_data = {
      from_stage: @booking.status,
      to_stage: @target_stage,
      timestamp: Time.current,
      user_id: current_user.id,
      user_name: current_user.full_name || current_user.email
    }

    # Add stage-specific data based on target stage
    case @target_stage
    when 'shipped'
      transition_data[:courier_service] = params[:courier_service]
      transition_data[:tracking_number] = params[:tracking_number]
      transition_data[:shipping_charges] = params[:shipping_charges]
      transition_data[:expected_delivery_date] = params[:expected_delivery_date]
    when 'processing'
      transition_data[:processing_team] = params[:processing_team]
      transition_data[:expected_completion_time] = params[:expected_completion_time]
      transition_data[:estimated_processing_time] = params[:estimated_processing_time]
    when 'packed'
      transition_data[:package_weight] = params[:package_weight]
      transition_data[:package_dimensions] = params[:package_dimensions]
      transition_data[:quality_status] = params[:quality_status]
    when 'delivered'
      transition_data[:delivery_person] = params[:delivery_person]
      transition_data[:delivery_contact] = params[:delivery_contact]
      transition_data[:delivered_to] = params[:delivered_to]
      transition_data[:delivery_time] = params[:delivery_time]
      transition_data[:customer_satisfaction] = params[:customer_satisfaction]
    when 'cancelled'
      transition_data[:cancellation_reason] = params[:cancellation_reason]
    when 'returned'
      transition_data[:return_reason] = params[:return_reason]
      transition_data[:return_condition] = params[:return_condition]
      transition_data[:refund_amount] = params[:refund_amount]
      transition_data[:refund_method] = params[:refund_method]
    end

    # Add transition notes
    transition_data[:transition_notes] = params[:transition_notes] if params[:transition_notes].present?

    transition_data
  end

  # Update booking with stage transition data
  def update_booking_with_transition(transition_data)
    # Get current stage history or initialize empty array
    current_history = @booking.stage_history.present? ? JSON.parse(@booking.stage_history) : []

    # Add new transition to history
    current_history << transition_data

    # Prepare update attributes
    update_attrs = {
      status: @target_stage,
      stage_history: current_history.to_json,
      stage_updated_at: Time.current,
      stage_updated_by: current_user.id,
      transition_notes: transition_data[:transition_notes]
    }

    # Add stage-specific fields to booking
    case @target_stage
    when 'shipped'
      update_attrs[:courier_service] = params[:courier_service] if params[:courier_service].present?
      update_attrs[:tracking_number] = params[:tracking_number] if params[:tracking_number].present?
      update_attrs[:shipping_charges] = params[:shipping_charges] if params[:shipping_charges].present?
      update_attrs[:expected_delivery_date] = params[:expected_delivery_date] if params[:expected_delivery_date].present?
    when 'processing'
      update_attrs[:processing_team] = params[:processing_team] if params[:processing_team].present?
      update_attrs[:expected_completion_time] = params[:expected_completion_time] if params[:expected_completion_time].present?
      update_attrs[:estimated_processing_time] = params[:estimated_processing_time] if params[:estimated_processing_time].present?
    when 'packed'
      update_attrs[:package_weight] = params[:package_weight] if params[:package_weight].present?
      update_attrs[:package_dimensions] = params[:package_dimensions] if params[:package_dimensions].present?
      update_attrs[:quality_status] = params[:quality_status] if params[:quality_status].present?
    when 'delivered'
      update_attrs[:delivery_person] = params[:delivery_person] if params[:delivery_person].present?
      update_attrs[:delivery_contact] = params[:delivery_contact] if params[:delivery_contact].present?
      update_attrs[:delivered_to] = params[:delivered_to] if params[:delivered_to].present?
      update_attrs[:delivery_time] = params[:delivery_time] if params[:delivery_time].present?
      update_attrs[:customer_satisfaction] = params[:customer_satisfaction] if params[:customer_satisfaction].present?
    when 'cancelled'
      update_attrs[:cancellation_reason] = params[:cancellation_reason] if params[:cancellation_reason].present?
    when 'returned'
      update_attrs[:return_reason] = params[:return_reason] if params[:return_reason].present?
      update_attrs[:return_condition] = params[:return_condition] if params[:return_condition].present?
      update_attrs[:refund_amount] = params[:refund_amount] if params[:refund_amount].present?
      update_attrs[:refund_method] = params[:refund_method] if params[:refund_method].present?
    end

    @booking.update!(update_attrs)
  rescue => e
    Rails.logger.error "Error updating booking with transition data: #{e.message}"
    raise e
  end

  def build_stage_transition_data
    transition_data = {
      from_stage: @booking.status,
      to_stage: @target_stage,
      timestamp: Time.current,
      user_id: current_user.id,
      user_name: current_user.try(:full_name) || current_user.email
    }

    # Add stage-specific data
    case @target_stage
    when 'shipped'
      transition_data[:courier_service] = params[:courier_service]
      transition_data[:tracking_number] = params[:tracking_number]
      transition_data[:shipping_charges] = params[:shipping_charges]
      transition_data[:expected_delivery_date] = params[:expected_delivery_date]
    when 'out_for_delivery'
      transition_data[:delivery_person_id] = params[:delivery_person_id]
      transition_data[:delivery_person] = params[:delivery_person]
      transition_data[:delivery_contact] = params[:delivery_contact]
    when 'delivered'
      transition_data[:delivery_person] = params[:delivery_person]
      transition_data[:delivery_time] = params[:delivery_time]
      transition_data[:customer_satisfaction] = params[:customer_satisfaction]
    when 'cancelled'
      transition_data[:cancellation_reason] = params[:cancellation_reason]
      transition_data[:refund_amount] = params[:refund_amount]
    when 'returned'
      transition_data[:return_reason] = params[:return_reason]
      transition_data[:refund_amount] = params[:refund_amount]
    end

    transition_data[:notes] = params[:transition_notes] if params[:transition_notes].present?
    transition_data
  end

  def update_booking_with_stage_transition(transition_data)
    @booking.status = @target_stage

    # Store transition-specific fields
    case @target_stage
    when 'shipped'
      @booking.tracking_number = transition_data[:tracking_number] if transition_data[:tracking_number].present?
      @booking.shipping_charges = transition_data[:shipping_charges] if transition_data[:shipping_charges].present?
      @booking.expected_delivery_date = transition_data[:expected_delivery_date] if transition_data[:expected_delivery_date].present?
      @booking.courier_service = transition_data[:courier_service] if transition_data[:courier_service].present?
    when 'delivered'
      @booking.delivery_time = transition_data[:delivery_time] if transition_data[:delivery_time].present?
      @booking.customer_satisfaction = transition_data[:customer_satisfaction] if transition_data[:customer_satisfaction].present?
      @booking.delivery_person = transition_data[:delivery_person] if transition_data[:delivery_person].present?
      @booking.delivered_to = transition_data[:delivered_to] if transition_data[:delivered_to].present?
    when 'cancelled'
      @booking.cancellation_reason = transition_data[:cancellation_reason] if transition_data[:cancellation_reason].present?
      @booking.refund_amount = transition_data[:refund_amount] if transition_data[:refund_amount].present?
    when 'returned'
      @booking.return_reason = transition_data[:return_reason] if transition_data[:return_reason].present?
      @booking.refund_amount = transition_data[:refund_amount] if transition_data[:refund_amount].present?
      @booking.return_condition = transition_data[:return_condition] if transition_data[:return_condition].present?
    when 'processing'
      @booking.processing_team = transition_data[:processing_team] if transition_data[:processing_team].present?
      @booking.estimated_processing_time = transition_data[:estimated_processing_time] if transition_data[:estimated_processing_time].present?
    when 'packed'
      @booking.package_weight = transition_data[:package_weight] if transition_data[:package_weight].present?
      @booking.package_dimensions = transition_data[:package_dimensions] if transition_data[:package_dimensions].present?
      @booking.quality_status = transition_data[:quality_status] if transition_data[:quality_status].present?
    when 'out_for_delivery'
      @booking.delivery_person = transition_data[:delivery_person] if transition_data[:delivery_person].present?
      @booking.delivery_contact = transition_data[:delivery_contact] if transition_data[:delivery_contact].present?
      @booking.delivery_person_id = transition_data[:delivery_person_id] if transition_data[:delivery_person_id].present?
    end

    # Update stage history - parse existing JSON and add new entry
    begin
      history = @booking.stage_history.present? ? JSON.parse(@booking.stage_history) : []
    rescue JSON::ParserError
      history = []
    end

    history << transition_data.stringify_keys
    @booking.stage_history = history.to_json
    @booking.stage_updated_at = Time.current
    @booking.stage_updated_by = current_user.id

    # Add notes if provided
    if transition_data[:notes].present?
      @booking.transition_notes = [@booking.transition_notes, transition_data[:notes]].compact.join("\n---\n")
    end

    @booking.save!
  rescue => e
    Rails.logger.error "Failed to update booking stage: #{e.message}"
    Rails.logger.error e.backtrace.join("\n")
    raise e
  end

  def booking_params
    params.require(:booking).permit(
      :customer_id, :customer_name, :customer_email, :customer_phone,
      :payment_method, :payment_status, :discount_amount, :notes,
      :delivery_address, :cash_received, :change_amount, :status, :store_id,
      :booking_date, :is_outlet_booking, *STAGE_DETAIL_FIELDS, :transition_notes, :delivery_person_id,
      booking_items_attributes: [:id, :product_id, :quantity, :price, :_destroy]
    )
  end

  # Stage detail columns that can be sent with a status change in PATCH /admin/bookings/:id.
  STAGE_DETAIL_FIELDS = %i[
    processing_team expected_completion_time estimated_processing_time
    package_weight package_dimensions quality_status
    courier_service tracking_number shipping_charges expected_delivery_date
    delivery_person delivery_contact delivered_to delivery_time customer_satisfaction
    cancellation_reason refund_amount refund_method
    return_reason return_condition
  ].freeze

  # Same history entry shape as the manage-stage screen (build_stage_transition_data).
  def record_stage_change(booking)
    history = begin
      booking.stage_history.present? ? JSON.parse(booking.stage_history) : []
    rescue JSON::ParserError
      []
    end
    entry = {
      from_stage: booking.status_was,
      to_stage: booking.status,
      timestamp: Time.current,
      user_id: current_user.id,
      user_name: current_user.try(:full_name) || current_user.email
    }
    STAGE_DETAIL_FIELDS.each { |f| entry[f] = booking[f] if booking.will_save_change_to_attribute?(f) }
    entry[:transition_notes] = booking.transition_notes if booking.transition_notes.present?
    history << entry

    booking.stage_history = history.to_json
    booking.stage_updated_at = Time.current
    booking.stage_updated_by = current_user.id
  end

  def booking_stage_json(booking)
    booking.slice(:id, :booking_number, :status, :payment_status, :payment_method, :total_amount,
                  :transition_notes, :stage_updated_at, :delivery_person_id, *STAGE_DETAIL_FIELDS)
           .merge('next_possible_statuses' => booking.next_possible_statuses)
  end

  def validate_stock_availability(booking, is_update: false)
    stock_errors = []

    booking.booking_items.reject(&:marked_for_destruction?).each do |item|
      next unless item.product_id.present? && item.quantity.present? && item.quantity > 0

      product = Product.find(item.product_id)
      available_stock = product.total_batch_stock

      # For updates, add back the current item's quantity if it exists
      if is_update && item.persisted? && item.quantity_changed?
        available_stock += (item.quantity_was || 0)
      end

      if item.quantity > available_stock
        stock_errors << {
          product: product,
          requested: item.quantity,
          available: available_stock,
          item: item
        }
      end
    end

    if stock_errors.any?
      stock_errors.each do |error|
        booking.errors.add(:base,
          "#{error[:product].name}: Only #{error[:available]} units available, but #{error[:requested]} requested")

        # Also add error to the specific booking item
        error[:item].errors.add(:quantity,
          "only #{error[:available]} units available")
      end

      flash.now[:alert] = "Stock validation failed: #{stock_errors.map { |e|
        "#{e[:product].name} (Available: #{e[:available]}, Requested: #{e[:requested]})"
      }.join(', ')}"

      return false
    end

    true
  end

  # Stage transition processing methods
  def process_confirmed_transition
    # The booking status and data have already been updated in update_booking_with_transition
    # Just need to provide the redirect response

    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking confirmed successfully!' }
      format.json { render json: { success: true, message: 'Booking confirmed successfully!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error confirming booking: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_processing_transition
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking moved to processing!' }
      format.json { render json: { success: true, message: 'Booking moved to processing!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error processing booking: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_packed_transition
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking marked as packed!' }
      format.json { render json: { success: true, message: 'Booking marked as packed!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error packing booking: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_shipped_transition
    # Validation for required fields
    unless params[:courier_service].present? && params[:tracking_number].present?
      respond_to do |format|
        format.html { redirect_to admin_bookings_path, alert: 'Courier service and tracking number are required for shipping' }
        format.json { render json: { success: false, error: 'Courier service and tracking number are required for shipping' } }
      end
      return
    end

    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking marked as shipped with tracking details!' }
      format.json { render json: { success: true, message: 'Booking marked as shipped with tracking details!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error shipping booking: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_out_for_delivery_transition
    # Validation for required fields
    unless params[:delivery_person_id].present?
      respond_to do |format|
        format.html { redirect_to manage_stage_admin_booking_path(@booking), alert: 'Please select a delivery person for out for delivery' }
        format.json { render json: { success: false, error: 'Please select a delivery person for out for delivery' } }
      end
      return
    end

    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking marked as out for delivery with delivery person assigned!' }
      format.json { render json: { success: true, message: 'Booking marked as out for delivery with delivery person assigned!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error updating delivery status: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_delivered_transition
    # Auto-transition to completed as per original logic
    @booking.update!(status: :completed)

    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking marked as delivered and completed!' }
      format.json { render json: { success: true, message: 'Booking marked as delivered and completed!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error marking as delivered: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_cancelled_transition
    unless params[:cancellation_reason].present?
      respond_to do |format|
        format.html { redirect_to admin_bookings_path, alert: 'Cancellation reason is required' }
        format.json { render json: { success: false, error: 'Cancellation reason is required' } }
      end
      return
    end

    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Booking cancelled successfully!' }
      format.json { render json: { success: true, message: 'Booking cancelled successfully!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error cancelling booking: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_returned_transition
    unless params[:return_reason].present?
      respond_to do |format|
        format.html { redirect_to admin_bookings_path, alert: 'Return reason is required' }
        format.json { render json: { success: false, error: 'Return reason is required' } }
      end
      return
    end

    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: 'Return processed successfully!' }
      format.json { render json: { success: true, message: 'Return processed successfully!', status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error processing return: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  def process_general_transition
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, notice: "Booking updated to #{@target_stage.humanize}!" }
      format.json { render json: { success: true, message: "Booking updated to #{@target_stage.humanize}!", status: @booking.status } }
    end
  rescue => e
    respond_to do |format|
      format.html { redirect_to admin_bookings_path, alert: "Error updating booking: #{e.message}" }
      format.json { render json: { success: false, error: e.message } }
    end
  end

  # Generate immediate invoice for paid booking
  def generate_immediate_invoice_for_booking(booking)
    # Create quick invoice for this specific booking with paid status
    invoice = Invoice.new(
      customer: booking.customer, # Optional for walk-in customers
      invoice_date: Date.current,
      due_date: Date.current + 5.days,
      status: :sent,
      payment_status: :fully_paid,
      paid_at: Time.current,
      quick_invoice: true
    )

    total_amount = 0

    # Create invoice items for each booking item, applying discount proportionally
    booking.booking_items.includes(:product).each do |item|
      product = item.product
      next unless product

      # Price including GST, with any booking-level discount applied proportionally
      unit_price = booking.invoice_unit_price_for(item)
      item_total = item.quantity * unit_price

      invoice_item = invoice.invoice_items.build(
        description: "#{product.name} - Booking ##{booking.booking_number} (#{booking.booking_date.strftime('%d %b %Y')})",
        quantity: item.quantity,
        unit_price: unit_price,
        total_amount: item_total,
        product: product
      )

      total_amount += item_total
    end

    invoice.total_amount = total_amount

    if invoice.save
      invoice.update_column(:paid_amount, invoice.total_amount)

      # Mark booking as invoiced and quick invoice
      booking.update!(
        invoice_generated: true,
        invoice_number: invoice.invoice_number,
        quick_invoice: true
      )

      Rails.logger.info "Immediate invoice ##{invoice.invoice_number} generated for paid booking ##{booking.booking_number}"
      return invoice
    else
      Rails.logger.error "Failed to generate immediate invoice for booking ##{booking.booking_number}: #{invoice.errors.full_messages.join(', ')}"
      return nil
    end
  end
end