# frozen_string_literal: false

# Converts the markdown the LLM writes into HTML for the page.

require 'erb'

module MarkdownConverter
  # Convert markdown text to HTML
  def self.convert(markdown_text)
    return '' if markdown_text.nil? || markdown_text.empty?

    html = markdown_text.dup

    # Escape HTML entities first
    html = ERB::Util.html_escape(html)

    # Convert headers (must be done before other formatting)
    html = html.gsub(/^### (.+)$/, '<h3>\1</h3>')
    html = html.gsub(/^## (.+)$/, '<h2>\1</h2>')
    html = html.gsub(/^# (.+)$/, '<h1>\1</h1>')

    # Convert horizontal rules
    html = html.gsub(/^---+$/, '<hr>')
    html = html.gsub(/^\*\*\*+$/, '<hr>')

    # Convert tables (before inline formatting)
    html = convert_tables(html)

    # Convert bold and italic (must be done before lists)
    html = html.gsub(/\*\*(.+?)\*\*/, '<strong>\1</strong>')
    html = html.gsub(/__(.+?)__/, '<strong>\1</strong>')
    html = html.gsub(/\*(.+?)\*/, '<em>\1</em>')
    html = html.gsub(/_(.+?)_/, '<em>\1</em>')

    # Convert inline code
    html = html.gsub(/`(.+?)`/, '<code>\1</code>')

    # Convert links
    html = html.gsub(/\[([^\]]+)\]\(([^)]+)\)/, '<a href="\2">\1</a>')

    # Convert lists (unordered)
    html = convert_unordered_lists(html)

    # Convert lists (ordered)
    html = convert_ordered_lists(html)

    # Convert paragraphs (double newlines to <p> tags)
    html = convert_paragraphs(html)

    html
  end

  private

  def self.convert_unordered_lists(html)
    lines = html.lines
    result = []
    in_list = false
    pending_blanks = []

    lines.each do |line|
      # Check for unordered list item (starts with -, *, or +)
      if line.match?(/^\s*[-*+]\s+(.+)/)
        unless in_list
          result << '<ul>'
          in_list = true
        end
        # Discard any blank lines that appeared between list items (loose list)
        pending_blanks.clear
        content = line.sub(/^\s*[-*+]\s+/, '').strip
        result << "<li>#{content}</li>"
      elsif line.strip.empty? && in_list
        # Blank line inside a list — hold it until we know if the list continues
        pending_blanks << line
      else
        if in_list
          result << '</ul>'
          in_list = false
          result.concat(pending_blanks)
          pending_blanks = []
        end
        result << line
      end
    end

    # Close list if still open
    if in_list
      result << '</ul>'
    else
      result.concat(pending_blanks)
    end

    result.join
  end

  def self.convert_ordered_lists(html)
    lines = html.lines
    result = []
    in_list = false
    pending_blanks = []

    lines.each do |line|
      # Check for ordered list item (starts with number followed by .)
      if line.match?(/^\s*\d+\.\s+(.+)/)
        unless in_list
          result << '<ol>'
          in_list = true
        end
        # Discard any blank lines that appeared between list items (loose list)
        pending_blanks.clear
        content = line.sub(/^\s*\d+\.\s+/, '').strip
        result << "<li>#{content}</li>"
      elsif line.strip.empty? && in_list
        # Blank line inside a list — hold it until we know if the list continues
        pending_blanks << line
      else
        if in_list
          result << '</ol>'
          in_list = false
          result.concat(pending_blanks)
          pending_blanks = []
        end
        result << line
      end
    end

    # Close list if still open
    if in_list
      result << '</ol>'
    else
      result.concat(pending_blanks)
    end

    result.join
  end

  def self.convert_tables(html)
    lines = html.lines
    result = []
    i = 0

    while i < lines.length
      # Detect table: current line has pipes and next line is a separator (|---|)
      if lines[i].match?(/^\s*\|.+\|/) && i + 1 < lines.length && lines[i + 1].match?(/^\s*\|[\s\-:|]+\|/)
        table_lines = []
        j = i
        while j < lines.length && lines[j].match?(/^\s*\|.+\|/)
          table_lines << lines[j]
          j += 1
        end

        header_cells = parse_table_row(table_lines[0])
        data_rows = table_lines[2..].map { |row| parse_table_row(row) }

        table_html = "<table>\n<thead>\n<tr>"
        header_cells.each { |cell| table_html += "<th>#{cell}</th>" }
        table_html += "</tr>\n</thead>\n<tbody>\n"
        data_rows.each do |row|
          table_html += "<tr>"
          row.each { |cell| table_html += "<td>#{cell}</td>" }
          table_html += "</tr>\n"
        end
        table_html += "</tbody>\n</table>\n"

        result << table_html
        i = j
      else
        result << lines[i]
        i += 1
      end
    end

    result.join
  end

  def self.parse_table_row(line)
    parts = line.split('|')
    # Remove leading/trailing empty strings from outer pipes
    parts = parts[1..] if parts.first&.strip&.empty?
    parts = parts[0..-2] if parts.last&.strip&.empty?
    parts.map(&:strip)
  end

  def self.convert_paragraphs(html)
    # Split on double newlines to identify paragraph blocks
    blocks = html.split(/\n\n+/)

    blocks.map do |block|
      block = block.strip
      next block if block.empty?

      # Don't wrap if already HTML tags
      if block.start_with?('<h1>', '<h2>', '<h3>', '<ul>', '<ol>', '<hr>', '<pre>', '<blockquote>', '<table>')
        block
      else
        # Check if entire block is just a list or header tag
        if block.match?(/^<(li|h\d|hr|ul|ol)/)
          block
        else
          # Wrap in paragraph tags, preserving internal newlines as <br>
          lines = block.split("\n")
          if lines.length > 1
            "<p>#{lines.join('<br>')}</p>"
          else
            "<p>#{block}</p>"
          end
        end
      end
    end.join("\n")
  end
end
