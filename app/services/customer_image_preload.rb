# Loads the profile / house / personal images of many customers in one query
# (attachments joined to blobs) instead of up to six preload queries, and fills
# the has_one_attached associations so customer.house_image etc. don't hit the DB.
#
#   images = CustomerImagePreload.scope(customer_ids).load_async   # optional, to overlap
#   CustomerImagePreload.assign(customers, images)
class CustomerImagePreload
  NAMES = %w[profile_image house_image personal_image].freeze

  # customer_ids can be an array or a subquery.
  def self.scope(customer_ids)
    ActiveStorage::Attachment.where(record_type: 'Customer', name: NAMES, record_id: customer_ids)
                             .eager_load(:blob).order(:id)
  end

  def self.assign(customers, attachments = nil)
    customers = customers.compact
    return if customers.empty?

    attachments ||= scope(customers.map(&:id).uniq)
    by_owner = attachments.group_by { |attachment| [attachment.record_id, attachment.name] }
    customers.each do |customer|
      NAMES.each do |name|
        attachment = by_owner[[customer.id, name]]&.first
        attachment.association(:record).target = customer if attachment
        customer.association(:"#{name}_attachment").target = attachment
      end
    end
  end
end
