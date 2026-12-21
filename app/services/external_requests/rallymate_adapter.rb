require "json"
require "nokogiri"
require "uri"

module ExternalRequests
  class RallymateAdapter
    SOURCE_NAME = "rallymate".freeze

    def initialize(env: ENV, http_client: nil)
      @env = env
      @http_client = http_client
    end

    def configured?
      games_url.present?
    end

    def fetch
      return [] unless configured?

      client = @http_client || build_client
      return [] unless authenticate_if_needed(client)

      response = client.get(games_url)
      unless response.is_a?(Net::HTTPSuccess)
        Rails.logger.warn("[ExternalRequests::RallymateAdapter] HTTP #{response.code} for #{games_url}")
        return []
      end

      if json_response?(response)
        parse_json_items(response.body)
      else
        parse_html_items(response.body)
      end
    rescue StandardError => e
      Rails.logger.warn("[ExternalRequests::RallymateAdapter] #{e.class}: #{e.message}")
      []
    end

    private

    def base_url
      @env["RALLYMATE_BASE_URL"].presence || "https://rallymate.ru"
    end

    def games_url
      @env["RALLYMATE_GAMES_URL"].to_s.strip
    end

    def default_sport
      @env["RALLYMATE_DEFAULT_SPORT"].presence || "Tennis"
    end

    def default_city
      @env["RALLYMATE_DEFAULT_CITY"].presence
    end

    def build_client
      HttpClient.new(
        cookie: @env["RALLYMATE_SESSION_COOKIE"],
        bearer_token: @env["RALLYMATE_API_TOKEN"]
      )
    end

    def authenticate_if_needed(client)
      login_url = @env["RALLYMATE_LOGIN_URL"].to_s.strip
      login_user = @env["RALLYMATE_EMAIL"].presence || @env["RALLYMATE_USERNAME"].presence
      password = @env["RALLYMATE_PASSWORD"].to_s
      return true if login_url.blank? || login_user.blank? || password.blank?

      creds = {
        email: login_user,
        username: login_user,
        password: password
      }
      response = @env["RALLYMATE_LOGIN_FORMAT"] == "form" ?
        client.post_form(login_url, creds) :
        client.post_json(login_url, creds)

      return true if response.is_a?(Net::HTTPSuccess)

      Rails.logger.warn("[ExternalRequests::RallymateAdapter] Login failed with HTTP #{response.code}")
      false
    end

    def json_response?(response)
      content_type = response["content-type"].to_s
      content_type.include?("json") || response.body.to_s.lstrip.start_with?("[", "{")
    end

    def parse_json_items(body)
      parsed = JSON.parse(body.to_s)
      records = case parsed
      when Array then parsed
      when Hash
        %w[items data games requests results].each do |key|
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

        raw_url = record["url"] || record["link"] || record["source_url"] || record["permalink"]
        source_url = if raw_url.present?
          URI.join(base_url, raw_url.to_s).to_s
        elsif record["id"].present?
          URI.join(base_url, "/games/#{record["id"]}").to_s
        end
        next if source_url.blank?

        description = record["description"] || record["text"] || record["comment"] || record["title"]
        raw_text = [ record["title"], record["description"] || record["text"] || record["comment"] ].compact_blank.uniq.join("\n")

        {
          source: SOURCE_NAME,
          source_url: source_url,
          kind: normalize_kind(record["kind"] || record["type"]),
          city: record["city"].presence || default_city,
          sport: normalize_sport(record["sport"]),
          skill_level: record["skill_level"] || record["level"],
          description: description.to_s.strip.presence || raw_text.presence,
          raw_text: raw_text.presence,
          proposed_date: record["date"] || record["proposed_date"],
          proposed_time: record["time"] || record["proposed_time"],
          court_name: record["court"] || record["court_name"] || record["club"]
        }
      end
    end

    def parse_html_items(body)
      doc = Nokogiri::HTML(body.to_s)
      seen = {}

      doc.css("a[href]").filter_map do |link|
        href = link["href"].to_s.strip
        next if href.blank? || href.start_with?("#", "javascript:", "mailto:")
        next unless href.match?(%r{/(?:games?|requests?|matches?|partners?|slots?|events?)/[\w-]+}i)

        url = URI.join(base_url, href).to_s
        next if seen[url]

        seen[url] = true
        container = link.ancestors("article, li, [data-game], [data-request]").first || link.parent || link
        text = container.text.to_s.squish
        next if text.length < 10

        {
          source: SOURCE_NAME,
          source_url: url,
          kind: "partner",
          city: default_city,
          sport: default_sport,
          description: text.truncate(500),
          raw_text: text.truncate(2_000)
        }
      end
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
