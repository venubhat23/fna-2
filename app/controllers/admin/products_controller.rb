class Admin::ProductsController < Admin::ApplicationController
  include LocationHelper
  include Admin::TableExport

  # See lib/local_ttl_cache.rb - Rails.cache is Solid Cache here (same remote Postgres
  # as the primary DB), so a Rails.cache "hit" still pays a network round trip. This
  # in-process cache turns the category dropdown lookup below into a hash read.
  FILTER_LOCAL_CACHE = LocalTtlCache.new

  before_action :set_product, only: [:show, :edit, :update, :destroy, :delete_preview, :toggle_status, :detail]
  before_action :authenticate_user!

  def index
    @products = Product.includes(:category, :product_variants, image_attachment: :blob, additional_images_attachments: :blob)

    if params[:search].present?
      @products = @products.search(params[:search])
    end

    if params[:product_id].present?
      @products = @products.where(id: params[:product_id])
    end

    if params[:category_id].present?
      @products = @products.by_category(params[:category_id])
    end

    if params[:status].present?
      @products = @products.where(status: params[:status])
    end

    if params[:stock_status].present?
      case params[:stock_status]
      when 'in_stock'
        @products = @products.in_stock
      when 'out_of_stock'
        @products = @products.out_of_stock
      end
    end

    @product_stats = product_stats(@products)
    @products = @products.recent.page(params[:page]).per(20)
    @selected_product = @products.first if params[:product_id].present?
    load_categories
  end

  # GET /admin/products/export(.csv|.pdf) - every product matching the index filters
  def export
    products = Product.includes(:category, :product_variants)
    products = products.search(params[:search]) if params[:search].present?
    products = products.where(id: params[:product_id]) if params[:product_id].present?
    products = products.by_category(params[:category_id]) if params[:category_id].present?
    products = products.where(status: params[:status]) if params[:status].present?
    case params[:stock_status]
    when 'in_stock' then products = products.in_stock
    when 'out_of_stock' then products = products.out_of_stock
    end

    money = ->(v) { v.present? ? format('%.2f', v) : nil }
    rows = products.recent.map do |product|
      [
        product.id,
        product.name,
        product.sku,
        product.category&.name,
        money.call(product.original_price || product.price),
        money.call(product.selling_price),
        money.call(product.effective_buying_price),
        product.gst_enabled ? "#{product.gst_percentage.to_f.to_s.sub(/\.0$/, '')}%" : 'No',
        product.stock.to_i,
        product.product_variants.size,
        product.status.to_s.humanize
      ]
    end

    category_name = params[:category_id].present? ? Category.find_by(id: params[:category_id])&.name : nil
    render_table_export(
      title: 'Products',
      filename: 'products',
      subtitle: export_filter_summary(search: 'Search', status: 'Status', stock_status: 'Stock')
                  .then { |s| category_name ? "#{s} · Category: #{category_name}" : s },
      headers: ['ID', 'Name', 'SKU', 'Category', 'MRP (₹)', 'Selling (₹)', 'Cost (₹)', 'GST', 'Stock', 'Variants', 'Status'],
      rows: rows
    )
  end

  # JSON for the Select2 search box on the index page. Searches every status, because the
  # catalog below it lists inactive and draft products too.
  def search
    term = params[:q].to_s.strip
    return render(json: []) if term.blank?

    pattern = "%#{Product.sanitize_sql_like(term)}%"
    products = Product.includes(:category, image_attachment: :blob)
                      .where('products.name ILIKE :pattern OR products.sku ILIKE :pattern', pattern: pattern)
                      .order(:name)
                      .limit(20)
    products = products.by_category(params[:category_id]) if params[:category_id].present?

    render json: products.map { |product|
      {
        id: product.id,
        text: product.name,
        sku: product.sku,
        category: product.category&.name,
        price: product.formatted_selling_price,
        status: product.status,
        image_url: product.main_image_url(width: 60, height: 60)
      }
    }
  end

  def show
    @delivery_rules = @product.delivery_rules.includes(:product)
  end

  def new
    @product = Product.new

    # Set category if provided in params
    if params[:category_id].present?
      category = Category.find_by(id: params[:category_id])
      @product.category_id = category.id if category
    end

    @product.delivery_rules.build(rule_type: 'everywhere') # Default rule
    load_categories
  end

  def create
    # Process delivery rule location data before creating product
    process_params_delivery_rule_data

    @product = Product.new(product_params)
    if @product.save
      # Handle Cloudinary uploads
      handle_cloudinary_uploads if params[:product][:cloudinary_images].present?
      redirect_to admin_product_path(@product), notice: 'Product was successfully created.'
    else
      load_categories
      render :new, status: :unprocessable_entity
    end
  end

  def edit
    load_categories
    @existing_rule = @product.delivery_rules.first
  end

  def update
    # Handle image removal before updating
    handle_image_removal if params[:remove_images].present?

    # Process delivery rule location data before updating
    process_params_delivery_rule_data

    # Store vendor purchase ID for stock batch linking before updating
    vendor_purchase_id = params[:vendor_purchase_id].presence

    if @product.update(product_params)
      # Clean up variants if multi-quantity was disabled
      @product.product_variants.destroy_all unless @product.has_multiple_quantities?

      # Handle Cloudinary uploads
      handle_cloudinary_uploads if params[:product][:cloudinary_images].present?

      # Link stock changes to vendor purchase if provided
      handle_stock_vendor_purchase_linking(vendor_purchase_id) if vendor_purchase_id && @product.saved_change_to_stock?

      # Handle main image reordering after update
      handle_main_image_setting if params[:main_image_id].present?

      redirect_to admin_product_path(@product), notice: 'Product was successfully updated.'
    else
      load_categories
      render :edit, status: :unprocessable_entity
    end
  end

  # Deletes the product and its associated records (see ProductDeletion). The delete
  # popup shows the counts from delete_preview first and the user confirms them.
  def destroy
    name = @product.name
    result = ProductDeletion.new(@product).delete!
    removed = result.except(:invoice_items).select { |_, n| n.to_i.positive? }
                    .map { |key, n| "#{n} #{key.to_s.humanize.downcase}" }
    message = "Product #{name} deleted."
    message += " Also removed: #{removed.join(', ')}." if removed.any?
    message += " #{result[:invoice_items]} invoice items kept and unlinked." if result[:invoice_items].to_i.positive?
    redirect_to admin_products_path, notice: message, status: :see_other
  rescue => e
    Rails.logger.error "Failed to delete product #{@product&.id}: #{e.message}"
    redirect_to admin_products_path, alert: "Failed to delete product: #{e.message}", status: :see_other
  end

  # GET /admin/products/:id/delete_preview - associated record counts for the delete popup.
  def delete_preview
    render json: { id: @product.id, name: @product.name, records: ProductDeletion.new(@product).summary }
  end

  def toggle_status
    new_status = case @product.status
                 when 'active'
                   'inactive'
                 when 'inactive'
                   'active'
                 else
                   'active'
                 end

    ok = @product.update(status: new_status)
    if ok
      message = @product.active? ? "\"#{@product.name}\" activated" : "\"#{@product.name}\" paused (inactive)"
    else
      message = "Could not change status: #{@product.errors.full_messages.to_sentence}"
    end

    respond_to do |format|
      format.json { render json: { status: @product.status, message: message } }
      format.html { redirect_back fallback_location: admin_products_path, (ok ? :notice : :alert) => message }
    end
  end

  def detail
    # Comprehensive product detail page with all e-commerce features
    @related_products = Product.where(category: @product.category).where.not(id: @product.id).limit(4)

    # Real reviews from database
    @reviews = @product.approved_reviews.recent.limit(10)
    @review_summary = {
      average_rating: @product.average_rating,
      total_reviews: @product.total_reviews,
      distribution: @product.review_percentage_distribution
    }

    # Initialize new review for the form
    @new_review = @product.product_reviews.build

    # Price tracking data for all products
    @all_products_with_prices = Product.active
      .where.not(today_price: nil)
      .select(:id, :name, :price, :today_price, :yesterday_price, :price_change_percentage, :last_price_update, :price_history)
      .limit(10)
      .order(:name)

    # Market overview statistics
    @market_stats = calculate_market_stats

    @specifications = get_product_specifications
    render layout: 'application'
  end

  def bulk_action
    case params[:bulk_action]
    when 'activate'
      Product.where(id: params[:product_ids]).update_all(status: 'active')
      message = 'Products activated successfully'
    when 'deactivate'
      Product.where(id: params[:product_ids]).update_all(status: 'inactive')
      message = 'Products deactivated successfully'
    when 'delete'
      Product.where(id: params[:product_ids]).destroy_all
      message = 'Products deleted successfully'
    else
      message = 'Invalid action'
    end

    redirect_to admin_products_path, notice: message
  end

  def products_chart
    # Get all products with price tracking
    @products_with_prices = Product.active
      .where.not(today_price: nil)
      .includes(:category)
      .order(:name)

    # Calculate market statistics
    @market_stats = calculate_market_stats

    render layout: 'application'
  end

  # Cloudinary upload action - MUST be public
  def upload_cloudinary_image
    respond_to do |format|
      if params[:image].present?
        begin
          Rails.logger.info "🔄 Starting Cloudinary upload for file: #{params[:image].original_filename}"
          Rails.logger.info "📁 File size: #{params[:image].size} bytes"
          Rails.logger.info "🎯 Content type: #{params[:image].content_type}"

          # Upload to Cloudinary
          result = Cloudinary::Uploader.upload(
            params[:image].tempfile,
            folder: 'products',
            public_id: "product-temp-#{SecureRandom.hex(8)}",
            overwrite: true,
            resource_type: :auto,
            transformation: [
              { width: 1200, height: 1200, crop: :limit, quality: :auto, fetch_format: :auto }
            ]
          )

          Rails.logger.info "✅ Cloudinary upload successful: #{result['public_id']}"

          format.json {
            render json: {
              success: true,
              public_id: result['public_id'],
              url: result['secure_url'],
              thumbnail_url: Cloudinary::Utils.cloudinary_url(result['public_id'], width: 300, height: 300, crop: :fill)
            }
          }
        rescue => e
          Rails.logger.error "❌ Cloudinary upload failed: #{e.message}"
          Rails.logger.error "📋 Error class: #{e.class.name}"
          Rails.logger.error "🔍 Backtrace: #{e.backtrace.first(3).join(' | ')}"

          format.json {
            render json: {
              success: false,
              error: "Upload failed: #{e.message}",
              error_class: e.class.name
            }, status: :unprocessable_entity
          }
        end
      else
        Rails.logger.warn "⚠️ No image provided in upload request"
        format.json {
          render json: {
            success: false,
            error: "No image provided"
          }, status: :bad_request
        }
      end
    end
  end

  private

  # Index stat cards, counted across every page of the filtered list in one query. Stock
  # matches the table's Stock column: variant totals for multi-quantity products, otherwise
  # products.stock.
  def product_stats(products)
    stock = <<~SQL.squish
      CASE WHEN products.has_multiple_quantities
        THEN COALESCE((SELECT SUM(pv.available_stock) FROM product_variants pv WHERE pv.product_id = products.id), 0)
        ELSE COALESCE(products.stock, 0)
      END
    SQL

    active, in_stock, low_stock = Product.where(id: products.select(:id)).pick(
      Arel.sql("COUNT(*) FILTER (WHERE products.status = 'active')"),
      Arel.sql("COUNT(*) FILTER (WHERE #{stock} > 0)"),
      Arel.sql("COUNT(*) FILTER (WHERE #{stock} BETWEEN 1 AND 10)")
    )

    { active: active, in_stock: in_stock, low_stock: low_stock }
  end

  def handle_stock_vendor_purchase_linking(vendor_purchase_id)
    return unless vendor_purchase_id

    begin
      vendor_purchase = VendorPurchase.find(vendor_purchase_id)

      # Find the most recent stock batch for this product
      latest_batch = @product.stock_batches.by_fifo.last

      # Update the stock batch to link to the vendor purchase
      if latest_batch && latest_batch.vendor_purchase_id.nil?
        latest_batch.update!(
          vendor_purchase: vendor_purchase,
          vendor: vendor_purchase.vendor
        )

        Rails.logger.info "Linked stock batch #{latest_batch.id} to vendor purchase #{vendor_purchase.purchase_number}"
      end
    rescue ActiveRecord::RecordNotFound
      Rails.logger.warn "Vendor purchase #{vendor_purchase_id} not found for stock linking"
    rescue => e
      Rails.logger.error "Failed to link stock to vendor purchase: #{e.message}"
    end
  end

  def process_params_delivery_rule_data
    return unless params[:product] && params[:product][:delivery_rules_attributes]

    params[:product][:delivery_rules_attributes].each do |index, rule_attrs|
      next unless rule_attrs

      rule_type = rule_attrs[:rule_type]

      # Handle legacy 'all' rule type for backward compatibility
      if rule_type == 'all'
        rule_attrs[:rule_type] = 'everywhere'
        rule_type = 'everywhere'
      end

      case rule_type
      when 'state'
        if rule_attrs[:location_data_states].present?
          location_data = rule_attrs[:location_data_states].reject(&:blank?)
          rule_attrs[:location_data] = location_data.to_json
        end
      when 'city'
        if rule_attrs[:location_data_cities].present?
          location_data = rule_attrs[:location_data_cities].reject(&:blank?)
          rule_attrs[:location_data] = location_data.to_json
        end
      when 'pincode'
        if rule_attrs[:location_data_pincodes].present?
          pincodes = rule_attrs[:location_data_pincodes].split(',').map(&:strip).reject(&:blank?)
          rule_attrs[:location_data] = pincodes.to_json
        end
      when 'everywhere'
        rule_attrs[:location_data] = '[]'
      end

      # Clean up the temporary parameters BEFORE they get to the model
      rule_attrs.delete(:location_data_states)
      rule_attrs.delete(:location_data_cities)
      rule_attrs.delete(:location_data_pincodes)
    end
  end

  def set_product
    @product = Product.includes(:product_variants).find(params[:id])
  end

  # Cached: this category dropdown doesn't change per-request, but was reloaded from
  # the DB on every index/new/edit/failed-save render.
  def load_categories
    @categories = FILTER_LOCAL_CACHE.fetch('admin_products_categories', 10.minutes) do
      Category.active.ordered.to_a
    end
  end

  def calculate_market_stats
    products_with_prices = Product.active.where.not(today_price: nil, yesterday_price: nil)

    # Single aggregate query replaces the .empty? check + 3 separate FILTER counts +
    # a redundant total count + a separate average query (6 round trips -> 1).
    price_increases, price_decreases, price_stable, avg_change = products_with_prices.pluck(
      Arel.sql("COUNT(*) FILTER (WHERE price_change_percentage > 0)"),
      Arel.sql("COUNT(*) FILTER (WHERE price_change_percentage < 0)"),
      Arel.sql("COUNT(*) FILTER (WHERE price_change_percentage = 0)"),
      Arel.sql("COALESCE(AVG(price_change_percentage), 0)")
    ).first

    total_products = price_increases + price_decreases + price_stable
    return {} if total_products.zero?

    avg_change = avg_change.round(2)

    biggest_gainer = products_with_prices.order(price_change_percentage: :desc).first
    biggest_loser = products_with_prices.order(price_change_percentage: :asc).first

    {
      total_products: total_products,
      price_increases: price_increases,
      price_decreases: price_decreases,
      price_stable: price_stable,
      avg_change: avg_change,
      biggest_gainer: biggest_gainer,
      biggest_loser: biggest_loser,
      market_trend: avg_change > 0 ? 'bullish' : (avg_change < 0 ? 'bearish' : 'stable')
    }
  end

  def handle_image_removal
    return unless params[:remove_images].present?

    image_ids_to_remove = params[:remove_images].map(&:to_i)

    # Handle main image removal
    if @product.image.attached? && image_ids_to_remove.include?(@product.image.id)
      Rails.logger.info "Removing main image: #{@product.image.filename}"
      @product.image.purge
    end

    # Handle additional images removal
    images_to_remove = @product.additional_images.where(id: image_ids_to_remove)
    images_to_remove.each do |image|
      Rails.logger.info "Removing additional image: #{image.filename}"
      image.purge
    end

    Rails.logger.info "Removed #{images_to_remove.count} additional images from product #{@product.id}"
  end

  def handle_main_image_setting
    return unless params[:main_image_id].present?

    main_image_id = params[:main_image_id].to_i

    # Check if it's currently an additional image
    main_image = @product.additional_images.find_by(id: main_image_id)
    return unless main_image

    # Move the selected image from additional_images to main image
    current_main = @product.image if @product.image.attached?

    # Detach from additional images
    @product.additional_images.detach(main_image.blob)

    # If there was a main image, move it to additional images
    if current_main
      @product.additional_images.attach(current_main.blob)
      @product.image.detach
    end

    # Set as main image
    @product.image.attach(main_image.blob)

    Rails.logger.info "Set image #{main_image_id} as main image for product #{@product.id}"
  end

  def get_product_specifications
    if @product.name.downcase.include?('iphone')
      {
        'Display' => '6.7-inch Super Retina XDR display with ProMotion technology',
        'Chip' => 'A17 Pro chip with 6-core GPU',
        'Camera System' => '48MP Main | 12MP Ultra Wide | 12MP Telephoto with 5x optical zoom',
        'Video' => '4K Dolby Vision recording up to 60 fps',
        'Battery' => 'Up to 29 hours video playback',
        'Storage Options' => '256GB, 512GB, 1TB',
        'Operating System' => 'iOS 17',
        'Connectivity' => '5G, Wi-Fi 6E, Bluetooth 5.3',
        'Materials' => 'Titanium design with textured matte glass back',
        'Water Resistance' => 'IP68 (maximum depth of 6 meters up to 30 minutes)',
        'Face ID' => 'Enabled by TrueDepth camera for secure authentication',
        'Action Button' => 'Customizable Action Button for quick shortcuts'
      }
    else
      {
        'Brand' => @product.category&.name || 'Premium Brand',
        'Model' => @product.name,
        'Weight' => @product.weight || 'Not specified',
        'Dimensions' => @product.dimensions || 'Not specified',
        'Warranty' => '1 Year Manufacturer Warranty',
        'In the Box' => 'Product, User Manual, Warranty Card',
        'Country of Origin' => 'Made in India',
        'Material' => 'Premium Quality Materials'
      }
    end
  end

  def process_delivery_rule_location_data
    return unless params[:product] && params[:product][:delivery_rules_attributes]

    params[:product][:delivery_rules_attributes].each do |index, rule_attrs|
      next unless rule_attrs

      rule_type = rule_attrs[:rule_type]

      # Handle legacy 'all' rule type for backward compatibility
      if rule_type == 'all'
        rule_attrs[:rule_type] = 'everywhere'
        rule_type = 'everywhere'
      end

      case rule_type
      when 'state'
        if rule_attrs[:location_data_states].present?
          location_data = rule_attrs[:location_data_states].reject(&:blank?)
          rule_attrs[:location_data] = location_data.to_json
        end
      when 'city'
        if rule_attrs[:location_data_cities].present?
          location_data = rule_attrs[:location_data_cities].reject(&:blank?)
          rule_attrs[:location_data] = location_data.to_json
        end
      when 'pincode'
        if rule_attrs[:location_data_pincodes].present?
          pincodes = rule_attrs[:location_data_pincodes].split(',').map(&:strip).reject(&:blank?)
          rule_attrs[:location_data] = pincodes.to_json
        end
      when 'everywhere'
        rule_attrs[:location_data] = '[]'
      end

      # Clean up the temporary parameters
      rule_attrs.delete(:location_data_states)
      rule_attrs.delete(:location_data_cities)
      rule_attrs.delete(:location_data_pincodes)
    end
  end

  def product_params
    params.require(:product).permit(
      :name, :description, :category_id, :price, :discount_price, :stock, :initial_stock,
      :status, :sku, :weight, :dimensions, :meta_title, :meta_description, :tags,
      :buying_price, :discount_type, :discount_value, :original_price, :discount_amount, :is_discounted,
      :product_type, :unit_type, :is_subscription_enabled, :has_multiple_quantities,
      :is_occasional_product, :occasional_start_date, :occasional_end_date, :occasional_description, :occasional_auto_hide,
      :occasional_schedule_type, :occasional_recurring_from_day, :occasional_recurring_from_time,
      :occasional_recurring_to_day, :occasional_recurring_to_time,
      :image_url, :additional_images_urls,
      # GST Configuration Parameters
      :gst_enabled, :gst_percentage, :cgst_percentage, :sgst_percentage, :igst_percentage,
      :gst_amount, :cgst_amount, :sgst_amount, :igst_amount, :final_amount_with_gst, :base_price_excluding_gst,
      :image,
      additional_images: [],
      remove_images: [],
      cloudinary_images: [],
      delivery_rules_attributes: [
        :id, :rule_type, :location_data, :is_excluded, :delivery_days, :delivery_charge, :_destroy,
        :location_data_pincodes, { location_data_states: [] }, { location_data_cities: [] }
      ],
      product_variants_attributes: [
        :id, :weight, :unit, :buying_price, :selling_price,
        :discount_enabled, :discount_type, :discount_value, :discount_amount,
        :available_stock, :is_default, :display_order,
        :gst_percentage, :gst_amount, :final_price_with_gst, :_destroy
      ]
    )
  end

  private

  def handle_cloudinary_uploads
    return unless params[:product][:cloudinary_images].is_a?(Array)

    uploaded_images = []

    params[:product][:cloudinary_images].each_with_index do |image_file, index|
      next unless image_file.respond_to?(:tempfile) || image_file.respond_to?(:read)

      begin
        result = Cloudinary::Uploader.upload(
          image_file.tempfile || image_file,
          folder: 'products',
          public_id: "product-#{@product.id}-#{index}-#{SecureRandom.hex(4)}",
          overwrite: true,
          resource_type: :auto,
          transformation: [
            { width: 1200, height: 1200, crop: :limit, quality: :auto, fetch_format: :auto }
          ]
        )

        uploaded_images << result['public_id']

        # Set first image as main image
        if index == 0 && @product.image_url.blank?
          @product.update_column(:image_url, result['public_id'])
        end
      rescue => e
        Rails.logger.error "Cloudinary upload failed: #{e.message}"
      end
    end

    # Add additional images to existing array
    if uploaded_images.any?
      if uploaded_images.length > 1
        additional_images = uploaded_images[1..-1] # Skip first image (main)
        current_additional = @product.additional_cloudinary_images
        @product.update_column(:additional_images_urls, (current_additional + additional_images).to_json)
      end
    end
  end
end