# Converts subscriptions that should be alternate-day (1st, 3rd, 5th ... of the month) but have a
# task on every day. Built for subscription 3618 (01 Oct 2026 - 31 Oct 2026).
#
# Only subscriptions running exactly 2026-10-01..2026-10-31 are touched; any other id is refused.
# Open (pending/assigned), uninvoiced tasks on even days are deleted. Delivered/completed/
# cancelled/missed/paused or invoiced tasks are never deleted - they are listed for manual review.
# Missing odd-day tasks are added.
#
#   1. Dry run (changes nothing):
#        SUB_IDS=3618 bin/rails runner script/fix_alternate_day_subscription.rb
#   2. Apply (writes a JSON backup of deleted rows to tmp/ first):
#        SUB_IDS=3618 MODE=apply bin/rails runner script/fix_alternate_day_subscription.rb

require 'json'

RANGE_START = Date.new(2026, 10, 1)
RANGE_END   = Date.new(2026, 10, 31)

mode    = (ENV['MODE'].presence || 'dry_run').to_s
sub_ids = ENV['SUB_IDS'].to_s.split(',').map(&:strip).reject(&:empty?).map(&:to_i)
abort 'SUB_IDS=<id[,id...]> is required' if sub_ids.empty?

wanted = (RANGE_START..RANGE_END).step(2).to_a # Oct 1, 3, 5 ... 31
open_statuses = MilkSubscription::RESCHEDULABLE_TASK_STATUSES
backup = []

MilkSubscription.where(id: sub_ids).includes(:customer, :product).find_each do |sub|
  puts "\nSubscription ##{sub.id} - #{sub.customer&.first_name} #{sub.customer&.last_name} / #{sub.product&.name}"
  puts "  pattern=#{sub.delivery_pattern} #{sub.start_date}..#{sub.end_date}"

  unless sub.start_date == RANGE_START && sub.end_date == RANGE_END
    puts '  SKIPPED - not a 01 Oct 2026 - 31 Oct 2026 subscription'
    next
  end

  tasks      = sub.milk_delivery_tasks.order(:delivery_date, :id).to_a
  off_days   = tasks.reject { |t| wanted.include?(t.delivery_date) }
  to_delete  = off_days.select { |t| open_statuses.include?(t.status) && !t.invoiced }
  to_keep    = off_days - to_delete
  missing    = wanted - tasks.map(&:delivery_date)
  duplicates = tasks.select { |t| wanted.include?(t.delivery_date) }
                    .group_by(&:delivery_date).select { |_, ts| ts.size > 1 }

  puts "  tasks now: #{tasks.size}, on even days: #{off_days.size}"
  puts "  will delete #{to_delete.size}: #{to_delete.map { |t| t.delivery_date.day }.join(', ')}"
  puts "  will add #{missing.size}: #{missing.map(&:day).join(', ')}" if missing.any?
  to_keep.each do |t|
    puts "  KEEP (needs manual review) task ##{t.id} #{t.delivery_date} status=#{t.status} invoiced=#{t.invoiced}"
  end
  duplicates.each { |d, ts| puts "  NOTE duplicate tasks on #{d}: #{ts.map(&:id).join(', ')}" }

  cf = CustomerFormat.find_by(customer_id: sub.customer_id, product_id: sub.product_id) if defined?(CustomerFormat)
  puts "  CustomerFormat ##{cf.id} pattern=#{cf.pattern} (next month is generated from this)" if cf

  next unless mode == 'apply'

  backup << { subscription: sub.attributes, deleted_tasks: to_delete.map(&:attributes) }
  File.write(Rails.root.join("tmp/fix_alternate_#{Time.current.strftime('%Y%m%d%H%M%S')}.json"),
             JSON.pretty_generate(backup))

  sub.update_columns(delivery_pattern: 'alternate', updated_at: Time.current)
  result = sub.reload.sync_delivery_tasks!
  puts "  APPLIED: removed #{result[:removed]}, added #{result[:added]}, " \
       "tasks now #{sub.milk_delivery_tasks.count}"
end

puts "\nDry run only - rerun with MODE=apply to change data." unless mode == 'apply'
