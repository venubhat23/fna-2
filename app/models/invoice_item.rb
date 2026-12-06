class InvoiceItem < ApplicationRecord
  belongs_to :invoice
  belongs_to :milk_delivery_task, optional: true
  belongs_to :product, optional: true

  DISCOUNT_TYPES = %w[percentage fixed].freeze

  validates :description, presence: true
  validates :quantity, presence: true, numericality: { greater_than: 0 }
  validates :unit_price, presence: true, numericality: { greater_than: 0 }
  validates :total_amount, presence: true, numericality: { greater_than: 0 }
  validates :discount_type, inclusion: { in: DISCOUNT_TYPES }, allow_blank: true
  validates :discount_value, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true

  before_validation :round_unit_price
  before_validation :normalize_discount
  before_validation :calculate_total_amount

  # Pre-discount unit price ("was ₹X"); falls back to the charged price.
  def list_unit_price
    original_unit_price.to_f > 0 ? original_unit_price : unit_price
  end

  # True when this line was sold below its list price.
  def line_discount?
    original_unit_price.to_f > 0 && original_unit_price.to_f.round(2) > unit_price.to_f.round(2)
  end

  # e.g. "10% off" or "₹15 off"
  def discount_label
    return nil unless line_discount?

    if discount_type == 'percentage' && discount_value.to_f > 0
      "#{discount_value.to_f.round(2).to_s.sub(/\.0+$/, '')}% off"
    else
      "₹#{discount_amount.to_f.round(2).to_s.sub(/\.0+$/, '')} off"
    end
  end

  def gst_rate
    product&.gst_enabled ? product.gst_percentage.to_f : 0
  end

  # unit_price is inclusive of GST, so the pre-GST amount is extracted from the line total
  def taxable_amount
    ((quantity || 0) * (unit_price || 0)) / (1 + gst_rate / 100.0)
  end

  private

  # unit_price is always the NET (charged) price and drives every total.
  # original_unit_price + discount_type/value record how it was reached;
  # discount_amount (₹ off the whole line) is derived from the gap.
  def normalize_discount
    return unless has_attribute?(:discount_amount) # before the migration has run

    self.discount_type = nil if discount_type.blank?
    self.discount_value = nil if discount_type.nil?
    self.original_unit_price = nil if original_unit_price.to_f <= 0

    self.discount_amount = if original_unit_price && unit_price.to_f > 0
                             [(original_unit_price.to_f - unit_price.to_f) * quantity.to_f, 0].max.round(2)
                           else
                             0
                           end
  end

  def calculate_total_amount
    self.total_amount = ((quantity || 0) * (unit_price || 0)).round(2)
  end

  def round_unit_price
    self.unit_price = unit_price.round(2) if unit_price.present?
  end
end
