# Bulk-resets every DeliveryPerson's password to "atma@123".
#
# Login already uses `mobile` as the username (see
# Api::V1::Mobile::AuthenticationController#delivery_login), so there's no
# separate `username` column to touch here — only password_digest.
#
# Run with:
#   bin/rails runner script/reset_delivery_person_passwords.rb
#
# validate: false skips the model's other required-field validations
# (email format, license/vehicle uniqueness, etc.) so this only ever
# touches password_digest, even for older/incomplete records.

NEW_PASSWORD = "atma@123"

count = 0
DeliveryPerson.find_each do |dp|
  dp.password = NEW_PASSWORD
  dp.save!(validate: false)
  count += 1
  puts "Reset password for #{dp.full_name} (mobile: #{dp.mobile})"
end

puts "Done. #{count} delivery person(s) updated."
