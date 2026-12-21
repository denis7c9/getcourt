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
          date: "2026-12-22",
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
end
