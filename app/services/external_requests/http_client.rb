require "json"
require "net/http"
require "uri"

module ExternalRequests
  class HttpClient
    MAX_REDIRECTS = 3
    USER_AGENT = "GetCourtExternalImporter/1.0 (+https://getcourt.co)"

    def initialize(cookie: nil, bearer_token: nil, extra_headers: {})
      @cookies = parse_cookie_header(cookie)
      @bearer_token = bearer_token.presence
      @extra_headers = extra_headers
    end

    def get(url)
      perform(:get, url)
    end

    def post_form(url, params)
      perform(:post_form, url, params)
    end

    def post_json(url, payload)
      perform(:post_json, url, payload)
    end

    private

    def perform(method, url, payload = nil, redirects_left: MAX_REDIRECTS, send_credentials: true)
      uri = URI.parse(url.to_s)
      raise ArgumentError, "Unsupported URL scheme: #{uri.scheme}" unless %w[http https].include?(uri.scheme&.downcase)

      req = build_request(method, uri, payload)
      apply_headers(req, send_credentials: send_credentials)

      response = Net::HTTP.start(
        uri.host,
        uri.port,
        use_ssl: uri.scheme&.downcase == "https",
        open_timeout: 10,
        read_timeout: 20
      ) { |http| http.request(req) }

      store_cookies(response) if send_credentials

      if response.is_a?(Net::HTTPRedirection) && redirects_left.positive? && response["location"].present?
        location_uri = URI.join(uri, response["location"])
        next_scheme = location_uri.scheme&.downcase
        return response unless %w[http https].include?(next_scheme)
        return response if uri.scheme&.downcase == "https" && next_scheme != "https"

        same_origin = send_credentials && origin_for(uri) == origin_for(location_uri)
        return perform(:get, location_uri.to_s, nil, redirects_left: redirects_left - 1, send_credentials: same_origin)
      end

      response
    end

    def origin_for(uri)
      [ uri.scheme&.downcase, uri.host&.downcase, uri.port ]
    end

    def build_request(method, uri, payload)
      case method
      when :get
        Net::HTTP::Get.new(uri)
      when :post_form
        req = Net::HTTP::Post.new(uri)
        req.set_form_data(payload.to_h)
        req
      when :post_json
        req = Net::HTTP::Post.new(uri)
        req["Content-Type"] = "application/json"
        req.body = payload.to_json
        req
      else
        raise ArgumentError, "Unsupported HTTP method: #{method}"
      end
    end

    def apply_headers(req, send_credentials: true)
      req["User-Agent"] = USER_AGENT
      req["Accept"] = "application/json, text/html;q=0.9, */*;q=0.8"
      return unless send_credentials

      req["Authorization"] = "Bearer #{@bearer_token}" if @bearer_token
      req["Cookie"] = cookie_header if @cookies.any?
      @extra_headers.each { |key, value| req[key] = value if value.present? }
    end

    def parse_cookie_header(raw)
      return {} if raw.blank?

      raw.to_s.split(";").each_with_object({}) do |pair, jar|
        key, value = pair.split("=", 2).map(&:strip)
        jar[key] = value if key.present? && value.present?
      end
    end

    def store_cookies(response)
      Array(response.get_fields("set-cookie")).each do |header|
        pair = header.split(";", 2).first.to_s
        key, value = pair.split("=", 2).map(&:strip)
        @cookies[key] = value if key.present? && value.present?
      end
    end

    def cookie_header
      @cookies.map { |key, value| "#{key}=#{value}" }.join("; ")
    end
  end
end
