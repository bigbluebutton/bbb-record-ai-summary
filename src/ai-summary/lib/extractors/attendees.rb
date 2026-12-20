# frozen_string_literal: false

# Unique participant names from ParticipantJoinEvent.

module Extractors
  class AttendeesExtractor
    def self.extract(events_doc, logger)
      attendees = []

      # Get unique participant names from ParticipantJoinEvent
      events_doc.xpath("//event[@eventname='ParticipantJoinEvent']/name").each do |name_node|
        name = name_node.text.strip
        attendees << name unless attendees.include?(name) || name.empty?
      end

      logger.info("Extracted #{attendees.length} attendees")
      attendees.any? ? attendees.sort : []
    end
  end
end
