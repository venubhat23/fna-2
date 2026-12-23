# Opens the DB connections and loads the table schemas right after boot, in the
# background. Otherwise the first requests after a deploy pay for both, one remote
# round trip at a time. Started from config/puma.rb.
module ConnectionWarmer
  def self.start(connections:)
    Thread.new do
      Rails.application.executor.wrap do
        open_connections(connections)
        load_schemas
      end
    rescue => e
      Rails.logger.warn "Connection warm-up failed: #{e.class}: #{e.message}"
    end
  end

  # Checked out together so each one is a different connection, then all returned.
  def self.open_connections(count)
    pool = ActiveRecord::Base.connection_pool
    held = []
    [count, pool.size - 1].min.times do
      held << pool.checkout
      held.last.select_value('SELECT 1')
    end
  ensure
    held&.each { |connection| pool.checkin(connection) }
  end

  def self.load_schemas
    ActiveRecord::Base.descendants.each do |model|
      next if model.abstract_class? || model.name.nil?
      model.columns_hash if model.table_exists?
    rescue => e
      Rails.logger.warn "Schema warm-up skipped #{model.name}: #{e.message}"
    end
  end
end
