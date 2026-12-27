class PlayRequest < ApplicationRecord
  KINDS = %w[partner coach court slot equipment coaching].freeze
  LIFETIME = 24.hours
  THREADS_URL = %r{https?://(?:www\.)?threads\.(?:com|net)/(?:@[\w.]+/post/|t/|share/)[\w-]+}i
  THREADS_SHARE_PATH = %r{\A/share/}i
  DEFAULT_EXTERNAL_HOSTS = %w[rallymate.ru t.me telegram.me].freeze
  SOURCE_LABELS = {
    "getcourt" => "GetCourt",
    "threads" => "Threads",
    "rallymate" => "RallyMate",
    "setka360" => "Setka360"
  }.freeze

  belongs_to :user
  belongs_to :game, optional: true
  belongs_to :city_record, class_name: "City", foreign_key: :city_id, optional: true
  has_many :responses, class_name: "PlayRequestResponse", dependent: :destroy

  normalizes :source_url, with: ->(value) { source_from(value) || external_source_from(value) }
  normalizes :city, :skill_level, :description, :court_name, with: ->(value) { value.strip }

  before_validation :resolve_city, if: :will_save_change_to_city?

  validates :kind, inclusion: { in: KINDS }
  validates :sport, inclusion: { in: SportCatalog::SPORTS }
  validates :city, :description, presence: true
  validates :city, :skill_level, :court_name, length: { maximum: 100 }
  validates :description, length: { maximum: 500 }
  validate :source_url_must_be_supported

  scope :open, -> { where(closed_at: nil).where(arel_table[:published_at].gt(LIFETIME.ago)) }
  scope :expired, -> do
    cutoff = LIFETIME.ago
    where(published_at: ..cutoff).or(where(published_at: nil, created_at: ..cutoff))
  end

  def self.purge_expired
    # The response foreign key cascades when its request is deleted.
    expired.in_batches.delete_all
  end

  def self.source_from(text)
    links = text.to_s.scan(THREADS_URL)
    link = links.find { |url| !URI(url).path.match?(THREADS_SHARE_PATH) } || links.first
    link&.sub(%r{\Ahttps?://[^/]+}i, "https://www.threads.com")
  end

  def self.threads_embed_url(value)
    url = source_from(value)
    "#{url}/embed/" if url && !URI(url).path.match?(THREADS_SHARE_PATH)
  end

  def self.external_source_from(value)
    raw = value.to_s.strip
    return if raw.blank?

    uri = URI.parse(raw)
    return unless %w[http https].include?(uri.scheme&.downcase) && uri.host.present?

    host = uri.host.downcase.delete_prefix("www.")
    return unless allowed_external_hosts.any? { |allowed| host == allowed || host.end_with?(".#{allowed}") }

    uri.fragment = nil
    uri.to_s
  rescue URI::InvalidURIError
    nil
  end

  def self.allowed_external_hosts
    env_hosts = ENV.fetch("EXTERNAL_REQUESTS_ALLOWED_HOSTS", "").split(",").map(&:strip)
    url_hosts = %w[RALLYMATE_BASE_URL RALLYMATE_GAMES_URL SETKA360_API_URL SETKA360_WEBAPP_URL].filter_map do |key|
      value = ENV[key].to_s.strip
      next if value.blank?

      URI.parse(value).host
    rescue URI::InvalidURIError
      nil
    end
    (DEFAULT_EXTERNAL_HOSTS + env_hosts + url_hosts).map { |host| host.downcase.delete_prefix("www.") }.reject(&:blank?).uniq
  end

  def source_url=(value)
    @raw_source_url = value
    super
  end

  def native_source?
    source_url.blank?
  end

  def threads_source?
    self.class.source_from(source_url).present?
  end

  def source_key
    return "getcourt" if native_source?
    return "threads" if threads_source?

    uri = URI.parse(source_url.to_s)
    host = uri.host.to_s.downcase.delete_prefix("www.")
    return "rallymate" if host == "rallymate.ru" || host.end_with?(".rallymate.ru")
    return "setka360" if %w[t.me telegram.me].include?(host) && uri.path.to_s.downcase.include?("setka360")

    "external"
  rescue URI::InvalidURIError
    "external"
  end

  def source_label
    SOURCE_LABELS[source_key] || URI.parse(source_url.to_s).host&.delete_prefix("www.") || "External"
  rescue URI::InvalidURIError
    "External"
  end

  def self.location_override_for(city_name)
    overrides_by_city[City.normalize_name(city_name)]
  end

  def self.overrides_by_city
    @overrides_by_city ||= LocationFilters::CITY_COUNTRY_OVERRIDES.reverse_each.to_h do |name, country|
      [ City.normalize_name(name), [ name, country ] ]
    end
  end
  private_class_method :overrides_by_city

  def self.catalog_city_for(city_name)
    return if city_name.blank?

    names = City.alias_names_for(City.normalize_name(city_name)) + [ city_name.downcase ]
    cities = City.where(name: city_name).or(City.where("LOWER(name) IN (?) OR LOWER(asciiname) IN (?)", names, names))
    country = location_override_for(city_name)&.last
    cities = cities.where(country_code: country) if country
    cities.order(population: :desc, id: :asc).first
  end

  def self.known_city?(city_name)
    location_override_for(city_name).present? || catalog_city_for(city_name).present?
  end

  def known_city?
    city_id.present? || self.class.known_city?(city)
  end

  def open?
    published_at.present? && closed_at.nil? && !expired?
  end

  def expired?
    started_at = published_at || created_at
    started_at.present? && started_at <= LIFETIME.ago
  end

  def convertible?
    kind == "partner" && closed_at.nil? && !expired?
  end

  def game_attributes
    skill = skill_level.presence
    known_skill = User::SKILL_LEVELS.include?(skill)
    comment = [ description, (skill unless known_skill) ].compact.join("\n").truncate(500)
    {
      sport: sport, date: proposed_date, time: proposed_time, court: matching_court,
      skill_level: (skill if known_skill), comment: comment, urgent_player_search: true
    }
  end

  private

  def source_url_must_be_supported
    return if @raw_source_url.blank? || source_url.present?

    errors.add(:source_url, :invalid)
  end

  def resolve_city
    self.city_record = nil if city_record && !will_save_change_to_city_id? && city != city_record.canonical_name
    self.city_record ||= self.class.catalog_city_for(city)
    self.city = city_record&.canonical_name || self.class.location_override_for(city)&.first || city
  end

  def matching_court
    return if court_name.blank?

    courts = Court.approved.where("name = :name OR LOWER(name) = :folded", name: court_name, folded: court_name.downcase)
      .where("city_name = ? OR LOWER(city_name) IN (?)", city, City.alias_names_for(City.normalize_name(city)))
    if city_record
      codes = [ city_record.country_code ]
      codes += [ nil, "" ] if self.class.catalog_city_for(city)&.country_code == city_record.country_code
      courts = courts.where(city_id: city_id).or(courts.where(city_id: nil, country_code: codes))
    end
    matches = courts.limit(2).to_a
    matches.first if matches.one?
  end
end
