# frozen_string_literal: false

# Shared notes from notes/notes.html: plain text for the LLM and the markdown,
# sanitized HTML for the page.

require 'nokogiri'
require 'loofah'

module Extractors
  # Keeps the shared notes' formatting and nothing else. The notes are written
  # by meeting participants and are embedded in the published page, so this is
  # an allow-list: an element or attribute that is not named here does not
  # reach the page.
  class NotesScrubber < Loofah::Scrubber
    # Kept, with the attributes listed for them.
    ELEMENTS = {
      'a' => %w[href title], 'img' => %w[src alt title width height],
      'ol' => %w[start type], 'td' => %w[colspan rowspan], 'th' => %w[colspan rowspan],
      'input' => %w[type checked disabled]
    }.merge(%w[p br b strong i em u s del strike sub sup span div ul li h1 h2 h3 h4 h5 h6
               blockquote code pre hr table thead tbody tfoot tr caption].to_h { |name| [name, []] }).freeze
    # Formatting hooks of the notes export (text colour, nesting, checklists);
    # the page styles them, see #notes-content in ai-summary.html.erb.
    GLOBAL_ATTRIBUTES = %w[data-style-type data-value data-nesting-level data-checked].freeze
    # Removed together with what is inside them. Any other element that is
    # not kept is replaced by its contents, so its text stays.
    DROPPED_WITH_CONTENT = %w[script style iframe frame frameset object embed applet svg math template
                              noscript noembed noframes title head textarea select option button
                              audio video canvas map].freeze
    LINK_URL  = /\A(?:https?:|mailto:)/i.freeze
    IMAGE_URL = %r{\A(?:https?:|data:image/(?:png|jpe?g|gif|webp);base64,)}i.freeze

    def initialize
      super
      # Children first, so that an element replaced by its contents leaves
      # contents that have already been checked.
      @direction = :bottom_up
    end

    def scrub(node)
      return node.remove if node.comment? || node.processing_instruction? || node.cdata?
      return unless node.element?

      name = node.name.downcase
      return node.remove if DROPPED_WITH_CONTENT.include?(name)
      return node.replace(node.children) unless ELEMENTS.key?(name)
      return node.remove if name == 'input' && node['type'].to_s.downcase != 'checkbox'

      allowed = ELEMENTS[name] + GLOBAL_ATTRIBUTES
      node.attribute_nodes.each do |attr|
        node.remove_attribute(attr.name) unless attr.namespace.nil? && allowed.include?(attr.name.downcase)
      end
      scrub_url(node, 'href', LINK_URL)
      scrub_url(node, 'src', IMAGE_URL)
      node['rel'] = 'noopener noreferrer nofollow' if name == 'a' && node['href']
      node['disabled'] = 'disabled' if name == 'input'
      node.remove if name == 'img' && node['src'].nil?
    end

    private

    # Browsers ignore whitespace and control characters inside a URL scheme, so
    # the check does too.
    def scrub_url(node, attribute, pattern)
      value = node[attribute]
      return if value.nil?

      node.remove_attribute(attribute) unless value.gsub(/[[:space:][:cntrl:]]/, '').match?(pattern)
    end
  end

  class NotesExtractor
    def extract(raw_archive_dir, html_to_plain_text_method, logger)
      notes_html_file = "#{raw_archive_dir}/notes/notes.html"

      unless File.exist?(notes_html_file)
        logger.warn("notes.html not found")
        return nil
      end

      html_content = File.read(notes_html_file)
      text_content = html_to_plain_text_method.call(html_content)

      return nil if text_content.strip.empty?

      { plain_text: text_content, html: sanitize_html(html_content) }
    end

    private

    # The body of the notes export, reduced to the elements and attributes
    # NotesScrubber allows. The export's own <style> block and every style
    # attribute are dropped: the page it is embedded in styles the notes.
    def sanitize_html(html_content)
      body = Nokogiri::HTML(html_content).at('body')
      return '' if body.nil?

      Loofah.fragment(body.inner_html).scrub!(NotesScrubber.new).to_html.strip
    end
  end
end
