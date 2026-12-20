# frozen_string_literal: false

# Rendering of the ERB templates, the helpers they call, and the choice of
# locale for the page.

require 'erb'
require_relative 'llm_client'

# Format a Time using locale month names and a date_format strftime pattern.
# The token {month} in date_format is replaced by the localized month name
# before strftime processes the rest of the pattern.
def format_localized_date(time, locale_strings)
  month_names = locale_strings["month_names"]
  month       = month_names ? month_names[time.month - 1] : time.strftime('%B')
  fmt         = locale_strings.fetch("date_format", "%B %-d, %Y at %-I:%M %p %Z")
  time.strftime(fmt.gsub('{month}', month))
end

# HTML-escape helper available inside the ERB templates. Plain ERB does not
# escape <%= %>, so any user-controlled value rendered in ai-summary.html.erb
# must go through h().
def h(text)
  ERB::Util.html_escape(text)
end

# Helper method to render markdown using ERB template
def render_markdown_into_template(template_path, data)
  template_content = File.read(template_path, encoding: 'utf-8')
  erb = ERB.new(template_content, trim_mode: '-')
  data.each { |key, value| instance_variable_set("@#{key}", value) }
  erb.result(binding)
end

# Contents of a file in the template's assets directory (assets/ next to the
# template being rendered). The stylesheet and the script of the page are
# kept as files and inlined with this, so the published page is one file.
def asset(name)
  content = File.read(File.join(@template_assets_dir, name), encoding: 'utf-8')
  # Inlined inside <style> or <script>: the text must not close that element.
  raise "asset #{name} contains a closing style or script tag" if content.match?(%r{</(?:style|script)}i)

  content
end

# Markup of assets/icons/<name>.svg at +size+ pixels, optionally with a class.
# The icons and their licences are listed in assets/icons/README.md.
def icon(name, size, css_class: nil)
  svg = File.read(File.join(@template_assets_dir, 'icons', "#{name}.svg"), encoding: 'utf-8').strip
  svg = svg.sub('width="24" height="24"', %(width="#{size}" height="#{size}"))
  svg = svg.sub('<svg ', %(<svg class="#{h(css_class)}" )) if css_class
  svg
end

# Helper method to render HTML using ERB template
def render_html_template(template_path, data)
  template_content = File.read(template_path, encoding: 'utf-8')
  erb = ERB.new(template_content, trim_mode: '-')
  @template_assets_dir = File.join(File.dirname(template_path), 'assets')

  # Set instance variables for ERB template access
  data.each { |key, value| instance_variable_set("@#{key}", value) }

  erb.result(binding)
end

# Language names a provider or an operator may give in place of an ISO 639-1 code.
LANGUAGE_NAME_CODES = {
  'english' => 'en', 'portuguese' => 'pt', 'portugues' => 'pt', 'português' => 'pt',
  'french' => 'fr', 'francais' => 'fr', 'français' => 'fr'
}.freeze

# Locale of the headings and labels of the generated documents. An explicit
# `locale:` wins. With `locale: auto` (or none) the documents follow the
# language the summary is written in: llm.language when set, else the language
# detected by the transcription, so a Portuguese meeting does not get English
# headings over a Portuguese summary. Codes without a locale file fall back to en.
def resolve_locale_code(format_props, transcript_language, playback_dir)
  configured = format_props.fetch('locale', 'auto').to_s.strip.downcase
  candidate = if configured.empty? || configured == 'auto'
                llm_language = LLMClient::Base.configured_language(format_props['llm'])
                llm_language.empty? ? transcript_language.to_s : llm_language
              else
                configured
              end
  candidate = candidate.strip.downcase
  code = LANGUAGE_NAME_CODES[candidate] || candidate.split(/[-_]/).first.to_s
  File.exist?("#{playback_dir}/locales/#{code}.json") ? code : 'en'
end
