# Checks and fixes every October 2026 subscription that should be alternate-day but has extra tasks.
#
# A subscription counts as alternate-day when either:
#   - its delivery_pattern is 'alternate'                 -> every 2nd day counted from its start_date
#   - the customer's active CustomerFormat for that product is 'alternative_day'
#                                                          -> Oct 1, 3, 5 ... 31 (same rule the generator uses)
#
# Only tasks dated in October 2026 are looked at. Open (pending/assigned) uninvoiced tasks on
# off days are deleted, and wanted days with no task get a pending one. Delivered/completed/
# cancelled/missed/paused or invoiced tasks are never deleted - they are listed for manual review.
# It does not use any method that isn't deployed yet, so you can paste it into a production console.
#
# Rails console (paste the whole file):
#   APPLY = false   # first: dry run, only prints
#   APPLY = true    # then: really fix (writes a JSON backup to tmp/ first)
# Optional, set before pasting:  ONLY_IDS = [3618]   SKIP_IDS = [1234]
#
# Or from a shell:
#   bin/rails runner script/fix_october_alternate_day.rb
#   APPLY=1 bin/rails runner script/fix_october_alternate_day.rb
#   ONLY_IDS=3618,3620 SKIP_IDS=1234 bin/rails runner script/fix_october_alternate_day.rb

require 'json'
require 'set'

oct_start  = Date.new(2026, 10, 1)
oct_end    = Date.new(2026, 10, 31)
apply      = defined?(APPLY) ? APPLY == true : ENV['APPLY'] == '1'
only_ids   = defined?(ONLY_IDS) ? Array(ONLY_IDS) : ENV['ONLY_IDS'].to_s.split(',').map(&:to_i)
skip_ids   = defined?(SKIP_IDS) ? Array(SKIP_IDS) : ENV['SKIP_IDS'].to_s.split(',').map(&:to_i)
open_stats = %w[pending assigned]

cf_alternate = CustomerFormat.where(status: 'active', pattern: 'alternative_day')
                             .pluck(:customer_id, :product_id).to_set

subs = MilkSubscription.where('start_date <= ? AND end_date >= ?', oct_end, oct_start)
subs = subs.where(id: only_ids) if only_ids.any?
subs = subs.where.not(id: skip_ids) if skip_ids.any?
subs = subs.includes(:customer, :product).to_a
         .select { |s| s.delivery_pattern == 'alternate' || cf_alternate.include?([s.customer_id, s.product_id]) }

tasks_by_sub = MilkDeliveryTask.where(subscription_id: subs.map(&:id), delivery_date: oct_start..oct_end)
                               .order(:delivery_date, :id).group_by(&:subscription_id)

plans = subs.filter_map do |sub|
  window = ([sub.start_date, oct_start].max..[sub.end_date, oct_end].min)
  wanted =
    if sub.delivery_pattern == 'alternate'
      (sub.start_date..sub.end_date).step(2).select { |d| window.cover?(d) }
    else
      window.select { |d| (d - oct_start).to_i.even? } # Oct 1, 3, 5 ... like GenerateFromCustomerFormat
    end

  tasks     = tasks_by_sub[sub.id] || []
  off_days  = tasks.reject { |t| wanted.include?(t.delivery_date) }
  to_delete = off_days.select { |t| open_stats.include?(t.status) && !t.invoiced }
  to_keep   = off_days - to_delete
  missing   = wanted - tasks.map(&:delivery_date)
  pattern_fix = sub.delivery_pattern != 'alternate'
  next if to_delete.empty? && missing.empty? && to_keep.empty? && !pattern_fix

  { sub: sub, wanted: wanted, tasks: tasks, to_delete: to_delete, to_keep: to_keep,
    missing: missing, pattern_fix: pattern_fix }
end

puts "\n#{subs.size} alternate-day subscriptions in October 2026, #{plans.size} need attention " \
     "(#{apply ? 'APPLY' : 'DRY RUN'})"

plans.each do |p|
  sub = p[:sub]
  why = sub.delivery_pattern == 'alternate' ? 'pattern=alternate' : "pattern=#{sub.delivery_pattern}, CustomerFormat=alternative_day"
  puts "\n##{sub.id} #{sub.customer&.first_name} #{sub.customer&.last_name} / #{sub.product&.name} " \
       "#{sub.start_date}..#{sub.end_date} (#{why})"
  puts "  October tasks now #{p[:tasks].size}, should be #{p[:wanted].size}"
  puts "  delete #{p[:to_delete].size}: #{p[:to_delete].map { |t| t.delivery_date.day }.join(', ')}" if p[:to_delete].any?
  puts "  add #{p[:missing].size}: #{p[:missing].map(&:day).join(', ')}" if p[:missing].any?
  puts "  set delivery_pattern daily -> alternate" if p[:pattern_fix]
  p[:to_keep].each do |t|
    puts "  KEEP (manual review) task ##{t.id} #{t.delivery_date} status=#{t.status} invoiced=#{t.invoiced}"
  end
end

if apply && plans.any?
  path = Rails.root.join("tmp/fix_october_alternate_#{Time.current.strftime('%Y%m%d%H%M%S')}.json")
  File.write(path, JSON.pretty_generate(plans.map { |p|
    { subscription: p[:sub].attributes, deleted_tasks: p[:to_delete].map(&:attributes) }
  }))
  puts "\nBackup written to #{path}"

  deleted = added = 0
  failed = []
  plans.each do |p|
    sub = p[:sub]
    d = 0
    MilkSubscription.transaction do
      sub.update_columns(delivery_pattern: 'alternate', updated_at: Time.current) if p[:pattern_fix]
      d = MilkDeliveryTask.where(id: p[:to_delete].map(&:id), status: open_stats, invoiced: false).delete_all
      p[:missing].each do |date|
        sub.milk_delivery_tasks.create!(
          customer_id: sub.customer_id, product_id: sub.product_id, quantity: sub.quantity,
          unit: sub.unit, delivery_date: date, status: 'pending', delivery_person_id: sub.delivery_person_id
        )
      end
    end
    deleted += d
    added += p[:missing].size
  rescue StandardError => e
    failed << sub.id
    puts "  FAILED ##{sub.id}: #{e.class}: #{e.message}"
  end
  puts "\nDone: #{deleted} tasks deleted, #{added} added, #{plans.size - failed.size} subscriptions fixed" \
       "#{", failed: #{failed.join(', ')} (just run again)" if failed.any?}"
elsif !apply
  puts "\nDry run only - nothing changed. Set APPLY = true (console) or APPLY=1 (runner) to fix."
end
