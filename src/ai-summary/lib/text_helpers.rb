# frozen_string_literal: false

# Small text and time helpers used by the extractors and the stage.

# Helper method to convert HTML to plain text
def html_to_plain_text(html_content)
  return "" if html_content.nil? || html_content.empty?

  text = html_content.dup
  # Remove style, script, and head tags with their content
  text.gsub!(/<(style|script|head)[^>]*>.*?<\/\1>/im, '')
  # Strip remaining HTML tags
  text.gsub!(/<[^>]*>/, "\n")
  # Remove HTML entities (numeric and named)
  text.gsub!(/&#\d+;|&[a-z]+;/i, ' ')
  # Remove Etherpad IDs (e.g., g.xxxxx$notes)
  text.gsub!(/^g\.\w+\$\w+\s*$/m, '')
  text.strip
end

# Convert a VTT timestamp string "HH:MM:SS.mmm" to milliseconds
def vtt_timestamp_to_ms(ts)
  return 0 if ts.nil? || ts.empty?
  parts = ts.split(':')
  return 0 unless parts.length == 3
  hours   = parts[0].to_i
  minutes = parts[1].to_i
  sec_ms  = parts[2].split('.')
  seconds = sec_ms[0].to_i
  millis  = (sec_ms[1] || '0').to_i
  (hours * 3_600_000) + (minutes * 60_000) + (seconds * 1_000) + millis
end

# Merge consecutive cues from the same speaker when the gap between them is below gap_ms.
# Used for display only — the underlying WebVTT file is not affected.
def group_transcript_cues(cues, gap_ms: 5000)
  return [] if cues.empty?

  groups = []
  current = cues.first.dup.tap { |c| c[:text] = c[:text].dup }

  cues[1..].each do |cue|
    gap = vtt_timestamp_to_ms(cue[:start]) - vtt_timestamp_to_ms(current[:end])
    if cue[:speaker] == current[:speaker] && gap < gap_ms
      current[:end]  = cue[:end]
      current[:text] = "#{current[:text]} #{cue[:text]}"
    else
      groups << current
      current = cue.dup.tap { |c| c[:text] = c[:text].dup }
    end
  end

  groups << current
  groups
end
