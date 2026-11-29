# frozen_string_literal: true

require 'set'

Jekyll::Hooks.register :site, :pre_render do |site|
  archives = site.pages.grep(Jekyll::Archives::Archive).select { |page| %w[category tag].include?(page.type) }
  next if archives.empty?

  english = site.config['lang'] == 'en'
  other_posts = site.in_source_dir(english ? '_posts' : 'en/_posts')
  other_terms = { 'category' => Set.new, 'tag' => Set.new }
  markdown = site.find_converter_instance(Jekyll::Converters::Markdown)

  Dir.glob('**/*', base: other_posts).each do |relative_path|
    next unless Jekyll::Document::DATE_FILENAME_MATCHER.match?(relative_path)

    path = File.join(other_posts, relative_path)
    next unless File.file?(path) && markdown.matches(File.extname(path))

    post = Jekyll::Document.new(path, site: site, collection: site.posts)
    post.read
    next unless post.content&.valid_encoding? && site.publisher.publish?(post)

    # Match the folder-based categories consumed by jekyll-archives.
    categories = relative_path.split('/')[0...-1]
    other_terms['category'].merge(categories.empty? ? post.data['categories'] : categories)
    other_terms['tag'].merge(post.data['tags'])
  end

  slug_mode = site.config.dig('jekyll-archives', 'slug_mode')
  other_slugs = other_terms.transform_values do |terms|
    terms.map { |term| Jekyll::Utils.slugify(term, mode: slug_mode) }.to_set
  end
  other_prefix = site.config.fetch('alternate_language_home').delete_suffix('/')
  archives.each do |page|
    page.data['archive_alt_url'] = other_prefix + page.url if other_slugs.fetch(page.type).include?(page.slug)
  end
end
