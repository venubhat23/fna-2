class AddLineDiscountsToInvoiceItems < ActiveRecord::Migration[8.0]
  def change
    # Per-product discount on an invoice line. unit_price stays the NET
    # (actually charged, GST-inclusive) price, so every existing total/GST
    # calculation is untouched; original_unit_price is the pre-discount price.
    add_column :invoice_items, :discount_type, :string
    add_column :invoice_items, :discount_value, :decimal, precision: 10, scale: 2
    add_column :invoice_items, :discount_amount, :decimal, precision: 10, scale: 2, default: 0
    add_column :invoice_items, :original_unit_price, :decimal, precision: 10, scale: 2
  end
end
