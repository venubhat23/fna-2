# Resets the password for ONE DeliveryPerson, found by mobile number.
# Matches against the same mobile format variants the login endpoint checks
# (see Api::V1::Mobile::AuthenticationController#find_by_mobile_variants),
# so it finds the record regardless of how the number is stored
# (10-digit, "91"-prefixed, "+91 xxxxx xxxxx", etc.).
#
# Run with:
#   bin/rails runner script/reset_single_delivery_person_password.rb
#
# validate: false skips the model's other required-field validations
# (email format, license/vehicle uniqueness, etc.) so this only ever
# touches password_digest.

TARGET_MOBILE = "9740717826"
NEW_PASSWORD  = "atma@123"

def format_mobile_number(mobile)
  return nil if mobile.blank?
  clean_mobile = mobile.to_s.gsub(/\D/, "")

  if clean_mobile.length == 10
    clean_mobile
  elsif clean_mobile.length == 12 && clean_mobile.start_with?("91")
    clean_mobile[2..-1]
  elsif clean_mobile.length == 13 && clean_mobile.start_with?("+91")
    clean_mobile[3..-1]
  end
end

formatted = format_mobile_number(TARGET_MOBILE)
raise "Could not normalize mobile number: #{TARGET_MOBILE}" unless formatted

variants = [
  formatted,
  "+91#{formatted}",
  "+91 #{formatted}",
  "#{formatted[0..4]} #{formatted[5..9]}",
  "+91 #{formatted[0..4]} #{formatted[5..9]}"
]

dp = DeliveryPerson.where(mobile: variants).first || DeliveryPerson.find_by(mobile: TARGET_MOBILE)

if dp.nil?
  puts "No DeliveryPerson found with mobile matching #{TARGET_MOBILE.inspect} (tried: #{variants.join(', ')})"
else
  dp.password = NEW_PASSWORD
  dp.save!(validate: false)
  puts "Reset password for #{dp.full_name} (id: #{dp.id}, mobile: #{dp.mobile}, status: #{dp.status})"
  puts "WARNING: account is inactive (status = false) and will still fail login." unless dp.status
end
