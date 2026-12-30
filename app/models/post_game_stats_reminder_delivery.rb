# Отметка «это занятие этому человеку уже напомнили». Уникальна по игре, человеку
# и дате занятия — у серии напоминание уходит по разу на каждое занятие.
class PostGameStatsReminderDelivery < ApplicationRecord
  belongs_to :game
  belongs_to :user
end
