# Shared CSV / print / PDF export for admin list pages.
#
# A controller builds headers + rows for its filtered (unpaginated) list and calls
# render_table_export. GET .../export.csv downloads a CSV, .../export.pdf a PDF, and
# .../export (html) shows a print-ready page that opens the browser's print dialog.
module Admin
  module TableExport
    extend ActiveSupport::Concern

    private

    def render_table_export(title:, filename:, headers:, rows:, subtitle: nil)
      @export_title = title
      @export_subtitle = subtitle
      @export_headers = headers
      @export_rows = rows
      @export_generated_at = Time.current
      stamped = "#{filename}_#{Date.current}"

      respond_to do |format|
        format.csv do
          require 'csv'
          csv = CSV.generate(headers: true) do |out|
            out << headers
            rows.each { |row| out << row }
          end
          # BOM so Excel opens the UTF-8 (₹, names) correctly.
          send_data "\uFEFF#{csv}", filename: "#{stamped}.csv", type: 'text/csv; charset=utf-8'
        end
        format.pdf do
          render pdf: stamped,
                 template: 'admin/shared/table_export',
                 formats: [:html],
                 layout: false,
                 orientation: headers.size > 6 ? 'Landscape' : 'Portrait',
                 page_size: 'A4',
                 margin: { top: 10, bottom: 12, left: 8, right: 8 },
                 footer: { right: 'Page [page] of [topage]', font_size: 8 },
                 disposition: 'attachment',
                 show_as_html: params[:debug].present?
        end
        format.html do
          @export_print = true
          render template: 'admin/shared/table_export', layout: false
        end
      end
    end

    # Short "Status: active · Customer: 12" line describing the filters in use.
    def export_filter_summary(labels)
      parts = labels.filter_map do |key, label|
        value = params[key]
        "#{label}: #{value}" if value.present?
      end
      parts.any? ? "Filters - #{parts.join(' · ')}" : 'All records'
    end
  end
end
