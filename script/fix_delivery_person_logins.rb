# Bulk-fixes mobile login for every DeliveryPerson:
#   - normalizes `mobile` to plain 10 digits (strips a "91" country-code
#     prefix, so it matches the variants the login endpoint checks - see
#     Api::V1::Mobile::AuthenticationController#find_by_mobile_variants)
#   - resets password to "atma@123" (same default used by
#     reset_delivery_person_passwords.rb)
#   - flags any inactive (status == false) accounts, since login also
#     requires `status` to be true and a wrong password isn't the only
#     reason "invalid username or password" shows up
#
# Run with:
#   bin/rails runner script/fix_delivery_person_logins.rb
#
# validate: false skips the model's other required-field validations
# (email format, license/vehicle uniqueness, etc.) so this only ever
# touches mobile and password_digest, even for older/incomplete records.

NEW_PASSWORD = "atma@123"

count = 0
inactive = []

DeliveryPerson.find_each do |dp|
  raw = dp.mobile.to_s.gsub(/\D/, "")
  normalized_mobile = (raw.length == 12 && raw.start_with?("91")) ? raw[2..-1] : raw

  dp.mobile = normalized_mobile
  dp.password = NEW_PASSWORD
  dp.save!(validate: false)

  inactive << dp if dp.status != true

  count += 1
  puts "Fixed #{dp.full_name} (mobile: #{dp.mobile})"
end

puts "Done. #{count} delivery person(s) updated."

if inactive.any?
  puts "\nWARNING: #{inactive.size} account(s) are inactive (status = false) and will still fail login:"
  inactive.each { |dp| puts "  ##{dp.id} #{dp.full_name} (#{dp.email})" }
end
