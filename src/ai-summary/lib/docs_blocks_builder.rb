# frozen_string_literal: false

# The BlockNote document published as ai-summary.json.

# Builds the BlockNote document published as ai-summary.json (the format La
# Suite Docs imports). It mirrors the sections of the markdown report.
class DocsBlocksBuilder
  # +data+ is the hash given to the markdown template: :strings, :notes_content,
  # :attendees, :polls, :transcript_diarized, :transcript, :transcript_gaps, :summary,
  # :action_items, :word_count.
  def initialize(data)
    @data    = data
    @strings = data[:strings]
  end

  # The document: an array of BlockNote blocks.
  def blocks
    @blocks = []
    add_notes
    add_attendees
    add_polls
    add_transcript
    add_summary
    add_action_items
    add_word_count
    @blocks
  end

  private

  def present?(value)
    value && !value.empty?
  end

  def text_node(text, bold: false, italic: false)
    styles = {}
    styles[:bold] = true if bold
    styles[:italic] = true if italic
    { type: "text", text: text.to_s, styles: styles }
  end

  def paragraph(*nodes)
    @blocks << { type: "paragraph", content: nodes.flatten }
  end

  def heading(text, level)
    @blocks << { type: "heading", props: { level: level }, content: [text_node(text)] }
  end

  def bullet(*nodes)
    @blocks << { type: "bulletListItem", content: nodes.flatten }
  end

  def divider
    @blocks << { type: "divider" }
  end

  # Splits "**bold** rest" into styled text nodes.
  def inline_nodes(text)
    text.split(/(\*\*[^*]+\*\*)/).reject(&:empty?).map do |part|
      part.start_with?('**') && part.end_with?('**') ? text_node(part[2..-3], bold: true) : text_node(part)
    end
  end

  def add_notes
    heading(@strings["heading_shared_notes"], 1)
    notes = @data[:notes_content]
    if present?(notes)
      notes.gsub(/<[^>]+>/, '').strip.split("\n").each do |line|
        next if line.strip.empty?

        paragraph(text_node(line.strip))
      end
    else
      paragraph(text_node(@strings["no_notes"]))
    end
    divider
  end

  def add_attendees
    attendees = @data[:attendees]
    return unless present?(attendees)

    heading("#{@strings['heading_attendees']} (#{attendees.length})", 2)
    attendees.each { |name| bullet(text_node(name)) }
    divider
  end

  def add_polls
    polls = @data[:polls]
    return unless present?(polls)

    heading("#{@strings['heading_poll_results']} (#{polls.length})", 2)
    polls.each_with_index do |poll, idx|
      heading("#{@strings['poll_prefix']} #{idx + 1}: #{poll[:question]}", 3)
      poll[:answers].each do |answer|
        vote_label = answer[:votes] == 1 ? @strings["vote_singular"] : @strings["vote_plural"]
        bullet(text_node(answer[:text], bold: true), text_node(": #{answer[:votes]} #{vote_label}"))
      end
    end
    divider
  end

  def add_transcript
    diarized = @data[:transcript_diarized]
    transcript = @data[:transcript]
    if present?(diarized)
      heading(@strings["heading_transcription_diarized"], 2)
      gaps = @data[:transcript_gaps]
      if present?(gaps)
        notice = @strings.fetch('transcript_gaps_notice', 'Part of the audio could not be transcribed:')
        paragraph(text_node("#{notice} #{gaps.join('; ')}.", italic: true))
      end
      diarized.each do |cue|
        paragraph(text_node("[#{cue[:start]} → #{cue[:end]}] #{cue[:speaker]}:", bold: true), text_node(" #{cue[:text]}"))
      end
      divider
    elsif present?(transcript)
      heading(@strings["heading_transcription"], 2)
      transcript.split("\n").each do |line|
        next if line.strip.empty?

        paragraph(text_node(line.strip))
      end
      divider
    end
  end

  def add_summary
    summary = @data[:summary]
    return unless present?(summary)

    heading(@strings["heading_summary"], 2)
    summary.split("\n").each do |line|
      line = line.strip
      next if line.empty?

      if (m = line.match(/\A#+\s+(.*)\z/))
        heading(m[1], 3)
      elsif (m = line.match(/\A[-*]\s+(.*)\z/))
        bullet(inline_nodes(m[1]))
      else
        paragraph(inline_nodes(line))
      end
    end
    divider
  end

  def add_action_items
    action_items = @data[:action_items]
    return unless present?(action_items)

    heading(@strings["heading_action_items"], 2)
    action_items.each do |ai|
      at = ai[:at] ? " (#{ai[:at]})" : ''
      bullet(text_node("#{ai[:owner]}:", bold: true), text_node(" #{ai[:label]}#{at}"))
    end
    divider
  end

  def add_word_count
    return unless @data[:word_count]

    paragraph(text_node("#{@strings['word_count_label']} #{@data[:word_count]} #{@strings['word_count_unit']}", italic: true))
  end
end
