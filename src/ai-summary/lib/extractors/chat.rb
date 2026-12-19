# frozen_string_literal: false

# Public chat messages. The caller loads the BigBlueButton recording library.

require 'nokogiri'

module Extractors
  class ChatExtractor
    # Event names used across different BBB versions for public chat messages
    CHAT_EVENT_NAMES = %w[GroupChatMessageBroadcastEvent PublicChatEvent].freeze

    # Public chat as [{ timestamp_ms:, sender:, message: }], times as positions
    # in the recording with its pauses removed.
    #
    # Uses BigBlueButton::Events.get_chat_events when the BBB core library has
    # it, so the summary follows the same rules as the other recording formats:
    # anonymized senders (bbb-anonymize-chat), deleted messages and their
    # replies gone, edited messages with their final text. A cleared chat is
    # left out as well: clearing is a moderator removing the messages.
    #
    # Falls back to reading the events directly (none of the above) when the
    # helper is missing or fails, as with the dev shim or an older BBB.
    def self.extract(events_doc, recording_start_ms, logger, recording_intervals: [], bbb_props: {})
      messages = extract_with_library(events_doc, logger, bbb_props)
      return messages if messages

      extract_from_events(events_doc, recording_start_ms, logger, recording_intervals: recording_intervals)
    end

    def self.extract_with_library(events_doc, logger, bbb_props)
      events = BigBlueButton::Events
      return nil unless events.respond_to?(:get_chat_events) && events.respond_to?(:first_event_timestamp) &&
                        events.respond_to?(:last_event_timestamp)

      first = events.first_event_timestamp(events_doc)
      last  = events.last_event_timestamp(events_doc)
      return nil if first.nil? || last.nil?

      # The helper stops before an event at the end time; +1 keeps a message
      # sent in the last millisecond.
      chats = events.get_chat_events(events_doc, first, last + 1, bbb_props || {})
      cleared = chats.count { |c| c[:out] }
      messages = chats.reject { |c| c[:out] }.filter_map do |chat|
        text = html_to_text(chat[:message])
        next if text.empty? || chat[:in].nil?

        { timestamp_ms: chat[:in].to_i, sender: chat[:sender].to_s, message: text }
      end
      messages.sort_by! { |m| m[:timestamp_ms] }

      logger.info("Extracted #{messages.size} public chat message(s) with the BBB library" \
                  "#{cleared.positive? ? " (#{cleared} cleared message(s) left out)" : ''}")
      messages
    rescue StandardError => e
      logger.warn("BBB library chat extraction failed (#{e.class}: #{e.message}); reading chat events directly")
      nil
    end

    # Chat messages are stored as HTML. Returns their text: block ends become
    # spaces, tags go, entities are decoded.
    def self.html_to_text(html)
      spaced = html.to_s.gsub(%r{<br\s*/?>|</p>|</div>|</li>}i, ' ')
      Nokogiri::HTML.fragment(spaced).text.gsub(/[[:space:]]+/, ' ').strip
    end

    def self.extract_from_events(events_doc, recording_start_ms, logger, recording_intervals: [])
      # Build userId → display name map
      user_names = {}
      events_doc.xpath("//event[@eventname='ParticipantJoinEvent']").each do |event|
        user_id = event.at_xpath('userId')&.text.to_s.strip
        name    = event.at_xpath('name')&.text.to_s.strip
        user_names[user_id] = name unless user_id.empty? || name.empty?
      end

      messages = []

      CHAT_EVENT_NAMES.each do |event_name|
        events_doc.xpath("//event[@eventname='#{event_name}']").each do |event|
          sender_id     = event.at_xpath('senderId')&.text.to_s.strip
          event_ts      = event['timestamp'].to_i
          raw_message   = event.at_xpath('message')&.text.to_s

          next if sender_id.empty? || event_ts == 0

          plain_message = strip_html(raw_message).strip
          next if plain_message.empty?

          # Compute pause-adjusted playback position.
          # Fallback: offset from the recording start when no recording
          # intervals are available. Both are `timestamp` attributes.
          playback_ms = if recording_intervals.empty?
            event_ts - recording_start_ms
          else
            get_playback_offset_ms(event_ts, recording_intervals)
          end
          next if playback_ms.nil?

          messages << {
            timestamp_ms: playback_ms,
            sender:       user_names[sender_id] || sender_id,
            message:      plain_message
          }
        end
      end

      # Deduplicate identical messages that may appear in both event types
      messages.uniq! { |m| [m[:sender], m[:message], m[:timestamp_ms]] }
      messages.sort_by! { |m| m[:timestamp_ms] }

      logger.info("Extracted #{messages.size} public chat message(s) from the events (no anonymization, deletions or edits)")
      messages
    end

    def self.strip_html(html)
      # Nokogiri decodes XML entities when reading .text, so raw_message may
      # contain literal HTML tags (e.g. "<p>hello</p>"). Strip them to plain text.
      html.gsub(/<[^>]+>/, ' ').gsub(/\s+/, ' ').strip
    end

    # Returns the pause-adjusted playback position (ms) for a BBB server timestamp,
    # or nil if the timestamp falls outside all recording intervals (pre-recording or paused).
    def self.get_playback_offset_ms(msg_ts, intervals)
      elapsed = 0
      intervals.each do |start_ts, stop_ts|
        return nil if msg_ts < start_ts

        if stop_ts.nil? || msg_ts <= stop_ts
          return elapsed + (msg_ts - start_ts)
        end

        elapsed += stop_ts - start_ts
      end
      nil
    end
  end
end
