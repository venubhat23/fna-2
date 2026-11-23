class Vendor < ApplicationRecord
  has_many :vendor_purchases, dependent: :destroy
  has_many :stock_batches, dependent: :destroy
  has_many :debit_notes, dependent: :restrict_with_error
  has_many :vendor_payments, through: :vendor_purchases

  validates :name, presence: true
  validates :payment_type, inclusion: { in: %w[Cash Credit] }
  validates :status, inclusion: { in: [true, false] }
  validates :email, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_blank: true
  validates :opening_balance, numericality: { greater_than_or_equal_to: 0 }, allow_blank: true

  scope :active, -> { where(status: true) }
  scope :inactive, -> { where(status: false) }

  # The `.sum(:column)` symbol form always issues a fresh SQL SUM, even when
  # vendor_purchases is already eager-loaded — summing the loaded records in
  # Ruby instead avoids a per-vendor query on pages that list many vendors.
  def total_purchases
    if vendor_purchases.loaded?
      vendor_purchases.sum(&:total_amount)
    else
      vendor_purchases.sum(:total_amount)
    end
  end

  def total_paid
    if vendor_purchases.loaded?
      vendor_purchases.sum(&:paid_amount)
    else
      vendor_purchases.sum(:paid_amount)
    end
  end

  def outstanding_balance
    total_purchases - total_paid + (opening_balance || 0)
  end

  def can_be_deleted?
    vendor_purchases.empty?
  end

  def display_name
    name
  end

  def payment_type_badge_class
    case payment_type
    when 'Cash'
      'bg-success text-white'
    when 'Credit'
      'bg-warning text-dark'
    else
      'bg-secondary text-white'
    end
  end

  def status_badge_class
    status ? 'bg-success text-white' : 'bg-danger text-white'
  end

  def status_text
    status ? 'Active' : 'Inactive'
  end
end