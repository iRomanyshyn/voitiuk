#!/usr/bin/env ruby
# frozen_string_literal: true

require "cgi"
require "date"
require "pathname"
require "rexml/document"
require "set"
require "uri"
require "yaml"

ROOT = Pathname.new(__dir__).join("..").expand_path
BUILD = ROOT.join("_site")
CANONICAL_HOST = "voitiuk.com"
SITEMAP_NAMESPACES = {
  "sm" => "http://www.sitemaps.org/schemas/sitemap/0.9",
  "xhtml" => "http://www.w3.org/1999/xhtml",
  "image" => "http://www.google.com/schemas/sitemap-image/1.1"
}.freeze
ERRORS = []
WARNINGS = []

def error(message)
  ERRORS << message
end

def warning(message)
  WARNINGS << message
end

def load_yaml(path)
  YAML.safe_load(path.read(encoding: "UTF-8"), permitted_classes: [Date, Time], aliases: true)
rescue Psych::Exception => e
  error("Invalid YAML in #{path.relative_path_from(ROOT)}: #{e.message}")
  nil
end

def front_matter(path)
  text = path.read(encoding: "UTF-8")
  return nil unless text.start_with?("---\n", "---\r\n")

  match = text.match(/\A---\s*\r?\n(.*?)\r?\n---\s*(?:\r?\n|\z)/m)
  return nil unless match

  data = YAML.safe_load(match[1], permitted_classes: [Date, Time], aliases: true) || {}
  { data: data, body: text[match.end(0)..] || "" }
rescue Psych::Exception => e
  error("Invalid front matter in #{path.relative_path_from(ROOT)}: #{e.message}")
  nil
end

def normalize_url(value)
  return nil if value.nil?

  raw = value.to_s.strip
  return nil if raw.empty?

  path = URI.parse(raw).path
  path = "/#{path}" unless path.start_with?("/")
  path.gsub(%r{/+}, "/")
rescue URI::InvalidURIError
  raw
end

def source_url(path, data)
  explicit = normalize_url(data["permalink"])
  return explicit if explicit

  relative = path.relative_path_from(ROOT).to_s.tr("\\", "/")
  relative = relative.sub(/\.(?:md|markdown|html)\z/i, "")
  relative = relative.sub(%r{/(?:index)\z}, "/")
  relative = "/" if relative == "index"
  relative = "/#{relative}" unless relative.start_with?("/")
  File.extname(relative).empty? && !relative.end_with?("/") ? "#{relative}/" : relative
end

def local_asset?(value)
  value.is_a?(String) && value.start_with?("/") && !value.start_with?("//")
end

def asset_path(value)
  clean = URI.parse(value).path.sub(%r{\A/}, "")
  ROOT.join(CGI.unescape(clean))
rescue URI::InvalidURIError
  ROOT.join(value.sub(%r{\A/}, ""))
end

def validate_asset(value, context)
  return unless local_asset?(value)
  error("Missing asset #{value.inspect} (#{context})") unless asset_path(value).file?
end

def walk_source_references(value, valid_ids, context = "data")
  case value
  when Hash
    value.each do |key, child|
      if key.to_s == "source_id" && child
        error("Unknown source_id #{child.inspect} in #{context}") unless valid_ids.include?(child.to_s)
      elsif key.to_s == "source_ids" && child
        Array(child).each do |id|
          error("Unknown source_id #{id.inspect} in #{context}") unless valid_ids.include?(id.to_s)
        end
      end
      walk_source_references(child, valid_ids, "#{context}.#{key}")
    end
  when Array
    value.each_with_index { |child, index| walk_source_references(child, valid_ids, "#{context}[#{index}]") }
  end
end

def built_url(path)
  relative = path.relative_path_from(BUILD).to_s.tr("\\", "/")
  return "/" if relative == "index.html"
  return "/#{relative.sub(%r{/index\.html\z}, "/")}" if relative.end_with?("/index.html")

  "/#{relative}"
end

def resolve_built_file(url_path)
  path = CGI.unescape(url_path.to_s)
  path = "/" if path.empty?
  relative = path.sub(%r{\A/}, "")
  candidates = []
  if path.end_with?("/")
    candidates << BUILD.join(relative, "index.html")
  else
    candidates << BUILD.join(relative)
    candidates << BUILD.join(relative, "index.html")
    candidates << BUILD.join("#{relative}.html") if File.extname(relative).empty?
  end
  candidates.find(&:file?)
end

def internal_reference(value, current_url)
  return nil if value.nil? || value.empty?
  return nil if value.start_with?("mailto:", "tel:", "javascript:", "data:", "blob:")

  uri = URI.parse(value)
  if uri.host
    return nil unless %w[http https].include?(uri.scheme) || uri.scheme.nil?
    return nil unless uri.host.casecmp?(CANONICAL_HOST)

    return [uri.path.empty? ? "/" : uri.path, uri.fragment]
  end
  return nil if uri.scheme

  resolved = URI.join("https://voitiuk.invalid#{current_url}", value)
  [resolved.path.empty? ? current_url : resolved.path, resolved.fragment]
rescue URI::InvalidURIError
  nil
end

def validate_internal_reference(reference, current_url, anchor_cache)
  resolved = internal_reference(reference, current_url)
  return unless resolved

  target_url, fragment = resolved
  target = resolve_built_file(target_url)
  if target.nil?
    error("Broken internal reference #{reference.inspect} on #{current_url}")
    return
  end
  return unless fragment && target.extname == ".html"

  decoded_fragment = CGI.unescape(fragment)
  error("Missing anchor ##{decoded_fragment} in #{target_url} (linked from #{current_url})") unless html_anchors(target, anchor_cache).include?(decoded_fragment)
end

def generated_xml(url)
  path = resolve_built_file(url)
  unless path
    error("Missing generated XML #{url}")
    return
  end

  REXML::Document.new(path.read(encoding: "UTF-8"))
rescue REXML::ParseException => e
  error("Invalid XML in #{url}: #{e.message.lines.first.strip}")
  nil
end

def validate_xml_url(value, context, anchor_cache)
  uri = URI.parse(value.to_s.strip)
  if uri.is_a?(URI::HTTPS) && uri.host == CANONICAL_HOST && uri.userinfo.nil? && uri.query.nil? && uri.fragment.nil?
    validate_internal_reference(uri.to_s, context, anchor_cache)
    return uri.path.empty? ? "/" : uri.path
  end

  error("Expected an absolute site URL in #{context}, got #{value.inspect}")
  nil
rescue URI::InvalidURIError
  error("Invalid URL #{value.inspect} in #{context}")
  nil
end

def validate_sitemap(pages, anchor_cache)
  sitemap_url = "/sitemap.xml"
  xml = generated_xml(sitemap_url)
  return unless xml
  unless REXML::XPath.first(xml, "/sm:urlset", SITEMAP_NAMESPACES)
    error("#{sitemap_url} is missing the sitemap urlset element")
    return
  end

  expected = { "/" => { "en" => "/en/", "uk" => "/uk/", "x-default" => "/" } }
  pages.each do |page|
    next unless %w[en uk].include?(page["lang"]) && page["sitemap"] != false

    expected[page.fetch("__url")] = {
      "en" => page["alternate_en"],
      "uk" => page["alternate_uk"],
      "x-default" => page["alternate_default"] || page["alternate_en"]
    }.compact.transform_values { |url| normalize_url(url) }
  end

  seen = Set.new
  REXML::XPath.each(xml, "/sm:urlset/sm:url", SITEMAP_NAMESPACES) do |entry|
    loc = REXML::XPath.first(entry, "sm:loc", SITEMAP_NAMESPACES)&.text
    page_url = validate_xml_url(loc, sitemap_url, anchor_cache)
    next unless page_url

    error("Duplicate sitemap URL #{page_url}") unless seen.add?(page_url)
    context = "#{sitemap_url} entry #{page_url}"
    alternates = {}
    REXML::XPath.each(entry, "xhtml:link[@rel='alternate']", SITEMAP_NAMESPACES) do |link|
      language = link.attributes["hreflang"]
      error("Duplicate hreflang #{language.inspect} in #{context}") if alternates.key?(language)
      alternates[language] = validate_xml_url(link.attributes["href"], context, anchor_cache)
    end
    if expected.key?(page_url)
      error("Incorrect hreflang links in #{context}: expected #{expected[page_url].inspect}, got #{alternates.inspect}") unless alternates == expected[page_url]
    else
      error("Unexpected URL #{page_url} in #{sitemap_url}")
    end

    REXML::XPath.each(entry, "image:image/image:loc", SITEMAP_NAMESPACES) do |image|
      validate_internal_reference(image.text.to_s.strip, context, anchor_cache)
    end
  end
  (expected.keys - seen.to_a).each { |url| error("Missing sitemap URL #{url}") }
end

def validate_publication_feed(locale, anchor_cache)
  channel_url = "/#{locale}/publications/"
  feed_url = "#{channel_url}feed.xml"
  xml = generated_xml(feed_url)
  return unless xml

  channel = xml.elements["/rss/channel"]
  unless channel && xml.root.attributes["version"] == "2.0"
    error("#{feed_url} is missing the RSS 2.0 channel")
    return
  end

  channel_path = validate_xml_url(channel.elements["link"]&.text, feed_url, anchor_cache)
  error("#{feed_url} channel should point to #{channel_url}") unless channel_path == channel_url
  self_link = REXML::XPath.first(channel, "atom:link[@rel='self']", "atom" => "http://www.w3.org/2005/Atom")
  self_path = validate_xml_url(self_link&.attributes&.[]("href"), feed_url, anchor_cache)
  error("#{feed_url} should link to itself") unless self_path == feed_url

  channel.elements.each("item") do |item|
    link = validate_xml_url(item.elements["link"]&.text, feed_url, anchor_cache)
    guid = item.elements["guid"]
    next unless guid && guid.attributes["isPermaLink"] != "false"

    guid_url = validate_xml_url(guid.text, feed_url, anchor_cache)
    error("RSS permalink GUID differs from the item link in #{feed_url}") unless guid_url == link
  end
end

def localized_value?(value)
  value.is_a?(Hash) && %w[en uk].all? { |locale| !value[locale].to_s.strip.empty? }
end

def valid_dimensions?(value)
  value.is_a?(Array) && value.length == 2 && value.all? { |dimension| dimension.is_a?(Integer) && dimension.positive? }
end

def validate_catalog(name, catalog, catalog_pages)
  context = "_data/#{name}.yml"
  unless catalog.is_a?(Hash)
    error("Catalogue #{name.inspect} referenced by catalog_data does not exist or is not a mapping")
    return
  end

  meta = catalog["meta"]
  unless meta.is_a?(Hash)
    error("#{context} is missing meta")
    return
  end

  assets_base = meta["assets_base"].to_s.strip
  error("#{context} is missing meta.assets_base") if assets_base.empty?
  extension = meta["image_extension"].to_s.strip
  extension = ".jpg" if extension.empty?
  source_ids = Array(meta["source_ids"]).reject { |id| id.to_s.strip.empty? }
  error("#{context} is missing meta.source_ids") if source_ids.empty?

  %w[en uk].each do |locale|
    error("#{context} has no #{locale.upcase} exhibition page") unless catalog_pages.any? { |page| page["lang"] == locale }
    page_copy = catalog.dig("page", locale)
    error("#{context} is missing page.#{locale}.title") unless page_copy.is_a?(Hash) && !page_copy["title"].to_s.strip.empty?
  end

  techniques = catalog["techniques"]
  techniques = {} unless techniques.is_a?(Hash)
  error("#{context} has no techniques") if techniques.empty?
  techniques.each do |id, technique|
    technique_context = "#{context} techniques.#{id}"
    error("#{technique_context} is missing code") unless technique.is_a?(Hash) && !technique["code"].to_s.strip.empty?
    error("#{technique_context} is missing localized labels") unless technique.is_a?(Hash) && localized_value?(technique["label"])
  end

  series_list = catalog["series"]
  unless series_list.is_a?(Array) && !series_list.empty?
    error("#{context} has no series")
    return
  end

  series_ids = Set.new
  work_slugs = Set.new
  series_list.each_with_index do |series, series_index|
    series_context = "#{context} series[#{series_index}]"
    unless series.is_a?(Hash)
      error("#{series_context} is not a mapping")
      next
    end

    series_id = series["id"].to_s.strip
    error("#{series_context} is missing id") if series_id.empty?
    error("#{series_context} duplicates series id #{series_id.inspect}") unless series_id.empty? || series_ids.add?(series_id)
    error("#{series_context} is missing localized titles") unless localized_value?(series["title"])

    series_works = series["works"]
    unless series_works.is_a?(Array) && !series_works.empty?
      error("#{series_context} has no works")
      next
    end

    series_works.each_with_index do |work, work_index|
      work_context = "#{series_context} works[#{work_index}]"
      unless work.is_a?(Hash)
        error("#{work_context} is not a mapping")
        next
      end

      slug = work["slug"].to_s.strip
      error("#{work_context} is missing slug") if slug.empty?
      error("#{work_context} duplicates work slug #{slug.inspect}") unless slug.empty? || work_slugs.add?(slug)
      error("#{work_context} is missing localized titles") unless localized_value?(work["title"])
      error("#{work_context} has invalid full_size") unless valid_dimensions?(work["full_size"])
      error("#{work_context} has invalid thumb_size") unless valid_dimensions?(work["thumb_size"])

      Array(work["technique"]).each do |technique_id|
        error("#{work_context} references unknown technique #{technique_id.inspect}") unless techniques.key?(technique_id)
      end
      error("#{work_context} is missing technique") if work["technique"].nil? || Array(work["technique"]).empty?

      next if slug.empty? || assets_base.empty?

      validate_asset("#{assets_base}/full/#{slug}#{extension}", "#{work_context} full image")
      validate_asset("#{assets_base}/thumbs/#{slug}#{extension}", "#{work_context} thumbnail")
    end
  end

  hero_slug = meta["hero_slug"].to_s.strip
  error("#{context} meta.hero_slug references unknown work #{hero_slug.inspect}") unless hero_slug.empty? || work_slugs.include?(hero_slug)
end

def html_anchors(path, cache)
  cache[path] ||= begin
    html = path.read(encoding: "UTF-8")
    html.scan(/\s(?:id|name)\s*=\s*["']([^"']+)["']/i).flatten.map { |id| CGI.unescapeHTML(id) }.to_set
  end
end

unless BUILD.directory?
  warn "ERROR: _site does not exist. Run `bundle exec jekyll build` first."
  exit 1
end

data_files = ROOT.join("_data").glob("*.yml")
data = data_files.to_h { |path| [path.basename(".yml").to_s, load_yaml(path)] }
sources = data.fetch("sources", {}) || {}
valid_source_ids = sources.keys.map(&:to_s).to_set
data.each { |name, value| walk_source_references(value, valid_source_ids, "_data/#{name}.yml") }

source_files = ROOT.glob("{*.md,*.html,*.xml,*.txt,.well-known/**/*.{md,html,xml,txt},en/**/*.{md,html,xml,txt},uk/**/*.{md,html,xml,txt}}")
pages = source_files.filter_map do |path|
  parsed = front_matter(path)
  next unless parsed

  page = parsed[:data]
  page["__path"] = path
  page["__url"] = source_url(path, page)
  walk_source_references(page, valid_source_ids, path.relative_path_from(ROOT).to_s)
  validate_asset(page["image"], path.relative_path_from(ROOT).to_s) if page["image"]
  page
end

pages.group_by { |page| page["__url"] }.each do |url, matches|
  next if url.nil? || matches.length == 1
  files = matches.map { |page| page["__path"].relative_path_from(ROOT) }.join(", ")
  error("Duplicate permalink #{url}: #{files}")
end

pages_by_url = pages.to_h { |page| [page["__url"], page] }
pages.select do |page|
  %w[en uk].include?(page["lang"]) &&
    page["layout"] != "redirect" &&
    page["page_key"] != "not-found"
end.each do |page|
  locale = page["lang"]
  own_key = "alternate_#{locale}"
  own_alternate = normalize_url(page[own_key])
  other_locale = locale == "en" ? "uk" : "en"
  other_key = "alternate_#{other_locale}"
  other_alternate = normalize_url(page[other_key])
  context = page["__path"].relative_path_from(ROOT)

  error("#{context} is missing #{own_key}") unless own_alternate
  error("#{context} has #{own_key}=#{own_alternate.inspect}, expected #{page['__url'].inspect}") if own_alternate && own_alternate != page["__url"]
  error("#{context} is missing #{other_key}") unless other_alternate
  next unless other_alternate

  pair = pages_by_url[other_alternate]
  if pair.nil?
    error("#{context} points to missing language pair #{other_alternate}")
  else
    error("#{context} pairs with #{other_alternate}, but its lang is #{pair['lang'].inspect}") unless pair["lang"] == other_locale
    reciprocal = normalize_url(pair[own_key])
    error("#{context} and #{pair['__path'].relative_path_from(ROOT)} have mismatched alternates") unless reciprocal == page["__url"]
  end
end

works = data.fetch("works", []) || []
work_ids = works.map { |work| work["id"] }.to_set
works.each do |work|
  id = work["id"] || "unknown"
  if work.key?("related_work_ids")
    related = work["related_work_ids"]
    if related.is_a?(Array) && related.size.between?(1, 2)
      error("Work #{id} has duplicate related works") unless related.uniq == related
      related.each do |related_id|
        error("Work #{id} has invalid related work #{related_id.inspect}") if related_id == id || !work_ids.include?(related_id)
      end
    else
      error("Work #{id} must list one or two related work IDs")
    end
  end
  validate_asset(work["image"], "work #{id} image")
  validate_asset(work["thumbnail"], "work #{id} thumbnail")
  %w[en uk].each do |locale|
    expected = "/#{locale}/works/#{work['slug']}/"
    detail = pages.find { |page| page["work_id"] == id && page["lang"] == locale }
    error("Work #{id} has no #{locale.upcase} detail page") unless detail
    error("Work #{id} #{locale.upcase} detail page should use #{expected}, got #{detail['__url']}") if detail && detail["__url"] != expected
    error("Work #{id} URL was not generated: #{expected}") unless resolve_built_file(expected)
  end
end

articles = data.fetch("articles", []) || []
articles.each_with_index do |article, index|
  validate_asset(article["image"], "_data/articles.yml item #{index + 1}")
  %w[en uk].each do |locale|
    url = normalize_url(article.dig("url", locale))
    error("Article item #{index + 1} is missing url.#{locale}") unless url
    error("Article URL was not generated: #{url}") if url && !resolve_built_file(url)
  end
end

pages.select { |page| page["catalog_data"] }.group_by { |page| page["catalog_data"].to_s }.each do |catalog_name, catalog_pages|
  validate_catalog(catalog_name, data[catalog_name], catalog_pages)
end

today = ENV["VALIDATION_DATE"] ? Date.parse(ENV.fetch("VALIDATION_DATE")) : Date.today
def validate_current_exhibitions(value, today, context = "_data/exhibitions.yml")
  case value
  when Hash
    if value["current"] == true && value["end_date"]
      end_date = Date.parse(value["end_date"].to_s)
      error("#{context} is marked current but ended on #{end_date}") if end_date < today
    end
    value.each { |key, child| validate_current_exhibitions(child, today, "#{context}.#{key}") }
  when Array
    value.each_with_index { |child, index| validate_current_exhibitions(child, today, "#{context}[#{index}]") }
  end
rescue Date::Error
  error("Invalid end_date in #{context}: #{value['end_date'].inspect}")
end
validate_current_exhibitions(data["exhibitions"], today) if data["exhibitions"]

anchor_cache = {}
validate_sitemap(pages, anchor_cache)
%w[en uk].each { |locale| validate_publication_feed(locale, anchor_cache) }

security_path = BUILD.join(".well-known", "security.txt")
if security_path.file?
  security_text = security_path.read(encoding: "UTF-8")
  expires_value = security_text[/^Expires:\s*(\S+)\s*$/i, 1]
  if expires_value.nil?
    error("security.txt is missing Expires")
  else
    begin
      expires_date = DateTime.iso8601(expires_value).to_date
      days_remaining = (expires_date - today).to_i
      error("security.txt expired on #{expires_date}") if days_remaining.negative?
      warning("security.txt expires in #{days_remaining} day(s) on #{expires_date}") if days_remaining.between?(0, 30)
    rescue Date::Error
      error("security.txt has invalid Expires value #{expires_value.inspect}")
    end
  end

  security_text.scan(%r{https?://#{Regexp.escape(CANONICAL_HOST)}[^\s]*}).uniq.each do |reference|
    validate_internal_reference(reference, "/.well-known/security.txt", anchor_cache)
  end
else
  error("Generated security.txt is missing")
end

BUILD.glob("**/*.html").each do |html_path|
  current_url = built_url(html_path)
  html = html_path.read(encoding: "UTF-8")
  html.scan(/<img\b.*?>/mi).each do |tag|
    next if tag.match?(/\bdata-lightbox-image\b/i)

    %w[alt width height decoding].each do |attribute|
      error("Image missing #{attribute}= on #{current_url}: #{tag.gsub(/\s+/, ' ')[0, 160]}") unless tag.match?(/\b#{attribute}\s*=/i)
    end
    next if tag.match?(/\bloading\s*=/i) || tag.match?(/\bfetchpriority\s*=\s*["']high["']/i)

    error("Image missing loading= on #{current_url}: #{tag.gsub(/\s+/, ' ')[0, 160]}")
  end
  references = html.scan(/\s(?:href|src|action|poster)\s*=\s*["']([^"']+)["']/i).flatten
  html.scan(/\ssrcset\s*=\s*["']([^"']+)["']/i).flatten.each do |srcset|
    references.concat(srcset.split(",").map { |candidate| candidate.strip.split(/\s+/, 2).first })
  end

  references.uniq.each do |reference|
    validate_internal_reference(reference, current_url, anchor_cache)
  end
end

WARNINGS.uniq.sort.each { |message| warn "WARNING: #{message}" }
ERRORS.uniq.sort.each { |message| warn "ERROR: #{message}" }

if ERRORS.empty?
  puts "Site validation passed (#{pages.length} source pages, #{works.length} works, #{articles.length} publication records)."
  exit 0
end

warn "Site validation failed with #{ERRORS.uniq.length} error(s) and #{WARNINGS.uniq.length} warning(s)."
exit 1
