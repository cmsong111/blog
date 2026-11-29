# frozen_string_literal: true

# _plugins/locale-override-hook.rb
#
# Chirpy ships ko-KR, but the site's HTML and hreflang use ko.

Jekyll::Hooks.register :site, :post_read do |site|
  locales = site.data['locales']
  next unless locales.is_a?(Hash)

  locale = locales['ko'] ||= locales['ko-KR']&.dup
  next unless locale.is_a?(Hash) && locale['post'].is_a?(Hash)

  locale['post'] = locale['post'].merge('relate_posts' => '함께 읽으면 좋은 글')
end
