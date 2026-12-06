module Admin::BookingsHelper
  BOOKING_SOURCES = {
    'mobile_api'       => { label: 'Mobile App',      icon: 'bi-phone',         css: 'source-mobile' },
    'customer'         => { label: 'Website',         icon: 'bi-globe',         css: 'source-customer' },
    'franchise'        => { label: 'Franchise',       icon: 'bi-shop',          css: 'source-franchise' },
    'affiliate'        => { label: 'Affiliate',       icon: 'bi-person-badge',  css: 'source-affiliate' },
    'delivery_person'  => { label: 'Delivery Person', icon: 'bi-person-badge',  css: 'source-delivery' }
  }.freeze

  DEFAULT_BOOKING_SOURCE = { label: 'Store', icon: 'bi-person-gear', css: 'source-store' }.freeze

  BOOKING_SOURCE_FILTER_OPTIONS = [
    ['All Sources', ''],
    ['Customer Website', 'customer'],
    ['Mobile App', 'mobile_api'],
    ['Franchise', 'franchise'],
    ['Store / Admin', 'admin'],
    ['Affiliate', 'affiliate'],
    ['Delivery Person', 'delivery_person']
  ].freeze

  def booking_source(booking)
    BOOKING_SOURCES.fetch(booking.booked_by, DEFAULT_BOOKING_SOURCE)
  end

  def booking_source_badge(booking)
    source = booking_source(booking)
    content_tag(:span, class: "badge source-badge #{source[:css]}") do
      concat content_tag(:i, nil, class: "#{source[:icon]} me-1")
      concat source[:label]
    end
  end

  # ---------------------------------------------------------------------------
  # WhatsApp (wa.me) messages for the bookings list: payment thank-you, payment
  # reminder ("R"), delivery reminder ("R" by the booking number) and send-invoice.
  # Plain text on purpose: emojis arrive garbled through wa.me (₹ is fine).
  # Each *_url helper returns nil when the booking has no usable mobile number.
  # ---------------------------------------------------------------------------
  WA_BUSINESS_NAME = 'Atma Nirbhar Farm'.freeze

  def booking_whatsapp_url(booking, text)
    digits = (booking.customer&.mobile || booking.customer_phone).to_s.gsub(/\D/, '').sub(/^0+/, '')
    digits = digits.delete_prefix('91') if digits.length == 12
    return nil unless digits.length == 10

    "https://wa.me/91#{digits}?text=#{ERB::Util.url_encode(text)}"
  end

  def booking_payment_thanks_whatsapp_url(booking)
    booking_whatsapp_url(booking, booking_payment_thanks_message(booking))
  end

  def booking_payment_reminder_whatsapp_url(booking)
    booking_whatsapp_url(booking, booking_payment_reminder_message(booking))
  end

  def booking_delivery_reminder_whatsapp_url(booking)
    booking_whatsapp_url(booking, booking_delivery_reminder_message(booking))
  end

  def booking_send_invoice_whatsapp_url(booking)
    booking_whatsapp_url(booking, booking_send_invoice_message(booking))
  end

  # Public (no-login) invoice links for the booking: { view:, pdf: } or nil.
  # Prefers the regular Invoice, then the BookingInvoice. Memoised per booking.
  def booking_public_invoice_links(booking)
    @booking_public_invoice_links ||= {}
    return @booking_public_invoice_links[booking.id] if @booking_public_invoice_links.key?(booking.id)

    links = if (inv = booking.associated_invoice)
              inv.generate_share_token! if inv.share_token.blank?
              { view: public_invoice_by_token_url(inv.share_token), pdf: public_invoice_by_token_url(inv.share_token, format: :pdf) }
            elsif (bi = booking.booking_invoices.first) && bi.share_token.present?
              { view: public_invoice_url(token: bi.share_token), pdf: public_invoice_download_url(token: bi.share_token) }
            end
    @booking_public_invoice_links[booking.id] = links
  end

  def booking_wa_name(booking)
    booking.customer&.display_name || booking.customer_name.presence || 'Customer'
  end

  def booking_wa_date(booking)
    (booking.booking_date || booking.created_at || Time.current).in_time_zone.strftime('%d %b %Y')
  end

  def booking_invoice_link_lines(booking)
    links = booking_public_invoice_links(booking)
    return [] unless links

    ['', "View Invoice: #{links[:view]}", "Download PDF: #{links[:pdf]}"]
  end

  # "Payment received, thank you". Partially paid bookings also quote the balance.
  def booking_payment_thanks_message(booking)
    invoice = booking.associated_invoice
    total = (invoice&.total_amount || booking.total_amount).to_f
    paid = booking.payment_status.to_s == 'paid' ? total : invoice&.paid_amount.to_f
    paid = total if paid <= 0
    reference = invoice&.invoice_number.present? ? "Invoice number: #{invoice.invoice_number}" : "Booking number: #{booking.booking_number}"
    received_on = (invoice&.paid_at || Time.current).in_time_zone.strftime('%d-%b-%Y')

    lines = ["Dear #{booking_wa_name(booking)},", '',
             "Payment (#{reference}) of Rs. #{format('%.2f', paid)} has been received from you on #{received_on}."]
    due = (total - paid).round(2)
    lines << "Balance due: Rs. #{format('%.2f', due)}" if due > 0
    lines += booking_invoice_link_lines(booking)
    lines += ['', 'Thank you for your business. We appreciate your trust in us!', '', WA_BUSINESS_NAME]
    lines.join("\n")
  end

  # Gentle reminder; amount = what's still pending.
  def booking_payment_reminder_message(booking)
    invoice = booking.associated_invoice
    total = (invoice&.total_amount || booking.total_amount).to_f
    pending = [total - invoice&.paid_amount.to_f, 0].max
    pending = total if pending.zero?
    reference = invoice&.invoice_number.present? ? "Invoice number: #{invoice.invoice_number}" : "Booking number: #{booking.booking_number}"

    lines = ["Dear #{booking_wa_name(booking)},", '',
             "This is a gentle reminder regarding the pending payment of Rs. #{format('%.2f', pending)} for your order (#{reference}).", '',
             'Kindly complete the payment at your earliest convenience and share the payment screenshot with us for confirmation.']
    lines += booking_invoice_link_lines(booking)
    lines += ['', "Thank you for shopping with #{WA_BUSINESS_NAME}."]
    lines.join("\n")
  end

  def booking_delivery_reminder_message(booking)
    ["Dear #{booking_wa_name(booking)},", '',
     "Greetings from #{WA_BUSINESS_NAME}!", '',
     "This is a reminder that your order (Booking #: #{booking.booking_number}) is scheduled for delivery tomorrow.", '',
     'Kindly ensure that someone is available to receive the order.', '',
     'Thank you for shopping with us!', '',
     'Warm regards,', WA_BUSINESS_NAME].join("\n")
  end

  def booking_send_invoice_message(booking)
    amount = number_to_currency(booking.total_amount.to_f, unit: '₹', precision: 2)
    lines = ["Dear #{booking_wa_name(booking)},", '', "Thank you for your booking with #{WA_BUSINESS_NAME}!", '',
             "Booking #: #{booking.booking_number}", "Date: #{booking_wa_date(booking)}", "Amount: #{amount}"]
    lines += booking_invoice_link_lines(booking)
    lines += ['', 'We appreciate your trust in us!', '', WA_BUSINESS_NAME]
    lines.join("\n")
  end
end
