# frozen_string_literal: false

# Meeting metadata: what the process stage reads from it and what it writes
# to metadata.xml. The caller loads the BigBlueButton recording library.

require 'nokogiri'

def extract_meta_prompt_addition(raw_archive_dir)
  meeting_metadata = BigBlueButton::Events.get_meeting_metadata("#{raw_archive_dir}/events.xml")
  meeting_metadata['bbb-ai-summary-prompt-addition'].to_s
end

# Meeting metadata gets copied into metadata.xml, which is served publicly with
# the published recording. Keys carrying credentials (e.g. the La Suite Docs
# access token) or internal prompt instructions must never be published.
SENSITIVE_META_KEY_PATTERN = /token|secret|password|api[-_]?key/i
EXCLUDED_META_KEYS = %w[bbb-ai-summary-prompt-addition].freeze

def publishable_meeting_metadata(raw_archive_dir)
  BigBlueButton::Events.get_meeting_metadata("#{raw_archive_dir}/events.xml").reject do |key, _value|
    k = key.to_s
    EXCLUDED_META_KEYS.include?(k) || k.match?(SENSITIVE_META_KEY_PATTERN)
  end
end

# Helper method to build complete metadata XML
def build_metadata_xml(meeting_id, events_doc, raw_archive_dir)
  # Extract timing information
  meeting_start = events_doc.xpath("//event")[0][:timestamp]
  meeting_end = events_doc.xpath("//event").last[:timestamp]

  match = /.*-(\d+)$/.match(meeting_id)
  real_start_time = match[1]
  real_end_time = (real_start_time.to_i + (meeting_end.to_i - meeting_start.to_i)).to_s

  # Build initial XML structure
  builder = Builder::XmlMarkup.new(:indent => 2)
  xml = builder.recording {
    builder.id(meeting_id)
    builder.state("processed")
    builder.published(false)
    builder.start_time(real_start_time)
    builder.end_time(real_end_time)
    builder.participants(BigBlueButton::Events.get_num_participants(events_doc))
    builder.playback
    builder.meta {
      publishable_meeting_metadata(raw_archive_dir).each { |k,v|
        builder.method_missing(k, v)
      }
    }
  }

  # Parse and append breakout room info if present
  metadata = Nokogiri::XML(xml)
  recording = metadata.root

  [events_doc.xpath("//meeting"),
   events_doc.xpath("//breakout"),
   events_doc.xpath("//breakoutRooms")].each do |nodes|
    recording << nodes if nodes.any?
  end

  # Format with no blanks
  Nokogiri::XML(metadata.to_xml) { |x| x.noblanks }
end
