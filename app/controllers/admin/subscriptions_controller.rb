class Admin::SubscriptionsController < Admin::ApplicationController
  include Admin::TableExport
  before_action :set_subscription, only: [:show, :edit, :update, :destroy, :toggle_status, :pause_subscription, :resume_subscription, :unassign_delivery_person, :assign_delivery_person, :delivery_schedule, :generate_tasks, :daily_tasks]
  before_action :check_sidebar_permission

  LIST_STATE_PARAMS = %i[page status start_date end_date month customer_id delivery_person_id search].freeze
  PER_PAGE = 10
  # First year offered in the month filter; every year from here to the current one is listed.
  MONTH_FILTER_START_YEAR = 2026

  # See lib/local_ttl_cache.rb - Rails.cache is Solid Cache here (same remote Postgres
  # as the primary DB), so a Rails.cache "hit" still pays a network round trip. This
  # in-process cache turns the lookups below into plain hash reads.
  LOCAL_CACHE = LocalTtlCache.new

  helper_method :month_filter_options, :month_filter_value

  def index
    # Stats, page rows and per-row summaries for this filter/page, from memory when
    # the same view was built recently and nothing it reads has been written since -
    # see lib/admin_subscriptions_cache.rb. Date.current is in the key because the
    # "today" stats and the month filter's year depend on it.
    page_data = AdminSubscriptionsCache.fetch(Date.current, *list_state_params.values_at(*LIST_STATE_PARAMS)) do
      build_index_page_data
    end

    @stats = page_data[:stats]
    @subscription_summaries = page_data[:summaries]
    @delivery_tasks_count_by_subscription = page_data[:task_counts]
    # PaginatableArray carries offset/total_count so the view's paginate and
    # "Showing x - y of z" work without Kaminari running its own SELECT COUNT.
    @subscriptions = Kaminari::PaginatableArray.new(
      page_data[:rows], limit: PER_PAGE, offset: page_data[:offset], total_count: @stats[:total]
    )
    # Not part of the cached page data: invoices aren't among the tables that bust
    # AdminSubscriptionsCache, and the row must flip to the invoice link right after "CI".
    @subscription_invoices = subscription_invoices_for(@subscriptions.map(&:id))

    # For filter options - cached, since this page does a full reload on every filter
    # change (status/month/customer/delivery person), and these lists rarely change.
    # Customers are searched via AJAX (Select2 -> search_customers); only the
    # currently selected one is needed to pre-fill the dropdown.
    @selected_customer = Customer.where(id: params[:customer_id]).pick(:first_name, :last_name, :id) if params[:customer_id].present?
    @products = LOCAL_CACHE.fetch('admin_subscriptions_filter_products', 10.minutes) do
      Product.where(product_type: 'milk').pluck(:name, :id)
    end
    @delivery_people = LOCAL_CACHE.fetch('admin_subscriptions_filter_delivery_people', 10.minutes) do
      DeliveryPerson.where(status: true).pluck(:first_name, :last_name, :id).map { |f, l, id| ["#{f} #{l}".strip, id] }
    end

    # Cached since these are only used for the "delete all" confirm dialog text - exact
    # precision isn't needed there, and counting both tables on every page load added to
    # the query overhead.
    @total_subscriptions_count = LOCAL_CACHE.fetch('admin_subscriptions_total_count', 5.minutes) { MilkSubscription.count }
    @total_delivery_tasks_count = LOCAL_CACHE.fetch('admin_delivery_tasks_total_count', 5.minutes) { MilkDeliveryTask.count }

    respond_to do |format|
      format.html
      format.json { render json: @subscriptions }
    end
  end

  # GET /admin/subscriptions/search_customers?q= - Select2 AJAX source for the customer filter
  def search_customers
    like = "%#{ActiveRecord::Base.sanitize_sql_like(params[:q].to_s.strip)}%"
    results = Customer.where("CONCAT_WS(' ', first_name, last_name) ILIKE :t OR mobile ILIKE :t", t: like)
                      .order(:first_name)
                      .limit(20)
                      .pluck(:first_name, :last_name, :mobile, :id)
                      .map { |f, l, m, id| { id: id, text: ["#{f} #{l}".strip, m.presence].compact.join(' - ') } }
    render json: { results: results }
  end

  # GET /admin/subscriptions/export(.csv|.pdf) - every subscription matching the index filters
  def export
    subscriptions = filtered_subscriptions_scope
                      .order(Arel.sql('customers.row_number ASC NULLS LAST'), created_at: :desc, id: :desc)
                      .eager_load(:customer, :product, :delivery_person)

    rows = subscriptions.map do |sub|
      [
        sub.id,
        sub.customer&.display_name,
        sub.customer&.mobile,
        sub.product&.name,
        "#{sub.quantity.to_f.to_s.sub(/\.0$/, '')} #{sub.unit}",
        sub.delivery_pattern.to_s.humanize,
        sub.delivery_time.to_s.humanize,
        sub.start_date&.strftime('%d-%m-%Y'),
        sub.end_date&.strftime('%d-%m-%Y'),
        sub.delivery_person&.display_name || 'Unassigned',
        sub.total_amount.present? ? format('%.2f', sub.total_amount) : nil,
        sub.status.to_s.humanize
      ]
    end

    month_label = month_filter_range&.begin&.strftime('%B %Y')
    render_table_export(
      title: 'Subscriptions',
      filename: 'subscriptions',
      subtitle: export_filter_summary(search: 'Search', status: 'Status', start_date: 'From', end_date: 'To',
                                      customer_id: 'Customer ID', delivery_person_id: 'Delivery Person ID')
                  .then { |s| month_label ? "#{s} · Month: #{month_label}" : s },
      headers: ['ID', 'Customer', 'Mobile', 'Product', 'Qty', 'Pattern', 'Time', 'Start', 'End',
                'Delivery Person', 'Amount (₹)', 'Status'],
      rows: rows
    )
  end

  def show
    @list_state = list_state_params
    @delivery_tasks = @subscription.milk_delivery_tasks.includes(:delivery_person).order(:delivery_date)
    @summary = @subscription.subscription_summary

    # Customer pattern data for sidebar
    @customer_patterns = MilkSubscription.joins(:customer)
                                        .joins("LEFT JOIN milk_delivery_tasks ON milk_subscriptions.id = milk_delivery_tasks.subscription_id AND DATE(milk_delivery_tasks.delivery_date) = DATE(NOW())")
                                        .select("customers.first_name, customers.last_name, customers.id as customer_id,
                                               COUNT(DISTINCT milk_subscriptions.id) as total_subscriptions,
                                               COUNT(milk_delivery_tasks.id) as daily_tasks_count")
                                        .group("customers.id, customers.first_name, customers.last_name")
                                        .order("customers.first_name")
  end

  def new
    @subscription = MilkSubscription.new
    @customers = Customer.all.pluck(:first_name, :last_name, :mobile, :id).map { |f, l, m, id| ["#{f} #{l} - #{m}", id] }
    # Show all active products or products suitable for subscriptions
    @products = Product.where(status: 'active').pluck(:name, :id)
    @delivery_people = DeliveryPerson.where(status: true).pluck(:first_name, :last_name, :id).map { |f, l, id| ["#{f} #{l}", id] }
    @product_variants_by_product = product_variants_lookup
  end

  def create
    products_data = params[:subscription][:products] || {}

    if products_data.empty?
      flash.now[:alert] = 'Please select at least one product for the subscription.'
      @customers = Customer.all.pluck(:first_name, :last_name, :mobile, :id).map { |f, l, m, id| ["#{f} #{l} - #{m}", id] }
      @products = Product.where(status: 'active').pluck(:name, :id)
      @delivery_people = DeliveryPerson.where(status: true).pluck(:first_name, :last_name, :id).map { |f, l, id| ["#{f} #{l}", id] }
      @product_variants_by_product = product_variants_lookup
      render :new
      return
    end

    created_subscriptions = []
    created_tasks = []
    errors = []

    MilkSubscription.transaction do
      products_data.each do |index, product_data|
        next if product_data[:product_id].blank?

        subscription_attributes = subscription_params.merge(
          product_id: product_data[:product_id],
          product_variant_id: product_data[:product_variant_id].presence,
          quantity: product_data[:quantity],
          unit: product_data[:unit] || 'liter',
          created_by: current_user.id
        )

        subscription = MilkSubscription.new(subscription_attributes)
        subscription.total_amount = subscription.calculate_total_amount

        if subscription.save
          created_subscriptions << subscription

          # Generate daily delivery tasks for this subscription
          tasks_count = generate_delivery_tasks_for_subscription(subscription)
          created_tasks << { subscription: subscription, tasks_count: tasks_count }
        else
          errors << "Product #{Product.find(product_data[:product_id]).name}: #{subscription.errors.full_messages.join(', ')}"
        end
      end

      if errors.any?
        raise ActiveRecord::Rollback
      end
    end

    if errors.any?
      flash.now[:alert] = "Failed to create subscriptions: #{errors.join('; ')}"
      @customers = Customer.all.pluck(:first_name, :last_name, :mobile, :id).map { |f, l, m, id| ["#{f} #{l} - #{m}", id] }
      @products = Product.where(status: 'active').pluck(:name, :id)
      @delivery_people = DeliveryPerson.where(status: true).pluck(:first_name, :last_name, :id).map { |f, l, id| ["#{f} #{l}", id] }
      @product_variants_by_product = product_variants_lookup
      render :new
    else
      total_tasks = created_tasks.sum { |ct| ct[:tasks_count] }
      message = "Successfully created #{created_subscriptions.count} subscriptions with #{total_tasks} delivery tasks!"

      if created_subscriptions.count == 1
        redirect_to admin_subscription_path(created_subscriptions.first), notice: message
      else
        redirect_to admin_subscriptions_path, notice: message
      end
    end
  end

  def edit
    @list_state = list_state_params
    @customers = Customer.all.pluck(:first_name, :last_name, :mobile, :id).map { |f, l, m, id| ["#{f} #{l} - #{m}", id] }
    @products = Product.where(status: 'active').pluck(:name, :id)
    @delivery_people = DeliveryPerson.where(status: true).pluck(:first_name, :last_name, :id).map { |f, l, id| ["#{f} #{l}", id] }
    @product_variants_by_product = product_variants_lookup
  end

  def update
    @list_state = list_state_params

    # Check if delivery person is being changed
    delivery_person_changed = @subscription.delivery_person_id != subscription_params[:delivery_person_id].to_i
    old_delivery_person = @subscription.delivery_person
    new_delivery_person_id = subscription_params[:delivery_person_id]

    if @subscription.update(subscription_params)
      # A new pattern or date range must reshape the open tasks, otherwise e.g. switching
      # Daily -> Alternate Days leaves the old every-day tasks in place.
      schedule_note = ''
      if (@subscription.saved_changes.keys & %w[delivery_pattern start_date end_date specific_dates]).any?
        sync = @subscription.sync_delivery_tasks!
        schedule_note = " Delivery schedule updated: #{sync[:removed]} tasks removed, #{sync[:added]} added."
      end

      # If delivery person changed, update all related delivery tasks
      if delivery_person_changed
        update_result = update_delivery_tasks_for_subscription(@subscription, new_delivery_person_id)

        new_delivery_person = DeliveryPerson.find(new_delivery_person_id) if new_delivery_person_id.present?
        old_name = old_delivery_person&.display_name || 'Not Assigned'
        new_name = new_delivery_person&.display_name || 'Not Assigned'

        update_message = "Subscription updated successfully! Delivery person changed from #{old_name} to #{new_name}."

        if update_result[:tasks] > 0 || update_result[:formats] > 0
          update_message += " Updated #{update_result[:tasks]} delivery tasks (including completed ones) and #{update_result[:formats]} customer formats."
        else
          update_message += " No delivery tasks found to update."
        end

        redirect_to admin_subscriptions_path(@list_state), notice: update_message + schedule_note
      else
        redirect_to admin_subscriptions_path(@list_state), notice: "Subscription updated successfully!#{schedule_note}"
      end
    else
      @customers = Customer.all.pluck(:first_name, :last_name, :mobile, :id).map { |f, l, m, id| ["#{f} #{l} - #{m}", id] }
      @products = Product.where(status: 'active').pluck(:name, :id)
      @delivery_people = DeliveryPerson.where(status: true).pluck(:first_name, :last_name, :id).map { |f, l, id| ["#{f} #{l}", id] }
      @product_variants_by_product = product_variants_lookup
      render :edit
    end
  end

  def destroy
    # Count associated tasks before deletion for reporting
    tasks_count = @subscription.milk_delivery_tasks.count
    customer_name = "#{@subscription.customer.first_name} #{@subscription.customer.last_name}".strip
    product_name = @subscription.product.name

    begin
      MilkSubscription.transaction do
        # Invoice items keep their own description/qty/price, so detach them
        # from the tasks (keeping already-generated invoices intact) before
        # removing the tasks - otherwise the invoice_items FK blocks the delete.
        InvoiceItem.where(milk_delivery_task_id: @subscription.milk_delivery_tasks.select(:id))
                   .update_all(milk_delivery_task_id: nil)

        # delete_all issues one bulk DELETE instead of destroy_all's per-row
        # load-then-destroy loop - safe since MilkDeliveryTask has no destroy
        # callbacks or dependent associations to run.
        @subscription.milk_delivery_tasks.delete_all

        # Then delete the subscription
        @subscription.destroy!
      end

      success_message = "Subscription deleted successfully! Removed subscription for #{customer_name} (#{product_name}) and #{tasks_count} associated daily tasks."

      respond_to do |format|
        format.html { redirect_to admin_subscriptions_path, notice: success_message }
        format.json { render json: { success: true, message: success_message } }
      end
    rescue => e
      Rails.logger.error "Error deleting subscription #{@subscription.id}: #{e.message}"
      error_message = "Failed to delete subscription: #{e.message}"

      respond_to do |format|
        format.html { redirect_to admin_subscriptions_path, alert: error_message }
        format.json { render json: { success: false, message: error_message } }
      end
    end
  end

  def delete_all
    ActiveRecord::Base.transaction do
      tasks_count = MilkDeliveryTask.count
      subs_count  = MilkSubscription.count
      InvoiceItem.where.not(milk_delivery_task_id: nil).update_all(milk_delivery_task_id: nil)
      MilkDeliveryTask.delete_all
      MilkSubscription.delete_all
      flash[:notice] = "Deleted #{subs_count} subscriptions and #{tasks_count} milk delivery tasks."
    end
    redirect_to admin_subscriptions_path
  rescue => e
    flash[:alert] = "Failed to delete: #{e.message}"
    redirect_to admin_subscriptions_path
  end

  def toggle_status
    new_status = @subscription.is_active? ? false : true
    @subscription.update(is_active: new_status)
    status_text = new_status ? 'activated' : 'deactivated'
    redirect_to admin_subscriptions_path(list_state_params), notice: "Subscription #{status_text} successfully!"
  end

  def pause_subscription
    @subscription.update(status: 'paused', is_active: false)
    # Pause all future delivery tasks (not completed ones)
    @subscription.milk_delivery_tasks.where(status: 'pending', delivery_date: Date.current..).update_all(status: 'paused')

    paused_tasks_count = @subscription.milk_delivery_tasks.where(status: 'paused').count
    redirect_to admin_subscriptions_path(list_state_params),
                notice: "Subscription paused successfully! #{paused_tasks_count} pending delivery tasks have been paused."
  end

  def resume_subscription
    @subscription.update(status: 'active', is_active: true)
    # Resume all paused delivery tasks
    resumed_tasks_count = @subscription.milk_delivery_tasks.where(status: 'paused').update_all(status: 'pending')

    redirect_to admin_subscriptions_path(list_state_params),
                notice: "Subscription resumed successfully! #{resumed_tasks_count} delivery tasks have been resumed."
  end

  # Removes the delivery person from the subscription and its customer formats, and
  # pauses (and unassigns) the upcoming open tasks. Past tasks keep their delivery
  # person so delivery history and sales reports stay intact.
  def unassign_delivery_person
    old_name = @subscription.delivery_person&.display_name || 'Not Assigned'
    paused_count = 0
    formats_count = 0

    MilkSubscription.transaction do
      paused_count = @subscription.milk_delivery_tasks
                                  .where(status: %w[pending assigned], delivery_date: Date.current..)
                                  .update_all(status: 'paused', delivery_person_id: nil, updated_at: Time.current)

      formats_count = CustomerFormat.where(customer_id: @subscription.customer_id, product_id: @subscription.product_id)
                                    .update_all(delivery_person_id: nil, updated_at: Time.current)

      @subscription.update!(delivery_person_id: nil, status: 'paused', is_active: false)
    end

    redirect_to admin_subscription_path(@subscription, list_state_params),
                notice: "Delivery person #{old_name} unassigned. #{paused_count} upcoming delivery tasks paused, #{formats_count} customer formats updated."
  rescue => e
    Rails.logger.error "Failed to unassign delivery person for subscription #{@subscription.id}: #{e.message}"
    redirect_to admin_subscription_path(@subscription, list_state_params), alert: "Failed to unassign delivery person: #{e.message}"
  end

  # Reverse of unassign_delivery_person: sets the delivery person on the subscription
  # and its customer formats, reactivates the subscription and resumes the upcoming
  # open tasks under that delivery person. Past tasks are left as they are.
  def assign_delivery_person
    delivery_person = DeliveryPerson.find_by(id: params[:delivery_person_id], status: true)
    unless delivery_person
      redirect_to edit_admin_subscription_path(@subscription, list_state_params),
                  alert: 'Please select an active delivery person to assign.'
      return
    end

    tasks_count = 0
    formats_count = 0

    MilkSubscription.transaction do
      tasks_count = @subscription.milk_delivery_tasks
                                 .where(status: %w[paused pending assigned], delivery_date: Date.current..)
                                 .update_all(
                                   [
                                     "delivery_person_id = ?, updated_at = ?, status = CASE WHEN status = 'paused' THEN 'pending' ELSE status END",
                                     delivery_person.id, Time.current
                                   ]
                                 )

      formats_count = CustomerFormat.where(customer_id: @subscription.customer_id, product_id: @subscription.product_id)
                                    .update_all(delivery_person_id: delivery_person.id, updated_at: Time.current)

      @subscription.update!(delivery_person_id: delivery_person.id, status: 'active', is_active: true)
    end

    redirect_to admin_subscription_path(@subscription, list_state_params),
                notice: "Delivery person #{delivery_person.display_name} assigned and subscription activated. #{tasks_count} upcoming delivery tasks updated, #{formats_count} customer formats updated."
  rescue => e
    Rails.logger.error "Failed to assign delivery person for subscription #{@subscription.id}: #{e.message}"
    redirect_to edit_admin_subscription_path(@subscription, list_state_params), alert: "Failed to assign delivery person: #{e.message}"
  end

  def delivery_schedule
    @delivery_tasks = @subscription.milk_delivery_tasks.includes(:delivery_person).order(:delivery_date)
    render json: @delivery_tasks.as_json(include: { delivery_person: { only: [:first_name, :last_name] } })
  end

  def generate_tasks
    # Regenerate tasks (useful if subscription was modified). Re-sync instead of
    # delete-and-recreate so delivered/completed/invoiced history survives.
    sync = @subscription.sync_delivery_tasks!
    redirect_to admin_subscription_path(@subscription),
                notice: "Delivery tasks regenerated: #{sync[:removed]} removed, #{sync[:added]} added."
  end

  def daily_tasks
    unless @subscription
      render json: { error: 'Subscription not found' }, status: :not_found and return
    end

    # Loaded once into memory and all stats below (avg/sum/total/completed/pending) are
    # computed from this same array in Ruby, instead of firing six separate SQL aggregate
    # queries (.any?/.average/.sum/.count x3) against milk_delivery_tasks before also
    # loading the full list for the JSON response - the list load was happening either way.
    tasks = @subscription.milk_delivery_tasks.includes(:delivery_person).order(:delivery_date).to_a

    quantities = tasks.map(&:quantity)
    current_avg_quantity = quantities.any? ? (quantities.sum / quantities.size).round(2) : @subscription.quantity
    current_total_quantity = quantities.sum.round(2)

    # Prepare data for JSON response
    subscription_data = {
      customer_name: "#{@subscription.customer.first_name} #{@subscription.customer.last_name}".strip,
      product_name: @subscription.product.name,
      original_quantity: @subscription.quantity,
      current_avg_quantity: current_avg_quantity,
      current_total_quantity: current_total_quantity,
      quantity: current_avg_quantity, # For backward compatibility
      unit: @subscription.unit,
      delivery_pattern: @subscription.delivery_pattern.humanize,
      start_date: @subscription.start_date.strftime('%d %b %Y'),
      end_date: @subscription.end_date.strftime('%d %b %Y')
    }

    # Calculate summary
    total_tasks = tasks.size
    completed_tasks = tasks.count { |t| t.status == 'completed' }
    pending_tasks = tasks.count { |t| t.status == 'pending' }
    completion_rate = total_tasks > 0 ? (completed_tasks.to_f / total_tasks * 100).round(1) : 0

    summary_data = {
      total: total_tasks,
      completed: completed_tasks,
      pending: pending_tasks,
      completion_rate: completion_rate
    }

    # Prepare tasks data
    tasks_data = tasks.map do |task|
      {
        id: task.id,
        delivery_date: task.delivery_date.strftime('%Y-%m-%d'),
        quantity: task.quantity,
        unit: @subscription.unit,
        status: task.status,
        completed_at: task.completed_at,
        delivery_person: task.delivery_person ? {
          id: task.delivery_person.id,
          name: "#{task.delivery_person.first_name} #{task.delivery_person.last_name}".strip
        } : nil
      }
    end

    render json: {
      subscription: subscription_data,
      summary: summary_data,
      tasks: tasks_data
    }
  end

  # Filter actions
  def active
    redirect_to admin_subscriptions_path(status: 'active')
  end

  def paused
    redirect_to admin_subscriptions_path(status: 'paused')
  end

  def expired
    redirect_to admin_subscriptions_path(status: 'expired')
  end

  # Generate daily tasks for all active subscriptions
  def generate_all_daily_tasks
    begin
      active_subscriptions = MilkSubscription.where(status: 'active', is_active: true)

      if active_subscriptions.empty?
        render json: {
          success: false,
          message: 'No active subscriptions found to generate tasks for.'
        }
        return
      end

      total_tasks_generated = 0
      subscriptions_processed = 0
      failed_subscriptions = []

      active_subscriptions.find_each do |subscription|
        begin
          tasks_count = generate_delivery_tasks_for_subscription(subscription)
          total_tasks_generated += tasks_count
          subscriptions_processed += 1
        rescue => e
          failed_subscriptions << {
            subscription_id: subscription.id,
            error: e.message
          }
        end
      end

      if failed_subscriptions.any?
        render json: {
          success: false,
          message: "Partially completed. Generated #{total_tasks_generated} tasks for #{subscriptions_processed} subscriptions. #{failed_subscriptions.count} subscriptions failed.",
          details: {
            total_tasks: total_tasks_generated,
            processed: subscriptions_processed,
            failed: failed_subscriptions.count,
            failed_details: failed_subscriptions
          }
        }
      else
        render json: {
          success: true,
          message: "Successfully generated #{total_tasks_generated} daily tasks for #{subscriptions_processed} active subscriptions!",
          details: {
            total_tasks: total_tasks_generated,
            processed: subscriptions_processed,
            active_subscriptions: active_subscriptions.count
          }
        }
      end

    rescue => e
      render json: {
        success: false,
        message: "Error generating daily tasks: #{e.message}"
      }
    end
  end

  # Tasks per request for complete_till_today. The UI calls it repeatedly so it can
  # show a real percentage; each call is a couple of round trips to the remote DB.
  COMPLETE_TILL_TODAY_BATCH_SIZE = 200
  # Rough seconds per batch, used only for the up-front time estimate (the UI switches
  # to a measured ETA after the first batch).
  COMPLETE_TILL_TODAY_SECONDS_PER_BATCH = 1.5

  # Preview for "Complete Till Today": what would be completed (1st of this month -> today).
  def complete_till_today_preview
    tasks = complete_till_today_scope
    total_tasks, customers, subscriptions = tasks.pick(
      Arel.sql('COUNT(*)'),
      Arel.sql('COUNT(DISTINCT customer_id)'),
      Arel.sql('COUNT(DISTINCT subscription_id)')
    )
    batches = (total_tasks.to_f / COMPLETE_TILL_TODAY_BATCH_SIZE).ceil

    render json: {
      success: true,
      start_date: complete_till_today_range.begin.iso8601,
      end_date: complete_till_today_range.end.iso8601,
      total_tasks: total_tasks,
      customers: customers,
      subscriptions: subscriptions,
      batch_size: COMPLETE_TILL_TODAY_BATCH_SIZE,
      estimated_seconds: [(batches * COMPLETE_TILL_TODAY_SECONDS_PER_BATCH).ceil, 1].max
    }
  end

  # Completes the next batch of pending/assigned tasks (1st of this month -> today).
  # Completed tasks drop out of the scope, so callers just repeat until remaining == 0.
  def complete_till_today
    ids = complete_till_today_scope.order(:id).limit(COMPLETE_TILL_TODAY_BATCH_SIZE).pluck(:id)
    completed = ids.empty? ? 0 : MilkDeliveryTask.where(id: ids, status: %w[pending assigned])
                                                  .update_all(status: 'completed', completed_at: Time.current, updated_at: Time.current)
    remaining = complete_till_today_scope.count

    Rails.logger.info "Complete till today: #{completed} tasks completed, #{remaining} remaining"
    render json: { success: true, completed: completed, remaining: remaining }
  rescue => e
    Rails.logger.error "Complete till today error: #{e.message}"
    render json: { success: false, message: "Error completing tasks: #{e.message}" }, status: :internal_server_error
  end

  # Preview for the "C" button: how many of the currently filtered subscriptions still
  # have pending/assigned tasks (within the month/delivery person filter, if set).
  def complete_filtered_preview
    total_subscriptions = filtered_subscriptions_scope.count
    total_tasks, customers, subscriptions = complete_filtered_scope.pick(
      Arel.sql('COUNT(*)'),
      Arel.sql('COUNT(DISTINCT customer_id)'),
      Arel.sql('COUNT(DISTINCT subscription_id)')
    )
    batches = (total_tasks.to_f / COMPLETE_TILL_TODAY_BATCH_SIZE).ceil

    render json: {
      success: true,
      total_subscriptions: total_subscriptions,
      pending_subscriptions: subscriptions,
      total_tasks: total_tasks,
      customers: customers,
      subscriptions: subscriptions,
      batch_size: COMPLETE_TILL_TODAY_BATCH_SIZE,
      estimated_seconds: [(batches * COMPLETE_TILL_TODAY_SECONDS_PER_BATCH).ceil, 1].max
    }
  end

  # Completes the next batch of the filtered pending tasks; callers repeat until remaining == 0.
  def complete_filtered
    ids = complete_filtered_scope.order(:id).limit(COMPLETE_TILL_TODAY_BATCH_SIZE).pluck(:id)
    completed = ids.empty? ? 0 : MilkDeliveryTask.where(id: ids, status: %w[pending assigned])
                                                  .update_all(status: 'completed', completed_at: Time.current, updated_at: Time.current)
    remaining = complete_filtered_scope.count

    Rails.logger.info "Complete filtered (#{list_state_params.except(:page).inspect}): #{completed} tasks completed, #{remaining} remaining"
    render json: { success: true, completed: completed, remaining: remaining }
  rescue => e
    Rails.logger.error "Complete filtered error: #{e.message}"
    render json: { success: false, message: "Error completing tasks: #{e.message}" }, status: :internal_server_error
  end

  # Bulk complete subscriptions and their pending daily tasks
  def bulk_complete
    subscription_ids = params[:subscription_ids]

    if subscription_ids.blank? || !subscription_ids.is_a?(Array)
      render json: { success: false, message: 'No subscription IDs provided' }, status: :bad_request
      return
    end

    begin
      # Find the selected subscriptions
      subscriptions = MilkSubscription.where(id: subscription_ids)

      if subscriptions.empty?
        render json: { success: false, message: 'No subscriptions found' }, status: :bad_request
        return
      end

      total_tasks_completed = 0
      subscriptions_processed = 0
      failed_subscriptions = []

      MilkSubscription.transaction do
        subscriptions.find_each do |subscription|
          begin
            # Find all pending daily tasks for this subscription
            pending_tasks = subscription.milk_delivery_tasks.where(status: ['pending', 'assigned'])

            # Mark all pending tasks as completed
            completed_tasks = pending_tasks.update_all(
              status: 'completed',
              completed_at: Time.current
            )

            total_tasks_completed += completed_tasks
            subscriptions_processed += 1

            Rails.logger.info "Bulk complete: Subscription #{subscription.id} - #{completed_tasks} tasks completed"

          rescue => e
            failed_subscriptions << {
              subscription_id: subscription.id,
              customer_name: "#{subscription.customer.first_name} #{subscription.customer.last_name}".strip,
              error: e.message
            }
            Rails.logger.error "Bulk complete failed for subscription #{subscription.id}: #{e.message}"
          end
        end

        # If any subscriptions failed, we could optionally rollback, but let's continue with partial success
      end

      if failed_subscriptions.any?
        render json: {
          success: false,
          message: "Partially completed. #{total_tasks_completed} tasks completed for #{subscriptions_processed} subscriptions. #{failed_subscriptions.count} subscriptions failed.",
          details: {
            total_tasks_completed: total_tasks_completed,
            processed: subscriptions_processed,
            failed: failed_subscriptions.count,
            failed_details: failed_subscriptions
          }
        }
      else
        render json: {
          success: true,
          message: "Successfully completed #{total_tasks_completed} daily tasks for #{subscriptions_processed} subscription(s)!",
          details: {
            total_tasks_completed: total_tasks_completed,
            subscriptions_processed: subscriptions_processed
          }
        }
      end

    rescue => e
      Rails.logger.error "Bulk complete error: #{e.message}"
      Rails.logger.error e.backtrace.join("\n")
      render json: {
        success: false,
        message: "Error completing subscriptions: #{e.message}"
      }, status: :internal_server_error
    end
  end

  private

  # { subscription_id => [Invoice, ...] } for the given subscriptions, in one query.
  # Invoice items reference the first task of each grouped product line, which covers
  # the usual case. When a customer has two subscriptions for the same product, the
  # second one's tasks are folded into that line without a direct link - so for a
  # subscription with invoiced tasks but no linked item, fall back to that customer's
  # invoices for the same month(s) that carry a delivery line for the same product.
  def subscription_invoices_for(ids)
    return {} if ids.empty?

    sql = <<~SQL
      SELECT invoices.*, mdt.subscription_id AS linked_subscription_id
      FROM invoices
      JOIN invoice_items ii ON ii.invoice_id = invoices.id
      JOIN milk_delivery_tasks mdt ON mdt.id = ii.milk_delivery_task_id
      WHERE mdt.subscription_id IN (:ids)
      UNION
      SELECT invoices.*, mdt.subscription_id AS linked_subscription_id
      FROM milk_delivery_tasks mdt
      JOIN invoices ON invoices.customer_id = mdt.customer_id
                   AND invoices.year = EXTRACT(YEAR FROM mdt.delivery_date)
                   AND invoices.month = EXTRACT(MONTH FROM mdt.delivery_date)
      WHERE mdt.subscription_id IN (:ids)
        AND mdt.invoiced = TRUE
        AND NOT EXISTS (
          SELECT 1 FROM invoice_items ii2
          JOIN milk_delivery_tasks t2 ON t2.id = ii2.milk_delivery_task_id
          WHERE t2.subscription_id = mdt.subscription_id
        )
        AND EXISTS (
          SELECT 1 FROM invoice_items ii3
          JOIN milk_delivery_tasks t3 ON t3.id = ii3.milk_delivery_task_id
          WHERE ii3.invoice_id = invoices.id AND t3.product_id = mdt.product_id
        )
    SQL

    Invoice.find_by_sql([sql, { ids: ids }])
           .group_by(&:linked_subscription_id)
           .transform_values { |invs| invs.sort_by { |inv| [inv.invoice_date || Date.new(1970), inv.id] } }
  end

  def set_subscription
    @subscription = MilkSubscription.includes(:customer, :product).find_by(id: params[:id])
    unless @subscription
      respond_to do |format|
        format.html { redirect_to admin_subscriptions_path, alert: 'Subscription not found.' }
        format.json { render json: { error: 'Subscription not found' }, status: :not_found }
      end
    end
  end

  def list_state_params
    params.permit(*LIST_STATE_PARAMS).to_h
  end

  def subscription_params
    params.require(:milk_subscription).permit(
      :customer_id, :product_id, :product_variant_id, :quantity, :unit, :start_date, :end_date,
      :delivery_time, :delivery_pattern, :specific_dates, :status,
      :is_active, :delivery_person_id
    )
  end

  # Variants for all active products, keyed by product_id, for the product-variant
  # picker on the new/edit subscription forms (JS shows/populates it once a product
  # is selected).
  def product_variants_lookup
    ProductVariant.joins(:product)
                   .where(products: { status: 'active' })
                   .ordered
                   .pluck(:product_id, :id, :weight, :unit, :selling_price)
                   .each_with_object(Hash.new { |h, k| h[k] = [] }) do |(product_id, id, weight, unit, price), lookup|
                     weight_label = weight.to_f.to_s.sub(/\.0$/, '')
                     lookup[product_id] << { id: id, label: "#{weight_label} #{unit}", price: price.to_f }
                   end
  end

  def filter_by_status(subscriptions)
    if params[:status].present?
      subscriptions.where(status: params[:status])
    else
      subscriptions
    end
  end

  def filter_by_date_range(subscriptions)
    if params[:start_date].present? && params[:end_date].present?
      start_date = Date.parse(params[:start_date])
      end_date = Date.parse(params[:end_date])
      subscriptions.for_date_range(start_date, end_date)
    else
      subscriptions
    end
  end

  # The month filter's date range, or nil when unset. Accepts "2026-12", or a bare month
  # number ("7", used by the sidebar link and old bookmarks) meaning the current year.
  # An invalid month raises rather than returning nil: complete_filtered uses this, and
  # silently dropping the filter would complete every month's tasks.
  def month_filter_range
    return if params[:month].blank?

    year, month = params[:month].to_s.match(/\A(?:(\d{4})-)?(\d{1,2})\z/)&.captures
    range_start = Date.new((year || Date.current.year).to_i, month.to_i, 1)
    range_start..range_start.end_of_month
  end

  def month_filter_value
    month_filter_range&.begin&.strftime('%Y-%m')
  end

  def month_filter_options
    (MONTH_FILTER_START_YEAR..Date.current.year).flat_map do |year|
      (1..12).map { |month| ["#{Date::MONTHNAMES[month]} #{year}", format('%d-%02d', year, month)] }
    end
  end

  def filter_by_month(subscriptions)
    if (range = month_filter_range)
      # Range comparison on delivery_date can use the existing index; EXTRACT() on the
      # column cannot. Subquery avoids the joins(...).distinct row-multiplication (a
      # subscription with N tasks in the month produced N duplicate joined rows before).
      subscriptions.where(
        id: MilkDeliveryTask.where(delivery_date: range).select(:subscription_id)
      )
    else
      subscriptions
    end
  end

  def filter_by_customer(subscriptions)
    if params[:customer_id].present?
      subscriptions.where(customer_id: params[:customer_id])
    else
      subscriptions
    end
  end

  def filter_by_delivery_person(subscriptions)
    if params[:delivery_person_id].present?
      tasks = MilkDeliveryTask.where(delivery_person_id: params[:delivery_person_id])
      # With a month filter too, the same task must match both, so a subscription only
      # shows when this delivery person delivers it in that month (matches the invoice
      # "Customers by Delivery Person" list).
      if (range = month_filter_range)
        tasks = tasks.where(delivery_date: range)
      end
      subscriptions.where(id: tasks.select(:subscription_id))
    else
      subscriptions
    end
  end

  def calculate_subscription_stats
    total = MilkSubscription.count
    active = MilkSubscription.where(status: 'active').count
    paused = MilkSubscription.where(status: 'paused').count
    expired = MilkSubscription.where(status: 'expired').count

    today_deliveries = MilkDeliveryTask.for_today.count
    pending_today = MilkDeliveryTask.for_today.pending.count

    # Delivery person statistics
    total_delivery_people = DeliveryPerson.where(status: true).count
    # Count delivery people who have tasks assigned (pending or assigned status)
    assigned_delivery_people = MilkDeliveryTask
      .joins(:delivery_person)
      .where(status: ['pending', 'assigned'])
      .where(delivery_people: { status: true })
      .select(:delivery_person_id)
      .distinct
      .count

    {
      total: total,
      active: active,
      paused: paused,
      expired: expired,
      today_deliveries: today_deliveries,
      pending_today: pending_today,
      total_delivery_people: total_delivery_people,
      assigned_delivery_people: assigned_delivery_people
    }
  end

  # Builds everything #index needs from the DB. The four queries below don't depend
  # on each other, so they're all started at once with load_async/async_* and run in
  # parallel on the async query executor (config/application.rb) - on the cross-region
  # DB that's one round trip of wall time instead of four.
  def build_index_page_data
    filtered = filtered_subscriptions_scope

    # Ordered by the customer's row number; id breaks ties so the page-rows query and
    # the page_ids subquery below always agree on which 10 rows are on this page.
    page = filtered.order(Arel.sql('customers.row_number ASC NULLS LAST'), created_at: :desc, id: :desc)
                   .page(params[:page]).per(PER_PAGE)

    # eager_load (all belongs_to) folds customer/product/delivery_person into the page
    # query. (:delivery_person is MilkSubscription's own belongs_to, not the one nested
    # under milk_delivery_tasks - task counts come from task_rows below.)
    rows = page.eager_load(:customer, :product, :delivery_person).load_async

    # Status breakdown, task count and average quantity per row from one GROUP BY
    # (subscription_id, status), instead of subscription_summary/current_average_quantity
    # per row (6+ queries per row - the original ~95-query, ~10s page loads).
    task_rows = MilkDeliveryTask.where(subscription_id: page.select(:id))
                                .group(:subscription_id, :status)
                                .async_pluck(:subscription_id, :status, Arel.sql('COUNT(*)'), Arel.sql('COALESCE(SUM(quantity), 0)'))

    stats = filtered_subscription_stats_async(filtered)

    task_status_counts = Hash.new { |h, k| h[k] = Hash.new(0) }
    task_counts = Hash.new(0)
    quantity_sums = Hash.new(0.0)
    task_rows.value.each do |subscription_id, status, count, quantity_sum|
      task_status_counts[subscription_id][status] = count
      task_counts[subscription_id] += count
      quantity_sums[subscription_id] += quantity_sum.to_f
    end

    records = rows.to_a
    summaries = records.each_with_object({}) do |subscription, hash|
      counts = task_status_counts[subscription.id]
      total = task_counts[subscription.id]
      completed = counts['completed']
      current_average_quantity = total.positive? ? (quantity_sums[subscription.id] / total).round(2) : subscription.quantity
      hash[subscription.id] = {
        total_deliveries: total,
        completed: completed,
        pending: counts['pending'],
        paused: counts['paused'],
        completion_rate: total.zero? ? 0 : (completed.to_f / total * 100).round(2),
        current_average_quantity: current_average_quantity,
        has_quantity_changes: total.positive? && current_average_quantity != subscription.quantity,
        daily_tasks_status: (counts['pending'] + counts['assigned']).zero? ? 'Ct' : 'PD'
      }
    end

    {
      rows: records,
      offset: page.offset_value,
      stats: stats.call,
      summaries: summaries,
      # Plain hash (no default proc) - the view does [id] || 0.
      task_counts: task_counts.to_h
    }
  end

  # Starts the stats queries and returns a lambda that waits for them and builds the
  # stats hash, so the caller can fire other queries in between.
  def filtered_subscription_stats_async(filtered_subscriptions)
    # Subquery instead of a separate .pluck(:id) round trip.
    subscription_ids = filtered_subscriptions.select(:id)

    # Single GROUP BY replaces 4 separate COUNT queries
    status_counts = filtered_subscriptions.group(:status).async_count

    # Today's deliveries, pending-today and distinct active delivery people with
    # pending/assigned tasks, all from one query.
    today = MilkDeliveryTask.connection.quote(Date.current)
    task_stats = MilkDeliveryTask
      .left_joins(:delivery_person)
      .where(subscription_id: subscription_ids)
      .where("milk_delivery_tasks.delivery_date = #{today} OR milk_delivery_tasks.status IN ('pending', 'assigned')")
      .async_pick(
        Arel.sql("COUNT(*) FILTER (WHERE milk_delivery_tasks.delivery_date = #{today})"),
        Arel.sql("COUNT(*) FILTER (WHERE milk_delivery_tasks.delivery_date = #{today} AND milk_delivery_tasks.status = 'pending')"),
        Arel.sql("COUNT(DISTINCT milk_delivery_tasks.delivery_person_id) FILTER (WHERE milk_delivery_tasks.status IN ('pending', 'assigned') AND delivery_people.status = TRUE)")
      )

    # Total delivery people remains global
    total_delivery_people = LOCAL_CACHE.fetch('admin_subscriptions_active_delivery_people_count', 5.minutes) { DeliveryPerson.where(status: true).count }

    lambda do
      counts = status_counts.value
      today_deliveries, pending_today, assigned_delivery_people = task_stats.value.map(&:to_i)
      {
        total: counts.values.sum,
        active: counts['active'].to_i,
        paused: counts['paused'].to_i,
        expired: counts['expired'].to_i,
        today_deliveries: today_deliveries,
        pending_today: pending_today,
        total_delivery_people: total_delivery_people,
        assigned_delivery_people: assigned_delivery_people
      }
    end
  end

  def generate_delivery_tasks_for_subscription(subscription)
    return 0 unless subscription.persisted?

    # Delete existing tasks if any. delete_all instead of destroy_all - no destroy
    # callbacks/dependent associations on MilkDeliveryTask, so a single bulk DELETE is
    # safe and avoids the per-row destroy loop.
    subscription.milk_delivery_tasks.delete_all

    delivery_dates = calculate_delivery_dates(subscription)
    tasks_created = 0

    delivery_dates.each do |date|
      task = subscription.milk_delivery_tasks.create!(
        customer: subscription.customer,
        product: subscription.product,
        quantity: subscription.quantity,
        unit: subscription.unit,
        delivery_date: date,
        status: 'pending',
        delivery_person: subscription.delivery_person
      )

      tasks_created += 1 if task.persisted?
    end

    tasks_created
  end

  def calculate_delivery_dates(subscription)
    dates = []
    start_date = subscription.start_date
    end_date = subscription.end_date

    case subscription.delivery_pattern
    when 'daily'
      current_date = start_date
      while current_date <= end_date
        dates << current_date
        current_date += 1.day
      end
    when 'alternate'
      current_date = start_date
      while current_date <= end_date
        dates << current_date
        current_date += 2.days
      end
    when 'specific_dates'
      if subscription.specific_dates.present?
        specific_dates = JSON.parse(subscription.specific_dates)
        specific_dates.each do |date_str|
          date = Date.parse(date_str)
          dates << date if date >= start_date && date <= end_date
        end
      end
    end

    dates.sort
  end

  # The list's filtered subscriptions (status/date range/month/customer/delivery person).
  def filtered_subscriptions_scope
    filtered = MilkSubscription.joins(:customer)
    filtered = filter_by_status(filtered)
    filtered = filter_by_date_range(filtered)
    filtered = filter_by_month(filtered)
    filtered = filter_by_customer(filtered)
    filtered = filter_by_delivery_person(filtered)
    filter_by_search(filtered)
  end

  # Free-text search on customer name/mobile/email, product name or subscription ID.
  # Callers already joins(:customer); product goes through a subquery.
  def filter_by_search(subscriptions)
    term = params[:search].to_s.strip
    return subscriptions if term.blank?

    like = "%#{ActiveRecord::Base.sanitize_sql_like(term)}%"
    conditions = ["CONCAT_WS(' ', customers.first_name, customers.last_name) ILIKE :t",
                  'customers.mobile ILIKE :t', 'customers.email ILIKE :t',
                  'milk_subscriptions.product_id IN (SELECT id FROM products WHERE name ILIKE :t)']
    conditions << 'milk_subscriptions.id = :id' if term.match?(/\A\d+\z/)
    subscriptions.where(conditions.join(' OR '), t: like, id: term.to_i)
  end

  # Pending/assigned tasks of the filtered subscriptions. With a month and/or delivery
  # person filter, only that month's / that person's tasks, so completing a filtered
  # view doesn't touch other months or other delivery people's tasks.
  def complete_filtered_scope
    tasks = MilkDeliveryTask.where(status: %w[pending assigned], subscription_id: filtered_subscriptions_scope.select(:id))
    if (range = month_filter_range)
      tasks = tasks.where(delivery_date: range)
    end
    tasks = tasks.where(delivery_person_id: params[:delivery_person_id]) if params[:delivery_person_id].present?
    tasks
  end

  def complete_till_today_range
    Date.current.beginning_of_month..Date.current
  end

  def complete_till_today_scope
    MilkDeliveryTask.where(status: %w[pending assigned], delivery_date: complete_till_today_range)
  end

  def check_sidebar_permission
    return if action_name == 'daily_tasks' # Allow daily_tasks without sidebar permission check
    unless current_user && current_user.has_sidebar_permission?('subscriptions')
      respond_to do |format|
        format.html { redirect_to admin_dashboard_path, alert: 'You do not have permission to access this page.' }
        format.json { render json: { error: 'Permission denied' }, status: :forbidden }
        format.any { head :forbidden } # csv/pdf export
      end
    end
  end

  def update_delivery_tasks_for_subscription(subscription, new_delivery_person_id)
    # Update ALL delivery tasks for this subscription (including completed ones)
    all_tasks = subscription.milk_delivery_tasks

    updated_tasks_count = 0
    updated_formats_count = 0

    MilkDeliveryTask.transaction do
      # Update ALL delivery tasks for this subscription
      # (one UPDATE; rows already on that delivery person are left alone)
      person_id = new_delivery_person_id.presence
      updated_tasks_count = all_tasks.count
      changing = person_id ? all_tasks.where.not(delivery_person_id: person_id).or(all_tasks.where(delivery_person_id: nil)) : all_tasks.where.not(delivery_person_id: nil)
      changing.update_all(delivery_person_id: person_id, updated_at: Time.current)

      # Update CustomerFormat records for this customer and product combination
      if defined?(CustomerFormat)
        customer_formats = CustomerFormat.where(
          customer: subscription.customer,
          product: subscription.product
        )

        customer_formats.find_each do |format|
          if new_delivery_person_id.present?
            format.update!(delivery_person_id: new_delivery_person_id)
          else
            format.update!(delivery_person_id: nil)
          end
          updated_formats_count += 1
        end
      end
    end

    Rails.logger.info "Updated #{updated_tasks_count} delivery tasks (all tasks) and #{updated_formats_count} customer formats for subscription #{subscription.id}"
    { tasks: updated_tasks_count, formats: updated_formats_count }
  rescue => e
    Rails.logger.error "Failed to update delivery tasks for subscription #{subscription.id}: #{e.message}"
    raise e
  end
end