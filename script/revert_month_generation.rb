# Reverts the subscriptions + delivery tasks that GenerateFromCustomerFormat / CopyFromLastMonth
# created for one month, so the month can be regenerated cleanly. Built for the October 2026
# run where two overlapping runs doubled the tasks from Oct 6 onward (57 tasks instead of 31).
#
# Scope: every MilkSubscription whose start_date is the 1st of the target month (that is how both
# generators create/reuse them) and all of their delivery tasks. Subscriptions that start on any
# other day are never touched. Optionally narrow by creation time with CREATED_FROM / CREATED_TO.
#
# Steps (run each with bin/rails runner):
#
#   1. Dry run - changes nothing, prints what would be deleted:
#        MONTH=2026-10 bin/rails runner script/revert_month_generation.rb
#
#   2. Revert - writes a JSON backup of every deleted row to tmp/, then deletes:
#        MONTH=2026-10 MODE=revert bin/rails runner script/revert_month_generation.rb
#
#   3. Regenerate in the console:
#        GenerateFromCustomerFormat.month(10, 2026)
#
#   4. Restore day-level changes (completed / paused / cancelled days, completed_at, notes,
#      per-day quantity edits) from the backup onto the regenerated tasks:
#        MODE=restore BACKUP=tmp/revert_2026-10_<timestamp>.json bin/rails runner script/revert_month_generation.rb
#
# Optional: CREATED_FROM="2026-09-30 00:00" CREATED_TO="2026-10-01 23:59" (app time zone) limits
# step 1/2 to subscriptions created in that window.

require 'json'

mode = (ENV['MODE'].presence || 'dry_run').to_s

if mode == 'restore'
  path = ENV['BACKUP'].presence or abort "BACKUP=<path to backup json> is required for MODE=restore"
  backup = JSON.parse(File.read(path))
  sub_qty = backup['subscriptions'].to_h { |s| [s['id'], s['quantity'].to_d] }

  # One entry per customer/product/day. Where the bad run left duplicates, prefer the copy
  # somebody actually touched (non-pending), then the oldest.
  changed = backup['tasks']
    .group_by { |t| [t['customer_id'], t['product_id'], t['delivery_date']] }
    .map { |_, copies| copies.min_by { |t| [t['status'] == 'pending' ? 1 : 0, t['id']] } }
    .select do |t|
      t['status'] != 'pending' || t['delivery_notes'].present? ||
        (sub_qty[t['subscription_id']] && t['quantity'].to_d != sub_qty[t['subscription_id']])
    end

  restored = 0
  missing = []
  changed.each do |t|
    task = MilkDeliveryTask.where(customer_id: t['customer_id'], product_id: t['product_id'],
                                  delivery_date: t['delivery_date']).order(:id).first
    unless task
      missing << t
      next
    end
    task.update_columns(
      status: t['status'], quantity: t['quantity'], delivery_person_id: t['delivery_person_id'],
      assigned_at: t['assigned_at'], completed_at: t['completed_at'],
      delivery_notes: t['delivery_notes'], updated_at: Time.current
    )
    restored += 1
  end

  puts "Restored #{restored} task(s) from #{path}"
  if missing.any?
    puts "No regenerated task found for #{missing.size} changed day(s) (customer_id / product_id / date / status):"
    missing.each { |t| puts "  #{t['customer_id']} / #{t['product_id']} / #{t['delivery_date']} / #{t['status']}" }
  end
  exit
end

abort "MODE must be dry_run, revert or restore" unless %w[dry_run revert].include?(mode)

month_start = Date.strptime(ENV.fetch('MONTH') { abort 'MONTH=YYYY-MM is required' }, '%Y-%m')
month_end = month_start.end_of_month

subs = MilkSubscription.where(start_date: month_start)
subs = subs.where('created_at >= ?', Time.zone.parse(ENV['CREATED_FROM'])) if ENV['CREATED_FROM'].present?
subs = subs.where('created_at <= ?', Time.zone.parse(ENV['CREATED_TO'])) if ENV['CREATED_TO'].present?
sub_ids = subs.pluck(:id)
tasks = MilkDeliveryTask.where(subscription_id: sub_ids)

total_tasks = tasks.count
dup_tasks = tasks.group(:subscription_id, :delivery_date).having('COUNT(*) > 1').count.sum { |_, n| n - 1 }
outside = tasks.where.not(delivery_date: month_start..month_end).count
invoiced = tasks.where(invoiced: true).count
invoice_items = InvoiceItem.where(milk_delivery_task_id: tasks.select(:id)).count
linked_bookings = Booking.where(subscription_id: sub_ids).count

puts "=" * 60
puts "#{mode == 'revert' ? 'REVERT' : 'DRY RUN'} - #{month_start.strftime('%B %Y')}"
puts "=" * 60
puts "Subscriptions (start_date #{month_start}): #{sub_ids.size}"
puts "Delivery tasks under them:   #{total_tasks}"
puts "  duplicate copies (same subscription + day): #{dup_tasks}"
puts "  by status: #{tasks.group(:status).count.sort.to_h}"
puts "  dated outside #{month_start.strftime('%B')}: #{outside}" if outside.positive?
puts "Subscriptions created, by hour (#{Time.zone.name}):"
subs.pluck(:created_at).group_by { |t| t.in_time_zone.strftime('%Y-%m-%d %H:00') }.sort.each do |hour, rows|
  puts "  #{hour}  #{rows.size}"
end
not_script_like = subs.where.not(delivery_time: '07:00').count
if not_script_like.positive?
  puts "NOTE: #{not_script_like} of these have a delivery_time other than '07:00' (the generators always use 07:00)."
  puts "      They may have been created from the app/admin. Use CREATED_FROM/CREATED_TO to exclude them if so."
end

if invoiced.positive? || invoice_items.positive?
  puts "STOP: #{invoiced} task(s) are invoiced and #{invoice_items} invoice item(s) point at these tasks."
  puts "      Delete or regenerate those invoices first - nothing was changed."
  exit 1
end

if linked_bookings.positive?
  puts "STOP: #{linked_bookings} booking(s) have subscription_id pointing at these subscriptions - nothing was changed."
  exit 1
end

if mode == 'dry_run'
  puts "Nothing changed. Re-run with MODE=revert to delete (a backup is written first)."
  exit
end

FileUtils.mkdir_p(Rails.root.join('tmp'))
backup_path = Rails.root.join('tmp', "revert_#{month_start.strftime('%Y-%m')}_#{Time.current.strftime('%Y%m%d%H%M%S')}.json")
File.write(backup_path, JSON.pretty_generate(
  month: month_start.strftime('%Y-%m'),
  subscriptions: subs.map(&:attributes),
  tasks: tasks.map(&:attributes)
))
puts "Backup written: #{backup_path}"

ActiveRecord::Base.transaction do
  deleted_tasks = tasks.delete_all
  deleted_subs = MilkSubscription.where(id: sub_ids).delete_all
  puts "Deleted #{deleted_tasks} delivery task(s) and #{deleted_subs} subscription(s)."
end

puts "Next: GenerateFromCustomerFormat.month(#{month_start.month}, #{month_start.year}) in the console,"
puts "then MODE=restore BACKUP=#{backup_path.relative_path_from(Rails.root)} bin/rails runner #{__FILE__.sub("#{Rails.root}/", '')}"
