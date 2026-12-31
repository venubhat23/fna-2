# Shows how a discounted price was reached (original price, ₹ and % off, price
# after discount) on the booking page and on every invoice template. Everything is
# built with tag helpers, not partials, so the PDF templates can use it too.
module PriceDiscountHelper
  # original / net are GST-inclusive prices per unit.
  PriceDiscount = Struct.new(:original, :net, :quantity) do
    def original_total = (original * quantity).round(2)
    def net_total = (net * quantity).round(2)
    def amount = (original_total - net_total).round(2)
    def percent = original.positive? ? ((original - net) * 100 / original).round(2) : 0
  end

  # nil when nothing was taken off.
  def price_discount(original, net, quantity)
    original = original.to_d
    net = net.to_d.round(2)
    return nil unless quantity.to_d.positive? && original.round(2) > net

    PriceDiscount.new(original, net, quantity.to_d)
  end

  # What a booking line cost once its share of the booking's discount is taken off.
  def booking_item_discount(booking, item)
    return nil unless booking.discount_amount.to_f.positive?

    price_discount(item.price, booking.invoice_unit_price_for(item), item.quantity)
  end

  # { invoice line => PriceDiscount } for the lines sold below their original price.
  # Invoices raised before the original price was stored on the line get it from
  # their booking, as long as the line still has the price the booking gave it.
  def invoice_discounts(invoice, items)
    discounts = {}.compare_by_identity
    from_booking = []

    items.each do |item|
      if item.respond_to?(:line_discount?) && item.line_discount?
        discounts[item] = price_discount(item.list_unit_price, item.unit_price, item.quantity)
      elsif item.is_a?(InvoiceItem) && item.product_id && item.description.to_s.include?('Booking #')
        from_booking << item
      end
    end

    booking = invoice.related_booking if from_booking.any? && invoice.respond_to?(:related_booking)
    if booking && booking.discount_amount.to_f.positive?
      from_booking.each do |item|
        next unless item.description.include?(booking.booking_number.to_s)

        line = booking.booking_items.find do |bi|
          bi.product_id == item.product_id && booking.invoice_unit_price_for(bi).round(2) == item.unit_price.to_f.round(2)
        end
        discounts[item] = price_discount(line.price, item.unit_price, item.quantity) if line
      end
    end

    discounts.compact
  end

  def rupees(amount)
    "₹#{number_with_delimiter(format('%.2f', amount.to_f))}"
  end

  # 23.75 => "23.75%", 10.0 => "10%"
  def percent_label(percent)
    "#{number_with_precision(percent, precision: 2, strip_insignificant_zeros: true)}%"
  end

  def struck_price(amount)
    content_tag(:span, rupees(amount), style: 'text-decoration: line-through; color: #6b7280;')
  end

  # Under the product name on an invoice: "Price ₹459.00 ₹350.00 (₹109.00 off, 23.75%)"
  def invoice_line_discount_tag(discount)
    return unless discount

    content_tag(:span, class: 'description', style: 'display: block; color: #047857;') do
      safe_join(['Price ', struck_price(discount.original), ' ', content_tag(:strong, rupees(discount.net)),
                 " (#{rupees(discount.original - discount.net)} off, #{percent_label(discount.percent)})"])
    end
  end

  # Rows for the invoice's totals column: original price, discount, price after discount.
  # total is what the invoice charges, so original - discount always equals it.
  def invoice_discount_summary_tag(discounts, total)
    saved = discounts.values.sum(&:amount)
    return unless saved.positive?

    original = total.to_d + saved
    rows = [
      ['ORIGINAL PRICE', struck_price(original), nil],
      ["DISCOUNT (#{percent_label((saved * 100 / original).round(2))})", "- #{rupees(saved)}", 'color: #047857;'],
      ['PRICE AFTER DISCOUNT', rupees(total), 'font-weight: bold;']
    ]
    safe_join(rows.map do |label, value, style|
      content_tag(:div, class: 'tax-line', style: style) do
        content_tag(:span, label, class: 'tax-label') + content_tag(:span, value, class: 'tax-amount')
      end
    end)
  end
end
