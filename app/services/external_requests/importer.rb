module ExternalRequests
  class Importer
    Result = Struct.new(:created, :skipped, :errors, keyword_init: true)

    def initialize(env: ENV, adapters: nil, draft_extractor: nil)
      @env = env
      @adapters = adapters || [
        RallymateAdapter.new(env: env),
        Setka360Adapter.new(env: env)
      ]
      @draft_extractor = draft_extractor
    end

    def call
      result = Result.new(created: 0, skipped: 0, errors: [])
      user = service_user
      unless user
        Rails.logger.info("[ExternalRequests::Importer] Skipped: EXTERNAL_REQUESTS_USER_EMAIL / EXTERNAL_REQUESTS_USER_ID is not configured or user not found")
        return result
      end

      active_adapters = @adapters.select(&:configured?)
      if active_adapters.empty?
        Rails.logger.info("[ExternalRequests::Importer] Skipped: no external sources configured")
        return result
      end

      active_adapters.each do |adapter|
        adapter.fetch.each do |item|
          import_item(user, item, result)
        rescue StandardError => e
          result.errors << "#{item[:source_url]}: #{e.class} #{e.message}"
        end
      end

      result
    end

    private

    def service_user
      if (user_id = @env["EXTERNAL_REQUESTS_USER_ID"].presence)
        return User.find_by(id: user_id)
      end

      if (email = @env["EXTERNAL_REQUESTS_USER_EMAIL"].presence)
        return User.find_by("LOWER(email) = ?", email.downcase.strip)
      end

      nil
    end

    def use_ai?
      @env["EXTERNAL_REQUESTS_USE_AI"] == "1"
    end

    def import_item(user, item, result)
      normalized_url = PlayRequest.external_source_from(item[:source_url])
      unless normalized_url
        result.skipped += 1
        return
      end

      PlayRequest.expired.where(user: user, source_url: normalized_url).delete_all
      if PlayRequest.exists?(user: user, source_url: normalized_url)
        result.skipped += 1
        return
      end

      attrs = enrich_with_ai(item)
      city = attrs[:city].to_s.strip
      description = attrs[:description].to_s.strip
      proposed_date = parse_date(attrs[:proposed_date])
      if city.blank? || description.blank? || (proposed_date.present? && proposed_date < Time.zone.today)
        result.skipped += 1
        return
      end

      play_request = PlayRequest.new(
        user: user,
        source_url: normalized_url,
        kind: PlayRequest::KINDS.include?(attrs[:kind]) ? attrs[:kind] : "partner",
        sport: SportCatalog::SPORTS.include?(attrs[:sport]) ? attrs[:sport] : "Tennis",
        city: city.truncate(100),
        skill_level: attrs[:skill_level].to_s.strip.truncate(100).presence,
        description: description.truncate(500),
        proposed_date: proposed_date,
        proposed_time: parse_time(attrs[:proposed_time]),
        court_name: attrs[:court_name].to_s.strip.truncate(100).presence,
        published_at: Time.current
      )

      if play_request.save
        result.created += 1
      else
        result.skipped += 1
        result.errors << "#{normalized_url}: #{play_request.errors.full_messages.to_sentence}"
      end
    end

    def enrich_with_ai(item)
      return item unless use_ai? && item[:raw_text].present? && item[:city].blank?

      extractor = @draft_extractor || Ai::ThreadsPostDraft.new
      extracted = extractor.call(message: item[:raw_text], screenshot: nil)
      return item unless extracted.is_a?(Hash)

      item.merge(extracted.compact_blank)
    rescue StandardError => e
      Rails.logger.warn("[ExternalRequests::Importer] AI parse failed for #{item[:source_url]}: #{e.class} #{e.message}")
      item
    end

    def parse_date(value)
      return value if value.is_a?(Date)
      return if value.blank?

      Date.parse(value.to_s)
    rescue ArgumentError
      nil
    end

    def parse_time(value)
      return value if value.is_a?(Time) || value.is_a?(ActiveSupport::TimeWithZone)
      return if value.blank?

      Time.zone.parse(value.to_s)
    rescue ArgumentError
      nil
    end
  end
end
