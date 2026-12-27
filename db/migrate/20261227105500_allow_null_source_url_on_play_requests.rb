class AllowNullSourceUrlOnPlayRequests < ActiveRecord::Migration[8.1]
  def change
    change_column_null :play_requests, :source_url, true
  end
end
