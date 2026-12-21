require "json"
require "uri"

module ExternalRequests
  class Setka360Adapter
    SOURCE_NAME = "setka360".freeze

    def initialize(env: ENV, http_client: nil)
      @env = env
      @http_client = http_client
    end

    def configured?
      endpoint_url.present?
    end

    def fetch
      return [] unless configured?

      client = @http_client || build_client
      response = client.get(endpoint_url)
      unless response.is_a?(Net::HTTPSuccess)
        Rails.logger.warn("[ExternalRequests::Setka360Adapter] HTTP #{response.code} for #{endpoint_url}")
        return []
      end

      parse_json_items(response.body)
    rescue StandardError => e
      Rails.logger.warn("[ExternalRequests::Setka360Adapter] #{e.class}: #{e.message}")
      []
    end

    private

    def bot_username
      @env["SETKA360_BOT_USERNAME"].presence.to_s.delete_prefix("@").presence || "setka360bot"
    end

    def endpoint_url
      @env["SETKA360_API_URL"].presence || @env["SETKA360_WEBAPP_URL"].presence
    end

    def default_sport
      @env["SETKA360_DEFAULT_SPORT"].presence || "Tennis"
    end

    def default_city
      @env["SETKA360_DEFAULT_CITY"].presence
    end

    def build_client
      headers = {}
      headers["X-Telegram-Init-Data"] = @env["SETKA360_INIT_DATA"] if @env["SETKA360_INIT_DATA"].present?
      HttpClient.new(
        cookie: @env["SETKA360_WEBAPP_COOKIE"],
        bearer_token: @env["SETKA360_API_TOKEN"],
        extra_headers: headers
      )
    end

    def parse_json_items(body)
      parsed = JSON.parse(body.to_s)
      records = case parsed
      when Array then parsed
      when Hash
        %w[items data messages games requests results].each do |key|
          return normalize_records(parsed[key]) if parsed[key].is_a?(Array)
        end
        []
      else
        []
      end

      normalize_records(records)
    end

    def normalize_records(records)
      records.filter_map do |record|
        next unless record.is_a?(Hash)

        text = record["description"] || record["text"] || record["message"] || record["title"]
        next if text.to_s.strip.blank?

        source_url = build_source_url(record)
        next if source_url.blank?

        {
          source: SOURCE_NAME,
          source_url: source_url,
          kind: normalize_kind(record["kind"] || record["type"]),
          city: record["city"].presence || default_city,
          sport: normalize_sport(record["sport"]),
          skill_level: record["skill_level"] || record["level"],
          description: text.to_s.strip.truncate(500),
          raw_text: text.to_s.strip.truncate(2_000),
          proposed_date: record["date"] || record["proposed_date"],
          proposed_time: record["time"] || record["proposed_time"],
          court_name: record["court"] || record["court_name"] || record["club"]
        }
      end
    end

    def build_source_url(record)
      raw_url = record["url"] || record["link"] || record["source_url"]
      return raw_url.to_s.strip if raw_url.present?

      item_id = record["id"] || record["message_id"]
      base = "https://t.me/#{bot_username}"
      item_id.present? ? "#{base}?start=#{URI.encode_www_form_component(item_id.to_s)}" : base
    end

    def normalize_kind(raw)
      candidate = raw.to_s.strip.downcase
      return candidate if PlayRequest::KINDS.include?(candidate)

      case candidate
      when /coach|тренер/ then "coach"
      when /coaching|урок|заняти/ then "coaching"
      when /slot|слот/ then "slot"
      when /court|корт/ then "court"
      when /equip|ракет|инвентар/ then "equipment"
      else "partner"
      end
    end

    def normalize_sport(raw)
      candidate = raw.to_s.strip
      match = SportCatalog::SPORTS.find { |sport| sport.casecmp?(candidate) }
      match || default_sport
    end
  end
end
