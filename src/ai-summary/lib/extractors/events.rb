# frozen_string_literal: false

# Recording-on intervals from RecordStatusEvent pairs.

module Extractors
  class EventsExtractor
    # Returns an ordered array of [start_ts, stop_ts] pairs covering each recording-on interval.
    def self.extract_start_stop_recording_intervals(events_doc)
      intervals     = []
      current_start = nil

      events_doc.xpath("//event[@eventname='RecordStatusEvent']").each do |ev|
        status = ev.at_xpath('status')&.text&.strip
        ts     = ev['timestamp'].to_i
        next unless ts > 0

        if status == 'true'
          current_start ||= ts
        elsif status == 'false' && current_start
          intervals << [current_start, ts]
          current_start = nil
        end
      end
      intervals << [current_start, nil] if current_start

      intervals
    end
  end
end
