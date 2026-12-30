require "test_helper"
require "ostruct"

class PostGameStatsReminderJobTest < ActiveJob::TestCase
    include ActionMailer::TestHelper

    # Понедельник; игра в 18:00 по Екатеринбургу (UTC+5) длится час по умолчанию,
    # так что напоминание наступает в 20:00 по Екатеринбургу — 15:00 UTC.
    DAY = Date.new(2026, 9, 7)
    NEXT_DAY = Date.new(2026, 9, 10)

    setup do
      @organizer = users(:one)
      prepare_user(@organizer, 111, "Asia/Yekaterinburg")
    end

    test "does nothing when game is missing" do
      with_stubbed_singleton_method(Telegram::Api, :send_with_buttons, ->(*) { flunk "should not send message" }) do
        PostGameStatsReminderJob.perform_now(-1)
      end
      assert_nil Game.find_by(id: -1)
    end

    test "the reminder is scheduled an hour after the occurrence ends" do
      game = build_game
      travel_to Time.utc(2026, 9, 1) do
        assert_equal [ DAY, game.occurrence_ends_at(DAY) + 1.hour ], game.next_post_game_stats_reminder
        assert_equal game.occurrence_ends_at(DAY) + 1.hour, game.scheduled_post_game_stats_reminder_time
        assert_equal Time.utc(2026, 9, 7, 15, 0), game.scheduled_post_game_stats_reminder_time
      end
    end

    test "a game without an end time still counts its default duration" do
      game = build_game(duration_minutes: 90)

      assert_equal Time.utc(2026, 9, 7, 15, 30), game.post_game_stats_reminder_at(DAY)
    end

    test "legacy job with only a game id sends the reminder with action buttons to the game creator" do
      game = games(:one)
      game.user.update_columns(telegram_chat_id: 123_456, telegram_locale: "en", notification_channel: "telegram")
      sent = nil

      travel_to Time.utc(2026, 12, 30, 6, 0) do
        with_stubbed_singleton_method(Telegram::Api, :send_with_buttons, ->(*args, **) { sent = args }) do
          PostGameStatsReminderJob.perform_now(game.id)
        end
      end

      assert_equal 123_456, sent[0]
      assert_includes sent[1], "Please fill in the statistics on GetCourt"
      assert_includes sent[1], "http://localhost:3000/games/#{game.id}#game-stats"
      assert_includes sent[1], "http://localhost:3000/account/notifications#post-game-stats-reminders"
      assert_equal "Fill stats", sent[2][0][0][:text]
      assert_equal "http://localhost:3000/games/#{game.id}#game-stats", sent[2][0][0][:url]
      assert sent[2].flatten.none? { |button| button.key?(:callback_data) }
      assert_equal "Game did not happen", sent[2][1][0][:text]
      assert_includes sent[2][1][0][:url], "mark_not_happened="
    end

    test "recurring game reschedules next reminder and stores new job id" do
      game = games(:one)
      game.update!(
        recurring: true,
        date: Date.current + 7.days,
        time: "10:30",
        post_game_stats_reminder_job_id: "old-job-id"
      )
      game.user.update_columns(telegram_chat_id: 123_456, notification_channel: "telegram")

      wait_until_seen = nil
      enqueued = OpenStruct.new(provider_job_id: "new-job-id")
      setter = Object.new
      setter.define_singleton_method(:perform_later) { |*_args| enqueued }

      with_stubbed_singleton_method(PostGameStatsReminderJob, :set, ->(wait_until:) { wait_until_seen = wait_until; setter }) do
        with_stubbed_singleton_method(game, :cancel_post_game_stats_reminder, true) do
          with_stubbed_singleton_method(Telegram::Api, :send_with_buttons, ->(*) { }) do
            PostGameStatsReminderJob.perform_now(game.id)
          end
        end
      end

      assert wait_until_seen.present?
      assert wait_until_seen > Time.current
      assert_equal "new-job-id", game.reload.post_game_stats_reminder_job_id
    end

    test "after a session the next reminder is enqueued for the next session with its date" do
      game = build_series
      base = game.post_game_stats_reminder_at(DAY)

      travel_to base do
        assert_enqueued_with(job: PostGameStatsReminderJob, args: [ game.id, NEXT_DAY ], at: game.post_game_stats_reminder_at(NEXT_DAY)) do
          capture_telegram { PostGameStatsReminderJob.perform_now(game.id, DAY) }
        end
      end
    end

    # Серия «пн + чт»: после понедельника напоминание должно ждать четверга, а
    # не следующего понедельника — шаг в неделю проскакивал занятие.
    test "the next reminder lands on the next session of the schedule" do
      game = build_series

      travel_to Time.zone.local(2026, 9, 7, 22, 0) do
        assert_equal [ NEXT_DAY, game.occurrence_ends_at(NEXT_DAY) + 1.hour ], game.next_post_game_stats_reminder
      end
    end

    # У занятия в 22:00 напоминание приходится на ночь следующих суток:
    # сегодняшний день к этому моменту ещё не отыгран.
    test "a reminder that fires after midnight still sees today's session" do
      game = build_series(time: "22:00", occurrence_dates: %w[2026-09-07 2026-09-08])

      travel_to game.post_game_stats_reminder_at(DAY) do
        assert_equal [ Date.new(2026, 9, 8), game.post_game_stats_reminder_at(Date.new(2026, 9, 8)) ],
                     game.next_post_game_stats_reminder
      end
    end

    # Расписание кончилось — напоминать больше не о чем.
    test "a finished schedule gets no further reminder" do
      game = build_series

      travel_to Time.zone.local(2026, 9, 10, 22, 0) do
        assert_nil game.next_post_game_stats_reminder
      end
    end

    test "a cancelled session is skipped when scheduling" do
      game = build_series
      PrebookingCancellation.create!(game: game, date: DAY, user: @organizer)

      travel_to Time.utc(2026, 9, 1) do
        assert_equal NEXT_DAY, game.next_post_game_stats_reminder.first
      end
    end

    test "does not send reminder when creator has no telegram chat id and no email" do
      game = build_game
      @organizer.update_columns(telegram_chat_id: nil, notification_channel: "telegram", email: nil)

      sent = run_main(game, DAY)

      assert_empty sent
      assert_equal 0, PostGameStatsReminderDelivery.count
    end

    test "sends reminder by email synchronously inside the job after final checks" do
      game = build_game
      @organizer.update_columns(email: "stats-reminder@example.com", locale: "en", notification_channel: "email")

      assert_enqueued_emails 0 do
        assert_emails 1 do
          sent = run_main(game, DAY)
          assert_empty sent
        end
      end
      assert_equal 1, PostGameStatsReminderDelivery.count
    end

    test "email reminder waking up in quiet hours or after unsubscribe sends no email" do
      game = build_game
      @organizer.update_columns(email: "stats-quiet@example.com", locale: "en", notification_channel: "email")

      assert_emails 0 do
        assert_enqueued_with(job: PostGameStatsReminderJob, args: [ game.id, DAY, @organizer.id ], at: Time.utc(2026, 9, 8, 4, 0)) do
          travel_to(Time.utc(2026, 9, 7, 17, 5)) { PostGameStatsReminderJob.perform_now(game.id, DAY, @organizer.id) } # 22:05 EKAT
        end
      end

      @organizer.update_columns(notify_post_game_stats: false)
      assert_emails 0 do
        travel_to(Time.utc(2026, 9, 8, 4, 0)) { PostGameStatsReminderJob.perform_now(game.id, DAY, @organizer.id) }
      end
      assert_equal 0, PostGameStatsReminderDelivery.count
    end

    # --- получатели --------------------------------------------------------

    test "reminds the organizer and confirmed participants, but not pending ones or guests" do
      game = build_game
      confirmed = join(game, users(:two), 222, "Europe/Moscow")
      pending = users(:three)
      prepare_user(pending, 333, "Europe/Moscow")
      Participation.create!(game: game, user: pending, status: "pending", created_at: Time.utc(2026, 9, 1))
      Participation.create!(game: game, guest_name: "Guest", status: "approved", created_at: Time.utc(2026, 9, 1))

      sent = run_main(game, DAY)

      assert_equal [ 111, 222 ].sort, sent.map(&:first).sort
      assert_equal [ @organizer.id, confirmed.id ].sort, PostGameStatsReminderDelivery.pluck(:user_id).sort
    end

    test "each recipient gets the reminder once even if the job runs again" do
      game = build_game
      join(game, users(:two), 222, "Europe/Moscow")

      first = run_main(game, DAY)
      second = run_main(game, DAY)

      assert_equal 2, first.size
      assert_empty second
      assert_equal 2, PostGameStatsReminderDelivery.count
    end

    test "a failed delivery does not use up the reminder" do
      game = build_game

      [ false, nil, {}, { "ok" => false, "error_code" => 429 } ].each do |failure|
        with_stubbed_singleton_method(NotificationDelivery, :deliver, failure) do
          travel_to game.post_game_stats_reminder_at(DAY) { PostGameStatsReminderJob.perform_now(game.id, DAY) }
        end
        assert_equal 0, PostGameStatsReminderDelivery.count, "expected #{failure.inspect} to clear delivery mark"
      end

      assert_equal 1, run_main(game, DAY).size
    end

    test "a network error for one recipient does not stop the others" do
      game = build_game
      join(game, users(:two), 222, "Europe/Moscow")
      calls = []

      stub = ->(*args, **) {
        calls << args[0]
        raise Net::ReadTimeout, "boom" if args[0] == 111
        { "ok" => true }
      }

      with_stubbed_singleton_method(Telegram::Api, :send_with_buttons, stub) do
        travel_to(game.post_game_stats_reminder_at(DAY)) { PostGameStatsReminderJob.perform_now(game.id, DAY) }
      end

      assert_equal [ 111, 222 ].sort, calls.sort
      assert_equal [ users(:two).id ], PostGameStatsReminderDelivery.pluck(:user_id)
    end

    test "an unsubscribe during delivery to an earlier recipient stops the next recipient" do
      game = build_game
      second = join(game, users(:two), 222, "Europe/Moscow")
      calls = []

      stub = ->(*args, **) {
        calls << args[0]
        second.update_columns(notify_post_game_stats: false) if args[0] == 111
        { "ok" => true }
      }

      with_stubbed_singleton_method(Telegram::Api, :send_with_buttons, stub) do
        travel_to(game.post_game_stats_reminder_at(DAY)) { PostGameStatsReminderJob.perform_now(game.id, DAY) }
      end

      assert_equal [ 111 ], calls
      assert_equal [ @organizer.id ], PostGameStatsReminderDelivery.pluck(:user_id)
    end

    test "series: a participant who joined after the session ended or left is not reminded for it" do
      game = build_series
      early = join(game, users(:two), 222, "Europe/Moscow")
      late = users(:three)
      prepare_user(late, 333, "Europe/Moscow")
      # Вступил вечером после конца понедельничного занятия (19:00 по Екатеринбургу).
      Participation.create!(game: game, user: late, status: "approved", created_at: Time.utc(2026, 9, 7, 16, 0))

      monday = run_main(game, DAY)
      assert_equal [ 111, 222 ].sort, monday.map(&:first).sort

      # К четвергу состав другой: ранний участник выбыл, поздний уже в составе.
      game.participations.find_by(user: early).destroy

      thursday = run_main(game, NEXT_DAY)
      assert_equal [ 111, 333 ].sort, thursday.map(&:first).sort
      assert_equal 2, PostGameStatsReminderDelivery.where(user_id: @organizer.id).count
    end

    # --- тихие часы и часовые пояса ----------------------------------------

    test "quiet hours boundaries are 22:00 inclusive to 09:00 exclusive in the recipient's zone" do
      zone = ActiveSupport::TimeZone["Asia/Yekaterinburg"]
      job = PostGameStatsReminderJob.new
      shift = ->(hour, min, sec) { job.send(:next_allowed_time, zone.local(2026, 9, 7, hour, min, sec), zone) }

      assert_equal zone.local(2026, 9, 7, 21, 59, 59), shift.(21, 59, 59)
      assert_equal zone.local(2026, 9, 8, 9, 0, 0), shift.(22, 0, 0)
      assert_equal zone.local(2026, 9, 8, 9, 0, 0), shift.(23, 59, 59)
      assert_equal zone.local(2026, 9, 7, 9, 0, 0), shift.(0, 0, 0)
      assert_equal zone.local(2026, 9, 7, 9, 0, 0), shift.(8, 59, 59)
      assert_equal zone.local(2026, 9, 7, 9, 0, 0), shift.(9, 0, 0)
      assert_equal zone.local(2026, 9, 7, 12, 0, 0), shift.(12, 0, 0)
    end

    test "a reminder due at 21:59 goes out immediately" do
      game = build_game(time: "19:59")

      assert_equal 1, run_main(game, DAY).size
    end

    test "a reminder due exactly at 22:00 is moved to 09:00 the next morning" do
      game = build_game(time: "20:00")
      due = Time.utc(2026, 9, 8, 4, 0) # 09:00 по Екатеринбургу

      sent = nil
      assert_enqueued_with(job: PostGameStatsReminderJob, args: [ game.id, DAY, @organizer.id ], at: due) do
        sent = run_main(game, DAY)
      end

      assert_empty sent
      assert_equal 0, PostGameStatsReminderDelivery.count
    end

    test "a reminder due at 08:59 waits for 09:00 of the same day and 09:00 itself goes out" do
      early = build_game(time: "06:59")
      assert_enqueued_with(job: PostGameStatsReminderJob, args: [ early.id, DAY, @organizer.id ], at: Time.utc(2026, 9, 7, 4, 0)) do
        assert_empty run_main(early, DAY)
      end

      on_time = build_game(time: "07:00")
      assert_equal 1, run_main(on_time, DAY).size
    end

    test "each recipient's quiet hours are counted in their own time zone" do
      game = build_game
      new_york = join(game, users(:two), 222, "America/New_York")
      tokyo = join(game, users(:three), 333, "Asia/Tokyo")

      sent = nil
      # 15:00 UTC: в Екатеринбурге 20:00, в Нью-Йорке 11:00, в Токио 00:00 следующего дня.
      assert_enqueued_with(job: PostGameStatsReminderJob, args: [ game.id, DAY, tokyo.id ], at: Time.utc(2026, 9, 8, 0, 0)) do
        sent = run_main(game, DAY)
      end

      assert_equal [ 111, 222 ].sort, sent.map(&:first).sort
      assert_equal [ @organizer.id, new_york.id ].sort, PostGameStatsReminderDelivery.pluck(:user_id).sort

      sent = capture_telegram do
        travel_to(Time.utc(2026, 9, 8, 0, 0)) { PostGameStatsReminderJob.perform_now(game.id, DAY, tokyo.id) }
      end
      assert_equal [ 333 ], sent.map(&:first)
    end

    test "a session ending before midnight with the reminder after it is sent on the next morning" do
      game = build_series(time: "22:30", occurrence_dates: %w[2026-09-07 2026-09-08])
      base = game.post_game_stats_reminder_at(DAY)
      assert_equal Time.utc(2026, 9, 7, 19, 30), base # 00:30 8 сентября по Екатеринбургу

      assert_enqueued_with(job: PostGameStatsReminderJob, args: [ game.id, DAY, @organizer.id ], at: Time.utc(2026, 9, 8, 4, 0)) do
        assert_empty run_main(game, DAY)
      end

      sent = capture_telegram do
        travel_to(Time.utc(2026, 9, 8, 4, 0)) { PostGameStatsReminderJob.perform_now(game.id, DAY, @organizer.id) }
      end

      assert_equal [ 111 ], sent.map(&:first)
      assert_equal [ DAY ], PostGameStatsReminderDelivery.pluck(:occurrence_date)
    end

    test "the actual send time is checked: a delayed job that wakes up in quiet hours is postponed again" do
      game = build_game

      sent = nil
      # 23:30 по Екатеринбургу — тихие часы, хотя базовое время давно прошло.
      assert_enqueued_with(job: PostGameStatsReminderJob, args: [ game.id, DAY, @organizer.id ], at: Time.utc(2026, 9, 8, 4, 0)) do
        sent = capture_telegram do
          travel_to(Time.utc(2026, 9, 7, 18, 30)) { PostGameStatsReminderJob.perform_now(game.id, DAY, @organizer.id) }
        end
      end

      assert_empty sent
    end

    test "a delayed job that wakes up before the reminder time sends nothing" do
      game = build_game

      assert_no_enqueued_jobs only: PostGameStatsReminderJob do
        sent = capture_telegram do
          travel_to(game.post_game_stats_reminder_at(DAY) - 1.minute) do
            PostGameStatsReminderJob.perform_now(game.id, DAY, @organizer.id)
          end
        end
        assert_empty sent
      end
    end

    # --- перепроверка перед отправкой --------------------------------------

    test "does not send when someone has entered statistics for the session" do
      game = build_game
      PlayerStatisticEntry.create!(
        user: @organizer, game: game, actor: @organizer, source: "web",
        data: { "singles_hours" => 1 }, recorded_at: Time.utc(2026, 9, 7, 14, 30)
      )

      assert_empty run_main(game, DAY)
      assert_equal 0, PostGameStatsReminderDelivery.count
    end

    test "does not send when a score was entered for the session" do
      game = build_game
      Match.create!(user: @organizer, game: game, mode: "singles", outcome: "win", played_at: Time.utc(2026, 9, 7, 14, 0))

      assert_empty run_main(game, DAY)
    end

    test "statistics entered before a postponed send cancel the postponed reminder" do
      game = build_game
      tokyo = join(game, users(:two), 222, "Asia/Tokyo")
      run_main(game, DAY)
      assert_equal 1, PostGameStatsReminderDelivery.count # организатор получил сразу, токиец ждёт 09:00

      Match.create!(user: @organizer, game: game, mode: "singles", outcome: "win", played_at: Time.utc(2026, 9, 7, 16, 0))

      sent = capture_telegram do
        travel_to(Time.utc(2026, 9, 8, 0, 0)) { PostGameStatsReminderJob.perform_now(game.id, DAY, tokyo.id) }
      end

      assert_empty sent
      assert_equal 1, PostGameStatsReminderDelivery.count
    end

    test "statistics of an earlier session do not silence the next one" do
      game = build_series
      PlayerStatisticEntry.create!(
        user: @organizer, game: game, actor: @organizer, source: "web",
        data: { "singles_hours" => 1 }, recorded_at: Time.utc(2026, 9, 7, 14, 30)
      )

      assert_empty run_main(game, DAY)
      assert_equal [ 111 ], run_main(game, NEXT_DAY).map(&:first)
    end

    test "a match played on Monday and recorded after Thursday's start closes Monday, not Thursday" do
      game = build_series
      Match.create!(
        user: @organizer, game: game, mode: "singles", outcome: "win",
        played_at: Time.utc(2026, 9, 7, 13, 30), # 18:30 пн по Екатеринбургу
        created_at: Time.utc(2026, 9, 10, 14, 0) # 19:00 чт по Екатеринбургу
      )

      assert_empty run_main(game, DAY)
      assert_equal [ 111 ], run_main(game, NEXT_DAY).map(&:first)
    end

    test "series reminder is skipped after roster resets to the next occurrence" do
      game = build_series(time: "10:00", occurrence_dates: %w[2026-09-07 2026-09-08])
      noon_after_game = Time.utc(2026, 9, 7, 7, 0) # 12:00 7 сентября по Екатеринбургу

      travel_to(noon_after_game) do
        assert PostGameStatsReminderJob.new.send(:occurrence_open?, game, DAY)
      end

      game.update_columns(last_participations_reset_at: Date.new(2026, 9, 8))

      sent = capture_telegram do
        travel_to(noon_after_game) { PostGameStatsReminderJob.perform_now(game.id, DAY, @organizer.id) }
      end

      assert_empty sent
      assert_equal 0, PostGameStatsReminderDelivery.count
    end

    test "does not send for a cancelled session, also when it was cancelled after queueing" do
      game = build_game(time: "20:00")
      run_main(game, DAY) # 22:00 — отложено на утро
      PrebookingCancellation.create!(game: game, date: DAY, user: @organizer)

      sent = capture_telegram do
        travel_to(Time.utc(2026, 9, 8, 4, 0)) { PostGameStatsReminderJob.perform_now(game.id, DAY, @organizer.id) }
      end

      assert_empty sent
    end

    test "does not send for a date that is no longer in the schedule" do
      game = build_series

      assert_empty run_main(game, Date.new(2026, 9, 8))
    end

    test "unsubscribed users are not reminded" do
      game = build_game
      join(game, users(:two), 222, "Europe/Moscow")
      users(:two).update_columns(notify_post_game_stats: false)

      assert_equal [ 111 ], run_main(game, DAY).map(&:first)
    end

    test "an organizer who unsubscribed is not reminded either" do
      game = build_game
      @organizer.update_columns(notify_post_game_stats: false)

      assert_empty run_main(game, DAY)
    end

    test "unsubscribing while a reminder is postponed stops it" do
      game = build_game
      tokyo = join(game, users(:two), 222, "Asia/Tokyo")
      run_main(game, DAY)
      tokyo.update_columns(notify_post_game_stats: false)

      sent = capture_telegram do
        travel_to(Time.utc(2026, 9, 8, 0, 0)) { PostGameStatsReminderJob.perform_now(game.id, DAY, tokyo.id) }
      end

      assert_empty sent
    end

    test "a participant who left before the postponed send is not reminded" do
      game = build_game
      tokyo = join(game, users(:two), 222, "Asia/Tokyo")
      run_main(game, DAY)
      game.participations.find_by(user: tokyo).destroy

      sent = capture_telegram do
        travel_to(Time.utc(2026, 9, 8, 0, 0)) { PostGameStatsReminderJob.perform_now(game.id, DAY, tokyo.id) }
      end

      assert_empty sent
    end

    # --- текст -------------------------------------------------------------

    test "the message links the game stats anchor and the unsubscribe checkbox in each locale" do
      game = build_game
      join(game, users(:two), 222, "Europe/Moscow", "ru")
      join(game, users(:three), 333, "Europe/Madrid", "es")

      sent = run_main(game, DAY).to_h { |args| [ args[0], args[1] ] }

      { 111 => "en", 222 => "ru", 333 => "es" }.each do |chat_id, locale|
        text = sent.fetch(chat_id)
        assert_includes text, "http://localhost:3000/games/#{game.id}#game-stats"
        assert_includes text, Telegram::I18n.t(:post_game_stats_unsubscribe, locale: locale)
        assert_includes text, "http://localhost:3000/account/notifications#post-game-stats-reminders"
      end
      assert_equal 3, sent.values.map { |text| text.lines.first }.uniq.size
    end

    private

    def prepare_user(user, chat_id, zone, locale = "en")
      user.update_columns(
        telegram_chat_id: chat_id, timezone: zone, telegram_locale: locale,
        notification_channel: "telegram", notify_post_game_stats: true
      )
      user
    end

    def build_game(time: "18:00", **attrs)
      Game.create!({ court: courts(:one), user: @organizer, date: DAY, time: time }.merge(attrs)).tap { enqueued_jobs.clear }
    end

    def build_series(time: "18:00", occurrence_dates: %w[2026-09-07 2026-09-10])
      build_game(time: time, occurrence_dates: occurrence_dates)
    end

    def join(game, user, chat_id, zone, locale = "en")
      prepare_user(user, chat_id, zone, locale)
      Participation.create!(game: game, user: user, status: "approved", created_at: Time.utc(2026, 9, 1))
      user
    end

    def capture_telegram
      sent = []
      with_stubbed_singleton_method(Telegram::Api, :send_with_buttons, ->(*args, **) { sent << args; { "ok" => true } }) { yield }
      sent
    end

    # Главный запуск ровно в момент «конец занятия + 1 час».
    def run_main(game, date)
      capture_telegram do
        travel_to(game.post_game_stats_reminder_at(date)) { PostGameStatsReminderJob.perform_now(game.id, date) }
      end
    end

    def with_stubbed_singleton_method(target, method_name, replacement)
      singleton = target.singleton_class
      had_method = singleton.method_defined?(method_name) || singleton.private_method_defined?(method_name)
      original = singleton.instance_method(method_name) if had_method
      callable = replacement.respond_to?(:call) ? replacement : ->(*) { replacement }

      singleton.define_method(method_name) do |*args, **kwargs, &block|
        callable.call(*args, **kwargs, &block)
      end

      yield
    ensure
      if had_method
        singleton.define_method(method_name, original)
      else
        singleton.remove_method(method_name)
      end
    end
end
