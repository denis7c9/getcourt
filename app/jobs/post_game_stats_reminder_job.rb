class PostGameStatsReminderJob < ApplicationJob
  queue_as :default

  # Тихие часы получателя в его поясе: с 22:00 включительно до 09:00. Попавшее
  # в них напоминание уходит в ближайшие 09:00.
  QUIET_HOURS_START = 22
  QUIET_HOURS_END = 9
  # Якорь блока статистики на странице игры и блока настроек в личном кабинете.
  STATS_ANCHOR = "game-stats"
  SETTINGS_ANCHOR = "post-game-stats-reminders"

  # Без user_id — «главный» запуск в момент «конец занятия + 1 час»: ставит
  # напоминание следующего занятия серии и раздаёт напоминания получателям.
  # С user_id — отправка одному человеку (в том числе отложенная до 09:00).
  # Старые задачи в очереди несут один game_id — дату занятия берём по часам.
  def perform(game_id, occurrence_date = nil, user_id = nil)
    game = Game.find_by(id: game_id)
    return unless game

    if user_id
      date = occurrence_date&.to_date
      deliver_to_recipient(game, date, User.find_by(id: user_id)) if date
      return
    end

    reschedule_recurring_reminder(game) if game.series?

    date = occurrence_date&.to_date || latest_occurrence_date(game)
    dispatch(game, date) if date
  end

  private

  def dispatch(game, date)
    return unless occurrence_open?(game, date)

    base = game.post_game_stats_reminder_at(date)
    return unless base

    if base > Time.current
      PostGameStatsReminderJob.set(wait_until: base).perform_later(game.id, date)
      return
    end

    recipients(game, date).each do |recipient|
      user_id = recipient.id
      next if already_sent?(game, date, user_id)

      user = User.find_by(id: user_id)
      next unless user

      now = Time.current
      due = next_allowed_time(now, zone_for(user, game))
      if due > now
        PostGameStatsReminderJob.set(wait_until: due).perform_later(game.id, date, user.id)
      else
        begin
          deliver_to_recipient(game, date, user)
        rescue StandardError => e
          Rails.logger.warn("[PostGameStatsReminderJob] Game##{game.id} User##{user.id} failed: #{e.class}: #{e.message}")
        end
      end
    end
  end

  # Всё проверяем заново прямо перед отправкой: между постановкой в очередь и
  # 09:00 занятие могли отменить, перебросить серию на следующую дату, внести
  # счёт, человек мог выйти из состава или отписаться. Время тоже сверяем по
  # часам, а не по плану: запуск мог прийти раньше срока или попасть в тихие часы.
  def deliver_to_recipient(game, date, user)
    return unless user

    user = User.find_by(id: user.id)
    game = Game.find_by(id: game.id)
    return unless user && game
    return unless occurrence_open?(game, date)

    base = game.post_game_stats_reminder_at(date)
    now = Time.current
    # Занятие перенесли на позже: напоминание поставит новый главный запуск.
    return if base.nil? || now < base

    due = next_allowed_time(now, zone_for(user, game))
    if due > now
      PostGameStatsReminderJob.set(wait_until: due).perform_later(game.id, date, user.id)
      return
    end

    return unless eligible_recipient?(game, date, user)

    send_once(game, date, user)
  end

  # Организатор и подтверждённые участники. Состав серии меняется от занятия к
  # занятию, поэтому участник должен был вступить до конца этого занятия.
  def recipients(game, date)
    users = [ game.user ]
    users += game.participations.approved.includes(:user).filter_map(&:user)
    users.compact.uniq(&:id).select { |user| eligible_recipient?(game, date, user) }
  end

  def eligible_recipient?(game, date, user)
    return false if user.merged_into_id.present? || !user.notify_post_game_stats?
    return false unless deliverable?(user)
    return true if user.id == game.user_id

    ends_at = game.occurrence_ends_at(date)
    game.participations.approved.where(user_id: user.id)
        .where("COALESCE(approved_at, created_at) <= ?", ends_at).exists?
  end

  # NotificationDelivery молча ничего не делает, если слать некуда, — а мы к
  # тому моменту уже отметили бы напоминание отправленным.
  def deliverable?(user)
    channel = user.notification_channel.to_s
    channel = "email" if channel == "telegram" && user.telegram_chat_id.blank?

    case channel
    when "telegram" then user.telegram_chat_id.present?
    when "email" then user.email.present? && !user.telegram_generated_email?
    else false
    end
  end

  def already_sent?(game, date, user_id)
    PostGameStatsReminderDelivery.exists?(game_id: game.id, user_id: user_id, occurrence_date: date)
  end

  # Сначала занимаем отметку (уникальный индекс не пустит второй запуск), потом
  # шлём синхронно (включая email), чтобы после финальных проверок письмо не
  # уехало позже в тихие часы или после отписки. Не доставили — снимаем отметку.
  def send_once(game, date, user)
    delivery = claim_delivery(game, date, user)
    return unless delivery

    result = NotificationDelivery.deliver(user: user, notification: notification_for(game, date), sync: true)
    delivery.destroy unless delivered_successfully?(result)
  rescue StandardError
    delivery&.destroy
    raise
  end

  def delivered_successfully?(result)
    return false if result.nil? || result == false
    return result["ok"] == true || result[:ok] == true if result.is_a?(Hash)

    true
  end

  def claim_delivery(game, date, user)
    PostGameStatsReminderDelivery.create!(game: game, user: user, occurrence_date: date, sent_at: Time.current)
  rescue ActiveRecord::RecordNotUnique
    nil
  end

  def notification_for(game, date)
    game_url = url_helpers.game_url(game, host: app_host, anchor: STATS_ANCHOR)
    settings_url = url_helpers.notifications_account_url(host: app_host, anchor: SETTINGS_ANCHOR)
    signed = game.signed_id(expires_in: 7.days, purpose: "mark_not_happened")
    not_happened_url = "#{url_helpers.game_url(game, host: app_host)}?mark_not_happened=#{CGI.escape(signed)}"

    NotificationDelivery::Notification.new(
      subject: ->(locale) { I18n.t("user_mailer.notification.stats_subject", locale: locale) },
      body: ->(locale) { reminder_text(game, date, locale, game_url, settings_url) },
      actions: ->(locale) { reminder_actions(locale, game_url, not_happened_url) }
    )
  end

  def reminder_text(game, date, locale, game_url, settings_url)
    datetime = [
      I18n.l(date, format: :telegram, locale: locale),
      Telegram::Helpers::GameFormatting.format_time_hhmm(game.time, locale: locale)
    ].compact.join(" ")
    text = Telegram::I18n.t(:post_game_stats_reminder, locale: locale, datetime: datetime)
    unsubscribe = Telegram::I18n.t(:post_game_stats_unsubscribe, locale: locale)
    "#{text}\n\n#{game_url}\n\n#{unsubscribe}\n#{settings_url}"
  end

  def reminder_actions(locale, game_url, not_happened_url)
    [
      { label: Telegram::I18n.t(:fill_stats, locale: locale), url: game_url },
      { label: Telegram::I18n.t(:game_did_not_happen, locale: locale), url: not_happened_url }
    ]
  end

  def url_helpers
    Rails.application.routes.url_helpers
  end

  def app_host
    ENV.fetch("APP_HOST", "http://localhost:3000")
  end

  # Занятие всё ещё требует напоминания: оно есть в расписании, не отменено,
  # карточка серии ещё относится к этой дате (иначе #game-stats ведёт на другое
  # занятие) и никто не внёс за него ни статистику, ни счёт.
  def occurrence_open?(game, date)
    return false unless game.occurrence_date?(date) && !game.cancelled_on?(date)
    return false if game.series? && game.display_date_for_show != date

    !stats_filled?(game, date)
  end

  # Окно занятия — от его начала до начала следующего: у серии одна игра
  # хранит записи всех занятий, и вчерашний счёт сегодняшнее не закрывает.
  def stats_filled?(game, date)
    from = game.occurrence_starts_at(date)
    following = game.occurrence_after(date)
    to = following && game.occurrence_starts_at(following)

    entries = PlayerStatisticEntry.where(game_id: game.id).where("recorded_at >= ?", from)
    entries = entries.where("recorded_at < ?", to) if to
    return true if entries.exists?

    matches = Match.where(game_id: game.id).where("played_at >= ?", from)
    matches = matches.where("played_at < ?", to) if to
    matches.exists?
  end

  # Последнее занятие, которое уже началось: так находим дату у задач, что
  # встали в очередь до появления аргумента.
  def latest_occurrence_date(game, now = Time.current)
    day = game.occurrence_on_or_before(now.in_time_zone(game.creator_time_zone).to_date)
    day = game.occurrence_before(day) if day && game.occurrence_starts_at(day) > now
    day
  end

  def zone_for(user, game)
    ActiveSupport::TimeZone[user.timezone_or_default] ||
      ActiveSupport::TimeZone[game.creator_time_zone] || Time.zone
  end

  # Сам момент, если он вне тихих часов получателя, иначе — ближайшие 09:00 по
  # его часам (после 22:00 — завтрашние, до 09:00 — сегодняшние).
  def next_allowed_time(time, zone)
    local = time.in_time_zone(zone)
    return time unless local.hour >= QUIET_HOURS_START || local.hour < QUIET_HOURS_END

    day = local.hour >= QUIET_HOURS_START ? local.to_date + 1 : local.to_date
    zone.local(day.year, day.month, day.day, QUIET_HOURS_END)
  end

  def reschedule_recurring_reminder(game)
    day, reminder_at = game.next_post_game_stats_reminder
    return unless reminder_at && reminder_at > Time.current

    game.cancel_post_game_stats_reminder if game.post_game_stats_reminder_job_id.present?

    enqueued = PostGameStatsReminderJob.set(wait_until: reminder_at).perform_later(game.id, day)
    jid = if enqueued.respond_to?(:provider_job_id)
      enqueued.provider_job_id
    elsif enqueued.respond_to?(:job_id)
      enqueued.job_id
    end
    game.update_column(:post_game_stats_reminder_job_id, jid) if jid
  end
end
