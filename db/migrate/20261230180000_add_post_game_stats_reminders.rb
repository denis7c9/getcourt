class AddPostGameStatsReminders < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :notify_post_game_stats, :boolean, default: true, null: false

    # Одна строка — одно отправленное напоминание: уникальный индекс не даёт
    # отправить его дважды ни повторному запуску джобы, ни гонке двух воркеров.
    create_table :post_game_stats_reminder_deliveries do |t|
      t.references :game, null: false, foreign_key: true
      t.references :user, null: false, foreign_key: true
      t.date :occurrence_date, null: false
      t.datetime :sent_at, null: false
      t.timestamps
    end

    add_index :post_game_stats_reminder_deliveries, %i[game_id user_id occurrence_date],
              unique: true, name: "index_post_game_stats_reminders_unique"
  end
end
