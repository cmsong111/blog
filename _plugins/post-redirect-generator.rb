# frozen_string_literal: true

# _plugins/post-redirect-generator.rb
#
# Generates lightweight static HTML redirect pages for posts declaring `redirect_from`
# in Front Matter without adding external gem dependencies.
# Works for both the Korean root build (`baseurl: ""`) and the English build (`baseurl: "/en"`).

module Jekyll
  class RedirectPage < PageWithoutAFile
    def initialize(site, base, dir, target_url, canonical_url, lang)
      super(site, base, dir, 'index.html')
      self.data = {
        'layout' => nil,
        'sitemap' => false,
        'noindex' => true
      }
      self.content = <<~HTML
        <!DOCTYPE html>
        <html lang="#{lang}">
        <head>
          <meta charset="utf-8">
          <title>Redirecting&hellip;</title>
          <meta name="robots" content="noindex">
          <link rel="canonical" href="#{canonical_url}">
          <meta http-equiv="refresh" content="0; url=#{target_url}">
          <script>window.location.replace(#{target_url.inspect});</script>
        </head>
        <body>
          <p>Redirecting to <a href="#{target_url}">#{target_url}</a>&hellip;</p>
        </body>
        </html>
      HTML
    end
  end

  class PostRedirectGenerator < Generator
    safe true
    priority :low

    def generate(site)
      baseurl = site.config['baseurl'].to_s.chomp('/')
      site_url = site.config['url'].to_s.chomp('/')
      lang = site.config['lang'].to_s.empty? ? 'ko' : site.config['lang'].to_s

      site.posts.docs.each do |post|
        sources = Array(post.data['redirect_from']).map(&:to_s).map(&:strip).reject(&:empty?)
        next if sources.empty?

        target_path = "#{baseurl}#{post.url}"
        canonical_url = "#{site_url}#{target_path}"

        sources.each do |src|
          clean_dir = src.sub(%r{\A/+}, '').sub(%r{/+\z}, '')
          next if clean_dir.empty?

          site.pages << RedirectPage.new(site, site.source, clean_dir, target_path, canonical_url, lang)
        end
      end
    end
  end
end
