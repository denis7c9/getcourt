require "test_helper"

class ExternalRequests::ImporterTest < ActiveSupport::TestCase
  setup do
    @service_user = User.create!(email: "importer-bot@example.com", name: "GetCourt Importer")
  end

  test "returns empty result when unconfigured" do
    result = ExternalRequests::Importer.new(env: {}).call
    assert_equal 0, result.created
    assert_equal 0, result.skipped
    assert_empty result.errors
  end

  test "rallymate adapter parses JSON items and importer creates deduplicated PlayRequest" do
    payload = {
      games: [
        {
          id: "42",
          title: "Evening doubles in Moscow",
          kind: "partner",
          city: "Moscow",
          sport: "Tennis",
          skill_level: "intermediate",
          date: Date.tomorrow.iso8601,
          time: "19:30",
          court_name: "Luzhniki"
        }
      ]
    }.to_json

    fake_response = Struct.new(:code, :body) do
      def is_a?(klass)
        klass == Net::HTTPSuccess || super
      end

      def [](key)
        key.downcase == "content-type" ? "application/json" : nil
      end
    end.new("200", payload)

    fake_client = Object.new
    fake_client.define_singleton_method(:get) { |_url| fake_response }

    env = {
      "EXTERNAL_REQUESTS_USER_EMAIL" => @service_user.email,
      "RALLYMATE_BASE_URL" => "https://rallymate.ru",
      "RALLYMATE_GAMES_URL" => "https://rallymate.ru/api/games"
    }
    adapter = ExternalRequests::RallymateAdapter.new(env: env, http_client: fake_client)

    assert_difference("PlayRequest.count", 1) do
      result = ExternalRequests::Importer.new(env: env, adapters: [ adapter ]).call
      assert_equal 1, result.created
      assert_empty result.errors
    end

    req = PlayRequest.find_by!(user: @service_user, source_url: "https://rallymate.ru/games/42")
    assert_equal "partner", req.kind
    assert_equal "Moscow", req.city
    assert_equal "RallyMate", req.source_label
    assert_not req.threads_source?
    assert_nil PlayRequest.threads_embed_url(req.source_url)

    assert_no_difference("PlayRequest.count") do
      result = ExternalRequests::Importer.new(env: env, adapters: [ adapter ]).call
      assert_equal 0, result.created
      assert_equal 1, result.skipped
    end
  end

  test "setka360 adapter builds t.me link and parses items" do
    payload = [
      {
        id: "77",
        text: "Ищу пару на падел завтра вечером",
        city: "Moscow",
        sport: "Padel",
        type: "partner"
      }
    ].to_json

    fake_response = Struct.new(:code, :body) do
      def is_a?(klass)
        klass == Net::HTTPSuccess || super
      end

      def [](key)
        key.downcase == "content-type" ? "application/json" : nil
      end
    end.new("200", payload)

    fake_client = Object.new
    fake_client.define_singleton_method(:get) { |_url| fake_response }

    env = {
      "EXTERNAL_REQUESTS_USER_EMAIL" => @service_user.email,
      "SETKA360_BOT_USERNAME" => "setka360bot",
      "SETKA360_API_URL" => "https://collector.example.test/setka360"
    }
    adapter = ExternalRequests::Setka360Adapter.new(env: env, http_client: fake_client)

    assert_difference("PlayRequest.count", 1) do
      result = ExternalRequests::Importer.new(env: env, adapters: [ adapter ]).call
      assert_equal 1, result.created
      assert_empty result.errors
    end

    req = PlayRequest.find_by!(user: @service_user, source_url: "https://t.me/setka360bot?start=77")
    assert_equal "Padel", req.sport
    assert_equal "Setka360", req.source_label
  end

  test "rejects disallowed external hosts in PlayRequest.external_source_from" do
    assert_nil PlayRequest.external_source_from("https://evil.example.com/game/1")
    assert_nil PlayRequest.external_source_from("javascript:alert(1)")
    assert_equal "https://rallymate.ru/games/1", PlayRequest.external_source_from("https://rallymate.ru/games/1#top")
  end

  test "skips explicitly closed non-expired requests without error" do
    url = "https://rallymate.ru/games/99"
    PlayRequest.create!(
      user: @service_user,
      source_url: url,
      kind: "partner",
      sport: "Tennis",
      city: "Moscow",
      description: "Closed game",
      published_at: 1.hour.ago,
      closed_at: 10.minutes.ago
    )

    adapter = build_stub_adapter([ { source_url: url, city: "Moscow", sport: "Tennis", description: "Closed game" } ])
    env = { "EXTERNAL_REQUESTS_USER_EMAIL" => @service_user.email }

    assert_no_difference("PlayRequest.count") do
      result = ExternalRequests::Importer.new(env: env, adapters: [ adapter ]).call
      assert_equal 0, result.created
      assert_equal 1, result.skipped
      assert_empty result.errors
    end
  end

  test "skips past events before publishing" do
    yesterday = (Time.zone.today - 1).iso8601
    today = Time.zone.today.iso8601
    items = [
      { source_url: "https://rallymate.ru/games/past", city: "Moscow", sport: "Tennis", description: "Past", proposed_date: yesterday },
      { source_url: "https://rallymate.ru/games/today", city: "Moscow", sport: "Tennis", description: "Today", proposed_date: today }
    ]

    adapter = build_stub_adapter(items)
    env = { "EXTERNAL_REQUESTS_USER_EMAIL" => @service_user.email }

    assert_difference("PlayRequest.count", 1) do
      result = ExternalRequests::Importer.new(env: env, adapters: [ adapter ]).call
      assert_equal 1, result.created
      assert_equal 1, result.skipped
      assert_empty result.errors
    end

    assert PlayRequest.exists?(user: @service_user, source_url: "https://rallymate.ru/games/today")
    assert_not PlayRequest.exists?(user: @service_user, source_url: "https://rallymate.ru/games/past")
  end

  test "http client strips credentials on cross-origin redirect and blocks https downgrade" do
    captured = []
    client = ExternalRequests::HttpClient.new(
      cookie: "sid=secret",
      bearer_token: "tok123",
      extra_headers: { "X-Telegram-Init-Data" => "init=abc" }
    )

    redirect_cross = Net::HTTPFound.new("1.1", "302", "Found")
    redirect_cross["location"] = "https://other.example.com/feed"
    ok_response = Net::HTTPOK.new("1.1", "200", "OK")

    stub_singleton(Net::HTTP, :start, ->(host, _port, **_opts, &block) {
      http = Object.new
      http.define_singleton_method(:request) do |req|
        captured << {
          host: host,
          auth: req["Authorization"],
          cookie: req["Cookie"],
          init_data: req["X-Telegram-Init-Data"]
        }
        host == "rallymate.ru" ? redirect_cross : ok_response
      end
      block.call(http)
    }) do
      res = client.get("https://rallymate.ru/api/games")
      assert_instance_of Net::HTTPOK, res
    end

    assert_equal 2, captured.size
    assert_equal "Bearer tok123", captured[0][:auth]
    assert_equal "sid=secret", captured[0][:cookie]
    assert_equal "init=abc", captured[0][:init_data]
    assert_nil captured[1][:auth]
    assert_nil captured[1][:cookie]
    assert_nil captured[1][:init_data]

    captured.clear
    downgrade = Net::HTTPFound.new("1.1", "302", "Found")
    downgrade["location"] = "http://rallymate.ru/api/games"

    stub_singleton(Net::HTTP, :start, ->(host, _port, **_opts, &block) {
      http = Object.new
      http.define_singleton_method(:request) do |_req|
        captured << host
        downgrade
      end
      block.call(http)
    }) do
      res = client.get("https://rallymate.ru/api/games")
      assert_instance_of Net::HTTPFound, res
    end

    assert_equal [ "rallymate.ru" ], captured
  end

  private

  def build_stub_adapter(items)
    adapter = Object.new
    adapter.define_singleton_method(:configured?) { true }
    adapter.define_singleton_method(:fetch) { items }
    adapter
  end
end
