# frozen_string_literal: true

# _plugins/category-folder-hook.rb
#
# Automatically populates post categories directly from the directory structure under `_posts/`.
# The folder names on disk are the Single Source of Truth for category names.
#
# Examples:
#   _posts/Backend/Spring/post.md          => categories: ["Backend", "Spring"]
#   _posts/AI/Spring AI/post.md            => categories: ["AI", "Spring AI"]
#   _posts/Tools/Vite/post.md              => categories: ["Tools", "Vite"]
#   _posts/Infrastructure/Home Lab/post.md => categories: ["Infrastructure", "Home Lab"]
#   _posts/Dev Story/Blog/post.md          => categories: ["Dev Story", "Blog"]

Jekyll::Hooks.register :site, :post_read do |site|
  site.posts.docs.each do |post|
    rel_path = post.relative_path.sub(%r{^_posts/}, '')
    subdirs = rel_path.split('/')[0...-1]

    # Subdirectories directly dictate post categories as-is
    unless subdirs.empty?
      post.data['categories'] = subdirs
    end
  end
end
