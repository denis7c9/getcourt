class AddMonthlyRecurrenceModeToGames < ActiveRecord::Migration[8.1]
  def up
    add_column :games, :monthly_recurrence_mode, :string, default: "weekday", null: false
    execute "UPDATE games SET monthly_recurrence_mode = 'day_of_month' WHERE recurring_monthly = 1"
  end

  def down
    remove_column :games, :monthly_recurrence_mode
  end
end
