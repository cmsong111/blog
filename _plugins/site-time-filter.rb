# frozen_string_literal: true

module SiteTimeFilter
  def site_time(value)
    return value if value.nil?

    time = value.is_a?(Time) ? value : Jekyll::Utils.parse_date(value.to_s)
    time.getlocal
  end
end

Liquid::Template.register_filter(SiteTimeFilter)
